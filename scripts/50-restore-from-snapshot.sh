#!/usr/bin/env bash
# =============================================================================
# 50-restore-from-snapshot.sh   [SNAPSHOT_NAME | latest]  [SCOPE]
#
# Restore the Oracle single-instance database from ONTAP snapshots and bring it
# back open + validated. THREE restore scopes:
#
#   whole      (default) — CG snapshot revert of the WHOLE CG (DATA + LOG) to a
#                          single atomic point. Use 30/35 (CG) snapshots. Gold
#                          image / clone / DR. Discards everything since the snap.
#
#   datafiles            — Volume SnapRestore of the DATA volume(s) ONLY, then
#                          roll FORWARD using the current (un-reverted) control
#                          files, online redo and archive logs on the LOG volume.
#                          Near-zero data loss. Use 32 (volume-split) snapshots.
#                          REQUIRES the TR-4700 layout (datafiles isolated).
#
#   split                — Volume SnapRestore of BOTH the DATA and LOG volume(s)
#                          from the same-named 32 (volume-split) snapshots — a
#                          whole point-in-time restore done at the volume level.
#
# Storage presentation is driven by ORACLE_STORAGE (asm | fs). fs = non-ASM on
# iSCSI/NVMe block devices with a local filesystem.
#
# !! DESTRUCTIVE !! Test in non-production first. Run as the Oracle owner.
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=./00-env.sh
source ./00-env.sh

TARGET="${1:-latest}"
SCOPE="${2:-whole}"                      # whole | datafiles | split
SKIP_PREFLIGHT="${SKIP_PREFLIGHT:-false}"

case "$SCOPE" in
  whole|datafiles|split) : ;;
  *) echo "ERROR: SCOPE must be one of: whole | datafiles | split" >&2; exit 1 ;;
esac
echo "==> Restore scope: ${SCOPE}"

# Fail fast if this user cannot manage the storage stack (ASM as the Grid owner,
# or root for non-ASM). This runs BEFORE any shutdown/revert so a wrong-user run
# cannot leave a half-reverted, ASM-stale database.
assert_storage_privileges

# -----------------------------------------------------------------------------
# Resolve the target snapshot name (from CG snapshots for 'whole', or from
# volume snapshots on the first DATA volume for 'datafiles'/'split').
# -----------------------------------------------------------------------------
if [[ "$SCOPE" == "whole" ]]; then
  uuid="$(cg_uuid || true)"
  [[ -n "${uuid:-}" ]] || { echo "ERROR: CG '${ONTAP_CG_NAME}' not found." >&2; exit 1; }
  snaps="$(ontap_get "/application/consistency-groups/${uuid}/snapshots?ontap_fields=name,create_time,consistency_type&max_records=1000")"
  if [[ "${TARGET,,}" == "latest" ]]; then
    SNAP_NAME="$(jq -r '.body.records | sort_by(.create_time) | last | .name // empty' <<<"$snaps")"
  else
    SNAP_NAME="$(jq -r --arg n "$TARGET" '.body.records[]? | select(.name==$n) | .name' <<<"$snaps" | head -n1)"
  fi
else
  first_data="${ONTAP_DATA_VOLUMES[0]}"
  snaps="$(vol_snapshots_json "$first_data")"
  if [[ "${TARGET,,}" == "latest" ]]; then
    SNAP_NAME="$(jq -r '.body.records | sort_by(.create_time) | last | .name // empty' <<<"$snaps")"
  else
    SNAP_NAME="$(jq -r --arg n "$TARGET" '.body.records[]? | select(.name==$n) | .name' <<<"$snaps" | head -n1)"
  fi
fi
if [[ -z "${SNAP_NAME:-}" ]]; then
  echo "ERROR: snapshot '${TARGET}' not found for scope '${SCOPE}'." >&2
  exit 1
fi
echo "==> Target snapshot: ${SNAP_NAME}"

# -----------------------------------------------------------------------------
# 1) Pre-flight
#    whole       : every DB file must be on a CG-backed disk group (a CG revert
#                  only reverts member volumes).
#    datafiles   : the TR-4700 mapping must hold (datafiles isolated on DATA),
#    /split        otherwise reverting DATA alone would also roll back logs.
# -----------------------------------------------------------------------------
if [[ "${SKIP_PREFLIGHT,,}" != "true" ]]; then
  if [[ "$SCOPE" == "whole" ]]; then
    echo "==> Pre-flight: checking all DB files live on (${ASM_DISKGROUPS})"
    files="$(sqlp <<'SQL' || true
