# Application-Consistent Snapshots for Oracle on Google Cloud NetApp Volumes (ONTAP mode) with Consistency Groups

*A step-by-step playbook for taking application-consistent storage snapshots of an Oracle single-instance database — and recovering from them inside tight SLAs — using NetApp ONTAP Consistency Groups on Google Cloud NetApp Volumes (GCNV).*

---

## Why this matters

When an Oracle database underpins a revenue or compliance-critical application, your recovery point (RPO) and recovery time (RTO) objectives are measured in **seconds to minutes**, not hours. Traditional streaming backups can't keep pace at scale, and per-volume snapshots taken independently risk **write-order inconsistency** — the datafile volume and the redo/FRA volume captured a fraction of a second apart, leaving you with an un-recoverable image.

NetApp ONTAP solves this with the **Consistency Group (CG)**: a logical container around all of a database's volumes so that a single snapshot captures **every volume at exactly the same instant**, preserving write order across the whole database. On **Google Cloud NetApp Volumes** Flex pools running in **ONTAP mode**, you get the full ONTAP snapshot engine — near-instant, space-efficient, redirect-on-write snapshots — driven through the Google control plane.

Pair the CG snapshot with Oracle's **hot-backup mode** (`BEGIN BACKUP` / `END BACKUP`) and the result is **application-consistent**: a clean, predictable image you can restore and recover with confidence.

This playbook gives you **standalone, copy-paste shell scripts** for each step. No `git clone`, no Ansible, no orchestration framework required — just `bash`, `curl`, `jq`, the Google Cloud CLI (`gcloud`), and SQLPlus on the database host.

> The same scripts shown inline below are saved next to this document under `[scripts/](./scripts)`, ready to `chmod +x` and run.

---

## Scope and assumptions

**Target audience:** Oracle DBAs, storage administrators, and platform/infrastructure engineers.

**In scope**

- Oracle **single-instance** databases (CDB/PDB or non-CDB) on **Oracle ASM**.
- ASM disk groups `**+DATA`** and `**+FRA*`* backed by GCNV (ONTAP-mode) volumes/LUNs over **iSCSI or NVMe/TCP**.
- Linux hosts (Oracle Linux / RHEL).
- Snapshot creation, verification, and full restore + recovery via **ONTAP Consistency Groups**.

**Out of scope**

- Oracle RAC and Data Guard topologies (the CG snapshot technique applies, but failover orchestration is separate).
- GCNV Flex pools running in **DEFAULT mode** — Consistency Groups require **ONTAP mode**.
- Application-managed backups (RMAN, Snapshot Manager). This playbook is a **storage-snapshot** strategy.

---

## How GCNV ONTAP-mode access works (no LIF, no passwords)

GCNV does **not** expose the ONTAP management LIF directly. Instead, every ONTAP REST call is **proxied through the Google control plane** and authenticated with your **Application Default Credentials (ADC)**:

```
https://netapp.googleapis.com/v1/projects/PROJECT/locations/LOCATION/storagePools/POOL/ontap/api/<ONTAP REST PATH>
Authorization: Bearer $(gcloud auth print-access-token)
```

You only ever provide **GCP identifiers** (project, location, pool) plus the **SVM** that owns the volumes. There is **no ONTAP hostname, username, or password** to manage. Authenticate the host once:

```bash
gcloud auth application-default login        # or attach a service account
gcloud auth print-access-token               # sanity check — must succeed
```

Two proxy conventions matter for the scripts below:

- ONTAP field selection uses the `**ontap_fields=**` query parameter (not `fields=`).
- Request and response bodies are wrapped in a `**{ "body": { ... } }**` envelope, so list results live under `**.body.records**`.

---

## Storage layout & consistency model

### Volume → ASM → Consistency Group mapping

A snapshot is only as consistent as the set of volumes it covers. **Every** volume holding database state must be a member of the CG. For the single-instance ASM layout:


| Oracle component                                            | ASM disk group | GCNV/ONTAP volume (example) | In the CG?          |
| ----------------------------------------------------------- | -------------- | --------------------------- | ------------------- |
| Datafiles, control files, online redo, SPFILE               | `+DATA`        | `orasi_primary_data1`       | ✅ Yes               |
| Archived redo logs, flashback logs, control-file autobackup | `+FRA`         | `orasi_primary_fra1`        | ✅ Yes               |
| Oracle binaries (`/u01`)                                    | n/a (XFS)      | `u01`                       | ❌ No (not DB state) |


