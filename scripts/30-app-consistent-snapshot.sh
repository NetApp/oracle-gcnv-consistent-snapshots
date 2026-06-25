#!/usr/bin/env bash
# =============================================================================
# 30-app-consistent-snapshot.sh
# Take an APPLICATION-CONSISTENT ONTAP Consistency Group snapshot of an Oracle
# single-instance database.
#
# Flow (atomic, failure-safe):
#   1. ALTER DATABASE BEGIN BACKUP        (freeze datafile headers; DB stays open)
#   2. ONTAP CG snapshot (consistency_type=application) over all DATA + FRA volumes
#   3. ALTER DATABASE END BACKUP          (always runs, even on error — see trap)
#   4. ALTER SYSTEM ARCHIVE LOG CURRENT   (close the backup; capture redo + SCN)
#
# TOPOLOGY NOTE — single CG vs the classic two-CG hot-backup procedure:
#   The textbook procedure uses TWO consistency groups (Datafiles, Logs) and TWO
#   snapshots: snapshot datafiles in BEGIN BACKUP, END BACKUP, ARCHIVE LOG
#   CURRENT, then snapshot the logs — the second snapshot is mandatory because
#   the two images are non-atomic and the datafile image needs the post-backup
#   archived redo to recover.
#   Here a SINGLE CG spans DATA + FRA and is snapshotted in ONE atomic call, so
#   the online redo logs (in +DATA) are captured at the same instant as the
#   fuzzy datafiles. Recovery rolls forward from that captured online redo, so
#   the separate "logs snapshot" is unnecessary. The END BACKUP marker is NOT in
#   the image, so the restore script clears the in-backup flag at MOUNT with
#   ALTER DATABASE END BACKUP (see 50-restore-from-snapshot.sh).
#
# Requires: ARCHIVELOG mode, SYSDBA via OS auth, and ADC (gcloud) on this host.
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=./00-env.sh
source ./00-env.sh

uuid="$(cg_uuid || true)"
[[ -n "${uuid:-}" ]] || { echo "ERROR: CG '${ONTAP_CG_NAME}' not found. Run 10-ensure-consistency-group.sh first." >&2; exit 1; }

SNAP_NAME="${SNAP_ENV}_${SNAP_DB_NAME}_appcons_$(date +%Y%m%d_%H%M%S)_${SNAP_CHANGE_ID}"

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
  # Idempotent: only issues END BACKUP if files are still in backup mode.
  local active; active="$(backup_active_count || echo 0)"
  if [[ "${active:-0}" -gt 0 ]]; then
    echo "Ending hot-backup mode (${active} file(s) active)..."
    sqlp <<'SQL'
ALTER DATABASE END BACKUP;
exit
SQL
  fi
}
# SAFETY NET: the database is NEVER left in backup mode, whatever happens.
trap end_backup EXIT

echo "==> Pre-check: datafiles already in backup mode?"
before="$(backup_active_count)"
echo "    v\$backup ACTIVE = ${before}"

if [[ "${before:-0}" -eq 0 ]]; then
  echo "==> ALTER DATABASE BEGIN BACKUP"
  sqlp <<'SQL'
WHENEVER SQLERROR EXIT SQL.SQLCODE
ALTER DATABASE BEGIN BACKUP;
exit
SQL
fi

echo "==> Creating application-consistent CG snapshot: ${SNAP_NAME}"
body="$(jq -n --arg name "$SNAP_NAME" \
  '{body: {name: $name, consistency_type: "application", comment: "Oracle app-consistent snapshot"}}')"
ontap_post "/application/consistency-groups/${uuid}/snapshots" "$body" >/dev/null

echo "==> Ending hot-backup mode + closing the backup"
end_backup
trap - EXIT   # explicit end succeeded; disarm the safety net

echo "==> ALTER SYSTEM ARCHIVE LOG CURRENT + capture SCN"
post_scn="$(sqlp <<'SQL'
WHENEVER SQLERROR EXIT SQL.SQLCODE
ALTER SYSTEM ARCHIVE LOG CURRENT;
set pages 0 feedback off heading off verify off echo off
SELECT current_scn FROM v$database;
exit
SQL
)"
post_scn="$(printf '%s\n' "$post_scn" | tail -n1 | tr -d '[:space:]')"

echo
echo "SUCCESS"
echo "  Snapshot         : ${SNAP_NAME}"
echo "  Consistency type : application"
echo "  Reference SCN    : ${post_scn}  (informational recoverability marker; NOT a restore check)"
echo "  Consistency group: ${ONTAP_CG_NAME} (uuid=${uuid})"
