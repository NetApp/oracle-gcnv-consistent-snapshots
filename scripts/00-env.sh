#!/usr/bin/env bash
# =============================================================================
# 00-env.sh  —  Shared configuration + helpers for application-consistent
#               ONTAP Consistency Group snapshots on Google Cloud NetApp Volumes
#               (GCNV) running in ONTAP mode.
#
# This file is SOURCED by every other script:   source ./00-env.sh
# It is standalone: no git clone, no Ansible, no NetApp toolkit required.
#
# Access model: GCNV ONTAP-mode pools are reached through the Google
# control-plane proxy and authenticated with Application Default Credentials
# (ADC). There is NO ONTAP management LIF, hostname, username, or password.
#   gcloud auth application-default login    # one-time, on this host
# =============================================================================
set -euo pipefail

# -----------------------------------------------------------------------------
# 1) GCNV (ONTAP-mode) target  —  EDIT THESE FOR YOUR ENVIRONMENT
# -----------------------------------------------------------------------------
export GCNV_PROJECT_ID="${GCNV_PROJECT_ID:-demos}"     # GCP project owning the pool
export GCNV_LOCATION="${GCNV_LOCATION:-us-west1-a}"              # storage pool zone
export GCNV_STORAGE_POOL="${GCNV_STORAGE_POOL:-orasi-flex-pool}"
export ONTAP_SVM="${ONTAP_SVM:-gcnv-1-svm-01}"    # SVM that owns the volumes

# Consistency Group name and the ONTAP volumes it spans (Oracle DATA + LOG).
# Find volume names with:  gcloud netapp storage-pools execute ... "volume show"
export ONTAP_CG_NAME="${ONTAP_CG_NAME:-cg_orcl_single}"

# --- Volume mapping (TR-4700 best practice: ISOLATE datafiles) -----------------
# The volume-split snapshot/restore (32-volume-split-snapshot.sh, datafile-only
# restore in 50) requires datafiles to live ALONE on the DATA volume(s), with the
# control files, online redo, archive logs, flashback and spfile on the LOG
# volume(s). This separation is what makes a datafile-only SnapRestore + roll
# forward possible (keep current control/redo/archive, recover to the latest SCN).
#   DATA volume(s) : datafiles (+ tempfiles) ONLY
#   LOG  volume(s) : control files + online redo + archive logs + flashback + spfile
ONTAP_DATA_VOLUMES=( "orasi_primary_data1" )
ONTAP_LOG_VOLUMES=(  "orasi_primary_fra1"  )
# The CG spans BOTH sets (whole-DB atomic snapshot/restore + SnapMirror grouping).
ONTAP_CG_VOLUMES=( "${ONTAP_DATA_VOLUMES[@]}" "${ONTAP_LOG_VOLUMES[@]}" )

# Snapshot naming inputs (environment / database / change reference).
export SNAP_ENV="${SNAP_ENV:-prod}"
export SNAP_DB_NAME="${SNAP_DB_NAME:-ORCL}"
export SNAP_CHANGE_ID="${SNAP_CHANGE_ID:-chg0000}"

# --- Clone + host mapping (60-clone-host-map.sh) — ASA r2 "More Options" flow ---
# Automates: use an existing snapshot → clone CG/volumes → new host group or new
# iSCSI host → LUN map. Refresh mode overwrites already-mapped clone LUN content
# while preserving serial_number + lun_maps (Pure-style: no host rescan/remap).
# Ref: https://docs.netapp.com/us-en/asa-r2/manage-data/data-cloning.html
export CLONE_CG_NAME="${CLONE_CG_NAME:-${ONTAP_CG_NAME}_clone}"
export CLONE_VOL_PREFIX="${CLONE_VOL_PREFIX:-cl_}"   # prefix applied to cloned volumes
export CLONE_HOST_OS="${CLONE_HOST_OS:-linux}"       # linux | windows | hpux | ...
export CLONE_PROTOCOL="${CLONE_PROTOCOL:-iscsi}"     # iscsi | fcp | mixed
# Host mapping style (ASA r2 System Manager labels):
#   new_host_group — create/ensure an igroup; add IQNs from CLONE_INITIATORS
#   new_host       — create/ensure a host igroup named CLONE_HOST_NAME (iSCSI)
#   existing       — map to an existing igroup (CLONE_HOST_GROUP); optionally add IQNs
export CLONE_MAP_MODE="${CLONE_MAP_MODE:-new_host_group}"
export CLONE_HOST_GROUP="${CLONE_HOST_GROUP:-ig_${SNAP_ENV}_${SNAP_DB_NAME}_clone}"
export CLONE_HOST_NAME="${CLONE_HOST_NAME:-host_${SNAP_ENV}_${SNAP_DB_NAME}_clone}"
# Space-separated iSCSI IQNs (or WWNs for FC). Required for new_host_group / new_host.
export CLONE_INITIATORS="${CLONE_INITIATORS:-}"
# Optional explicit LUN pairs for Pure-style refresh (same volume required by ONTAP):
#   "source_lun_path:target_lun_path" space-separated. Empty = auto from clone volumes.
export CLONE_LUN_PAIRS="${CLONE_LUN_PAIRS:-}"

