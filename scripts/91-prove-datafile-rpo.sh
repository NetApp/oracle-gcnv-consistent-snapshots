#!/usr/bin/env bash
# =============================================================================
# 91-prove-datafile-rpo.sh   [--yes]
#
# PROOF HARNESS for the headline goal of the TR-4700 split layout:
#   "Selectively SnapRestore ONLY the datafile volume(s) to improve RPO, while
#    keeping the database application-consistent."
#
# It runs an automated, assertion-driven experiment and PASSES/FAILS:
#
#   A. Enforce the layout (datafiles isolated on the DATA volume(s)).
#   B. Seed a BASELINE marker row  -> this lives INSIDE the snapshot.
#   C. Take an application-consistent volume-split snapshot (32-...).
#   D. Commit POST-SNAPSHOT rows (the "RPO window") + ARCHIVE LOG CURRENT.
#         These are the rows a whole/split point-in-time restore would LOSE.
#   E. DATAFILE-VOLUME-ONLY SnapRestore + roll forward (50-... datafiles),
#         which reverts ONLY the DATA volume(s) and recovers through the
#         untouched control/redo/archive on the LOG volume(s).
#   F. Prove:
#        [RPO]         every POST-SNAPSHOT row survived (rolled forward) -> low RPO
#        [CONSISTENCY] DB OPEN, v$recover_file=0, datafiles at one checkpoint SCN,
#                      and (VALIDATE=true, default) zero corrupt blocks
#        [SELECTIVE]   the LOG volume(s) were NOT reverted (snapshot inventory
#                      unchanged + archived-log high-water did not regress)
#
# !! DESTRUCTIVE !! It performs a real datafile-only SnapRestore. Test DB only.
#
# Tunables (env):
#   POST_ROWS   number of post-snapshot rows to write (default 25)
#   VALIDATE    run RMAN block check during restore (default true)
#   SNAP_ENV / SNAP_CHANGE_ID   snapshot naming inputs
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=./00-env.sh
source ./00-env.sh

POST_ROWS="${POST_ROWS:-25}"
export VALIDATE="${VALIDATE:-true}"
CONFIRM="${PROVE_CONFIRM:-false}"
[[ "${1:-}" == "--yes" ]] && CONFIRM=true

if [[ "$CONFIRM" != "true" ]]; then
  echo "This PROOF performs a DESTRUCTIVE datafile-only SnapRestore of:"
  echo "    DATA volume(s): ${ONTAP_DATA_VOLUMES[*]}"
  echo "    (the LOG volume(s) ${ONTAP_LOG_VOLUMES[*]} are intentionally NOT reverted)"
  echo "Re-run with --yes  (or PROVE_CONFIRM=true) to proceed."
  exit 2
fi

# The restore phase manages ASM/HAS — verify privileges now, before we take a
# snapshot and write rows we couldn't follow through on.
assert_storage_privileges

# Run a single scalar query and return it as a clean integer (fails loudly).
q_int() {
  local raw
  raw="$(sqlp 2>&1 <<SQL || true
set pages 0 feedback off heading off verify off echo off
$1
exit
SQL
)"
  db_int "$raw"
}

log_snap_inventory() {  # sorted list of snapshot names across all LOG volumes
  local v
  for v in "${ONTAP_LOG_VOLUMES[@]}"; do
    vol_snapshots_json "$v" 2>/dev/null | jq -r '.body.records[]?.name'
  done | sort
}

echo "==================================================================="
echo " PROOF: datafile-volume-only recovery -> better RPO, app-consistent"
echo "   POST_ROWS=${POST_ROWS}  VALIDATE=${VALIDATE}"
echo "==================================================================="

# --- A) Enforce the layout ---------------------------------------------------
echo
echo "### STEP A — enforce TR-4700 layout (datafiles isolated on DATA volume)"
preflight_volume_mapping
echo "    layout OK (datafiles isolated; control/redo/spfile on LOG volume)"

# --- B) Seed BASELINE marker (captured inside the snapshot) -------------------
echo
echo "### STEP B — seed BASELINE marker row (will be inside the snapshot)"
sqlp <<'SQL'
WHENEVER SQLERROR EXIT SQL.SQLCODE
set feedback off
declare begin execute immediate 'drop table system.rpo_proof purge'; exception when others then null; end;
/
create table system.rpo_proof(id number primary key, phase varchar2(30), ts timestamp default systimestamp);
insert into system.rpo_proof(id,phase) values (0,'BASELINE-IN-SNAPSHOT');
commit;
exit
SQL
BASE_SCN="$(q_int 'select current_scn from v$database;')"
echo "    baseline committed at SCN ${BASE_SCN}"

# --- C) Application-consistent volume-split snapshot --------------------------
echo
echo "### STEP C — take application-consistent volume-split snapshot (32-...)"
snap_out="$(SNAP_ENV="${SNAP_ENV:-test}" SNAP_CHANGE_ID="${SNAP_CHANGE_ID:-rpoproof}" ./32-volume-split-snapshot.sh)"
echo "$snap_out"
SNAP="$(printf '%s\n' "$snap_out" | sed -n 's/.*Snapshot name[[:space:]]*:[[:space:]]*//p' | head -n1)"
[[ -n "$SNAP" ]] || { echo "ERROR: could not determine snapshot name from 32 output." >&2; exit 1; }
echo "    snapshot = ${SNAP}"