> **Golden rule:** the CG must span **all** disk groups that hold control files, redo logs, datafiles, and tempfiles. The restore script enforces this with a pre-flight check — a CG revert only reverts its member volumes, so any database file living outside `+DATA`/`+FRA` would be left inconsistent.

### Crash-consistent vs application-consistent


|                | Crash-consistent                                   | **Application-consistent (recommended)**         |
| -------------- | -------------------------------------------------- | ------------------------------------------------ |
| **Method**     | Snapshot the CG without quiescing Oracle           | `BEGIN BACKUP` → CG snapshot → `END BACKUP`      |
| **Impact**     | Zero coordination, fastest                         | Brief uptick in redo; **no outage**              |
| **Recovery**   | Relies on crash/instance recovery from online redo | Clean, predictable media recovery                |
| **ARCHIVELOG** | Optional                                           | **Required**                                     |
| **Use case**   | Non-prod clones, reporting, DR drills              | **Production restores, gold images, compliance** |


**Guidance:** use **application-consistent** snapshots for any image that backs a production recovery SLA. Reserve crash-consistent snapshots for non-production or when Oracle coordination isn't possible.

---

## Prerequisites checklist

**Database**

- [ ] **ARCHIVELOG mode is enabled** (required for application-consistent snapshots and point-in-time recovery). Verify: `SELECT log_mode FROM v$database;` → `ARCHIVELOG`.
- [ ] Control files, redo logs, datafiles, and tempfiles **all reside on `+DATA` / `+FRA`** (the CG-backed disk groups).
- [ ] SYSDBA access via OS authentication on the database host.

**Host / OS**

- [ ] `bash`, `curl`, and `**jq`** are installed.
- [ ] The **Google Cloud CLI (`gcloud`)** is installed and **ADC is configured** (`gcloud auth application-default login`).
- [ ] SQLPlus is on `PATH` for the Oracle SID (resolved from `/etc/oratab`).

**GCNV / ONTAP**

- [ ] The Flex pool is in **ONTAP mode**.
- [ ] You know your `project`, `location` (pool zone), `pool` name, and the **SVM** that owns the volumes.
- [ ] You know the **ONTAP volume names** for `+DATA` and `+FRA` (e.g. from `volume show`).

> ### ⚠️ Where — and as whom — to run these scripts
>
> Run the snapshot/restore scripts **on the Oracle database host, as the `oracle` software owner** (a user in the `dba` group). The scripts need **both** SYSDBA access (`sqlplus / as sysdba`) **and** an ONTAP token on the same shell:
>
> - **SYSDBA** only works for the Oracle owner / a `dba`-group user. Running as a generic OS-Login user (e.g. `youruser_domain_com`) fails with `ORA-01031` / `ORA-01017`.
> - **The ONTAP token** comes from `gcloud auth print-access-token`. On a GCE VM this falls back to the VM's **attached service account** (no per-user login needed), provided that service account has the NetApp Volumes admin role. Otherwise run `gcloud auth application-default login` *as the `oracle` user*.
>
> Quick switch + sanity check:
>
> ```bash
> sudo -iu oracle
> gcloud auth print-access-token >/dev/null && echo "token OK"
> sqlplus -s / as sysdba <<< 'select open_mode, log_mode from v$database;'
> ```
>
> The read-only `20-verify-consistency-group.sh` is the exception — it only calls the ONTAP API, so it runs fine as any user with a valid token.

---

## The workflow at a glance

```
                ┌──────────────────────────────────────────────────────────┐
   one-time     │  00-env.sh         set GCP/SVM/CG identifiers + helpers    │
                │  10-ensure-cg.sh   create the Consistency Group (DATA+FRA) │
                └──────────────────────────────────────────────────────────┘
                                          │
   each backup  ┌───────────────────────────────────────────────────────────┐
                │  30-app-consistent-snapshot.sh                              │
                │     BEGIN BACKUP → CG snapshot (application) → END BACKUP    │
                │                  → ARCHIVE LOG CURRENT → capture SCN         │
                └───────────────────────────────────────────────────────────┘
                                          │
   verify       │  20-verify-cg.sh   /   40-list-snapshots.sh                 │
                                          │
   recover      ┌───────────────────────────────────────────────────────────┐
                │  50-restore-from-snapshot.sh  [name|latest]                 │
                │     stop DB+HAS → CG revert → start HAS → MOUNT/RECOVER/OPEN │
                └───────────────────────────────────────────────────────────┘
```