# -----------------------------------------------------------------------------
# 2) Oracle (only used by scripts that quiesce / recover the database)
# -----------------------------------------------------------------------------
export ORACLE_SID="${ORACLE_SID:-ORCL}"
export DB_UNIQUE_NAME="${DB_UNIQUE_NAME:-ORCL}"
export GRID_HOME="${GRID_HOME:-/u01/app/26.0.0/grid}"
# ASM disk groups backed by the CG volumes (space-separated). Used on restore.
export ASM_DISKGROUPS="${ASM_DISKGROUPS:-DATA FRA}"

# Disk-group → volume-class mapping for the split model. The pre-flight check
# (preflight_volume_mapping) asserts datafiles live ONLY on the DATA disk group(s)
# and that control files / online redo / spfile live on the LOG disk group(s).
#   ASM example : ORACLE_DATA_DISKGROUPS="DATA"  ORACLE_LOG_DISKGROUPS="FRA"
#   non-ASM     : set ORACLE_STORAGE=fs and use the *_PATHS globs below instead.
export ORACLE_DATA_DISKGROUPS="${ORACLE_DATA_DISKGROUPS:-DATA}"
export ORACLE_LOG_DISKGROUPS="${ORACLE_LOG_DISKGROUPS:-FRA}"

# Storage presentation: asm | fs  (fs = non-ASM on iSCSI/NVMe block + filesystem).
# For non-ASM, datafiles must live under ORACLE_DATA_PATHS and control/redo/arch/
# spfile under ORACLE_LOG_PATHS (space-separated mount-point prefixes), and those
# filesystems must sit on the DATA / LOG block volumes respectively.
export ORACLE_STORAGE="${ORACLE_STORAGE:-asm}"
export ORACLE_DATA_PATHS="${ORACLE_DATA_PATHS:-/oradata}"
export ORACLE_LOG_PATHS="${ORACLE_LOG_PATHS:-/oralog /orafra}"

# -----------------------------------------------------------------------------
# 3) ONTAP REST over the Google proxy  (do not edit below)
# -----------------------------------------------------------------------------
export ONTAP_BASE="https://netapp.googleapis.com/v1/projects/${GCNV_PROJECT_ID}/locations/${GCNV_LOCATION}/storagePools/${GCNV_STORAGE_POOL}/ontap/api"

_require() { command -v "$1" >/dev/null 2>&1 || { echo "ERROR: required command '$1' not found on PATH" >&2; exit 1; }; }
_require gcloud; _require jq; _require curl

ontap_token() { gcloud auth print-access-token; }

# Generic REST call with explicit HTTP-status checking (works on older curl too).
# GCNV proxy conventions: ONTAP field selection uses `ontap_fields=`; request and
# response bodies are wrapped in a `{ "body": { ... } }` envelope, so list records
# live under `.body.records`.
_ontap() {
  local method="$1" path="$2" data="${3:-}" tmp http
  tmp="$(mktemp)"
  if [[ -n "$data" ]]; then
    http="$(curl -sS -o "$tmp" -w '%{http_code}' -X "$method" \
      -H "Authorization: Bearer $(ontap_token)" \
      -H "Content-Type: application/json" -H "Accept: application/json" \
      -d "$data" "${ONTAP_BASE}${path}")"
  else
    http="$(curl -sS -o "$tmp" -w '%{http_code}' -X "$method" \
      -H "Authorization: Bearer $(ontap_token)" \
      -H "Accept: application/json" "${ONTAP_BASE}${path}")"
  fi
  cat "$tmp"; rm -f "$tmp"
  if [[ "$http" -lt 200 || "$http" -ge 300 ]]; then
    echo "ERROR: ONTAP REST ${method} ${path} returned HTTP ${http}" >&2
    return 1
  fi
}
ontap_get()    { _ontap GET    "$1";        }
ontap_post()   { _ontap POST   "$1" "$2";   }
ontap_patch()  { _ontap PATCH  "$1" "$2";   }
ontap_delete() { _ontap DELETE "$1";        }

