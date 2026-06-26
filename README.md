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


| Oracle component                                                          | ASM disk group | GCNV/ONTAP volume (example) | Volume class | In the CG?          |
| ------------------------------------------------------------------------- | -------------- | --------------------------- | ------------ | ------------------- |
| **Datafiles + tempfiles ONLY**                                            | `+DATA`        | `orasi_primary_data1`       | **DATA**     | ✅ Yes               |
| Control files, online redo, archived redo, flashback logs, **SPFILE**     | `+FRA`         | `orasi_primary_fra1`        | **LOG**      | ✅ Yes               |
| Oracle binaries (`/u01`)                                                  | n/a (XFS)      | `u01`                       | —            | ❌ No (not DB state) |


> **Golden rule (TR-4700 isolation):** datafiles must live **alone** on the **DATA** volume, and control files + online redo + archive + flashback + SPFILE must live on the **LOG** volume. This is what makes the **volume-split** model possible: you can snapshot/SnapRestore the datafile volume on its own and **roll forward** using the current logs on the LOG volume. The CG still spans **both** volumes for whole-DB atomic snapshots and SnapMirror grouping. Both the scripts (`preflight_volume_mapping`) and the Ansible restore enforce this mapping and **abort** if it is violated.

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

## Two snapshot models: whole-CG vs volume-split

This bundle supports **two** application-consistent models over the **same single CG**:

| Model            | What it snapshots                                  | Restore options                                           | Script / playbook                                   |
| ---------------- | -------------------------------------------------- | -------------------------------------------------------- | --------------------------------------------------- |
| **Whole-CG**     | One atomic CG snapshot of DATA **+** LOG together  | `whole` — CG revert to that exact point                  | `30-app-consistent-snapshot.sh` · mode `cg`         |
| **Volume-split** | Separate per-volume snapshots of DATA and LOG      | `datafiles` (roll-forward) · `split` (point-in-time)     | `32-volume-split-snapshot.sh` · mode `volume_split` |

A **CG snapshot is all-or-nothing** across every member volume, so it can't bracket the datafile snapshot inside `BEGIN/END BACKUP` separately from the logs. The **volume-split** model uses native **per-volume** snapshots (which coexist with the CG) to do exactly that, following the classic NetApp/Oracle hot-backup sequence:

```
1. ALTER DATABASE BEGIN BACKUP            (freeze datafile headers; DB stays open)
2. snapshot the DATA volume(s)            (fuzzy datafiles)
3. ALTER DATABASE END BACKUP              (always runs — shell trap / always block)
4. ALTER SYSTEM ARCHIVE LOG CURRENT       (flush the backup-window redo to archive)
5. BACKUP CONTROLFILE (binary + trace) onto the LOG volume
6. snapshot the LOG volume(s)             (control + redo + archive + spfile)
```

Because END BACKUP precedes ARCHIVE LOG CURRENT, the **LOG snapshot independently contains the end-backup marker and the archived backup-window redo** — so the DATA snapshot can be recovered with just the LOG snapshot, or rolled forward against the *live* logs.

### Restore scopes (`50-restore-from-snapshot.sh [name|latest] [scope]`)

| Scope       | Reverts                              | Recovery                                              | Data loss             | Use when                         |
| ----------- | ------------------------------------ | ---------------------------------------------------- | --------------------- | -------------------------------- |
| `whole`     | Whole CG (DATA + LOG)                | media recovery to the snapshot point                 | back to snapshot      | gold image / clone / DR          |
| `datafiles` | **DATA volume(s) only**              | roll **forward** using current control/redo/archive  | **near-zero**         | datafile corruption / logical error with intact logs |
| `split`     | DATA + LOG volume(s) (volume snaps)  | media recovery to the snapshot point                 | back to snapshot      | volume-level point-in-time       |

The `datafiles` scope is the payoff of the split model: revert **only** the datafile volume from a `32` snapshot, keep the **current** control files, online redo and archive logs on the LOG volume, and `RECOVER AUTOMATIC DATABASE` rolls forward to the latest SCN.

### Non-ASM (iSCSI / NVMe + filesystem)

Set `ORACLE_STORAGE=fs` and list the mount points in `ORACLE_DATA_PATHS` (datafiles) and `ORACLE_LOG_PATHS` (control/redo/arch/spfile). On restore the script unmounts the affected filesystem(s), SnapRestores the volume(s), `fsck`s and remounts, then recovers and opens. **Only iSCSI/NVMe block + local filesystem is supported for non-ASM** (no NFS).