---

## Step 0 — Configure your environment

Edit the identifiers at the top of `00-env.sh` once. Every other script sources it. This is the only file you normally edit.

```bash
#!/usr/bin/env bash
# 00-env.sh — shared configuration + helpers (sourced by every other script)
set -euo pipefail

# 1) GCNV (ONTAP-mode) target — EDIT THESE
export GCNV_PROJECT_ID="${GCNV_PROJECT_ID:-gcp-nv-1p-demos}"
export GCNV_LOCATION="${GCNV_LOCATION:-us-west1-a}"              # storage pool zone
export GCNV_STORAGE_POOL="${GCNV_STORAGE_POOL:-orasi-flex-unified-pool}"
export ONTAP_SVM="${ONTAP_SVM:-gcnv-86a226126b1eb47-svm-01}"    # SVM that owns the volumes

# Consistency Group name + the ONTAP volumes it spans (Oracle DATA + FRA).
export ONTAP_CG_NAME="${ONTAP_CG_NAME:-cg_orcl_single}"
ONTAP_CG_VOLUMES=( "orasi_primary_data1" "orasi_primary_fra1" )

# Snapshot naming inputs.
export SNAP_ENV="${SNAP_ENV:-prod}"
export SNAP_DB_NAME="${SNAP_DB_NAME:-ORCL}"
export SNAP_CHANGE_ID="${SNAP_CHANGE_ID:-chg0000}"

# 2) Oracle (used by the scripts that quiesce / recover the DB)
export ORACLE_SID="${ORACLE_SID:-ORCL}"
export DB_UNIQUE_NAME="${DB_UNIQUE_NAME:-ORCL}"
export GRID_HOME="${GRID_HOME:-/u01/app/26.0.0/grid}"
export ASM_DISKGROUPS="${ASM_DISKGROUPS:-DATA FRA}"

# 3) ONTAP REST over the Google proxy (do not edit below)
export ONTAP_BASE="https://netapp.googleapis.com/v1/projects/${GCNV_PROJECT_ID}/locations/${GCNV_LOCATION}/storagePools/${GCNV_STORAGE_POOL}/ontap/api"

_require() { command -v "$1" >/dev/null 2>&1 || { echo "ERROR: '$1' not found on PATH" >&2; exit 1; }; }
_require gcloud; _require jq; _require curl

ontap_token() { gcloud auth print-access-token; }

# Generic REST call with explicit HTTP-status checking.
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
  [[ "$http" -ge 200 && "$http" -lt 300 ]] || { echo "ERROR: ONTAP REST ${method} ${path} -> HTTP ${http}" >&2; return 1; }
}
ontap_get()   { _ontap GET   "$1";      }
ontap_post()  { _ontap POST  "$1" "$2"; }
ontap_patch() { _ontap PATCH "$1" "$2"; }

# Resolve the Consistency Group UUID by name (records live under .body.records).
cg_uuid() {
  ontap_get "/application/consistency-groups?ontap_fields=uuid,name&max_records=1000" \
    | jq -r --arg n "$ONTAP_CG_NAME" '.body.records[]? | select(.name==$n) | .uuid' | head -n1
}

# Run SQL*Plus as SYSDBA, resolving ORACLE_HOME from /etc/oratab. Reads SQL on stdin.
sqlp() {
  local home; home="$(awk -F: -v s="$ORACLE_SID" '$1==s{print $2}' /etc/oratab 2>/dev/null || true)"
  [[ -n "$home" ]] || { echo "ERROR: ORACLE_SID '$ORACLE_SID' not in /etc/oratab" >&2; return 1; }
  ORACLE_HOME="$home" ORACLE_SID="$ORACLE_SID" PATH="$home/bin:$PATH" sqlplus -s / as sysdba
}
```

Confirm connectivity before going further:

```bash
gcloud auth application-default login
source ./00-env.sh
ontap_get "/cluster?ontap_fields=name,version" | jq .
```

---

