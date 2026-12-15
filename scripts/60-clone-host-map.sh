#!/usr/bin/env bash
# =============================================================================
# 60-clone-host-map.sh
# Simplified clone + host-group / host-mapping workflow for faster dev/test
# refreshes on GCNV ONTAP-mode (mirrors ASA r2 System Manager "More Options"
# when cloning a storage unit / consistency group).
#
# ASA r2 UI reference (System Manager → Clone → More Options):
#   https://docs.netapp.com/us-en/asa-r2/manage-data/data-cloning.html#clone-storage-units
#     • Use an existing snapshot
#     • Create a new host group  (select initiators)
#     • Add a new host           (iSCSI; select/add initiators)
#
# Why this exists (Pure vs NetApp):
#   Pure refreshes overwrite snapshot content onto the *same* LUN identity, so
#   hosts skip rescan / device create-delete. NetApp's equivalent for an
#   already-mapped clone LUN is PATCH /storage/luns/{uuid} with clone.source —
#   ONTAP preserves serial_number + lun_maps. First-time provision still needs
#   clone + igroup + map (this script); subsequent refreshes use that overwrite.
#
# Usage:
#   ./60-clone-host-map.sh provision        [snapshot_name|latest]
#   ./60-clone-host-map.sh refresh          [snapshot_name|latest]  # Pure-style (same-volume LUN pairs)
#   ./60-clone-host-map.sh refresh-recreate [snapshot_name|latest]  # delete+reclone FlexClone CG
#   ./60-clone-host-map.sh map-only                                 # igroup + map existing clones
#
# Configure in 00-env.sh (or env): CLONE_*, CLONE_INITIATORS (IQNs), CLONE_MAP_MODE.
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=./00-env.sh
source ./00-env.sh

MODE="${1:-}"
TARGET="${2:-latest}"

usage() {
  cat <<'EOF' >&2
Usage: ./60-clone-host-map.sh <mode> [snapshot_name|latest]

  provision         Clone CG from an existing snapshot, ensure host group/host, map LUNs
  refresh           Pure-style: overwrite mapped clone LUN data (keeps serial + maps).
                    Requires CLONE_LUN_PAIRS (source and target must share a volume).
  refresh-recreate  Delete existing clone CG/volumes, re-clone from snapshot, re-map.
                    Use when clones are FlexClone volumes (typical). Set CONFIRM=true.
  map-only          Ensure host group/host and map LUNs on existing clone volumes

Env (see 00-env.sh): CLONE_CG_NAME, CLONE_VOL_PREFIX, CLONE_MAP_MODE,
  CLONE_HOST_GROUP, CLONE_HOST_NAME, CLONE_INITIATORS, CLONE_PROTOCOL, CLONE_HOST_OS,
  CLONE_LUN_PAIRS
EOF
  exit 1
}

case "$MODE" in
  provision|refresh|refresh-recreate|map-only) ;;
  *) usage ;;
esac

# -----------------------------------------------------------------------------
# Resolve source CG + snapshot name
# -----------------------------------------------------------------------------
resolve_snapshot() {
  local cuuid snaps
  cuuid="$(cg_uuid || true)"
  [[ -n "${cuuid:-}" ]] || { echo "ERROR: CG '${ONTAP_CG_NAME}' not found. Run 10-ensure-consistency-group.sh first." >&2; exit 1; }
  snaps="$(ontap_get "/application/consistency-groups/${cuuid}/snapshots?ontap_fields=name,create_time,consistency_type&max_records=1000")"
  if [[ "$TARGET" == "latest" ]]; then
    SNAP_NAME="$(jq -r '.body.records | sort_by(.create_time) | last | .name // empty' <<<"$snaps")"
  else
    SNAP_NAME="$(jq -r --arg n "$TARGET" '.body.records[]? | select(.name==$n) | .name' <<<"$snaps" | head -n1)"
  fi
  [[ -n "${SNAP_NAME:-}" ]] || {
    echo "ERROR: snapshot '${TARGET}' not found on CG '${ONTAP_CG_NAME}'. Run 40-list-snapshots.sh." >&2
    exit 1
  }
  PARENT_CG_UUID="$cuuid"
  echo "==> Source CG      : ${ONTAP_CG_NAME} (${PARENT_CG_UUID})"
  echo "==> Snapshot       : ${SNAP_NAME}"
}