---

## ⚠️ Layout prerequisite & relocation runbook (existing databases)

The split model **requires** datafiles isolated on the DATA volume. A default DBCA install **multiplexes control files and online redo across both `+DATA` and `+FRA` and stores the SPFILE on `+DATA`** — which violates the mapping. New databases created by this toolkit are compliant (`oracle_isolate_datafiles: true` puts redo + control on `+FRA` via `db_create_online_log_dest_1` and relocates the SPFILE to `+FRA`).

**Existing database — automated (recommended):** the Ansible playbook `19_relocate_db_files_to_fra.yml` does the whole relocation idempotently (online redo move online; control files + SPFILE moved in a single `srvctl` bounce; control files copied via ASM so **no `OPEN RESETLOGS`**), takes a safety CG snapshot first, and asserts compliance at the end:

```bash
# Dry run first — report exactly what would move, change nothing, no bounce:
ansible-playbook -i inventories/single playbooks/19_relocate_db_files_to_fra.yml --check
# (equivalently: -e relocate_dry_run=true)

# Apply:
ansible-playbook -i inventories/single playbooks/19_relocate_db_files_to_fra.yml -e relocate_confirm=true
```

**Existing database — manual** equivalent, online where possible:

```sql
-- 1) Add a redo member on +FRA for every group, then drop the +DATA members.
--    (Repeat per group; you cannot drop the CURRENT/ACTIVE group's member — switch first.)
ALTER DATABASE ADD LOGFILE MEMBER '+FRA' TO GROUP 1;   -- ...repeat per group
ALTER SYSTEM SWITCH LOGFILE;  ALTER SYSTEM CHECKPOINT;  -- cycle so members are INACTIVE
ALTER DATABASE DROP LOGFILE MEMBER '+DATA/<db>/onlinelog/...';  -- the +DATA member(s)

-- 2) Move a control file copy to +FRA and drop the +DATA copy (needs a bounce):
--    set control_files to the +FRA copies, then RMAN restore controlfile or copy via ASM.
ALTER SYSTEM SET control_files='+FRA/<db>/controlfile/current.ctl','+FRA' SCOPE=SPFILE;
-- shutdown; in ASM, copy current control file to +FRA; STARTUP.

-- 3) Move the SPFILE to +FRA and re-point Oracle Restart:
CREATE SPFILE='+FRA/<db_unique>/spfile<SID>.ora' FROM SPFILE;
!srvctl modify database -d <db_unique> -spfile +FRA/<db_unique>/spfile<SID>.ora
-- echo SPFILE='+FRA/...' > $ORACLE_HOME/dbs/init<SID>.ora ; restart.
```

Verify compliance any time with `VERIFY_LAYOUT=true ./20-verify-consistency-group.sh` (or `preflight_volume_mapping` directly). The snapshot/restore scripts run this check automatically and **abort** on a violation (override with `PREFLIGHT_SKIP=true` at your own risk).

---

## Prerequisites checklist

**Database**

- [ ] **ARCHIVELOG mode is enabled** (required for application-consistent snapshots and point-in-time recovery). Verify: `SELECT log_mode FROM v$database;` → `ARCHIVELOG`.
- [ ] **Datafiles + tempfiles reside ONLY on `+DATA`**; control files, online redo, archive, flashback and SPFILE reside on `+FRA` (required for the volume-split / datafile-only restore — see the relocation runbook). Both disk groups are CG-backed.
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
> Run everything **on the Oracle database host, as the `oracle` software owner**, from a directory `oracle` owns (e.g. copy the bundle to `/opt/oracle/toolkit` and `chown -R oracle:oinstall`). Do **not** hand-edit the scripts on the host with `vi`/paste — copy whole files (`scp`/`rsync`) to avoid corruption. A single identity must satisfy **all three** privilege levels, and they are *not* the same:
>
> | Operation | Needs | Who can |
> | --- | --- | --- |
> | Snapshot (`30`/`32`/`35`) | SYSDBA (OS auth) + ONTAP token | Oracle owner / `dba`-group user with a gcloud token |
> | **Restore (`50`) / proof (`91`)** | **Grid/ASM admin** (`crsctl`/`srvctl`, OLR, ADR) **+ SYSDBA + ONTAP token** | **Only the Grid/Oracle software owner** |
> | Verify (`20`/`40`) | ONTAP token only | any user with a valid token |
>
> - **SYSDBA** (`sqlplus / as sysdba`) needs the Oracle owner or a `dba`-group user. A generic OS-Login user (e.g. `youruser_domain_com`) fails with `ORA-01031` / `ORA-01017`.
> - **Grid/ASM admin** is the trap most people hit: a `dba`-group user can run SQL as SYSDBA but **cannot** manage Oracle Restart. Running a restore as that user fails at `crsctl stop has` with `PROCL-00042` / `DIA-49802` (OLR/ADR `Permission denied`) — **after** the `shutdown abort`, leaving a half-reverted, ASM-stale database. The scripts now call `assert_storage_privileges` up front and **abort before any change** with a clear "run as the Grid/Oracle owner" message. Always run `50`/`91` as `oracle`.
> - **The ONTAP token** comes from `gcloud auth print-access-token`. On a GCE VM this falls back to the VM's **attached service account** (no per-user login), provided it has the NetApp Volumes admin role. Otherwise run `gcloud auth application-default login` *as the `oracle` user*.
>
> Quick switch + sanity check (run all three as `oracle`):
>
> ```bash
> sudo -iu oracle
> gcloud auth print-access-token >/dev/null && echo "token OK"          # ONTAP
> sqlplus -s / as sysdba <<< 'select open_mode, log_mode from v$database;'   # SYSDBA
> /u01/app/26.0.0/grid/bin/crsctl check has                             # Grid/ASM (no PROCL-00042)
> ```

