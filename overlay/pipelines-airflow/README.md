# pipelines-airflow NO-AWS overlay

Run the **unmodified** pipelines-airflow DAGs against the local `la_pipelines`
container of [la-docker-compose](https://github.com/living-atlases/la-docker-compose),
with **zero changes to the pipelines-airflow repo** (least impact on ALA).

## How it works (3 pieces, all validated in the spike)

1. **Storage → MinIO, no code change.** boto3 honours `AWS_ENDPOINT_URL_S3`, so the
   DAGs' `boto3.client/resource("s3")` calls hit MinIO. (Spike E1: PASS.)

   MinIO is not decoration: it is the registry the DAGs *discover work in*
   (`Ingest_all_datasets` lists datasets from the bucket, `Load_dataset` uploads the
   archive it fetched from collectory), while every `la-pipelines` stage reads the shared
   volume. The `s3-dist-cp` steps are what bridge the two, so the overlay **performs them
   for real** with boto3, in-process — the Airflow image ships boto3 but no `aws` CLI.
   Ansible mounts the pipelines directories into the Airflow containers at the *same
   absolute paths* `la_pipelines` sees, so there is no path map to drift, and files
   written by Airflow (uid 50000) are handed to the pipelines uid afterwards.
   `PIPELINES_LOCAL_NOOP_COPIES=1` restores the old blanket no-op.
2. **Compute → local shims, no DAG edits.** [`sitecustomize.py`](sitecustomize.py) runs at
   interpreter startup and swaps the 4 EMR operator/sensor classes
   (`EmrCreateJobFlowOperator`, `EmrAddStepsOperator`, `EmrStepSensor`,
   `EmrJobFlowSensor`) for local shims. The shims read the standard EMR step dicts the
   DAGs build: `s3-dist-cp` copies become no-ops (data on the shared volume);
   `command-runner` bash steps run with `--cluster`→`--embedded` inside `la_pipelines`
   (`--embedded` is the one local Spark mode every stage accepts; `--local` is rejected
   by uuid/image-sync/sample/solr/…).
   This covers BOTH the 12 DAGs that call `run_large_emr` and the 5 that inline the EMR
   operators. (Spike E2: PASS — mechanism + translation.)

   The translator also reconciles four more EMR-isms, all of them things the cluster
   provided that a container does not:
   - **`sudo -u hadoop` is stripped.** EMR steps run as root and drop to the `hadoop`
     service user; neither that user nor `sudo` exists here, and the step already runs
     as the right uid. `ala_helper.emr_python_step` emits this prefix unconditionally.
   - **`/tmp/<file>` references are repointed at the mounted `dags/` tree.** On EMR those
     files arrive via the cluster's BootstrapActions (`dags/sh/bootstrap-*.sh` copying
     from S3); with no cluster to bootstrap, nothing lands in `/tmp`. The files are part
     of `dags/`, which Ansible mounts at `PA_DAGS_DIR` (`/opt/pa-dags`) in **both**
     `la_airflow` and `la_pipelines`, so the rewritten command is valid in whichever
     container the step runs. A `/tmp` path we do not ship is left alone.
   - **`python3` steps run in `la_airflow`.** `la_pipelines` has no python3 at all; the
     CLIs those steps invoke (`create_solr_collection_cli.py`,
     `update_collection_alias_cli.py`) only need Solr, which `la_airflow` reaches on the
     same network. Everything else stays in `la_pipelines`.
   - **`ActionOnFailure` is honoured.** The DAGs mark genuinely optional steps `CONTINUE`
     (copying outliers that may not exist, deleting s3-dist-cp scratch dirs). The shim
     used to ignore that and turn each of them into a hard stop.
3. **Config → seeded Variables.** The committed `ala_config.py` is AWS-hardcoded and reads
   ~40 Variables at import. [`variables/airflow-variables.local.json`](variables/airflow-variables.local.json)
   provides real LA service URLs + harmless EMR/EC2/S3 dummies (the shims ignore the dummies).

## Two deployments: `docker-exec` and `ssh-cluster`

Everything above describes the default: the compute is a `la_pipelines` container on this
host, one node, in-process Spark, every step `docker exec`ed into it.