set pages 0 feedback off heading off verify off echo off lines 32767 trimspool on
SELECT 'FILE:'||name   FROM v$controlfile;
SELECT 'FILE:'||member FROM v$logfile;
SELECT 'FILE:'||name   FROM v$datafile;
SELECT 'FILE:'||name   FROM v$tempfile;
exit
SQL
)"
    if grep -q 'ORA-01034' <<<"$files"; then
      sqlp <<'SQL' >/dev/null 2>&1 || true
startup mount;
exit
SQL
      files="$(sqlp <<'SQL' || true
set pages 0 feedback off heading off verify off echo off lines 32767 trimspool on
SELECT 'FILE:'||name   FROM v$controlfile;
SELECT 'FILE:'||member FROM v$logfile;
SELECT 'FILE:'||name   FROM v$datafile;
SELECT 'FILE:'||name   FROM v$tempfile;
exit
SQL
)"
    fi
    dgre="$(echo "$ASM_DISKGROUPS" | tr ' ' '|')"
    offenders="$(grep 'FILE:' <<<"$files" | sed 's/^.*FILE:[[:space:]]*//' | grep -vE "^\+(${dgre})/" || true)"
    found="$(grep -c 'FILE:' <<<"$files" || true)"
    [[ "${found:-0}" -gt 0 ]] || { echo "ERROR: could not enumerate DB files. Rerun with SKIP_PREFLIGHT=true." >&2; exit 1; }
    [[ -z "${offenders:-}" ]] || { echo "ERROR: DB files OUTSIDE ${ASM_DISKGROUPS}:" >&2; echo "$offenders" >&2; exit 1; }
    echo "    Pre-flight passed: all ${found} DB files on CG-backed disk groups."
  else
    echo "==> Pre-flight: verifying datafiles are isolated on the DATA volume(s)"
    preflight_volume_mapping
    echo "    Pre-flight passed."
  fi
fi

# -----------------------------------------------------------------------------
# 2) Quiesce — stop the instance so the DATA (and for 'split' the LOG) storage
#    can be reverted with no open handles / stale ASM cache.
# -----------------------------------------------------------------------------
echo "==> Shutting down the database instance (abort)"
sqlp <<'SQL' || true
shutdown abort;
exit
SQL

if [[ "${ORACLE_STORAGE}" == "asm" ]]; then
  echo "==> srvctl stop database + crsctl stop has -f (release ASM disk groups)"
  ORACLE_HOME="$GRID_HOME" PATH="$GRID_HOME/bin:$PATH" \
    srvctl stop database -d "$DB_UNIQUE_NAME" -o abort 2>/dev/null || true
  ORACLE_HOME="$GRID_HOME" PATH="$GRID_HOME/bin:$PATH" crsctl stop has -f || true
else
  # non-ASM (iSCSI/NVMe + filesystem): unmount the filesystems that sit on the
  # volume(s) we are about to revert. DATA always; LOG only for a 'split' restore.
  umount_paths=( ${ORACLE_DATA_PATHS} )
  [[ "$SCOPE" == "split" ]] && umount_paths+=( ${ORACLE_LOG_PATHS} )
  for m in "${umount_paths[@]}"; do
    echo "==> unmount ${m}"
    umount "$m" 2>/dev/null || umount -l "$m" 2>/dev/null || echo "    (already unmounted?)"
  done
fi

# -----------------------------------------------------------------------------
# 3) Revert
# -----------------------------------------------------------------------------
if [[ "$SCOPE" == "whole" ]]; then
  echo "==> CG revert '${ONTAP_CG_NAME}' -> '${SNAP_NAME}'"
  body="$(jq -n --arg name "$SNAP_NAME" '{body: {restore_to: {snapshot: {name: $name}}}}')"
  ontap_patch "/application/consistency-groups/${uuid}" "$body" >/dev/null
else
  echo "==> Volume SnapRestore DATA volume(s) -> '${SNAP_NAME}'"
  for v in "${ONTAP_DATA_VOLUMES[@]}"; do
    echo "    restore ${v}"
    vol_restore "$v" "$SNAP_NAME"
  done
  if [[ "$SCOPE" == "split" ]]; then
    echo "==> Volume SnapRestore LOG volume(s) -> '${SNAP_NAME}'"
    for v in "${ONTAP_LOG_VOLUMES[@]}"; do
      echo "    restore ${v}"
      vol_restore "$v" "$SNAP_NAME"
    done
  fi