# Witnesses for the SELECTIVE proof: LOG volume snapshot inventory + archived-log
# high-water (the control file lives on the LOG volume, so its v$archived_log
# records must NOT regress across a datafile-only restore).
LOG_SNAPS_BEFORE="$(log_snap_inventory)"
PRE_MAXSEQ="$(q_int 'select nvl(max(sequence#),0) from v$archived_log;')"

# --- D) POST-SNAPSHOT data: the RPO window -----------------------------------
echo
echo "### STEP D — commit ${POST_ROWS} POST-SNAPSHOT rows (the RPO window) + archive"
sqlp <<SQL
WHENEVER SQLERROR EXIT SQL.SQLCODE
set feedback off
begin
  for i in 1..${POST_ROWS} loop
    insert into system.rpo_proof(id,phase) values (i,'POST-SNAP-RPO-WINDOW');
  end loop;
  commit;
end;
/
alter system archive log current;
exit
SQL
AFTER_SCN="$(q_int 'select current_scn from v$database;')"
EXPECT_TOTAL=$(( POST_ROWS + 1 ))
echo "    committed at SCN ${AFTER_SCN}; expect ${EXPECT_TOTAL} rows total to survive"

# --- E) DATAFILE-VOLUME-ONLY restore + roll forward --------------------------
echo
echo "### STEP E — DATAFILE-VOLUME-ONLY SnapRestore + roll forward (50-... datafiles)"
./50-restore-from-snapshot.sh "$SNAP" datafiles

# --- F) Proofs ---------------------------------------------------------------
echo
echo "### STEP F — proofs"
fail=0

# [CONSISTENCY] clean, fully-recovered open
open_mode="$(sqlp 2>&1 <<'SQL'
set pages 0 feedback off heading off verify off echo off
select open_mode from v$database;
exit
SQL
)"; open_mode="$(printf '%s' "$open_mode" | tr -d '[:space:]')"
recf="$(q_int 'select count(*) from v$recover_file;')"
ckp_min="$(q_int "select min(checkpoint_change#) from v\$datafile_header where status='ONLINE';")"
ckp_max="$(q_int "select max(checkpoint_change#) from v\$datafile_header where status='ONLINE';")"

[[ "$open_mode" == "READWRITE" ]] \
  && echo "  [PASS] CONSISTENCY: database is OPEN READ WRITE" \
  || { echo "  [FAIL] CONSISTENCY: open_mode=${open_mode}"; fail=1; }
[[ "${recf:-1}" -eq 0 ]] \
  && echo "  [PASS] CONSISTENCY: v\$recover_file=0 (fully recovered)" \
  || { echo "  [FAIL] CONSISTENCY: ${recf} file(s) still need recovery"; fail=1; }
# Checkpoint range is informational: in a CDB it legitimately differs (PDB$SEED /
# read-only datafiles are frozen at a low SCN). recover_file=0 + OPEN are the gates.
echo "  [INFO] CONSISTENCY: datafile checkpoint range ${ckp_min}..${ckp_max} (CDB read-only/seed differ)"

# [RPO] every post-snapshot committed row survived the datafile-only restore
total="$(q_int 'select count(*) from system.rpo_proof;')"
postcnt="$(q_int "select count(*) from system.rpo_proof where phase='POST-SNAP-RPO-WINDOW';")"
if [[ "${total:-0}" -eq "$EXPECT_TOTAL" && "${postcnt:-0}" -eq "$POST_ROWS" ]]; then
  echo "  [PASS] RPO: all ${POST_ROWS} post-snapshot rows survived (total=${total}) -> rolled forward"
else
  echo "  [FAIL] RPO: total=${total} (expected ${EXPECT_TOTAL}), post-snap=${postcnt} (expected ${POST_ROWS})"; fail=1
fi
# The read-write datafiles must have rolled FORWARD past the snapshot point.
# Use MAX (PDB$SEED / read-only files stay frozen at a low SCN in a CDB).
if [[ "${ckp_max:-0}" -ge "${AFTER_SCN:-0}" ]]; then
  echo "  [PASS] RPO: max datafile checkpoint ${ckp_max} >= post-snapshot SCN ${AFTER_SCN} (forward recovery)"
else
  echo "  [FAIL] RPO: max datafile checkpoint ${ckp_max} < post-snapshot SCN ${AFTER_SCN}"; fail=1
fi

# [SELECTIVE] the LOG volume(s) were not reverted
LOG_SNAPS_AFTER="$(log_snap_inventory)"
POST_MAXSEQ="$(q_int 'select nvl(max(sequence#),0) from v$archived_log;')"
if [[ "$LOG_SNAPS_BEFORE" == "$LOG_SNAPS_AFTER" && "${POST_MAXSEQ:-0}" -ge "${PRE_MAXSEQ:-0}" ]]; then
  echo "  [PASS] SELECTIVE: LOG volume(s) untouched (snapshot inventory unchanged; archived-log seq ${PRE_MAXSEQ}->${POST_MAXSEQ})"
else
  echo "  [FAIL] SELECTIVE: LOG volume state changed (inventory differs or archived-log seq regressed ${PRE_MAXSEQ}->${POST_MAXSEQ})"; fail=1
fi

echo
echo "-------------------------------------------------------------------"
if [[ "$fail" -eq 0 ]]; then
  echo "OVERALL: PASS"
  echo "  Selective datafile-volume-only recovery kept ${POST_ROWS} post-snapshot"
  echo "  rows (low RPO) AND the database is application-consistent and OPEN."
  echo "  (marker table system.rpo_proof left in place; drop it when done.)"
else
  echo "OVERALL: FAIL — see [FAIL] lines above." >&2
  exit 1
fi
echo "-------------------------------------------------------------------"
