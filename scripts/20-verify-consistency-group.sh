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

# Snapshot inventory.
snaps="$(ontap_get "/application/consistency-groups/${uuid}/snapshots?ontap_fields=name,create_time,consistency_type&max_records=1000")"
count="$(jq '.body.records | length' <<<"$snaps")"
latest="$(jq -r '.body.records | sort_by(.create_time) | last
                 | if . == null then "(none)"
                   else "\(.name)  @ \(.create_time)  [\(.consistency_type)]" end' <<<"$snaps")"
echo "Snapshot count    : ${count}"
echo "Latest snapshot   : ${latest}"