# Cloned volume name for a parent volume.
clone_vol_name() { printf '%s%s' "$CLONE_VOL_PREFIX" "$1"; }

# Resolve which igroup name to use for mapping.
target_igroup_name() {
  case "$CLONE_MAP_MODE" in
    new_host) echo "$CLONE_HOST_NAME" ;;
    new_host_group|existing) echo "$CLONE_HOST_GROUP" ;;
    *) echo "ERROR: CLONE_MAP_MODE must be new_host_group | new_host | existing (got '${CLONE_MAP_MODE}')." >&2; return 1 ;;
  esac
}

# -----------------------------------------------------------------------------
# Host group / host (igroup) — ASA r2 "New host group" / "New hosts" (iSCSI)
# -----------------------------------------------------------------------------
ensure_igroup() {
  local ig_name initiators_json body resp iuuid iqns=() i
  ig_name="$(target_igroup_name)"
  iuuid="$(igroup_uuid "$ig_name" || true)"

  if [[ -n "${iuuid:-}" ]]; then
    echo "==> Host group/host '${ig_name}' already exists (uuid=${iuuid})."
    # Optionally add any missing initiators.
    if [[ -n "${CLONE_INITIATORS:-}" ]]; then
      read -r -a iqns <<<"$CLONE_INITIATORS"
      for i in "${iqns[@]}"; do
        [[ -n "$i" ]] || continue
        if ontap_get "/protocols/san/igroups/${iuuid}/initiators?ontap_fields=name&max_records=1000" \
             | jq -e --arg n "$i" '.body.records[]? | select(.name==$n)' >/dev/null 2>&1; then
          echo "    initiator already present: ${i}"
        else
          echo "    adding initiator: ${i}"
          body="$(jq -n --arg n "$i" '{body: {name: $n}}')"
          resp="$(ontap_post "/protocols/san/igroups/${iuuid}/initiators" "$body")"
          wait_if_job "$resp"
        fi
      done
    fi
    IGROUP_UUID="$iuuid"
    IGROUP_NAME="$ig_name"
    return 0
  fi

  if [[ "$CLONE_MAP_MODE" == "existing" ]]; then
    echo "ERROR: igroup '${ig_name}' not found (CLONE_MAP_MODE=existing)." >&2
    exit 1
  fi

  [[ -n "${CLONE_INITIATORS:-}" ]] || {
    echo "ERROR: set CLONE_INITIATORS to one or more iSCSI IQNs (space-separated)." >&2
    echo "       Example: export CLONE_INITIATORS='iqn.1994-05.com.redhat:dev-host1'" >&2
    exit 1
  }

  read -r -a iqns <<<"$CLONE_INITIATORS"
  initiators_json="$(printf '%s\n' "${iqns[@]}" | jq -R '{name: .}' | jq -s '.')"

  echo "==> Creating ${CLONE_MAP_MODE} '${ig_name}' (protocol=${CLONE_PROTOCOL}, os=${CLONE_HOST_OS})"
  echo "    initiators: ${CLONE_INITIATORS}"

  body="$(jq -n \
    --arg name "$ig_name" \
    --arg svm  "$ONTAP_SVM" \
    --arg os   "$CLONE_HOST_OS" \
    --arg proto "$CLONE_PROTOCOL" \
    --argjson inits "$initiators_json" \
    '{body: {name: $name, svm: {name: $svm}, os_type: $os, protocol: $proto, initiators: $inits}}')"

  resp="$(ontap_post "/protocols/san/igroups" "$body")"
  wait_if_job "$resp"

  for _ in $(seq 1 30); do
    iuuid="$(igroup_uuid "$ig_name" || true)"
    [[ -n "${iuuid:-}" ]] && break
    sleep 2
  done
  [[ -n "${iuuid:-}" ]] || { echo "ERROR: igroup '${ig_name}' did not appear after create." >&2; exit 1; }
  IGROUP_UUID="$iuuid"
  IGROUP_NAME="$ig_name"
  echo "    ready (uuid=${IGROUP_UUID})"
}

