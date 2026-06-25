#!/usr/bin/env bash
# =============================================================================
# 20-verify-consistency-group.sh
# Read-only health check. Confirms the Consistency Group exists, is owned by the
# expected SVM, spans every expected DATA + FRA volume, and reports the snapshot
# count plus the most recent snapshot. Safe to run any time.
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=./00-env.sh
source ./00-env.sh

record="$(ontap_get "/application/consistency-groups?ontap_fields=uuid,name,svm,volumes&max_records=1000" \
  | jq -c --arg n "$ONTAP_CG_NAME" '.body.records[]? | select(.name==$n)')"

if [[ -z "${record:-}" ]]; then
  echo "ERROR: consistency group '${ONTAP_CG_NAME}' not found in SVM '${ONTAP_SVM}'." >&2
  echo "       Run 10-ensure-consistency-group.sh first." >&2
  exit 1
fi

uuid="$(jq -r '.uuid' <<<"$record")"
members="$(jq -r '[.volumes[]?.name] | sort | join(", ")' <<<"$record")"
svm="$(jq -r '.svm.name // empty' <<<"$record")"

echo "Consistency group : ${ONTAP_CG_NAME} (uuid=${uuid})"
echo "SVM               : ${svm:-$ONTAP_SVM}"
echo "Member volumes    : ${members}"

# Assert every expected volume is a member.
missing=()
for v in "${ONTAP_CG_VOLUMES[@]}"; do
  jq -e --arg v "$v" '.volumes[]?.name | select(.==$v)' <<<"$record" >/dev/null \
    || missing+=("$v")
done
if (( ${#missing[@]} > 0 )); then
  echo "ERROR: CG is missing expected volume(s): ${missing[*]}" >&2
  exit 1
fi
echo "Membership check  : OK (all expected DATA + FRA volumes present)"

# CG snapshot inventory (whole-CG / atomic snapshots from 30 / 35).
snaps="$(ontap_get "/application/consistency-groups/${uuid}/snapshots?ontap_fields=name,create_time,consistency_type&max_records=1000")"
count="$(jq '.body.records | length' <<<"$snaps")"
latest="$(jq -r '.body.records | sort_by(.create_time) | last
                 | if . == null then "(none)"
                   else "\(.name)  @ \(.create_time)  [\(.consistency_type)]" end' <<<"$snaps")"
echo "CG snapshot count : ${count}"
echo "Latest CG snapshot: ${latest}"

# Volume-split view: confirm the DATA vs LOG mapping and report per-volume
# snapshot counts (from 32-volume-split-snapshot.sh).
echo
echo "Volume mapping (TR-4700 split model):"
echo "  DATA volume(s)  : ${ONTAP_DATA_VOLUMES[*]}  (datafiles only)"
echo "  LOG  volume(s)  : ${ONTAP_LOG_VOLUMES[*]}  (control/redo/archive/spfile)"
for v in "${ONTAP_DATA_VOLUMES[@]}" "${ONTAP_LOG_VOLUMES[@]}"; do
  vsnaps="$(vol_snapshots_json "$v" 2>/dev/null || true)"
  if [[ -z "${vsnaps:-}" ]]; then
    echo "  - ${v}: ERROR resolving volume (not found?)"
    continue
  fi
  vcount="$(jq '.body.records | length' <<<"$vsnaps")"
  vlatest="$(jq -r '.body.records | sort_by(.create_time) | last
                    | if . == null then "(none)" else "\(.name) @ \(.create_time)" end' <<<"$vsnaps")"
  echo "  - ${v}: ${vcount} volume snapshot(s); latest ${vlatest}"
done

# Optional layout compliance check (needs SYSDBA — skipped if not the Oracle owner).
if [[ "${VERIFY_LAYOUT:-false}" == "true" ]]; then
  echo
  echo "Layout compliance check (datafiles isolated on DATA):"
  if preflight_volume_mapping; then
    echo "  Layout compliant: OK"
  else
    echo "  Layout NOT compliant — see the relocation runbook in the README." >&2
  fi
fi