---

## The workflow at a glance

```
                ┌──────────────────────────────────────────────────────────┐
   one-time     │  00-env.sh         set GCP/SVM/CG identifiers + helpers    │
                │  10-ensure-cg.sh   create the Consistency Group (DATA+FRA) │
                └──────────────────────────────────────────────────────────┘
                                          │
   each backup  ┌───────────────────────────────────────────────────────────┐
   CHOOSE A     │  30-app-consistent-snapshot.sh   (whole-CG, atomic)   ──┐   │
   MODEL        │  32-volume-split-snapshot.sh     (DATA + LOG split)   ──┤   │
                │  35-crash-consistent-snapshot.sh (non-prod / drills)  ──┘   │
                └───────────────────────────────────────────────────────────┘
                                          │
   verify       │  20-verify-cg.sh   /   40-list-snapshots.sh                 │
                                          │
   recover      ┌───────────────────────────────────────────────────────────┐
   SCOPE MUST   │  50-restore-from-snapshot.sh  [name|latest]  [scope]        │
   MATCH MODEL  │    30/35 → whole     32 → datafiles (roll-fwd) | split      │
                │    stop DB+HAS → revert → start HAS → MOUNT/RECOVER/OPEN     │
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

# Consistency Group name + volume mapping (TR-4700: isolate datafiles).
#   DATA volume(s) = datafiles ONLY ; LOG volume(s) = control/redo/arch/spfile.
export ONTAP_CG_NAME="${ONTAP_CG_NAME:-cg_orcl_single}"
ONTAP_DATA_VOLUMES=( "orasi_primary_data1" )
ONTAP_LOG_VOLUMES=(  "orasi_primary_fra1"  )
ONTAP_CG_VOLUMES=( "${ONTAP_DATA_VOLUMES[@]}" "${ONTAP_LOG_VOLUMES[@]}" )   # CG spans both

# Snapshot naming inputs.
export SNAP_ENV="${SNAP_ENV:-prod}"
export SNAP_DB_NAME="${SNAP_DB_NAME:-ORCL}"
export SNAP_CHANGE_ID="${SNAP_CHANGE_ID:-chg0000}"

# 2) Oracle (used by the scripts that quiesce / recover the DB)
export ORACLE_SID="${ORACLE_SID:-ORCL}"
export DB_UNIQUE_NAME="${DB_UNIQUE_NAME:-ORCL}"
export GRID_HOME="${GRID_HOME:-/u01/app/26.0.0/grid}"
export ASM_DISKGROUPS="${ASM_DISKGROUPS:-DATA FRA}"
# Volume-mapping pre-flight inputs (asm | fs). For ASM, the disk-group classes:
export ORACLE_STORAGE="${ORACLE_STORAGE:-asm}"
export ORACLE_DATA_DISKGROUPS="${ORACLE_DATA_DISKGROUPS:-DATA}"   # datafiles only
export ORACLE_LOG_DISKGROUPS="${ORACLE_LOG_DISKGROUPS:-FRA}"      # ctrl/redo/arch/spfile
# For non-ASM (ORACLE_STORAGE=fs), use mount-point prefixes instead:
export ORACLE_DATA_PATHS="${ORACLE_DATA_PATHS:-/oradata}"
export ORACLE_LOG_PATHS="${ORACLE_LOG_PATHS:-/oralog /orafra}"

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

## Step 3 — Take a snapshot (first, choose your model)

Snapshots are the heart of the playbook — but **before you run anything, decide which model you need**, because *the snapshot you take here dictates which `50-restore-from-snapshot.sh` scope you can use later.* All three models are application- or crash-consistent over the **same** Consistency Group; they differ in **how they capture DATA vs LOG**, and therefore in **how you can recover**.

### Which model? (decision rubric)

| If your recovery goal is…                                                                  | Take this snapshot                                   | Script                            | …and later restore with                                            |
| ------------------------------------------------------------------------------------------ | ---------------------------------------------------- | --------------------------------- | ------------------------------------------------------------------ |
| **Whole-DB point-in-time** — gold image, clone, DR, "rewind the *entire* DB to that instant" | **Whole-CG** (one atomic snapshot of DATA **+** FRA) | `30-app-consistent-snapshot.sh`   | `50 … whole`                                                       |
| **Zero-RPO recovery** \* — fix datafile corruption / a logical error while keeping the live logs | **Volume-split** (separate DATA & LOG snapshots)     | `32-volume-split-snapshot.sh`     | `50 … datafiles` (roll-forward) **or** `50 … split` (point-in-time) |
| **Non-prod clone / DR drill** — no Oracle quiesce needed                                     | **Crash-consistent**                                 | `35-crash-consistent-snapshot.sh` | `50 … whole`                                                       |

> **\* RPO under normal conditions is effectively zero.** The `datafiles` restore reverts **only** the datafile volume and rolls **forward** using the **current** archive + online redo — still live on the intact LOG volume — up to the last commit, so **no committed transaction is lost, independent of snapshot frequency**. Snapshot cadence only bounds RPO in the **degraded** case where those logs are themselves unavailable (e.g. the LOG volume is lost), when recovery falls back to the most recent snapshot.

> **The one rule to remember:** the restore scope must **match the snapshot you took**. A **`30` (CG) snapshot can only be restored `whole`.** Only a **`32` (volume-split) snapshot** unlocks the `datafiles` roll-forward and `split` scopes — you **cannot** do a datafile-only roll-forward from a `30` snapshot, because a CG snapshot captures DATA and LOG as one inseparable atomic image. See [Two snapshot models](#two-snapshot-models-whole-cg-vs-volume-split) for the why.

### Option A — Whole-CG application-consistent snapshot (`30`)

The default, and the simplest. **One atomic CG snapshot** captures DATA **+** FRA at the same instant. The sequence is **atomic, tightly timed, and failure-safe** — the database is **never** left in backup mode, even if the snapshot call fails, thanks to a shell `trap`.

1. Check whether any datafiles are already in backup mode.
2. `ALTER DATABASE BEGIN BACKUP` — freezes datafile headers; the database **stays open** for reads and writes.
3. Take the ONTAP CG snapshot with `consistency_type=application` (the **single atomic call** over **all** member volumes — DATA and FRA together).
4. `ALTER DATABASE END BACKUP` — released immediately (and guaranteed by the trap).
5. `ALTER SYSTEM ARCHIVE LOG CURRENT` and capture the post-snapshot SCN for the audit trail.

→ **Restore later with the `whole` scope:** `./50-restore-from-snapshot.sh latest whole`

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

### Option B — Volume-split application-consistent snapshot (`32`)

Use this when you want the **datafile-only roll-forward** (zero RPO under normal conditions \*). Instead of one atomic CG snapshot, it takes **two native per-volume snapshots** — the datafile volume *inside* the begin/end-backup bracket, then the log volume *separately* — following the classic NetApp/Oracle hot-backup sequence:

```
1. ALTER DATABASE BEGIN BACKUP            (freeze datafile headers; DB stays open)
2. snapshot the DATA volume(s)            (fuzzy datafiles)
3. ALTER DATABASE END BACKUP              (always runs — shell trap)
4. ALTER SYSTEM ARCHIVE LOG CURRENT       (flush backup-window redo to archive)
5. BACKUP CONTROLFILE (binary + trace) onto the LOG volume
6. snapshot the LOG volume(s)             (control + redo + archive + spfile)
```

Because END BACKUP precedes ARCHIVE LOG CURRENT, the **LOG snapshot independently carries the end-backup marker and the backup-window archived redo** — so the DATA snapshot can be rolled forward against either the snapshot's logs or the *live* logs. **Requires the TR-4700 layout** (datafiles isolated on the DATA volume); the script's pre-flight aborts otherwise.

```bash
SNAP_ENV=prod SNAP_DB_NAME=ORCL SNAP_CHANGE_ID=chg1234 ./32-volume-split-snapshot.sh
```

This produces a single `<ENV>_<DB>_split_<timestamp>_<CHANGE_ID>` snapshot **name shared by both** the DATA and LOG volumes (visible under each volume in `40-list-snapshots.sh`, not as a CG snapshot). Restore later with **one of two scopes**:

- **`datafiles`** — revert **only** the DATA volume, keep the live control/redo/archive on the LOG volume, and roll **forward** to the latest SCN (RPO ≈ 0 under normal conditions \* — replays the live logs up to the last commit): `./50-restore-from-snapshot.sh latest datafiles`
- **`split`** — revert **both** volumes to that volume-snapshot point (whole point-in-time at the volume level): `./50-restore-from-snapshot.sh latest split`

The full script is in [`scripts/32-volume-split-snapshot.sh`](./scripts/32-volume-split-snapshot.sh).

### Option C — Crash-consistent snapshot (non-prod / drills)

For non-production clones or DR drills where Oracle coordination isn't needed, skip hot-backup mode entirely — checkpoint, archive the current log, then snapshot with `consistency_type=crash`. Restore later with the **`whole`** scope.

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

This is where the strategy proves itself. A single command reverts to a chosen snapshot and brings the database back **open and validated**. It is **destructive** — all changes since the snapshot are discarded (except the `datafiles` roll-forward, which is near-zero loss) — so test in non-production first.

> **Match the scope to the snapshot you took in [Step 3](#step-3--take-a-snapshot-first-choose-your-model):** a **`30`** (whole-CG) snapshot → **`whole`**; a **`32`** (volume-split) snapshot → **`datafiles`** (roll-forward) or **`split`** (point-in-time). The scope is the 2nd argument: `./50-restore-from-snapshot.sh [name|latest] [whole|datafiles|split]`.

The script mirrors a safe operational runbook:

1. **Pre-flight guard** — confirm every control file, redo log, datafile, and tempfile is on a CG-backed disk group. A CG revert only reverts its member volumes; anything outside `+DATA`/`+FRA` would be left inconsistent, so the script **aborts before any change** if it finds an offender.
2. **Quiesce** — `shutdown abort`, set the database resource offline, and `crsctl stop has -f` so ASM fully releases the disk groups (reverting storage under a live ASM leaves a stale cache, e.g. `ORA-00204`).
3. **Revert** — `PATCH` the CG with `restore_to.snapshot.name`.
4. **Restart storage stack** — `crsctl start has`, then wait for each ASM disk group to remount.
5. **Recover & open** — `STARTUP MOUNT` → `ALTER DATABASE END BACKUP` → `RECOVER AUTOMATIC DATABASE` (clears hot-backup fuzziness / rolls forward) → `ALTER DATABASE OPEN` → open PDBs.
6. **Validate** — assert `v$recover_file = 0`, no files left in backup mode, and — with `VALIDATE=true` — zero corrupt blocks via `RMAN VALIDATE CHECK LOGICAL DATABASE`. (The datafile `checkpoint_change#` range is printed for information only: in a **CDB** it legitimately differs because `PDB$SEED` and read-only files are frozen at a low SCN, so it is **not** a pass/fail gate.)