# Poll an async ONTAP job until success/failure.  wait_ontap_job <job_uuid>
wait_ontap_job() {
  local juuid="$1" state="" i
  for i in $(seq 1 60); do
    state="$(ontap_get "/cluster/jobs/${juuid}?ontap_fields=state,message,code" \
      | jq -r '.body.state // .rawResponse.state // empty')"
    case "$state" in
      success) return 0 ;;
      failure|error)
        echo "ERROR: ONTAP job ${juuid} failed: $(ontap_get "/cluster/jobs/${juuid}" \
          | jq -r '.body.message // .rawResponse.message // "unknown"')" >&2
        return 1 ;;
    esac
    sleep 5
  done
  echo "ERROR: timed out waiting for ONTAP job ${juuid} (last state=${state:-unknown})." >&2
  return 1
}

# If a POST/PATCH response contains a job UUID, wait for it.
wait_if_job() {
  local resp="$1" juuid
  juuid="$(jq -r '.body.job.uuid // .job.uuid // empty' <<<"$resp")"
  [[ -n "${juuid:-}" ]] || return 0
  echo "    waiting for job ${juuid} ..."
  wait_ontap_job "$juuid"
}

# Resolve an igroup UUID by exact name (empty if not found).
igroup_uuid() {
  local name="$1"
  ontap_get "/protocols/san/igroups?name=${name}&svm.name=${ONTAP_SVM}&ontap_fields=uuid,name&max_records=1000" \
    | jq -r --arg n "$name" '.body.records[]? | select(.name==$n) | .uuid' | head -n1
}

# Resolve the Consistency Group UUID by name (empty string if not found).
cg_uuid() {
  ontap_get "/application/consistency-groups?ontap_fields=uuid,name&max_records=1000" \
    | jq -r --arg n "$ONTAP_CG_NAME" '.body.records[]? | select(.name==$n) | .uuid' | head -n1
}

# -----------------------------------------------------------------------------
# Volume-level snapshot helpers (for the split data/log snapshot workflow).
# A CG snapshot is all-or-nothing across the whole CG; to snapshot the datafile
# volume(s) and the log volume(s) at different points (begin/end backup bracket),
# we use native per-volume snapshots, which coexist with the CG.
# -----------------------------------------------------------------------------

# Resolve a volume UUID by exact name (empty string if not found).
vol_uuid() {
  local name="$1"
  ontap_get "/storage/volumes?name=${name}&ontap_fields=uuid,name&max_records=1000" \
    | jq -r --arg n "$name" '.body.records[]? | select(.name==$n) | .uuid' | head -n1
}

# Create a snapshot on one volume:  vol_snapshot <volume_name> <snapshot_name>
vol_snapshot() {
  local vname="$1" sname="$2" vuuid body
  vuuid="$(vol_uuid "$vname")"
  [[ -n "${vuuid:-}" ]] || { echo "ERROR: volume '${vname}' not found on SVM '${ONTAP_SVM}'." >&2; return 1; }
  body="$(jq -n --arg n "$sname" '{body: {name: $n, comment: "Oracle volume snapshot"}}')"
  ontap_post "/storage/volumes/${vuuid}/snapshots" "$body" >/dev/null
}

# Create the same-named snapshot on every volume in a list:
#   vol_snapshot_set <snapshot_name> vol1 [vol2 ...]
vol_snapshot_set() {
  local sname="$1"; shift
  local v
  for v in "$@"; do
    echo "    snapshot volume ${v} -> ${sname}"
    vol_snapshot "$v" "$sname"
  done
}