# -----------------------------------------------------------------------------
# Clone CG from an existing snapshot (volume prefix applied to members)
# -----------------------------------------------------------------------------
clone_cg_from_snapshot() {
  local body resp cuuid=""
  cuuid="$(ontap_get "/application/consistency-groups?ontap_fields=uuid,name&max_records=1000" \
    | jq -r --arg n "$CLONE_CG_NAME" '.body.records[]? | select(.name==$n) | .uuid' | head -n1)"

  if [[ -n "${cuuid:-}" ]]; then
    echo "==> Clone CG '${CLONE_CG_NAME}' already exists (uuid=${cuuid}) — skipping create."
    echo "    Tip: use mode 'refresh' to overwrite LUN content, or delete the clone CG first."
    CLONE_CG_UUID="$cuuid"
    return 0
  fi

  echo "==> Cloning CG '${ONTAP_CG_NAME}' → '${CLONE_CG_NAME}' from snapshot '${SNAP_NAME}'"
  echo "    volume prefix: ${CLONE_VOL_PREFIX}"

  body="$(jq -n \
    --arg name "$CLONE_CG_NAME" \
    --arg svm  "$ONTAP_SVM" \
    --arg pfx  "$CLONE_VOL_PREFIX" \
    --arg puuid "$PARENT_CG_UUID" \
    --arg pname "$ONTAP_CG_NAME" \
    --arg snap "$SNAP_NAME" \
    '{body: {
        name: $name,
        svm: {name: $svm},
        clone: {
          volume: {prefix: $pfx},
          parent_consistency_group: {uuid: $puuid, name: $pname},
          parent_snapshot: {name: $snap},
          guarantee: {type: "none"}
        }
      }}')"

  resp="$(ontap_post "/application/consistency-groups" "$body")"
  wait_if_job "$resp"

  echo -n "    waiting for clone CG"
  for _ in $(seq 1 60); do
    cuuid="$(ontap_get "/application/consistency-groups?ontap_fields=uuid,name&max_records=1000" \
      | jq -r --arg n "$CLONE_CG_NAME" '.body.records[]? | select(.name==$n) | .uuid' | head -n1)"
    [[ -n "${cuuid:-}" ]] && break
    echo -n "."; sleep 5
  done
  echo
  [[ -n "${cuuid:-}" ]] || { echo "ERROR: clone CG '${CLONE_CG_NAME}' did not appear." >&2; exit 1; }
  CLONE_CG_UUID="$cuuid"
  echo "    clone CG ready (uuid=${CLONE_CG_UUID})"
}

# List LUN records (uuid, name, volume) for a set of volume names.
luns_on_volumes_json() {
  local vols=("$@") v filter=""
  # Fetch all LUNs on the SVM once; filter locally by volume name.
  ontap_get "/storage/luns?svm.name=${ONTAP_SVM}&ontap_fields=uuid,name,location.volume.name,serial_number,status.state&max_records=1000" \
    | jq -c --argjson vols "$(printf '%s\n' "${vols[@]}" | jq -R . | jq -s .)" \
        '[.body.records[]? | select(.location.volume.name as $vn | $vols | index($vn))]'
}

# Map every LUN on the clone volumes to the target igroup (idempotent).
map_clone_luns() {
  local vols=() v lun_json lun_uuid lun_name body resp mapped
  for v in "${ONTAP_CG_VOLUMES[@]}"; do
    vols+=("$(clone_vol_name "$v")")
  done

  echo "==> Mapping LUNs on clone volumes → igroup '${IGROUP_NAME}'"
  echo "    volumes: ${vols[*]}"

  lun_json="$(luns_on_volumes_json "${vols[@]}")"
  if [[ "$(jq 'length' <<<"$lun_json")" -eq 0 ]]; then
    echo "WARNING: no LUNs found on clone volumes. If these are NFS volumes, host mapping is N/A."
    echo "         For block/iSCSI, confirm LUNs exist under the cloned volumes."
    return 0
  fi

  while IFS= read -r row; do
    lun_uuid="$(jq -r '.uuid' <<<"$row")"
    lun_name="$(jq -r '.name' <<<"$row")"
    mapped="$(ontap_get "/protocols/san/lun-maps?lun.uuid=${lun_uuid}&igroup.uuid=${IGROUP_UUID}&ontap_fields=lun.uuid,igroup.uuid&max_records=10" \
      | jq -r '.body.records | length')"
    if [[ "${mapped:-0}" -gt 0 ]]; then
      echo "    already mapped: ${lun_name}"
      continue
    fi
    echo "    mapping: ${lun_name}"
    body="$(jq -n \
      --arg svm "$ONTAP_SVM" \
      --arg lu  "$lun_uuid" \
      --arg ig  "$IGROUP_UUID" \
      '{body: {svm: {name: $svm}, lun: {uuid: $lu}, igroup: {uuid: $ig}}}')"
    resp="$(ontap_post "/protocols/san/lun-maps" "$body")"
    wait_if_job "$resp"
  done < <(jq -c '.[]' <<<"$lun_json")
}