```bash
# Restore the latest snapshot, or pass an explicit name from step 4:
./50-restore-from-snapshot.sh latest whole
./50-restore-from-snapshot.sh prod_ORCL_appcons_20260619_142530_chg1234 whole

# Datafile-only roll-forward (RPO ~0 under normal conditions — replays live logs to the last commit) from a volume-split (32) snapshot,
# with an added RMAN block-integrity check:
VALIDATE=true ./50-restore-from-snapshot.sh latest datafiles
```

> **On SCNs:** the script prints `REFERENCE_SCN` for the audit trail only — it is the database's global SCN, which **always advances** past the snapshot during recovery/open, so a pre-snapshot vs post-restore SCN comparison is meaningless and intentionally **not** done. The deterministic gates above (`v$recover_file`, backup-mode, uniform `checkpoint_change#`, and `v$database_block_corruption`) are what prove the restore. For physical data-block integrity use `VALIDATE=true` (RMAN) — *not* `current_scn` or `ORA_ROWSCN`.

> **Expected during a `datafiles` roll-forward:** because only the DATA volume is reverted while the control file/redo on the LOG volume are kept, `STARTUP MOUNT`/`END BACKUP` will report `ORA-01208: data file is an old version` and `ORA-01235: END BACKUP failed for N file(s)` for the reverted datafiles. **This is normal** — `RECOVER AUTOMATIC DATABASE` then rolls those "old" files forward to the current SCN and the database opens (no resetlogs). `END BACKUP` is intentionally non-fatal in the script for exactly this reason.

