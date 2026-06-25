#!/usr/bin/env bash
# =============================================================================
# 40-list-snapshots.sh
# List all snapshots of the Consistency Group, oldest to newest, with their
# consistency type and creation time. Use to confirm a snapshot landed and to
# pick a target name for restore.
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=./00-env.sh
source ./00-env.sh

uuid="$(cg_uuid || true)"
[[ -n "${uuid:-}" ]] || { echo "ERROR: CG '${ONTAP_CG_NAME}' not found." >&2; exit 1; }

echo "CG (whole-DB / atomic) snapshots for '${ONTAP_CG_NAME}' (uuid=${uuid}):"
echo
printf '%-3s  %-22s  %-13s  %s\n' "#" "CREATE_TIME" "CONSISTENCY" "NAME"
printf '%-3s  %-22s  %-13s  %s\n' "---" "----------------------" "-------------" "----"

ontap_get "/application/consistency-groups/${uuid}/snapshots?ontap_fields=name,create_time,consistency_type&max_records=1000" \
  | jq -r '.body.records | sort_by(.create_time)
           | to_entries[]
           | "\(.key+1)\t\(.value.create_time // "-")\t\(.value.consistency_type // "-")\t\(.value.name)"' \
  | while IFS=$'\t' read -r n t c name; do
      printf '%-3s  %-22s  %-13s  %s\n' "$n" "$t" "$c" "$name"
    done

# Per-volume snapshots (from 32-volume-split-snapshot.sh) for each DATA / LOG volume.
for v in "${ONTAP_DATA_VOLUMES[@]}" "${ONTAP_LOG_VOLUMES[@]}"; do
  echo
  echo "Volume snapshots for '${v}':"
  printf '%-3s  %-22s  %s\n' "#" "CREATE_TIME" "NAME"
  printf '%-3s  %-22s  %s\n' "---" "----------------------" "----"
  vol_snapshots_json "$v" 2>/dev/null \
    | jq -r '.body.records | sort_by(.create_time)
             | to_entries[]
             | "\(.key+1)\t\(.value.create_time // "-")\t\(.value.name)"' \
    | while IFS=$'\t' read -r n t name; do
        printf '%-3s  %-22s  %s\n' "$n" "$t" "$name"
      done
done
