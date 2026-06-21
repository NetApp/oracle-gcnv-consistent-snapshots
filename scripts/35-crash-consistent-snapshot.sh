#!/usr/bin/env bash
# =============================================================================
# 35-crash-consistent-snapshot.sh
# Take a CRASH-CONSISTENT ONTAP Consistency Group snapshot (no hot-backup mode).
# Faster and zero-coordination, but recovery relies on instance/crash recovery
# from online redo. Use for non-production clones, reporting, or DR drills.
# For production restore SLAs prefer 30-app-consistent-snapshot.sh.
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=./00-env.sh
source ./00-env.sh

uuid="$(cg_uuid || true)"
[[ -n "${uuid:-}" ]] || { echo "ERROR: CG '${ONTAP_CG_NAME}' not found. Run 10-ensure-consistency-group.sh first." >&2; exit 1; }

SNAP_NAME="${SNAP_ENV}_${SNAP_DB_NAME}_crashcons_$(date +%Y%m%d_%H%M%S)_${SNAP_CHANGE_ID}"

echo "==> Coordinating database I/O (checkpoint + archive current log) and recording SCN"
pre_scn="$(sqlp <<'SQL'
WHENEVER SQLERROR EXIT SQL.SQLCODE
ALTER SYSTEM CHECKPOINT;
ALTER SYSTEM ARCHIVE LOG CURRENT;
set pages 0 feedback off heading off verify off echo off
SELECT current_scn FROM v$database;
exit
SQL
)"
pre_scn="$(printf '%s\n' "$pre_scn" | tail -n1 | tr -d '[:space:]')"

echo "==> Creating crash-consistent CG snapshot: ${SNAP_NAME}"
body="$(jq -n --arg name "$SNAP_NAME" \
  '{body: {name: $name, consistency_type: "crash", comment: "Oracle crash-consistent snapshot"}}')"
ontap_post "/application/consistency-groups/${uuid}/snapshots" "$body" >/dev/null

echo
echo "SUCCESS"
echo "  Snapshot         : ${SNAP_NAME}"
echo "  Consistency type : crash"
echo "  SCN at snapshot  : ${pre_scn}"
echo "  Consistency group: ${ONTAP_CG_NAME} (uuid=${uuid})"
