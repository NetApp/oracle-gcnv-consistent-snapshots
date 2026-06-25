#!/usr/bin/env bash
# =============================================================================
# 32-volume-split-snapshot.sh
# Application-consistent backup using SEPARATE per-volume snapshots of the
# datafile volume(s) and the log volume(s), inside ONE consistency group.
#
# Why volume snapshots (not a CG snapshot)? A CG snapshot is all-or-nothing
# across every member volume; to snapshot the datafiles and the logs at two
# different points in the begin/end-backup bracket you need native per-volume
# snapshots (which coexist with the CG). This is the classic NetApp/Oracle
# hot-backup sequence and it requires the TR-4700 layout: datafiles ISOLATED on
# the DATA volume(s); control files + online redo + archive + spfile on the LOG
# volume(s). The pre-flight enforces that before anything is taken.
#
# Sequence (blog ordering — END BACKUP before ARCHIVE LOG CURRENT, so the log
# snapshot captures the end-backup marker and is independently recoverable):
#   1. ALTER DATABASE BEGIN BACKUP                 (freeze datafile headers)
#   2. snapshot the DATA volume(s)                 (fuzzy datafiles)
#   3. ALTER DATABASE END BACKUP                   (always runs — see trap)
#   4. ALTER SYSTEM ARCHIVE LOG CURRENT            (flush backup-window redo)
#   5. BACKUP CONTROLFILE (binary + trace) onto the LOG volume
#   6. snapshot the LOG volume(s)                  (control + redo + archive)
#
# Requires: ARCHIVELOG mode, SYSDBA via OS auth, ADC (gcloud) on this host.
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=./00-env.sh
source ./00-env.sh

SNAP_NAME="${SNAP_ENV}_${SNAP_DB_NAME}_split_$(date +%Y%m%d_%H%M%S)_${SNAP_CHANGE_ID}"

# --- 0) Pre-flight: the split model is only safe on a compliant layout --------
if [[ "${PREFLIGHT_SKIP:-false}" != "true" ]]; then
  echo "==> Pre-flight: verifying datafiles are isolated on the DATA volume(s)"
  preflight_volume_mapping
  echo "    Pre-flight passed."
else
  echo "==> Pre-flight SKIPPED (PREFLIGHT_SKIP=true)"
fi

# Sanity: the volumes we intend to snapshot must resolve.
for v in "${ONTAP_DATA_VOLUMES[@]}" "${ONTAP_LOG_VOLUMES[@]}"; do
  [[ -n "$(vol_uuid "$v")" ]] || { echo "ERROR: volume '${v}' not found on SVM '${ONTAP_SVM}'." >&2; exit 1; }
done

backup_active_count() {
  local raw; raw="$(sqlp 2>&1 <<'SQL'
set pages 0 feedback off heading off verify off echo off
SELECT COUNT(*) FROM v$backup WHERE status='ACTIVE';
exit
SQL
)"
  db_int "$raw"
}

end_backup() {
  # Idempotent: only END BACKUP if files are still in backup mode.
  local active; active="$(backup_active_count || echo 0)"
  if [[ "${active:-0}" -gt 0 ]]; then
    echo "Ending hot-backup mode (${active} file(s) active)..."
    sqlp <<'SQL'
ALTER DATABASE END BACKUP;
exit
SQL
  fi
}
# SAFETY NET: never leave the database in backup mode, whatever happens.
trap end_backup EXIT

# --- 1) BEGIN BACKUP ---------------------------------------------------------
before="$(backup_active_count)"
echo "==> v\$backup ACTIVE before = ${before}"
if [[ "${before:-0}" -eq 0 ]]; then
  echo "==> [1] ALTER DATABASE BEGIN BACKUP"
  sqlp <<'SQL'
WHENEVER SQLERROR EXIT SQL.SQLCODE
ALTER DATABASE BEGIN BACKUP;
exit
SQL
fi

# --- 2) Snapshot the DATA volume(s) (datafiles, fuzzy) -----------------------
echo "==> [2] Snapshot DATA volume(s): ${ONTAP_DATA_VOLUMES[*]}  (snap=${SNAP_NAME})"
vol_snapshot_set "$SNAP_NAME" "${ONTAP_DATA_VOLUMES[@]}"

# --- 3) END BACKUP (explicit; trap remains as a backstop) --------------------
echo "==> [3] ALTER DATABASE END BACKUP"
end_backup