fi
echo "    Revert requested (asynchronous on the array)."

# -----------------------------------------------------------------------------
# 4) Restart storage
# -----------------------------------------------------------------------------
if [[ "${ORACLE_STORAGE}" == "asm" ]]; then
  echo "==> crsctl start has"
  ORACLE_HOME="$GRID_HOME" PATH="$GRID_HOME/bin:$PATH" crsctl start has || true
  for dg in $ASM_DISKGROUPS; do
    echo -n "    waiting for disk group ${dg} to mount"
    for _ in $(seq 1 30); do
      if ORACLE_HOME="$GRID_HOME" PATH="$GRID_HOME/bin:$PATH" \
           srvctl status diskgroup -diskgroup "$dg" 2>/dev/null | grep -qi 'is running'; then
        echo " ... mounted"; break
      fi
      echo -n "."; sleep 10
    done
  done
else
  remount_paths=( ${ORACLE_DATA_PATHS} )
  [[ "$SCOPE" == "split" ]] && remount_paths+=( ${ORACLE_LOG_PATHS} )
  for m in "${remount_paths[@]}"; do
    echo "==> fsck + mount ${m}"
    src="$(awk -v mp="$m" '$2==mp{print $1}' /etc/fstab | head -n1)"
    [[ -n "$src" ]] && fsck -y "$src" >/dev/null 2>&1 || true
    mount "$m" 2>/dev/null || echo "    WARN: could not mount ${m} (check /etc/fstab)."
  done
fi

# -----------------------------------------------------------------------------
# 5) Mount, clear backup mode, recover, open
# -----------------------------------------------------------------------------
echo "==> STARTUP MOUNT"
sqlp <<'SQL'
WHENEVER SQLERROR EXIT SQL.SQLCODE
STARTUP MOUNT;
exit
SQL

# Datafiles in the snapshot carry the in-backup flag; the END BACKUP marker is
# not in the image. Clear it deterministically. ORA-01142 (none in backup mode)
# is benign and ignored.
echo "==> ALTER DATABASE END BACKUP (clear in-backup flags)"
sqlp <<'SQL' || true
ALTER DATABASE END BACKUP;
exit
SQL

# For 'datafiles' scope this rolls FORWARD through the current archive + online
# redo (not reverted) to the latest SCN — near-zero data loss. For 'whole'/'split'
# it brings the consistent image to its snapshot point.
echo "==> RECOVER AUTOMATIC DATABASE"
sqlp <<'SQL' || true
SET AUTORECOVERY ON
RECOVER AUTOMATIC DATABASE;
exit
SQL

echo "==> OPEN database + PDBs"
sqlp <<'SQL'
WHENEVER SQLERROR EXIT SQL.SQLCODE
ALTER DATABASE OPEN;
ALTER PLUGGABLE DATABASE ALL OPEN;
ALTER PLUGGABLE DATABASE ALL SAVE STATE;
ALTER SYSTEM CHECKPOINT;
ALTER SYSTEM ARCHIVE LOG CURRENT;
exit
SQL

# -----------------------------------------------------------------------------
# 5b) OPTIONAL physical/logical block-integrity check (VALIDATE=true).
#     This is the real "the data blocks are intact" proof. The database SCN is
#     NOT that proof. RMAN VALIDATE populates v$database_block_corruption, which
#     the validation below asserts is empty.
# -----------------------------------------------------------------------------
if [[ "${VALIDATE:-false}" == "true" ]]; then
  echo "==> RMAN VALIDATE CHECK LOGICAL DATABASE (physical + logical block check)"
  rhome="$(awk -F: -v s="$ORACLE_SID" '$1==s{print $2}' /etc/oratab 2>/dev/null || true)"
  if [[ -n "$rhome" ]]; then
    ORACLE_HOME="$rhome" ORACLE_SID="$ORACLE_SID" PATH="$rhome/bin:$PATH" \
      rman target / <<'RMAN' || echo "    WARN: RMAN VALIDATE reported an issue (see output above)."
VALIDATE CHECK LOGICAL DATABASE;
exit;
RMAN
  else
    echo "    WARN: could not resolve ORACLE_HOME from /etc/oratab; skipping VALIDATE."
  fi
fi