A portal that already ingests at scale usually has the other thing: a **permanent
standalone Spark cluster with its own HDFS**, on its own machines, which is what
`la-pipelines` was written for. There, Airflow is not the compute — it replaces the CI job
that used to hold the `ssh <master> la-pipelines <stage> --cluster` command, and gives the
people who launch a reindex a web button instead of an account on the cluster's network.

Set `PIPELINES_SSH_HOST` and the overlay runs every step by ssh on that master. The mode is
chosen by the presence of the host, not by a mode name, so a deployment cannot end up in ssh
mode with nowhere to ssh to.

| Variable | Default | What it is |
|---|---|---|
| `PIPELINES_SSH_HOST` | *(unset)* | The cluster's Spark master. Unset means docker-exec. |
| `PIPELINES_SSH_USER` | `spark` | The user that owns the pipelines data on the master. |
| `PIPELINES_SSH_KEY` | `/opt/airflow-ssh/id_ed25519` | Private key, mounted into the Airflow containers. |
| `PIPELINES_SSH_KNOWN_HOSTS` | `/opt/airflow-ssh/known_hosts` | Host key. ssh runs with `StrictHostKeyChecking=yes`. |
| `PIPELINES_SSH_DAGS_DIR` | *(unset)* | Where the `dags/` tree lives **on the master**. |
| `PIPELINES_SSH_OPTS` | *(empty)* | Extra `ssh` options, appended verbatim. |
| `PIPELINES_COMPUTE_BACKEND` | `local` | `ssh-cluster` is accepted as a synonym: both mean "not EMR". |

What changes per step, and why:

- **`--cluster` is left alone.** The cluster the DAG was written for is the one that is
  there. This is the same `spark-submit` the CI job runs today.
- **`s3-dist-cp` steps become no-ops.** They exist because EMR's HDFS is born empty with
  each ephemeral cluster: data is staged in from S3 at the start and back out at the end.
  A persistent HDFS already holds it, which is why such a portal has no S3 in the picture.
- **`aws s3 …` housekeeping becomes a no-op.** No S3, no `aws` CLI on the master — and
  "Clear S3 outlier" is `ActionOnFailure=TERMINATE_CLUSTER`, so left alone it kills an
  otherwise good reindex.
- **`python3` steps run on the master**, not in `la_airflow`: the master has python3 and is
  the node configured to talk to the cluster's Solr. Both CLIs use only the standard library.
- **The archive fetch fails loudly.** `download-datasets.sh` pulls the DwCA out of S3. On
  this kind of deployment the download is `la-pipelines copy` from the collectory, and no
  DAG step does that yet, so the step raises with that reason instead of no-op'ing: a
  silent skip there is what makes an ingest index nothing and surface stages later.
- **`/tmp/<cli>` is repointed at `PIPELINES_SSH_DAGS_DIR`.** The locally mounted `dags/`
  tree still decides *which* `/tmp` names are staged files; only the root is swapped. With
  the variable unset, a step that needs one fails at translation rather than on the far end.

What a deployment has to provide:

```yaml
# docker-compose: the key and the host key, read-only. Mode 600, owned by uid 50000
# (the Airflow user), or ssh refuses to use the key.
volumes:
  - /data/airflow-ssh:/opt/airflow-ssh:ro
```

- The public key in the pipelines user's `authorized_keys` **on the master**, with no
  `sudo` in the picture: the overlay runs `ssh <user>@<master> bash -lc '<step>'`.
- The `dags/` tree deployed on the master (that is where the staged CLIs run from).
- TCP 22 open from the Airflow host to the master. That is all this mode needs: nothing on
  the Airflow side connects to Solr, ZooKeeper or HDFS itself. Whether those happen to be
  reachable from there too is a property of the network, not of this overlay -- and note
  that a container's egress commonly bypasses the host firewall, so a host-level rule is
  not what would confine it.
- `solr_url` (and the other service Variables) resolvable **from the master**, not from the
  Airflow container — the steps run there now.

