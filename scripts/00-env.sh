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
export GCNV_PROJECT_ID="${GCNV_PROJECT_ID:-gcp-nv-1p-demos}"     # GCP project owning the pool
export GCNV_LOCATION="${GCNV_LOCATION:-us-west1-a}"              # storage pool zone
export GCNV_STORAGE_POOL="${GCNV_STORAGE_POOL:-orasi-flex-unified-pool}"
export ONTAP_SVM="${ONTAP_SVM:-gcnv-86a226126b1eb47-svm-01}"    # SVM that owns the volumes

# Consistency Group name and the ONTAP volumes it spans (Oracle DATA + FRA).
# Find volume names with:  gcloud netapp storage-pools execute ... "volume show"
export ONTAP_CG_NAME="${ONTAP_CG_NAME:-cg_orcl_single}"
ONTAP_CG_VOLUMES=( "orasi_primary_data1" "orasi_primary_fra1" )

# Snapshot naming inputs (environment / database / change reference).
export SNAP_ENV="${SNAP_ENV:-prod}"
export SNAP_DB_NAME="${SNAP_DB_NAME:-ORCL}"
export SNAP_CHANGE_ID="${SNAP_CHANGE_ID:-chg0000}"

# -----------------------------------------------------------------------------
# 2) Oracle (only used by scripts that quiesce / recover the database)
# -----------------------------------------------------------------------------
export ORACLE_SID="${ORACLE_SID:-ORCL}"
export DB_UNIQUE_NAME="${DB_UNIQUE_NAME:-ORCL}"
export GRID_HOME="${GRID_HOME:-/u01/app/26.0.0/grid}"
# ASM disk groups backed by the CG volumes (space-separated). Used on restore.
export ASM_DISKGROUPS="${ASM_DISKGROUPS:-DATA FRA}"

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
ontap_get()   { _ontap GET   "$1";        }
ontap_post()  { _ontap POST  "$1" "$2";   }
ontap_patch() { _ontap PATCH "$1" "$2";   }

# Resolve the Consistency Group UUID by name (empty string if not found).
cg_uuid() {
  ontap_get "/application/consistency-groups?ontap_fields=uuid,name&max_records=1000" \
    | jq -r --arg n "$ONTAP_CG_NAME" '.body.records[]? | select(.name==$n) | .uuid' | head -n1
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