# --- 4) Flush the backup-window redo into an archived log --------------------
echo "==> [4] ALTER SYSTEM ARCHIVE LOG CURRENT"
sqlp <<'SQL'
WHENEVER SQLERROR EXIT SQL.SQLCODE
ALTER SYSTEM ARCHIVE LOG CURRENT;
exit
SQL

# --- 5) Back up the control file onto the LOG volume (binary + trace) ---------
# Binary copy lands on the LOG volume so it is captured by the step-6 snapshot;
# the trace is a CREATE CONTROLFILE script for manual rebuilds. For ASM the trace
# can only be written to a filesystem dir (CONTROLFILE_TRACE_DIR), so it is
# best-effort there; the binary copy is the one captured in the snapshot.
ts="$(date +%Y%m%d_%H%M%S)"
if [[ "${ORACLE_STORAGE}" == "asm" ]]; then
  log_dg="+${ORACLE_LOG_DISKGROUPS%% *}"            # first LOG disk group, e.g. +FRA
  CTRL_BIN_DEST="${CONTROLFILE_BIN_DEST:-${log_dg}}"
else
  log_path="${ORACLE_LOG_PATHS%% *}"               # first LOG mount, e.g. /orafra
  CTRL_BIN_DEST="${CONTROLFILE_BIN_DEST:-${log_path}/controlfile_backup}"
fi
CONTROLFILE_TRACE_DIR="${CONTROLFILE_TRACE_DIR:-${log_path:-/tmp}/controlfile_trace}"

# The trace target is ALWAYS a host filesystem path (ASM cannot hold a text
# trace), so the directory must exist before the DB server writes to it — this
# is what triggered ORA-01278 in ASM mode. Create it here (and, for non-ASM,
# the binary destination too). Best-effort: the binary copy is the important one.
mkdir -p "${CONTROLFILE_TRACE_DIR}" 2>/dev/null || true
[[ "${ORACLE_STORAGE}" != "asm" ]] && mkdir -p "${CTRL_BIN_DEST}" 2>/dev/null || true

echo "==> [5] BACKUP CONTROLFILE  binary=${CTRL_BIN_DEST}  trace_dir=${CONTROLFILE_TRACE_DIR}"
sqlp <<SQL || echo "    WARN: control-file backup reported an issue (continuing)."
WHENEVER SQLERROR CONTINUE
ALTER DATABASE BACKUP CONTROLFILE TO '${CTRL_BIN_DEST}/ctrl_${SNAP_DB_NAME}_${ts}.ctl' REUSE;
ALTER DATABASE BACKUP CONTROLFILE TO TRACE AS '${CONTROLFILE_TRACE_DIR}/ctrl_${SNAP_DB_NAME}_${ts}.trc' REUSE;
exit
SQL

# --- 6) Snapshot the LOG volume(s) (control + redo + archive + spfile) --------
echo "==> [6] Snapshot LOG volume(s): ${ONTAP_LOG_VOLUMES[*]}  (snap=${SNAP_NAME})"
vol_snapshot_set "$SNAP_NAME" "${ONTAP_LOG_VOLUMES[@]}"

trap - EXIT   # everything succeeded; disarm the safety net

# --- Capture a reference SCN for the audit trail -----------------------------
# Informational only: the DB SCN advances past this during any recovery/open,
# so it is a recoverability marker, NOT a value to diff against a restore.
post_scn="$(sqlp <<'SQL'
WHENEVER SQLERROR EXIT SQL.SQLCODE
set pages 0 feedback off heading off verify off echo off
SELECT current_scn FROM v$database;
exit
SQL
)"; post_scn="$(printf '%s\n' "$post_scn" | tail -n1 | tr -d '[:space:]')"

echo
echo "SUCCESS  (volume-split application-consistent backup)"
echo "  Snapshot name    : ${SNAP_NAME}"
echo "  DATA volume(s)   : ${ONTAP_DATA_VOLUMES[*]}"
echo "  LOG  volume(s)   : ${ONTAP_LOG_VOLUMES[*]}"
echo "  Reference SCN    : ${post_scn}  (informational recoverability marker; NOT a restore check)"
echo
echo "Restore options:"
echo "  - datafile-only roll-forward : ./50-restore-from-snapshot.sh ${SNAP_NAME} datafiles"
echo "  - whole point-in-time        : ./50-restore-from-snapshot.sh ${SNAP_NAME} split"