Known limitation: the shim runs the whole step list inside one `execute()` and the step sensor
is a no-op, so an hours-long stage holds an ssh session open inside a single Airflow task.
Restarting the Airflow containers therefore kills a run in flight — which the CI job this
replaces did not, since it ran on the master itself. Launching the step detached on the master
and polling it from the sensor is the fix; it is not done yet.

## Usage

```bash
export PIPELINES_AIRFLOW_REPO=/path/to/pipelines-airflow
export LA_NETWORK=<la-docker-compose network name>   # e.g. la
# merge with the la-docker-compose stack (so DAGs resolve solr/collectory/... by hostname):
docker compose -f /data/docker-compose/docker-compose.yml \
               -f overlay/compose/docker-compose.airflow.yml up -d
# Airflow UI: http://localhost:8088  (user "admin"; password = $AIRFLOW_ADMIN_PASSWORD, default "admin")
```

Execution target: by default the shim does `docker exec la_pipelines bash -lc "<cmd>"`
(needs the mounted docker socket). Alternatively set `PIPELINES_LOCAL_BIN=1` and give the
Airflow worker the la-pipelines volume + binary to run without the socket.

## Admin password & rotation

The admin user is created by [`compose/seed.sh`](compose/seed.sh) with
`airflow users create --username admin --password "${AIRFLOW_ADMIN_PASSWORD:-admin}" ... || true`.

- **Where the password comes from.** Deployed as part of la-docker-compose with
  `use_airflow: true`, Ansible passes `AIRFLOW_ADMIN_PASSWORD` from the inventory variable
  `airflow_admin_password` — a random passphrase written to `<project>-local-passwords.ini`
  (`[all:vars]`) by generator-living-atlas ≥ 1.8.28. It reaches the overlay both via the
  launch task's `environment:` and via the stack `.env` (`COMPOSE_ENV_FILES`). Run
  standalone, it falls back to `admin` unless you `export AIRFLOW_ADMIN_PASSWORD` yourself.
- **Idempotency caveat — changing the value does NOT rotate an existing user.** `seed.sh`
  runs only at `airflow-init` time and ends in `|| true`. On a redeploy the init container
  is recreated (its env changed) and `seed.sh` re-runs, but `airflow users create` fails on
  the already-existing `admin` and `|| true` swallows it, so the password stays as first
  seeded.

To actually rotate the password:

```bash
# surgical: delete + recreate the admin with the new password (after regenerating .env)
docker exec la_airflow airflow users delete -u admin
docker exec la_airflow airflow users create --username admin \
  --password "$AIRFLOW_ADMIN_PASSWORD" --firstname a --lastname a \
  --role Admin --email admin@example.org

# or clean-slate: wipe the overlay's metadata DB so seed.sh reseeds admin
#   (WARNING: -v also drops MinIO buckets + Airflow run history for the overlay)
docker compose -f docker-compose.airflow.yml down -v
docker compose -f docker-compose.airflow.yml up -d
```

## Prerequisite in la-docker-compose (not part of this overlay)

The `la_pipelines` container config (`la-pipelines-local.yaml`) currently points at
`hdfs://...` but no Hadoop is deployed. Switch those paths to `file:///data/...` (or create
the referenced `la-pipelines-docker.yaml.j2`) and tune JVM heap (the container OOMs / Exit
137). This is the open item for the E4 end-to-end run.

## Where this lives & how it stays maintainable

Host this overlay **inside la-docker-compose** (it is deployment glue and is meaningless
without that stack); consume pipelines-airflow as a checkout/submodule pinned to a SHA. A
separate repo is only worth it with ≥2 independent consumers. The runtime shim
(`sitecustomize.py` + `pa_local_compute.py`) is kept Airflow-free and self-contained so it
*could* be extracted later if that day comes.

An overlay couples to upstream internals, so it needs a tripwire. **Run the contract test on
every bump of the pinned pipelines-airflow** — it turns silent drift into a loud failure:

```bash
# static (no Airflow needed) — var sync + translation rules + class swap:
PIPELINES_AIRFLOW_REPO=/path/to/pipelines-airflow python3 tests/test_contract_static.py
# DAG-level (inside the running Airflow container) — no real EMR operator survives:
tests/run-in-airflow.sh
```