# Revert one volume to a snapshot (SnapRestore):  vol_restore <volume_name> <snapshot_name>
# REST: PATCH /storage/volumes/{uuid} with restore_to.snapshot.name (destructive).
vol_restore() {
  local vname="$1" sname="$2" vuuid body
  vuuid="$(vol_uuid "$vname")"
  [[ -n "${vuuid:-}" ]] || { echo "ERROR: volume '${vname}' not found." >&2; return 1; }
  body="$(jq -n --arg n "$sname" '{body: {restore_to: {snapshot: {name: $n}}}}')"
  ontap_patch "/storage/volumes/${vuuid}" "$body" >/dev/null
}

# Emit the raw snapshot list (JSON) for a volume.
vol_snapshots_json() {
  local vname="$1" vuuid
  vuuid="$(vol_uuid "$vname")"
  [[ -n "${vuuid:-}" ]] || return 1
  ontap_get "/storage/volumes/${vuuid}/snapshots?ontap_fields=name,create_time&max_records=1000"
}

# -----------------------------------------------------------------------------
# Pre-flight: assert the TR-4700 volume mapping actually holds, i.e. datafiles
# live ONLY on the DATA disk group(s)/paths and control files + online redo +
# spfile live ONLY on the LOG disk group(s)/paths. Fails LOUDLY otherwise, so a
# split snapshot/restore is never taken against a non-compliant layout.
# Returns 0 when compliant, non-zero (with diagnostics) when not.
# -----------------------------------------------------------------------------
preflight_volume_mapping() {
  local files
  files="$(sqlp 2>&1 <<'SQL'
set pages 0 feedback off heading off verify off echo off lines 32767 trimspool on
SELECT 'DATA:'||name   FROM v$datafile;
SELECT 'TEMP:'||name   FROM v$tempfile;
SELECT 'CTRL:'||name   FROM v$controlfile;
SELECT 'REDO:'||member FROM v$logfile;
SELECT 'SPFL:'||value  FROM v$parameter WHERE name='spfile' AND value IS NOT NULL;
exit
SQL
)"
  if printf '%s' "$files" | grep -qiE 'ORA-[0-9]|SP2-[0-9]|insufficient privileges'; then
    echo "ERROR: could not enumerate DB files as SYSDBA. Run as the Oracle owner." >&2
    printf '       %s\n' "$(printf '%s' "$files" | tr '\n' ' ' | sed 's/  */ /g')" >&2
    return 1
  fi

  local rc=0 line tag path
  if [[ "${ORACLE_STORAGE}" == "asm" ]]; then
    local data_re log_re
    data_re="\\+($(echo "$ORACLE_DATA_DISKGROUPS" | tr ' ' '|'))/"
    log_re="\\+($(echo "$ORACLE_LOG_DISKGROUPS"  | tr ' ' '|'))/"
    while IFS= read -r line; do
      [[ "$line" == *:* ]] || continue
      tag="${line%%:*}"; path="${line#*:}"
      case "$tag" in
        DATA|TEMP)  # datafiles/tempfiles MUST be on a DATA disk group
          [[ "$path" =~ $data_re ]] || { echo "VIOLATION: ${tag} not on DATA disk group: ${path}" >&2; rc=1; } ;;
        CTRL|REDO|SPFL)  # control/redo/spfile MUST be on a LOG disk group
          [[ "$path" =~ $log_re ]] || { echo "VIOLATION: ${tag} not on LOG disk group: ${path}" >&2; rc=1; } ;;
      esac
    done <<<"$files"
  else
    local data_re log_re
    data_re="^($(echo "$ORACLE_DATA_PATHS" | tr ' ' '|'))"
    log_re="^($(echo "$ORACLE_LOG_PATHS"  | tr ' ' '|'))"
    while IFS= read -r line; do
      [[ "$line" == *:* ]] || continue
      tag="${line%%:*}"; path="${line#*:}"
      case "$tag" in
        DATA|TEMP)
          [[ "$path" =~ $data_re ]] || { echo "VIOLATION: ${tag} not under ORACLE_DATA_PATHS: ${path}" >&2; rc=1; } ;;
        CTRL|REDO|SPFL)
          [[ "$path" =~ $log_re ]] || { echo "VIOLATION: ${tag} not under ORACLE_LOG_PATHS: ${path}" >&2; rc=1; } ;;
      esac
    done <<<"$files"
  fi

  if [[ "$rc" -ne 0 ]]; then
    echo "ERROR: volume mapping is NOT compliant (datafiles must be isolated on the DATA" >&2
    echo "       volume; control/redo/spfile must be on the LOG volume). See the relocation" >&2
    echo "       runbook in the README. Override with PREFLIGHT_SKIP=true at your own risk." >&2
  fi
  return "$rc"
}