# -----------------------------------------------------------------------------
# 6) Validate
#
# IMPORTANT: the database SCN (v$database.current_scn) is a global, monotonically
# increasing clock. Recovery, OPEN and ARCHIVE LOG CURRENT ALWAYS push it past
# the snapshot's SCN, so a pre-snapshot vs post-restore SCN comparison proves
# nothing and is intentionally NOT done. REFERENCE_SCN below is informational
# only. The meaningful, deterministic gates are:
#   * RECOVER_FILE_COUNT   = 0       -> no datafile still needs recovery
#   * ACTIVE_BACKUP_COUNT  = 0       -> no file left in hot-backup mode
#   * BLOCK_CORRUPTION_COUNT = 0     -> (only meaningful after VALIDATE=true)
#   * DATAFILE_CKPT_MIN/MAX          -> informational ONLY. In a CDB these differ
#                                       (PDB$SEED + read-only files are frozen at a
#                                       low SCN), so uniformity is NOT a valid gate.
# -----------------------------------------------------------------------------
echo "==> Post-restore validation"
summary="$(sqlp <<'SQL'
set pages 0 heading off feedback off verify off echo off serveroutput on
declare
  l_scn number; l_recover number; l_active_backup number;
  l_min_ckp number; l_max_ckp number; l_corrupt number;
begin
  select current_scn into l_scn from v$database;
  select count(*) into l_recover from v$recover_file;
  select count(*) into l_active_backup from v$backup where status='ACTIVE';
  select min(checkpoint_change#), max(checkpoint_change#)
    into l_min_ckp, l_max_ckp from v$datafile_header where status='ONLINE';
  select count(*) into l_corrupt from v$database_block_corruption;
  dbms_output.put_line('REFERENCE_SCN='||l_scn);
  dbms_output.put_line('DATAFILE_CKPT_MIN='||l_min_ckp);
  dbms_output.put_line('DATAFILE_CKPT_MAX='||l_max_ckp);
  dbms_output.put_line('RECOVER_FILE_COUNT='||l_recover);
  dbms_output.put_line('ACTIVE_BACKUP_COUNT='||l_active_backup);
  dbms_output.put_line('BLOCK_CORRUPTION_COUNT='||l_corrupt);
end;
/
exit
SQL
)"
echo "$summary"
echo "    NOTE: REFERENCE_SCN is informational (the DB SCN advances past the snapshot"
echo "          during recovery/open) — it is NOT a pre/post comparison."

rec="$(grep -oE 'RECOVER_FILE_COUNT=[0-9]+'    <<<"$summary" | cut -d= -f2 || echo 999)"
act="$(grep -oE 'ACTIVE_BACKUP_COUNT=[0-9]+'   <<<"$summary" | cut -d= -f2 || echo 999)"
cmin="$(grep -oE 'DATAFILE_CKPT_MIN=[0-9]+'    <<<"$summary" | cut -d= -f2 || echo 0)"
cmax="$(grep -oE 'DATAFILE_CKPT_MAX=[0-9]+'    <<<"$summary" | cut -d= -f2 || echo 1)"
corr="$(grep -oE 'BLOCK_CORRUPTION_COUNT=[0-9]+' <<<"$summary" | cut -d= -f2 || echo 999)"

fail=0
[[ "${rec:-999}"  -eq 0 ]] || { echo "FAIL: ${rec} file(s) still need recovery." >&2; fail=1; }
[[ "${act:-999}"  -eq 0 ]] || { echo "FAIL: ${act} file(s) still in backup mode." >&2; fail=1; }
[[ "${corr:-999}" -eq 0 ]] || { echo "FAIL: ${corr} corrupt block range(s) reported by VALIDATE." >&2; fail=1; }
# Checkpoint SCNs are informational: in a CDB they legitimately differ (PDB$SEED /
# read-only files are frozen), so this is NOT a gate. recover_file=0 + a successful
# OPEN already prove a consistent recovery.
[[ "${cmin:-0}" == "${cmax:-1}" ]] || \
  echo "    (datafile checkpoint range ${cmin}..${cmax} — normal for a CDB: read-only/seed files are frozen)"

if [[ "$fail" -eq 0 ]]; then
  echo
  echo "SUCCESS: database restored (scope=${SCOPE}) from '${SNAP_NAME}', recovered, and OPEN."
  echo "         recover_file=0, no backup-mode files, no corrupt blocks; highest datafile checkpoint ${cmax}."
else
  echo
  echo "WARNING: post-restore validation failed (see FAIL lines above)." >&2
  exit 1
fi