## Step 1 — Create the Consistency Group (one-time)

Group the `+DATA` and `+FRA` volumes into a single CG so that future snapshots are write-order consistent across the whole database. This is idempotent — re-running is a no-op once the CG exists.

```bash
#!/usr/bin/env bash
# 10-ensure-consistency-group.sh
set -euo pipefail
cd "$(dirname "$0")"; source ./00-env.sh

uuid="$(cg_uuid || true)"
if [[ -n "${uuid:-}" ]]; then
  echo "Consistency group '${ONTAP_CG_NAME}' already exists (uuid=${uuid})."; exit 0
fi

echo "Creating consistency group '${ONTAP_CG_NAME}' over: ${ONTAP_CG_VOLUMES[*]}"
vols_json="$(printf '%s\n' "${ONTAP_CG_VOLUMES[@]}" \
  | jq -R '{name: ., provisioning_options: {action: "add"}}' | jq -s '.')"
body="$(jq -n --arg name "$ONTAP_CG_NAME" --arg svm "$ONTAP_SVM" --argjson vols "$vols_json" \
  '{body: {name: $name, svm: {name: $svm}, volumes: $vols}}')"
ontap_post "/application/consistency-groups" "$body" >/dev/null

echo -n "Waiting for the consistency group to come online"
for _ in $(seq 1 30); do
  uuid="$(cg_uuid || true)"; [[ -n "${uuid:-}" ]] && break
  echo -n "."; sleep 10
done; echo
[[ -n "${uuid:-}" ]] || { echo "ERROR: CG did not appear after creation." >&2; exit 1; }
echo "Consistency group '${ONTAP_CG_NAME}' is ready (uuid=${uuid})."
```

Run it:

```bash
chmod +x ./*.sh
./10-ensure-consistency-group.sh
```

---

## Step 2 — Verify the Consistency Group

A read-only health check: confirms the CG exists, is owned by the right SVM, spans every expected volume, and reports the latest snapshot. Run any time.

```bash
#!/usr/bin/env bash
# 20-verify-consistency-group.sh
set -euo pipefail
cd "$(dirname "$0")"; source ./00-env.sh

record="$(ontap_get "/application/consistency-groups?ontap_fields=uuid,name,svm,volumes&max_records=1000" \
  | jq -c --arg n "$ONTAP_CG_NAME" '.body.records[]? | select(.name==$n)')"
[[ -n "${record:-}" ]] || { echo "ERROR: CG '${ONTAP_CG_NAME}' not found. Run step 1." >&2; exit 1; }

uuid="$(jq -r '.uuid' <<<"$record")"
members="$(jq -r '[.volumes[]?.name] | sort | join(", ")' <<<"$record")"
echo "Consistency group : ${ONTAP_CG_NAME} (uuid=${uuid})"
echo "SVM               : $(jq -r '.svm.name // empty' <<<"$record")"
echo "Member volumes    : ${members}"

missing=()
for v in "${ONTAP_CG_VOLUMES[@]}"; do
  jq -e --arg v "$v" '.volumes[]?.name | select(.==$v)' <<<"$record" >/dev/null || missing+=("$v")
done
(( ${#missing[@]} == 0 )) || { echo "ERROR: CG missing volume(s): ${missing[*]}" >&2; exit 1; }
echo "Membership check  : OK"

snaps="$(ontap_get "/application/consistency-groups/${uuid}/snapshots?ontap_fields=name,create_time,consistency_type&max_records=1000")"
echo "Snapshot count    : $(jq '.body.records | length' <<<"$snaps")"
echo "Latest snapshot   : $(jq -r '.body.records | sort_by(.create_time) | last
                 | if .==null then "(none)" else "\(.name)  @ \(.create_time)  [\(.consistency_type)]" end' <<<"$snaps")"
```

```bash
./20-verify-consistency-group.sh
```

---

## Step 3 — Take an application-consistent snapshot

This is the heart of the playbook. The sequence is **atomic, tightly timed, and failure-safe** — the database is **never** left in backup mode, even if the snapshot call fails, thanks to a shell `trap`.