# -----------------------------------------------------------------------------
# Guard: refuse to run a RESTORE unless the caller can actually manage the
# storage stack. In ASM mode that means the Grid/Oracle software owner (access
# to crsctl / OLR / ADR); a SYSDBA-only user cannot dismount the disk groups,
# so a revert would happen underneath a still-mounted ASM, leaving it reading
# reverted disks. In non-ASM mode the revert needs root (umount/fsck/mount).
# Detects the exact OLR/ADR permission failures seen with the wrong user and
# aborts BEFORE any shutdown/revert. Returns non-zero (with guidance) on failure.
# -----------------------------------------------------------------------------
assert_storage_privileges() {
  if [[ "${ORACLE_STORAGE}" == "asm" ]]; then
    [[ -x "${GRID_HOME}/bin/crsctl" ]] || {
      echo "ERROR: ${GRID_HOME}/bin/crsctl not found or not executable (check GRID_HOME)." >&2; return 1; }
    local out
    out="$("${GRID_HOME}/bin/crsctl" check has 2>&1 || true)"
    # CRS-4639 (stack simply down) is fine — the restore will start it. We only
    # block on privilege/OLR/ADR errors.
    if grep -qiE 'PROCL-00042|olr\.loc|Permission denied|DIA-4980|CRS-4046|CLSD' <<<"$out"; then
      echo "ERROR: user '$(id -un)' cannot manage Oracle Restart (HAS/ASM)." >&2
      echo "       crsctl reported a privilege/OLR/ADR error:" >&2
      printf '       %s\n' "$(printf '%s' "$out" | tr '\n' ' ' | sed 's/  */ /g' | cut -c1-280)" >&2
      echo "       Restores manage ASM disk groups — run as the Grid/Oracle software owner:" >&2
      echo "           sudo su - oracle      # then re-run this script" >&2
      return 1
    fi
  else
    if [[ "$(id -u)" -ne 0 ]]; then
      echo "ERROR: a non-ASM restore must unmount/fsck/mount the volume filesystems," >&2
      echo "       which requires root. Re-run as root (or via sudo)." >&2
      return 1
    fi
  fi
  return 0
}

# Run SQL*Plus as SYSDBA, resolving ORACLE_HOME from /etc/oratab. Reads SQL on stdin.
sqlp() {
  local home; home="$(awk -F: -v s="$ORACLE_SID" '$1==s{print $2}' /etc/oratab 2>/dev/null || true)"
  [[ -n "$home" ]] || { echo "ERROR: ORACLE_SID '$ORACLE_SID' not found in /etc/oratab (run as the 'oracle' user?)" >&2; return 1; }
  ORACLE_HOME="$home" ORACLE_SID="$ORACLE_SID" PATH="$home/bin:$PATH" sqlplus -s / as sysdba
}

# Turn raw SQL*Plus output into a clean integer, or fail LOUDLY if the query
# did not return a number (e.g. SQL*Plus could not connect as SYSDBA because the
# script is not running as the Oracle owner / a user in the dba group). This
# prevents the cryptic "ERROR: unbound variable" you get when a non-numeric
# string (like an ORA-/ERROR message) is fed into a `[[ ... -gt ... ]]` test.
db_int() {
  local raw="$1"
  if printf '%s' "$raw" | grep -qiE 'ORA-[0-9]|SP2-[0-9]|TNS:|insufficient privileges|^[[:space:]]*ERROR'; then
    echo "ERROR: SQL*Plus could not run as SYSDBA. Run as the 'oracle' user (in the dba group) with ORACLE_SID='${ORACLE_SID}'." >&2
    printf '       SQL*Plus said: %s\n' "$(printf '%s' "$raw" | tr '\n' ' ' | sed 's/  */ /g')" >&2
    return 1
  fi
  local num; num="$(printf '%s' "$raw" | tr -dc '0-9')"
  [[ -n "$num" ]] || { echo "ERROR: expected a numeric result from the database but got none." >&2; return 1; }
  printf '%s' "$num"
}