(The static test already caught one missing Variable — `spark_submit_args` — that a
line-based grep had missed.)

## Ingestion e2e (real single-dataset ingest → Solr)

`scripts/e2e-airflow-ingest.sh` (in the la-docker-compose repo root) ingests a tiny
fixed DwCA (`e2e/fixtures/dr-test/`, 8 records) through the **real** pipeline and
asserts the records reach Solr + biocache-service. Run it on the host where the
stack lives (all access is `docker exec`, no REST API):

```bash
# on the stack host (or: ssh <host> ... bash /tmp/e2e-airflow-ingest.sh):
DR_UID=dr-e2e-test scripts/e2e-airflow-ingest.sh --report-only
```

Design notes:
- Triggers **`Ingest_small_datasets` directly with `run_indexing=true`** — the only
  single-dataset path that reaches Solr (`Load_dataset` triggers ingest with
  `run_indexing=false`, so it never indexes).
- The archive is seeded straight into `la_pipelines` at
  `{{dwca_import_dir}}/<dr>/<dr>.zip` (where `dwca-avro` reads it); the S3-copy
  bootstrap step is a no-op in the overlay. `--seed-minio` also pushes it to MinIO.
- **SDS is optional**: the run passes `pipelines_skip_stages: "sds"` in the DAG conf;
  `sitecustomize` reads it (conf > Airflow Variable `pipelines_skip_stages` > env
  `PIPELINES_SKIP_STAGES`) and no-ops the `sds` stage — so sensitive-data-service
  need not be deployed. Add more stages to skip the same way (comma-separated).
- In CI: param `RUN_AIRFLOW_INGEST=true` runs the `Airflow Ingest E2E` Jenkins stage
  against the already-running stack (independent of redeploy).

## Notifications (generic, provider-agnostic)

`airflow_local_settings.py` (auto-loaded by Airflow from the overlay's PYTHONPATH)
attaches notifications to every DAG/task via cluster policies — **no DAG changes**,
mirroring ALA (per-task failure + per-DAG-run success). Provider is auto-detected
from credentials placed in `.env-custom` (never committed):

```bash
# .env-custom (Telegram wins over Slack; unset + no creds => silent no-op)
NOTIFICATIONS_ENABLED=true
TELEGRAM_BOT_TOKEN=123:abc
TELEGRAM_CHAT_ID=-100123
# or: SLACK_WEBHOOK_URL=https://hooks.slack.com/services/...
PIPELINES_ENV_LABEL=lademo      # optional prefix in the message
```

The DAGs' own Slack path stays off (`SLACK_NOTIFICATION=false`); this overlay layer
handles everything generically.

## Files
- `sitecustomize.py` — bootstrap: swaps the 4 EMR classes for local shims.
- `airflow_local_settings.py` — cluster policy: generic Telegram/Slack notifications.
- `pa_local_compute.py` — Airflow-free step translation (s3-dist-cp→no-op; `--cluster`→`--embedded`; `PIPELINES_SKIP_STAGES` stage no-op).
- `variables/airflow-variables.local.json` — 75 Variables mapped to committed `ala_config` names.
- `compose/Dockerfile.airflow` — Airflow image + providers + docker CLI. la-compose pulls it published
  as `livingatlases/la-airflow-overlay:<airflow_overlay_image_version>` (built by la-docker-images) and
  builds nothing on the host; `airflow_overlay_image_repo: ""` falls back to `up --build`. Editing it needs a new version (the hash in
  `scripts/test-airflow-overlay-image.sh` goes red otherwise). A failed overlay start is written to
  `la_compose_deploy_warnings_file`, which the CI turns into UNSTABLE.
- `compose/docker-compose.airflow.yml` — Airflow (+MinIO) services for la-docker-compose.
- `compose/seed.sh` — init: DB, Variables, dummy connections, MinIO buckets.
- `tests/` — contract tests (static + DAG-level) and the in-container runner.

See `./SPIKE_RESULTS.md` for the evidence and the overlay-vs-PR rationale, and `./HANDOFF.md`
for the E4 integration brief.