The full `50-restore-from-snapshot.sh` is in `[scripts/](./scripts/50-restore-from-snapshot.sh)`. Its core revert call is simply:

```bash
body="$(jq -n --arg name "$SNAP_NAME" '{body: {restore_to: {snapshot: {name: $name}}}}')"
ontap_patch "/application/consistency-groups/${uuid}" "$body"
```

…wrapped in the shutdown / start-HAS / mount / recover / open / validate sequence above. On success you'll see:

```
SUCCESS: database restored (scope=datafiles) from '<snapshot>', recovered, and OPEN.
         recover_file=0, no backup-mode files, all datafiles consistent at checkpoint <SCN>.
```

### Prove it end-to-end (`91-prove-datafile-rpo.sh`)

> **⚠️ Validation / test harness only — NOT an operational step. Production recovery uses `50`.**
> `91` is a one-time confidence/regression test you run on a **throwaway/test database** to verify the datafile-only roll-forward works in *your* environment (re-run after a patch, upgrade, or layout change). It is **not** part of routine maintenance and must **never** run against production. It does **not** add any extra database bounce: internally it simply calls `./50-restore-from-snapshot.sh <snap> datafiles` (one `shutdown abort`, same as any real restore) and wraps it with before/after assertions. For an actual recovery, run **`50` directly** — you do not need `91`.