# -----------------------------------------------------------------------------
# Pure-style refresh: overwrite mapped clone LUN content; keep serial + maps.
# ONTAP requires source + target LUNs in the SAME volume — set CLONE_LUN_PAIRS.
# For FlexClone volume clones (typical provision path), use refresh-recreate.
# -----------------------------------------------------------------------------
refresh_luns() {
  local pairs=() src tgt src_uuid tgt_uuid body resp pair_count=0 all_luns src_vol tgt_vol

  [[ -n "${CLONE_LUN_PAIRS:-}" ]] || {
    echo "ERROR: mode 'refresh' requires CLONE_LUN_PAIRS (Pure-style same-volume overwrite)." >&2
    echo "       Example:" >&2
    echo "         export CLONE_LUN_PAIRS='/vol/data1/lun_gold:/vol/data1/lun_dev'" >&2
    echo "       For FlexClone CG clones from 'provision', use instead:" >&2
    echo "         CONFIRM=true ./60-clone-host-map.sh refresh-recreate latest" >&2
    exit 1
  }

  echo "==> Pure-style LUN refresh (overwrite data; preserve serial_number + lun_maps)"
  echo "    Note: source LUN must already reflect the desired point-in-time"
  echo "          (snapshot '${SNAP_NAME}' is recorded for audit; overwrite uses live source LUN)."

  all_luns="$(ontap_get "/storage/luns?svm.name=${ONTAP_SVM}&ontap_fields=uuid,name,location.volume.name&max_records=1000")"
  read -r -a pairs <<<"$CLONE_LUN_PAIRS"
  for pair in "${pairs[@]}"; do
    src="${pair%%:*}"
    tgt="${pair#*:}"
    [[ -n "$src" && -n "$tgt" && "$src" != "$tgt" ]] || {
      echo "ERROR: bad CLONE_LUN_PAIRS entry '${pair}' (want source_path:target_path)." >&2; exit 1; }
    src_uuid="$(jq -r --arg n "$src" '.body.records[]? | select(.name==$n) | .uuid' <<<"$all_luns" | head -n1)"
    tgt_uuid="$(jq -r --arg n "$tgt" '.body.records[]? | select(.name==$n) | .uuid' <<<"$all_luns" | head -n1)"
    [[ -n "${src_uuid:-}" ]] || { echo "ERROR: source LUN '${src}' not found." >&2; exit 1; }
    [[ -n "${tgt_uuid:-}" ]] || { echo "ERROR: target LUN '${tgt}' not found." >&2; exit 1; }
    src_vol="$(jq -r --arg u "$src_uuid" '.body.records[]? | select(.uuid==$u) | .location.volume.name' <<<"$all_luns")"
    tgt_vol="$(jq -r --arg u "$tgt_uuid" '.body.records[]? | select(.uuid==$u) | .location.volume.name' <<<"$all_luns")"
    if [[ "$src_vol" != "$tgt_vol" ]]; then
      echo "ERROR: '${src}' (vol ${src_vol}) and '${tgt}' (vol ${tgt_vol}) are not in the same volume." >&2
      echo "       ONTAP LUN overwrite-as-clone requires the same volume. Use refresh-recreate for FlexClones." >&2
      exit 1
    fi
    echo "    overwrite ${tgt} ← ${src}"
    body="$(jq -n --arg su "$src_uuid" '{body: {clone: {source: {uuid: $su}}}}')"
    resp="$(ontap_patch "/storage/luns/${tgt_uuid}" "$body")"
    wait_if_job "$resp"
    pair_count=$((pair_count + 1))
  done

  [[ "$pair_count" -gt 0 ]] || { echo "ERROR: no LUN pairs refreshed." >&2; exit 1; }
  echo "    refreshed ${pair_count} LUN(s) — host should NOT need rescan (serial + maps preserved)."
}

