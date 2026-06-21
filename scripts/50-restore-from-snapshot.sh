#!/usr/bin/env bash
# =============================================================================
# 50-restore-from-snapshot.sh   [SNAPSHOT_NAME | latest]
# Restore the Oracle single-instance database from an ONTAP Consistency Group
# snapshot and bring it back open + validated — the recovery half of the SLA.
#
# Flow:
#   1. Pre-flight: every control file / redo log / datafile / tempfile must live
#      on a CG-backed ASM disk group (reverting only reverts DATA + FRA).
#   2. Shut the instance down hard and stop the Oracle Restart (HAS) stack so ASM
#      releases the disk groups (reverting under a live ASM => stale cache).
#   3. ONTAP CG revert to the chosen snapshot (PATCH restore_to.snapshot.name).
#   4. Start HAS, wait for the ASM disk groups to remount.
#   5. STARTUP MOUNT -> END BACKUP (clear fuzzy flags) -> RECOVER AUTOMATIC
#      DATABASE -> OPEN -> open PDBs.
#   6. Validate: v$recover_file=0, no files left in backup mode.
#
# !! DESTRUCTIVE !! This discards all changes since the snapshot. Test in
# non-production first. Run as the Oracle software owner with SYSDBA OS auth.
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=./00-env.sh
source ./00-env.sh

TARGET="${1:-latest}"
SKIP_PREFLIGHT="${SKIP_PREFLIGHT:-false}"

uuid="$(cg_uuid || true)"
[[ -n "${uuid:-}" ]] || { echo "ERROR: CG '${ONTAP_CG_NAME}' not found." >&2; exit 1; }

# --- Resolve the target snapshot name ('latest' or an explicit name) ----------
snaps="$(ontap_get "/application/consistency-groups/${uuid}/snapshots?ontap_fields=name,create_time,consistency_type&max_records=1000")"
if [[ "${TARGET,,}" == "latest" ]]; then
  SNAP_NAME="$(jq -r '.body.records | sort_by(.create_time) | last | .name // empty' <<<"$snaps")"
else
  SNAP_NAME="$(jq -r --arg n "$TARGET" '.body.records[]? | select(.name==$n) | .name' <<<"$snaps" | head -n1)"
fi
if [[ -z "${SNAP_NAME:-}" ]]; then
  echo "ERROR: snapshot '${TARGET}' not found. Available:" >&2
  jq -r '.body.records | sort_by(.create_time)[].name' <<<"$snaps" >&2
  exit 1
fi
echo "==> Restore target snapshot: ${SNAP_NAME}"

# --- 1) Pre-flight: confirm every DB file is on a CG-backed disk group ---------
if [[ "${SKIP_PREFLIGHT,,}" != "true" ]]; then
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
  # If the DB is down it cannot be queried; mount it read-only to enumerate files.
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
  offenders="$(grep 'FILE:' <<<"$files" | sed 's/^.*FILE:[[:space:]]*//' \
    | grep -vE "^\+(${dgre})/" || true)"
  found="$(grep -c 'FILE:' <<<"$files" || true)"
  if [[ "${found:-0}" -eq 0 ]]; then
    echo "ERROR: could not enumerate DB files (DB unqueryable). Fix the DB or rerun with SKIP_PREFLIGHT=true." >&2
    exit 1
  fi
  if [[ -n "${offenders:-}" ]]; then
    echo "ERROR: these DB files are OUTSIDE the CG-backed disk groups (${ASM_DISKGROUPS}):" >&2
    echo "$offenders" >&2
    echo "Reverting would leave them inconsistent. Aborting before any change." >&2
    exit 1
  fi
  echo "    Pre-flight passed: all ${found} DB files are on CG-backed disk groups."
fi

# --- 2) Shut down DB + HAS so ASM releases the CG-backed disk groups -----------
echo "==> Shutting down the database instance (abort)"
sqlp <<'SQL' || true
shutdown abort;
exit
SQL

echo "==> srvctl stop database (target offline) + crsctl stop has -f"
ORACLE_HOME="$GRID_HOME" PATH="$GRID_HOME/bin:$PATH" \
  srvctl stop database -d "$DB_UNIQUE_NAME" -o abort 2>/dev/null || true
ORACLE_HOME="$GRID_HOME" PATH="$GRID_HOME/bin:$PATH" crsctl stop has -f || true

# --- 3) ONTAP CG revert to the chosen snapshot --------------------------------
echo "==> Reverting consistency group '${ONTAP_CG_NAME}' to snapshot '${SNAP_NAME}'"
body="$(jq -n --arg name "$SNAP_NAME" '{body: {restore_to: {snapshot: {name: $name}}}}')"
ontap_patch "/application/consistency-groups/${uuid}" "$body" >/dev/null
echo "    Revert requested (asynchronous on the array)."

# --- 4) Start HAS and wait for the ASM disk groups to remount -----------------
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

# --- 5) Mount, recover, open --------------------------------------------------
echo "==> STARTUP MOUNT"
sqlp <<'SQL'
WHENEVER SQLERROR EXIT SQL.SQLCODE
STARTUP MOUNT;
exit
SQL

# The snapshot was taken while the datafiles were in BEGIN BACKUP, so every file
# in the image carries the in-backup ("fuzzy") flag. The END BACKUP redo marker
# that would clear it was generated AFTER the snapshot and is not captured here,
# so clear the flag deterministically while mounted. ORA-01142 (no files in
# backup mode, e.g. a crash-consistent snapshot) is benign and ignored.
echo "==> ALTER DATABASE END BACKUP (clear in-backup flags captured by the snapshot)"
sqlp <<'SQL' || true
ALTER DATABASE END BACKUP;
exit
SQL

echo "==> RECOVER AUTOMATIC DATABASE (rolls forward from captured online redo)"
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

# --- 6) Validate --------------------------------------------------------------
echo "==> Post-restore validation"
summary="$(sqlp <<'SQL'
set pages 0 heading off feedback off verify off echo off serveroutput on
declare
  l_scn number; l_recover number; l_active_backup number;
begin
  select current_scn into l_scn from v$database;
  select count(*) into l_recover from v$recover_file;
  select count(*) into l_active_backup from v$backup where status='ACTIVE';
  dbms_output.put_line('POST_RESTORE_SCN='||l_scn);
  dbms_output.put_line('RECOVER_FILE_COUNT='||l_recover);
  dbms_output.put_line('ACTIVE_BACKUP_COUNT='||l_active_backup);
end;
/
exit
SQL
)"
echo "$summary"

rec="$(grep -oE 'RECOVER_FILE_COUNT=[0-9]+' <<<"$summary" | cut -d= -f2 || echo 999)"
act="$(grep -oE 'ACTIVE_BACKUP_COUNT=[0-9]+' <<<"$summary" | cut -d= -f2 || echo 999)"
if [[ "${rec:-999}" -eq 0 && "${act:-999}" -eq 0 ]]; then
  echo
  echo "SUCCESS: database restored from '${SNAP_NAME}', recovered, and OPEN."
  echo "         v\$recover_file=0, no files in backup mode."
else
  echo
  echo "WARNING: validation counters not clean (recover_file=${rec}, active_backup=${act})." >&2
  exit 1
fi