To *prove* the headline goal — selectively recover **only** the datafile volume(s) for better RPO while staying application-consistent — run the assertion-driven harness (destructive; test DB only, run as `oracle`):

```bash
./91-prove-datafile-rpo.sh --yes        # VALIDATE=true by default
```

It seeds a baseline row, takes a volume-split snapshot, commits post-snapshot "RPO-window" rows, does a `datafiles` SnapRestore + roll-forward, then asserts:

- **[RPO]** every post-snapshot committed row survived (rolled forward) → near-zero data loss;
- **[CONSISTENCY]** DB `OPEN`, `v$recover_file=0`, zero corrupt blocks (RMAN);
- **[SELECTIVE]** the LOG volume(s) were **not** reverted (snapshot inventory unchanged + archived-log high-water did not regress).

Ending in `OVERALL: PASS`.

---

## Meeting tight SLAs


| SLA dimension    | How this playbook delivers                                                                                                                                                                                                      |
| ---------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **RPO**          | A datafile-only restore (`50 … datafiles`) rolls **forward** through the current archive + online redo on the intact LOG volume to the last commit, so **RPO under normal conditions is effectively zero** — independent of snapshot frequency. Snapshot cadence only bounds RPO in the degraded case where the logs themselves are lost. |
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
| `[30-app-consistent-snapshot.sh](./scripts/30-app-consistent-snapshot.sh)`     | Whole-CG application-consistent snapshot (BEGIN/END BACKUP) |
| `[32-volume-split-snapshot.sh](./scripts/32-volume-split-snapshot.sh)`         | **Volume-split** 6-step snapshot (DATA + LOG separately)    |
| `[35-crash-consistent-snapshot.sh](./scripts/35-crash-consistent-snapshot.sh)` | Crash-consistent snapshot (non-prod / drills)        |
| `[40-list-snapshots.sh](./scripts/40-list-snapshots.sh)`                       | List CG **and** per-volume snapshots                 |
| `[50-restore-from-snapshot.sh](./scripts/50-restore-from-snapshot.sh)`         | Restore + recover + validate (`whole` / `datafiles` / `split`); `VALIDATE=true` adds an RMAN block check |
| `[91-prove-datafile-rpo.sh](./scripts/91-prove-datafile-rpo.sh)`               | **Test/validation only (not operational):** proof harness asserting datafile-volume-only recovery → better RPO + app-consistency (PASS/FAIL). Production recovery uses `50`. |


> **Test in non-production first.** Validate the full snapshot **and restore** cycle against your release, patch level, and storage layout before relying on it for production SLAs.