1. Check whether any datafiles are already in backup mode.
2. `ALTER DATABASE BEGIN BACKUP` — freezes datafile headers; the database **stays open** for reads and writes.
3. Take the ONTAP CG snapshot with `consistency_type=application`.
4. `ALTER DATABASE END BACKUP` — released immediately (and guaranteed by the trap).
5. `ALTER SYSTEM ARCHIVE LOG CURRENT` and capture the post-snapshot SCN for the audit trail.

```bash
#!/usr/bin/env bash
# 30-app-consistent-snapshot.sh
set -euo pipefail
cd "$(dirname "$0")"; source ./00-env.sh

uuid="$(cg_uuid || true)"
[[ -n "${uuid:-}" ]] || { echo "ERROR: CG '${ONTAP_CG_NAME}' not found. Run step 1." >&2; exit 1; }
SNAP_NAME="${SNAP_ENV}_${SNAP_DB_NAME}_appcons_$(date +%Y%m%d_%H%M%S)_${SNAP_CHANGE_ID}"

backup_active_count() {                          # returns a clean integer, or fails loudly
  local raw; raw="$(sqlp 2>&1 <<'SQL'
set pages 0 feedback off heading off verify off echo off
SELECT COUNT(*) FROM v$backup WHERE status='ACTIVE';
exit
SQL
)"
  db_int "$raw"
}
end_backup() {                                   # idempotent
  local active; active="$(backup_active_count || echo 0)"
  if [[ "${active:-0}" -gt 0 ]]; then
    echo "Ending hot-backup mode (${active} file(s) active)..."
    sqlp <<'SQL'
ALTER DATABASE END BACKUP;
exit
SQL
  fi
}
trap end_backup EXIT                             # SAFETY NET — never left in backup mode

before="$(backup_active_count)"; echo "v\$backup ACTIVE before = ${before}"
if [[ "${before:-0}" -eq 0 ]]; then
  echo "==> ALTER DATABASE BEGIN BACKUP"
  sqlp <<'SQL'
WHENEVER SQLERROR EXIT SQL.SQLCODE
ALTER DATABASE BEGIN BACKUP;
exit
SQL
fi

echo "==> CG snapshot (application): ${SNAP_NAME}"
body="$(jq -n --arg name "$SNAP_NAME" \
  '{body: {name: $name, consistency_type: "application", comment: "Oracle app-consistent snapshot"}}')"
ontap_post "/application/consistency-groups/${uuid}/snapshots" "$body" >/dev/null

end_backup; trap - EXIT                           # explicit end succeeded; disarm

echo "==> ARCHIVE LOG CURRENT + capture SCN"
post_scn="$(sqlp <<'SQL'
WHENEVER SQLERROR EXIT SQL.SQLCODE
ALTER SYSTEM ARCHIVE LOG CURRENT;
set pages 0 feedback off heading off verify off echo off
SELECT current_scn FROM v$database;
exit
SQL
)"; post_scn="$(printf '%s\n' "$post_scn" | tail -n1 | tr -d '[:space:]')"

echo; echo "SUCCESS  snapshot=${SNAP_NAME}  type=application  post_scn=${post_scn}"
```

```bash
SNAP_ENV=prod SNAP_DB_NAME=ORCL SNAP_CHANGE_ID=chg1234 ./30-app-consistent-snapshot.sh
```

**Snapshot naming convention** — `<ENV>_<DB_NAME>_appcons_<YYYYMMDD_HHMMSS>_<CHANGE_ID>`, e.g. `prod_ORCL_appcons_20260619_142530_chg1234`. The embedded environment, change reference, and timestamp make every image self-describing and audit-friendly.

> **Keep the backup window in seconds, not minutes.** Because ONTAP snapshots are near-instant, the database spends only the few seconds of the REST call in hot-backup mode — exactly the behavior the automation is designed to guarantee.

### (Optional) Crash-consistent snapshot

For non-production clones or DR drills where Oracle coordination isn't needed, skip hot-backup mode entirely — checkpoint, archive the current log, then snapshot with `consistency_type=crash`.

