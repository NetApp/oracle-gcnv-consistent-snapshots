#!/usr/bin/env bash
# =============================================================================
# 10-ensure-consistency-group.sh
# Ensure an ONTAP Consistency Group exists spanning the Oracle DATA + FRA
# volumes on a GCNV ONTAP-mode pool. Idempotent: a no-op if the CG already
# exists. Run once before your first snapshot.
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=./00-env.sh
source ./00-env.sh

uuid="$(cg_uuid || true)"
if [[ -n "${uuid:-}" ]]; then
  echo "Consistency group '${ONTAP_CG_NAME}' already exists (uuid=${uuid}). Nothing to do."
  exit 0
fi

echo "Creating consistency group '${ONTAP_CG_NAME}' on SVM '${ONTAP_SVM}'"
echo "  member volumes: ${ONTAP_CG_VOLUMES[*]}"

# Build the volume object list: each existing volume is ADDed to the new CG.
vols_json="$(printf '%s\n' "${ONTAP_CG_VOLUMES[@]}" \
  | jq -R '{name: ., provisioning_options: {action: "add"}}' | jq -s '.')"

body="$(jq -n \
  --arg name "$ONTAP_CG_NAME" \
  --arg svm  "$ONTAP_SVM" \
  --argjson vols "$vols_json" \
  '{body: {name: $name, svm: {name: $svm}, volumes: $vols}}')"

ontap_post "/application/consistency-groups" "$body" >/dev/null

# The POST is asynchronous (ONTAP returns a job). Poll until the CG is queryable.
echo -n "Waiting for the consistency group to come online"
for _ in $(seq 1 30); do
  uuid="$(cg_uuid || true)"
  [[ -n "${uuid:-}" ]] && break
  echo -n "."; sleep 10
done
echo
[[ -n "${uuid:-}" ]] || { echo "ERROR: consistency group did not appear after creation." >&2; exit 1; }
echo "Consistency group '${ONTAP_CG_NAME}' is ready (uuid=${uuid})."