# Delete an existing clone CG (and its volumes) so provision can recreate it.
delete_clone_cg() {
  local cuuid resp v cname vuuid
  cuuid="$(ontap_get "/application/consistency-groups?ontap_fields=uuid,name&max_records=1000" \
    | jq -r --arg n "$CLONE_CG_NAME" '.body.records[]? | select(.name==$n) | .uuid' | head -n1)"
  if [[ -z "${cuuid:-}" ]]; then
    echo "==> No existing clone CG '${CLONE_CG_NAME}' to delete."
    return 0
  fi
  echo "==> Deleting clone CG '${CLONE_CG_NAME}' (uuid=${cuuid})"
  resp="$(ontap_delete "/application/consistency-groups/${cuuid}" 2>/dev/null || true)"
  if [[ -n "${resp:-}" ]]; then
    wait_if_job "$resp" || true
  fi
  for v in "${ONTAP_CG_VOLUMES[@]}"; do
    cname="$(clone_vol_name "$v")"
    vuuid="$(vol_uuid "$cname" || true)"
    if [[ -n "${vuuid:-}" ]]; then
      echo "    deleting leftover volume '${cname}'"
      resp="$(ontap_delete "/storage/volumes/${vuuid}")"
      wait_if_job "$resp" || true
    fi
  done
  for _ in $(seq 1 30); do
    cuuid="$(ontap_get "/application/consistency-groups?ontap_fields=uuid,name&max_records=1000" \
      | jq -r --arg n "$CLONE_CG_NAME" '.body.records[]? | select(.name==$n) | .uuid' | head -n1)"
    [[ -z "${cuuid:-}" ]] && break
    sleep 5
  done
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------
echo "Mode: ${MODE}"
echo "SVM : ${ONTAP_SVM}"
echo "Map : ${CLONE_MAP_MODE}"
echo

case "$MODE" in
  provision)
    resolve_snapshot
    clone_cg_from_snapshot
    ensure_igroup
    map_clone_luns
    ;;
  refresh)
    resolve_snapshot
    ensure_igroup
    refresh_luns
    ;;
  refresh-recreate)
    [[ "${CONFIRM:-}" == "true" ]] || {
      echo "ERROR: refresh-recreate deletes clone CG '${CLONE_CG_NAME}' and recreates it." >&2
      echo "       Re-run with CONFIRM=true after quiescing the clone DB on the host." >&2
      exit 1
    }
    resolve_snapshot
    delete_clone_cg
    clone_cg_from_snapshot
    ensure_igroup
    map_clone_luns
    ;;
  map-only)
    ensure_igroup
    map_clone_luns
    ;;
esac

echo
echo "SUCCESS (${MODE})"
echo "  Clone CG     : ${CLONE_CG_NAME}${CLONE_CG_UUID:+ (${CLONE_CG_UUID})}"
echo "  Host group   : ${IGROUP_NAME:-n/a}${IGROUP_UUID:+ (${IGROUP_UUID})}"
echo "  Snapshot     : ${SNAP_NAME:-n/a}"
echo
case "$MODE" in
  provision|map-only)
    cat <<EOF
Next (dev host, first time only):
  • Discover / login iSCSI targets on the SVM, then:
      sudo iscsiadm -m session --rescan
      sudo multipath -r          # if multipathd is in use
  • Present ASM disks / filesystems and open the clone DB as needed.

Later refreshes:
  # FlexClone volumes (this provision path) — recreate from a newer snapshot:
  CONFIRM=true ./60-clone-host-map.sh refresh-recreate latest
  # Same-volume gold/dev LUN pairs (Pure-style, no host rescan):
  CLONE_LUN_PAIRS='/vol/.../gold:/vol/.../dev' ./60-clone-host-map.sh refresh latest
EOF
    ;;
  refresh)
    cat <<EOF
Clone LUN content was overwritten in place. No igroup/LUN remapping was changed.
Bring the clone database back up on the existing devices.
EOF
    ;;
  refresh-recreate)
    cat <<EOF
Clone CG was deleted and recreated from '${SNAP_NAME}', then re-mapped to '${IGROUP_NAME}'.
If LUN serial numbers changed, refresh multipath on the host:
  sudo iscsiadm -m session --rescan
  sudo multipath -r
EOF
    ;;
esac