```bash
#!/usr/bin/env bash
# 35-crash-consistent-snapshot.sh
set -euo pipefail
cd "$(dirname "$0")"; source ./00-env.sh

uuid="$(cg_uuid || true)"
[[ -n "${uuid:-}" ]] || { echo "ERROR: CG not found." >&2; exit 1; }
SNAP_NAME="${SNAP_ENV}_${SNAP_DB_NAME}_crashcons_$(date +%Y%m%d_%H%M%S)_${SNAP_CHANGE_ID}"

pre_scn="$(sqlp <<'SQL'
WHENEVER SQLERROR EXIT SQL.SQLCODE
ALTER SYSTEM CHECKPOINT;
ALTER SYSTEM ARCHIVE LOG CURRENT;
set pages 0 feedback off heading off verify off echo off
SELECT current_scn FROM v$database;
exit
SQL
)"; pre_scn="$(printf '%s\n' "$pre_scn" | tail -n1 | tr -d '[:space:]')"

body="$(jq -n --arg name "$SNAP_NAME" \
  '{body: {name: $name, consistency_type: "crash", comment: "Oracle crash-consistent snapshot"}}')"
ontap_post "/application/consistency-groups/${uuid}/snapshots" "$body" >/dev/null
echo "SUCCESS  snapshot=${SNAP_NAME}  type=crash  scn=${pre_scn}"
```

---

## Step 4 — List & confirm snapshots

```bash
#!/usr/bin/env bash
# 40-list-snapshots.sh
set -euo pipefail
cd "$(dirname "$0")"; source ./00-env.sh
uuid="$(cg_uuid || true)"; [[ -n "${uuid:-}" ]] || { echo "ERROR: CG not found." >&2; exit 1; }

printf '%-3s  %-22s  %-13s  %s\n' "#" "CREATE_TIME" "CONSISTENCY" "NAME"
ontap_get "/application/consistency-groups/${uuid}/snapshots?ontap_fields=name,create_time,consistency_type&max_records=1000" \
  | jq -r '.body.records | sort_by(.create_time) | to_entries[]
           | "\(.key+1)\t\(.value.create_time // "-")\t\(.value.consistency_type // "-")\t\(.value.name)"' \
  | while IFS=$'\t' read -r n t c name; do printf '%-3s  %-22s  %-13s  %s\n' "$n" "$t" "$c" "$name"; done
```

```bash
./40-list-snapshots.sh
```

You can also confirm database state after a snapshot at any time:

```sql
SELECT open_mode, log_mode FROM v$database;          -- expect READ WRITE, ARCHIVELOG
SELECT COUNT(*) FROM v$backup WHERE status='ACTIVE';  -- expect 0 (never left in backup mode)
```

---

## Step 5 — Restore & recover from a snapshot (the SLA payoff)

This is where the strategy proves itself. A single command reverts the CG to a chosen snapshot and brings the database back **open and validated**. It is **destructive** — all changes since the snapshot are discarded — so test in non-production first.

The script mirrors a safe operational runbook:

1. **Pre-flight guard** — confirm every control file, redo log, datafile, and tempfile is on a CG-backed disk group. A CG revert only reverts its member volumes; anything outside `+DATA`/`+FRA` would be left inconsistent, so the script **aborts before any change** if it finds an offender.
2. **Quiesce** — `shutdown abort`, set the database resource offline, and `crsctl stop has -f` so ASM fully releases the disk groups (reverting storage under a live ASM leaves a stale cache, e.g. `ORA-00204`).
3. **Revert** — `PATCH` the CG with `restore_to.snapshot.name`.
4. **Restart storage stack** — `crsctl start has`, then wait for each ASM disk group to remount.
5. **Recover & open** — `STARTUP MOUNT` → `RECOVER AUTOMATIC DATABASE` (clears hot-backup fuzziness) → `ALTER DATABASE OPEN` → open PDBs.
6. **Validate** — assert `v$recover_file = 0` and no files left in backup mode.

```bash
# Restore the latest snapshot, or pass an explicit name from step 4:
./50-restore-from-snapshot.sh latest
./50-restore-from-snapshot.sh prod_ORCL_appcons_20260619_142530_chg1234
```

The full `50-restore-from-snapshot.sh` is in `[scripts/](./scripts/50-restore-from-snapshot.sh)`. Its core revert call is simply:

```bash
body="$(jq -n --arg name "$SNAP_NAME" '{body: {restore_to: {snapshot: {name: $name}}}}')"
ontap_patch "/application/consistency-groups/${uuid}" "$body"
```

…wrapped in the shutdown / start-HAS / mount / recover / open / validate sequence above. On success you'll see:

```
SUCCESS: database restored from '<snapshot>', recovered, and OPEN.
         v$recover_file=0, no files in backup mode.
```

---

## Meeting tight SLAs


| SLA dimension    | How this playbook delivers                                                                                                                                                                                                      |
| ---------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **RPO**          | Snapshot as frequently as your change rate demands — ONTAP snapshots are near-instant and space-efficient (redirect-on-write), so a cadence of minutes is practical. Each app-consistent snapshot is independently recoverable. |
| **RTO**          | A CG revert is a metadata operation — the array does not copy data back. Recovery time is dominated by the Oracle stack bounce + media recovery of a small amount of redo, typically **minutes**.                               |
| **Consistency**  | The Consistency Group guarantees **write-order consistency** across `+DATA` and `+FRA` in a single atomic snapshot — no torn, cross-volume images.                                                                              |
| **Auditability** | Self-describing snapshot names (env/db/type/timestamp/change-id) plus a captured SCN per snapshot give a clean recovery and compliance trail.                                                                                   |
| **Safety**       | Hot-backup mode is `trap`-protected (never left on); restore is pre-flight-gated and post-validated.                                                                                                                            |


---

## Operational best practices & common pitfalls


| Pitfall                                      | Avoid it by…                                                                                                                                                 |
| -------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| A database file lives outside `+DATA`/`+FRA` | Keep **all** control files, redo logs, datafiles, and tempfiles on CG-backed disk groups. The restore pre-flight will catch and block this.                  |
| Volumes snapped at slightly different times  | Always snapshot through the **Consistency Group**, never per-volume — that's what guarantees write-order consistency.                                        |
| Database left in `BEGIN BACKUP` mode         | The snapshot script's `trap` runs `END BACKUP` on **every** exit path. Don't remove it.                                                                      |
| Long backup window under load                | Keep the window to seconds by doing only the snapshot REST call between BEGIN and END BACKUP; schedule heavy snapshots outside peak write windows if needed. |
| Interactive auth prompts in scheduled runs   | Pre-stage ADC with a **service account** (NetApp Volumes admin role) so `gcloud auth print-access-token` never prompts.                                      |
| Not in ARCHIVELOG mode                       | Application-consistent recovery **requires** ARCHIVELOG. Enable it before relying on these snapshots for production restores.                                |
| Restoring under a live ASM                   | The restore script stops the Oracle Restart (HAS) stack first so ASM re-reads the reverted disks cleanly.                                                    |


---

## Summary

Running Google Cloud NetApp Volumes in **ONTAP mode** gives Oracle the full ONTAP snapshot engine plus **Consistency Groups**, all driven through the Google control plane with **ADC** — no LIFs, no stored credentials. Combine the CG with Oracle hot-backup mode and you get **application-consistent**, near-instant, space-efficient snapshots that restore to a clean, predictable database in **minutes** — exactly what tight RPO/RTO SLAs demand.

The standalone scripts in `[scripts/](./scripts)` let you adopt this today with nothing more than `bash`, `curl`, `jq`, `gcloud`, and SQLPlus:


| Script                                                                         | Purpose                                              |
| ------------------------------------------------------------------------------ | ---------------------------------------------------- |
| `[00-env.sh](./scripts/00-env.sh)`                                             | Shared config + ONTAP REST / SQL helpers (edit once) |
| `[10-ensure-consistency-group.sh](./scripts/10-ensure-consistency-group.sh)`   | Create the CG over `+DATA` + `+FRA` (idempotent)     |
| `[20-verify-consistency-group.sh](./scripts/20-verify-consistency-group.sh)`   | Verify CG membership + latest snapshot               |
| `[30-app-consistent-snapshot.sh](./scripts/30-app-consistent-snapshot.sh)`     | Application-consistent snapshot (BEGIN/END BACKUP)   |
| `[35-crash-consistent-snapshot.sh](./scripts/35-crash-consistent-snapshot.sh)` | Crash-consistent snapshot (non-prod / drills)        |
| `[40-list-snapshots.sh](./scripts/40-list-snapshots.sh)`                       | List CG snapshots                                    |
| `[50-restore-from-snapshot.sh](./scripts/50-restore-from-snapshot.sh)`         | Restore + recover + validate from a snapshot         |


> **Test in non-production first.** Validate the full snapshot **and restore** cycle against your release, patch level, and storage layout before relying on it for production SLAs.

