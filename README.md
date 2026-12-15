# Living Atlas Docker Compose

This repository generates `docker-compose.yml` configurations and runs the
Living Atlas ecosystem with plain **Docker Compose** (no Swarm, no Kubernetes).
It bridges the gap between the `ala-install` Ansible playbooks (designed for VMs)
and containerized deployments without duplicating configuration logic.

The Compose stack can be split across **several machines**: each service runs in
its own container but the whole set behaves as if it were a single VM, with
hosts and name resolution handled through nginx (see
[Hosts & resolution](#hosts--resolution)).

## Usage

The easiest way to use this repository is through
[la-toolkit](https://github.com/living-atlases/la-toolkit), which drives the
playbooks and produces compatible inventories via the Living Atlas Yeoman
generator ([`generator-living-atlas`](https://github.com/living-atlases/generator-living-atlas)).
la-toolkit and the generator pull this repo in automatically, so most users never
clone it directly — the [Prerequisites](#prerequisites) and
[Testing & local development](#testing--local-development) sections below are
aimed at contributors working on this repo itself.

### A configuration to start from

Configuring a first portal in la-toolkit from an empty form means guessing which
services this stack actually implements, and one of those guesses is a dead end:
the legacy standalone **solr** and **biocache-store** path is not deployed here.
Indexing is pipelines + solrcloud + zookeeper. Leaving the legacy services enabled
strands them — they have no docker support, so a Docker Compose cluster will not
take them.

`inventories/testing/topologies/1host/.yo-rc.json` is a working single-host
configuration you can import with the **(+)** button in la-toolkit and edit from
there. It is the fixture the CI topology matrix runs against, sanitized: hosts
renamed to `la-mh-*`, IPs to `10.77.0.*`, secrets replaced. It carries
`LA_use_solr: false` and no biocache-store, with `solrcloud`, `zookeeper` and
`pipelines` all on the one host.

After importing, replace the hostnames, IPs, domain and project name with your own,
then configure your SSH keys. [`topologies/README.md`](topologies/README.md)
describes the 2- and 3-host variants and how the placement overlays are generated.

## Project status

What works, and what you should not rely on yet. Read this before planning a
deployment around it.

**Deployed and exercised on every CI run.** The core stack — nginx, CAS, the
datastores (MySQL, PostgreSQL, MongoDB, Cassandra, Solr/ZooKeeper,
Elasticsearch), collectory, biocache (service and hub), bie (index and hub),
species-list, spatial, image-service, logger, alerts, regions, data-quality,
geoserver, geonetwork, doi and the sensitive-data services — is deployed on
every build of the CI matrix, across four host topologies (1, 2 and 3 hosts),
and gated on all containers reporting healthy.

**Experimental — Airflow / pipelines ingestion.** The ingestion side is not
finished. The `pipelines-airflow` submodule is not even initialized in a default
checkout, heap tuning for `la_pipelines` is still pending, and paths have not
been moved from `hdfs://` to `file:///data/...`. There is an end-to-end ingest
test, but treat the whole area as a preview.

**Caveats worth knowing before you start.**

- `sensitive-data-service` runs the *legacy* ALA image, matched to a vintage
  name index. Its upstream data files need repairing at deploy time (malformed
  XML, and species entries referencing categories and zones by display name
  instead of id), which this repo does for you — but it means the service is
  pinned to that legacy combination.
- `sds-static-home` (the nextgen static home) is not deployed.
- The legacy `sds` (sds-webapp2 1.7.1) needs a **Lucene 8** name index, mounted at
  `/data/lucene/namematching`. la-compose downloads and unpacks it from
  `sds_webapp_nameindex_url`, which defaults to the nextgen SDS's own tarball
  (`ala_sensitive_data_service_namematching_source`). A Lucene 6 build such as the
  pipelines' `custom_namematching_url` does not work: the app fails with
  `IndexFormatTooOldException`. The finder also needs at least one species list
  flagged SDS. Without one, every `/ws/<name>` lookup answers 500, as on a portal
  with no data.
- The `ala-install` submodule points at
  [`vjrj/ala-install@docker-compose-min-pr`](https://github.com/vjrj/ala-install/tree/docker-compose-min-pr),
  a fork carrying the container-mode adaptations. Splitting it into minimal PRs
  to upstream ALA is pending, so expect that pin to move.
- A deployment split across VMs *and* containers (some datastores on VMs, the
  rest in Compose) is supported but is the least-travelled path; it is where
  most of the recent bugs have surfaced.

### How to help

There is room to help at every size. Small checks and scripts that need no cluster are labelled [`good first issue`](https://github.com/living-atlases/la-docker-compose/issues?q=is%3Aissue+is%3Aopen+label%3A%22good+first+issue%22). Bigger areas where outside experience matters are labelled [`help wanted`](https://github.com/living-atlases/la-docker-compose/issues?q=is%3Aissue+is%3Aopen+label%3A%22help+wanted%22): services we do not validate yet, Airflow ingestion, and data hubs spread across hosts. If you run a Living Atlas, reports of what breaks on your inventory are just as useful. See [CONTRIBUTING.md](CONTRIBUTING.md) for the ground rules and for the checks to run before a PR.

## Overview

Unlike a traditional deployment, where `ala-install` directly mutates the state of
a VM, this project runs the `ala-install` roles in **config-only mode** — reusing
the tasks that are *not* VM-specific — to generate the configuration files, nginx
vhosts, database schemas, etc. that each service needs. (Docker itself is still
installed on the host; almost everything else is rendered into files rather than
applied to the machine.) It then wraps the result in a `docker-compose.yml`,
mounts those configurations as volumes, and runs the service containers built by
the separate
[`la-docker-images`](https://github.com/living-atlases/la-docker-images) project.

Alongside `docker-compose.yml`, the generator writes a `.env` file holding the
variables the Compose file references (image tags, host ports, paths, generated
secrets). Like every other artifact under `/data/docker-compose/`, `.env` is
regenerated on each run and should not be hand-edited — see the
[Testing & local development](#testing--local-development) automation-only rule.

For how to reconfigure a deployment — selecting image registries/tags, JVM
tuning, and **persistent overrides that survive `ansiblew`** (`.env-custom`,
per-service `application-local-config.yml`, `*-local-extras.ini`) — see
[Configuration & customization](#configuration--customization).

### Key benefits

- **Reuses `ala-install`** — the canonical ALA deployment tooling, with years of
  accumulated logic, fixes, and field-tested configuration across many Living
  Atlas portals. We inherit all of that instead of re-implementing (and
  re-debugging) it for containers.
- Maintains a single source of truth for inventory variables.
- Generated artifacts are reproducible: everything comes from Ansible.

---

## Repository layout

- `ala-install/` — ALA Ansible roles, pulled in as a **git submodule**.
  Currently a small [fork](https://github.com/vjrj/ala-install) (branch
  `docker-compose-min-pr`) that keeps changes minimal, aiming at an upstream PR
  to `ala-install` that does not affect VM deployments.
- `roles/la-compose/` — core role that parses `ala-install` facts and generates
  `docker-compose.yml`.
- `roles/la-volumes/` — role managing persistent Docker volumes.
- `playbooks/` — Ansible entrypoints (`site.yml`, `config-gen.yml`,
  `db-init.yml`, plus validation helpers).
- `inventories/testing/lademo-inventories/` — inventory generated by
  `yo living-atlas`, used by CI and local validation.
- `scripts/` — developer-loop tooling. See [`scripts/README.md`](scripts/README.md).
- `molecule/unit/` — Molecule unit tests for `la-compose` helpers.
- `Jenkinsfile` — CI pipeline; the source of truth for how the stack is tested
  and deployed in real VMs.

The generated runtime stack lives in `/data/docker-compose/` (configurable via the
`docker_compose_data_dir` Ansible variable).

---

## Prerequisites

> For contributors working on this repo directly. Regular users go through
> [la-toolkit](https://github.com/living-atlases/la-toolkit) (see [Usage](#usage)).

Versions that actually matter:

| | |
|---|---|
| Docker Compose | **≥ 2.20** — the generated `docker-compose.yml` uses the top-level `include:` key, added in 2.20. Older versions fail to parse it. |
| Node | **22** — what CI pins for the Yeoman generator and the Cypress suites. |
| Ansible | **ansible 10.3.0 / ansible-core 2.17.3**, the pair ala-install supports. CI deploys and tests with it; `ansible-constraints.txt` pins it and `scripts/setup-molecule.sh` installs it. |
| Docker Engine | No hard floor established. CI runs Docker 29.x with the containerd snapshotter. |

Clone the repository **with submodules** so that `ala-install/` is populated:

```bash
git clone --recurse-submodules <repo-url>
# or, on an existing checkout:
git submodule update --init --recursive
```

You also need the Living Atlas Yeoman generator
([`generator-living-atlas`](https://github.com/living-atlases/generator-living-atlas))
installed to (re)generate the testing inventory.

---

## How it works

The flow is always: **generate config → deploy the stack** (containers, volumes,
networks, …).

1. `config-gen.yml` runs the `ala-install` roles in config-only mode and the
   `la-compose` role to produce `/data/docker-compose/docker-compose.yml`,
   `.env`, and the per-service config files.
2. `site.yml` does the same and then runs `docker compose up -d`.
3. The first time (or after wiping volumes) `db-init.yml` initializes the
   datastores and users (MySQL/MongoDB, Cassandra, SOLR, CAS Flyway migrations,
   default CAS admin, OIDC service registration, …).

Inspect the generated stack at any time:

```bash
cd /data/docker-compose
docker compose config
docker compose ps
docker compose logs -f <service>
```

---

## Hosts & resolution

Living Atlas services address each other by hostname (e.g. `collectory.l-a.site`,
`biocache.l-a.site`, or similar). In this stack those hostnames resolve to the
nginx reverse proxy, which routes each request to the right container — so a
service does not need to know whether its peer lives in the same container, the
same machine, or a different one. This is what lets the same inventory run as a
single all-in-one host or spread across **several machines** while the services
keep talking to each other by their public hostnames.

This is not very different from how `ala-install` already works when LA services
are spread across (or co-located on) VMs; here the same model is mapped onto
containers behind nginx.

---

## SSL & certificates

Running a real ALA deployment **without SSL is not recommended**.

SSL is configured the same way as in `ala-install`, through Ansible variables
(`ssl_certificate_server_dir`, `ssl_cert_file`, `ssl_key_file`, …), so a real
deployment provides its own certificates for its own domain.

For evaluation, the stack ships a **test mode** so that developers new to the
community can try Living Atlas without owning a domain or its SSL certificates:
`use_la_site_certs` serves wildcard certificates for subdomains of `l-a.site`.
This is auto-detected: when the configured domain is `l-a.site` (or a subdomain
of it), SSL is configured automatically with the bundled wildcard certificates,
so a developer can try the stack without providing any certificate of their own.
See the upstream guidance on
[domains and subdomains to use](https://github.com/AtlasOfLivingAustralia/documentation/wiki/Before-Start-Your-LA-Installation#domain-or-subdomains-to-use).

---

## Regenerating the inventory

The testing inventory is generated, not hand-edited. Regenerate it with the
Living Atlas Yeoman generator from the `inventories/testing/` directory:

```bash
cd inventories/testing
yo living-atlas --replay-dont-ask --force
```

This produces the inventory under
[`inventories/testing/lademo-inventories/`](inventories/testing/lademo-inventories/)
(`lademo-inventory.ini`).

---

## Configuration & customization

How to reconfigure a deployment: which knobs exist, where to set them, and which
overrides **survive** a re-run of `ansiblew`.

### Configuration layers (precedence, low → high)

1. **Role defaults** — `roles/la-compose/defaults/main.yml`.
2. **ala-install group_vars** — `ala-install/ansible/group_vars/all/`.
3. **Generated inventory** — `<deployment>-inventory.ini`, produced by
   `generator-living-atlas`. Regenerated; **do not hand-edit**.
4. **`<deployment>-local-extras.ini`** — operator override layer that **survives**
   inventory regeneration (git-ignored). A **la-toolkit convention**: each
   deployment/inventory has its own `*-local-extras.ini` for overriding any
   inventory variable.
5. **Per-service bulk-load** (`generate-compose.yml`) — highest precedence.

To change a generated value permanently, set the Ansible variable in
`*-local-extras.ini` (or inventory) and regenerate. To override runtime env or
per-service app config *without* inventory, use `.env-custom` or
`application-local-config.yml` (below).

### Selecting images

Each ALA service image resolves to `{{ registry }}/{{ image }}:{{ tag }}`.

- **Registry — global**: `docker_registry` (empty = Docker Hub).
- **Registry — per-service**: `<service>_registry` overrides the global registry
  for a single service (falls back to `docker_registry`). The variable name uses
  the service's version-variable prefix, e.g. `collectory_registry`,
  `biocache_hub_registry`, `cas_registry`. Third-party images expose
  `geonetwork_registry` (default Docker Hub) and `geoserver_image` (the whole
  reference: the official `docker.osgeo.org/geoserver:<geoserver_version>`, or
  `livingatlases/geoserver:<version>-brotli` for the versions listed in
  `geoserver_derived_versions`).
- **Tag / version**: `<service>_version` (or `<service>_image_tag` /
  `<service>_docker_tag` for some), set in inventory / `*-local-extras.ini`, or
  one-off via `-e cas_version=6.6.0`.

```ini
[all:vars]
docker_registry=livingatlases
# pull only collectory from a private registry:
collectory_registry=registry.example.org/atlas
collectory_version=1.6.4
```

Version-variable per service lives in
`roles/la-compose/vars/docker-services-desc.yaml` (`version_variable`); the image
name and tag var are in each `services/*.yml.j2`. **Not configurable without
rebuilding the image** (in
[`la-docker-images`](https://github.com/living-atlases/la-docker-images)): the
container UID/GID (1000) and bundled Java version.

### JVM tuning

Per-service options are emitted to `.env` as `<SERVICE>_JAVA_OPTS`. Tune via
inventory / `*-local-extras.ini`: `<service>_max_memory` (default `2g` → `-Xmx`),
`<service>_min_memory` (default `1g` → `-Xms`), `java_security_opts`.

> **Images built before 2026-08-17 ignore this.** The Java image templates
> expanded `JAVA_OPTS` when the Dockerfile was generated, so the defaults
> (`-Xmx2g -Xms2g -Xss512k`) were baked into the image `CMD` and the runtime
> variable was never read. This side is correct: the value does reach the
> container environment, and `docker exec <c> env | grep JAVA_OPTS` shows it.
> To confirm whether an image is affected, check whether its own command still
> carries the flags:
> ```bash
> docker inspect <container> --format '{{.Config.Cmd}}'
> ```
> Fixed in la-docker-images (see its issue #3); services need rebuilt images
> for `*_max_memory` / `*_min_memory` to take effect.

Because a service sets `JAVA_OPTS: ${<SERVICE>_JAVA_OPTS}`, that variable **replaces**
the image's own `ENV JAVA_OPTS` instead of adding to it. So `.env` has to carry every
option the image would otherwise supply, not just the memory ones — including
`-Dspring.config.additional-location=/data/<artifact>/config/` and
`-Dspring.config.name=application,application-local-config`, which is how a service
picks up `application-local-config.yml`.

That did not matter while the flags were frozen into the image `CMD`: they arrived
regardless of what `.env` said. With rebuilt images they only arrive from here, so
`.env` now emits them and `scripts/test-java-opts-env.sh` keeps it that way. A handful
of services (alerts, image-service…) also re-add them in a `command:`
override, written back when that was the only way to honour `JAVA_OPTS` at all; those
are redundant now but harmless, since a later `-D` on the command line wins.

### Persistent overrides (survive `ansiblew`)

- **Environment / `.env` → `.env-custom`.** `.env` is regenerated each run. For
  persistent env overrides (passwords, `<SERVICE>_JAVA_OPTS`, `COMPOSE_PROFILES`),
  edit `/data/docker-compose/.env-custom`: Ansible creates it **once**
  (`force: no`) and never overwrites it. Compose loads `.env` then `.env-custom`
  (`COMPOSE_ENV_FILES=.env,.env-custom`, wired by the role), so `.env-custom`
  wins. For manual runs, `export COMPOSE_ENV_FILES=.env,.env-custom` first.
  Requires Docker Compose ≥ v2.24. Both files hold passwords and are `0600`,
  owned by `docker_container_uid` (1000): run compose by hand as that user or
  with `sudo`. So are the compose files with an inline password (`mysql.yml`,
  `alerts.yml`, `geoserver.yml`, `geonetwork.yml`).
- **Per-service app config (Spring Boot).** Services logger, alerts,
  image-service, doi, regions, data-quality, spatial-service, spatial-hub,
  ecodata, biocollect start with
  `-Dspring.config.name=application,application-local-config,...`, so editing
  `/data/<service>/config/application-local-config.yml` overrides the generated
  config. Ansible seeds an explanatory placeholder once (`force: no`).
- **Grails services (limitation).** collectory, biocache-hub, bie-hub, bie-index
  and species-list load a single generated external config and have **no**
  second-level local-override file. Change them via `*-local-extras.ini` /
  inventory and regenerate.
- **Files ala-install overwrites with ALA's (`docker_config_files`).** Some
  ala-install roles copy files from their own templates with `force=yes` and no
  variable: `charts.json` (biocache-hub, bie-hub, collectory), bie-index's
  `conservation-lists.json` / `vernacular-lists.json` / `favourites.json` /
  `wiki-lists.json`, biocache-service's `download-email-*.html` and
  `messages*.properties`. Keep the portal's versions in the inventory and list
  them; each deploy copies them over ALA's, after the configs are generated and
  before the containers start. A changed file restarts only the service that
  mounts it (the same config hash as the rest). In `[docker_compose:vars]`, on
  one line:

  ```ini
  docker_config_files = [{"src": "files/ala-hub/charts.json", "dest": "/data/ala-hub/config/charts.json"}, {"src": "files/biocache/download-email-es.html", "dest": "/data/biocache/config/download-email-es.html", "mode": "0640"}]
  ```

  `src` is relative to the inventory's directory (or absolute, or
  `{{ inventory_dir }}/...`). `dest` must be a file in a service's config dir,
  `/data/<service>/config/`, or the deploy fails; an entry only lands on the
  hosts that run that service, and one that no host runs is a warning. `mode` is
  a quoted string, `'0644'` by default; the owner is `docker_container_uid`.
  During a deploy ALA's file is back for the few minutes between the ala-install
  role and this copy; the content hash is unchanged, so nothing restarts.

  Two more kinds of `dest`. Removing an entry does not delete the file it copied.
  - **The portal's i18n overlay**, `/data/i18n-custom/<app>/messages_<lang>.properties`
    (`i18n_custom_dir`). The apps read `/var/opt/atlas/i18n/<app>/` before the
    ala-i18n pack, key by key, so a partial file is enough. Each service mounts,
    read-only, only the `<app>` dirs it reads (`i18n_custom_apps`: `biocache-hubs` and
    `downloads-plugin` for biocache-hub, `collectory-plugin`, `regions`, `bie-plugin`...)
    that have an entry, and a changed file restarts only those services.
  - **http-level nginx conf**, `/data/docker-compose/nginx/conf.d/<name>.conf`
    (`map`, `limit_conn_zone`, `limit_conn`...), on every host that runs nginx and
    applied by the deploy's `nginx -t` + reload. To limit only some vhosts, key the
    zone on a `map` of `$host` that is empty for the others: nginx does not count an
    empty key.

### Selecting which services run

- **Per-host**: from inventory groups (`services_enabled`) — a service is
  generated only on the host whose inventory declares it.
- **Compose profiles** (`COMPOSE_PROFILES`, from `compose_profiles`): `infra`,
  `dbs`, `core-auth`, `app-core`, `monitoring`, `full`.
- **`skip_services`**: list of service keys to omit from generation/build even if
  their group is present.

### Branding & Spatial skin

When a branding source is deployed for the deployment (either a local path or a
git URL), config-gen **auto-detects** it and enables `use_branding`, and the
Spatial hub automatically switches from the generic ALA layout to the portal's
`spatial-layout` skin. The detection is keyed off the cluster-wide
`branding_source` (not per-host build lists), so it also applies **cross-host**:
the skin is materialized on the host that owns Spatial even when branding lives on
a different machine. See the auto-detect logic in
`ala-install/.../generate-compose.yml`. To force the layout explicitly, set
`spatial_hub_skin_layout` in `*-local-extras.ini` / inventory.

### Alert emails (alerts)

Since alerts 5.x the alert emails carry the ALA branding: ALA logo and link, "ALA Alerts" header, the Acknowledgement of Country, the NCRIS/CSIRO logos and the ALA mailing address. Alerts versions with `email.branding` support take all of it from config and their text from i18n, with the ALA values as defaults, so every other portal has to set its own. The ala-install `alerts` role writes these variables to `alerts-config.properties` only when they are set:

| Variable | Config key | What it is |
|---|---|---|
| `alerts_email_home_url` | `email.branding.homeUrl` | Link of the logo |
| `alerts_email_logo_url` | `email.branding.logoUrl` | Logo image URL (empty: the ALA logo) |
| `alerts_email_banner_url` | `email.branding.bannerUrl` | Header background image; `none` for a plain colour band |
| `alerts_email_header_color` | `email.branding.headerColor` | Header band colour |
| `alerts_email_header_accent_color` | `email.branding.headerAccentColor` | Optional line under the header band |
| `alerts_email_footer_color` | `email.branding.footerColor` | Footer band colour |
| `alerts_email_acknowledgement` | `email.branding.acknowledgement` | ALA's Acknowledgement of Country (HTML); `''` hides it |
| `alerts_email_footer_text` | `email.branding.footerText` | Your own footer text (HTML) |
| `alerts_email_footer_logos` | `email.branding.footerLogos` | `false` hides the NCRIS, CSIRO and GBIF logos |
| `alerts_email_mailing_address` | `email.branding.mailingAddress` | Mailing address (HTML); `''` hides it |
| `alerts_email_contact_email` | `email.branding.contactEmail` | Optional contact address in the footer |
| `alerts_mail_enabled` | `mail.enabled` | `false` stops every alert email; the alerts are still checked, so those changes are never sent |

A portal that is not the ALA sets at least these, in its inventory or in the LA Toolkit's Ansible Extras:

```ini
[alerts:vars]
alerts_email_home_url = https://www.example.org
alerts_email_logo_url = https://www.example.org/images/logo.png
alerts_email_banner_url = none
alerts_email_acknowledgement =
alerts_email_footer_logos = false
alerts_email_mailing_address =
alerts_email_footer_text = <p>Example Atlas is run by ...</p>
```

The header title and the "you opted in to ... alerts" line use `skin.orgNameShort` (`orgNameShort` in the inventory). The rest of the text (summaries, labels, buttons) are `email.*` keys of the `alerts` i18n, and the portal's overlay (`/data/i18n-custom/alerts/messages_<lang>.properties`, see Persistent overrides) changes any of them, for instance `email.header.title=Alertas de {0} · {1}`.

Check a change before the subscribers get it: with `alerts_mail_enabled = false` nothing is sent, and on staging the mailhog service shows what would go out. Look for `Australia`, `ALA `, `ncris`, `csiro` and `ala.org.au` in the rendered emails.

### Dashboard (legacy stats war, and what replaces it)

`dashboard` runs the **legacy** ALA dashboard: a Grails war (`livingatlases/dashboard`,
published tags 2.3 … 2.6) that reads every figure over HTTP from the portal's own services
and keeps no datastore of its own. Enable it like any other service (`use_dashboard` in the
generator, which puts the host in the `dashboard` inventory group); it needs its own vhost
(`dashboard.<domain>`) and gets a gatus check from it, like every other front-end.

Two things are specific to it:

- **`{{ data_dir }}/dashboard/data.json` is portal data, not config.** It holds the static
  counts the app shows next to the live ones, so the role seeds it once and never overwrites
  it (`force=false`). A redeploy will not put the sample figures back, and nothing will
  update them either: that file is maintained by hand.
- **Panels fail one by one.** Each panel is a separate web-service call cached for a day
  (`CacheService`, `maxAgeInDays=1`), so one unreachable service costs one panel, not the
  page. A panel stuck on stale or missing data is usually a cache entry, not a deploy: hit
  `/clearCache/<key>` (no login) and reload.

The replacement is **atlas-index's `dashboard-ui`** (with `search-service` behind it, which
reimplements the logger endpoints this war calls). It has no published image yet, so there is
no modern image to select here — the pair will work like `sds` / `sensitive-data-service`:
the legacy key keeps the war, the modern one gets its own service and image. Until then this
is the only dashboard, and the Java version comes from the toolkit's dependency matrix
(2.3 and later need Java 11; the published 2.6 image ships Temurin 11).

---

## Production redeploys (non-destructive contract)

Re-running the deploy (`ansiblew` / `site.yml`) over a **live** stack is designed
to be safe: it must destroy nothing, apply configuration changes, and keep
services up. The pieces that enforce this (all in `roles/la-compose/`):

- **Data**: DB volumes are external and never removed; DB/Solr/CAS inits are
  create-if-missing; `tasks/schema-migrations.yml` applies check-then-`ALTER`
  migrations to *existing* databases (so CREATE-time fixes reach aged volumes
  without a clean deploy).
- **Backups**: `tasks/pre-deploy-backup.yml` dumps MySQL/MongoDB/PostgreSQL via
  `docker exec` *before* anything mutates (the container port of ala-install's
  `db-backup` role; complements the scheduled `la_db-backup` container).
  Default on when `la_env=production`; a failed dump aborts the deploy.
- **Uptime**: the normal-path `docker compose up` runs with `--no-recreate`, so
  it converges the topology (creates missing services, starts stopped ones) but
  never recreates or stops a live container — a redeploy over an unchanged stack
  is a no-op, with no new container IDs and no nginx rebind/downtime window.
  `la_nginx` is never force-removed; regenerated vhosts are applied with
  `nginx -t` + graceful reload, and services whose bind-mounted config content
  changed are selectively restarted (`tasks/config-restart-detect.yml` /
  `-apply.yml`). Containers found unhealthy at deploy time are **restarted, not
  recreated** (`tasks/pre-deploy-container-cleanup.yml`): a restart resets the
  sticky health state exactly like a recreate but keeps the container and its ID. A deliberate full recreate stays available via
  `docker_force_recreate` (CI/staging only — `enforce-production-safety` forbids
  it in production).
- **Guard rails**: `tasks/validate-service-consistency.yml` aborts if
  `up --remove-orphans` would delete a running service that vanished from the
  generated compose (override: `-e allow_service_removal=true`). With
  `la_env=production` in the inventory, destructive flags
  (`docker_force_recreate`, `force_db_init`, `allow_service_removal`,
  `docker_desktop_workaround`) fail the run before anything is touched.

Key variables (see `roles/la-compose/defaults/main.yml`): `la_env` (`ci` |
`staging` | `production`), `pre_deploy_backup`, `la_backup_dir`,
`pre_deploy_backup_keep`, `config_change_restart`, `allow_service_removal`,
`docker_desktop_workaround`.

### Image versions

Every service template reads its image from the host's `.env`, `image: ${<SVC>_IMAGE:-<the reference rendered from the inventory>}`. Without a line in the `.env` it is the same reference as always. `docker_service_images` in `roles/la-compose/defaults/main.yml` lists each of those variables with the inventory variable that sets its version.

With `la_env=production` the deploy refuses an image that resolves to `latest` or to no tag, and names the inventory variable to set (`tasks/check-image-pins.yml`, after the render and before any pull). In ci/dev it only warns. For an image that only publishes `latest` (`ala-namematching-server`, `la-pipelines`), pin it by digest, e.g. `namematching_docker_tag: "latest@sha256:<digest>"`. Only the `l-a-site-certs` image may float: the wildcard certificate is renewed into it.

To change the version of one service on a running portal, without a render:

```bash
scripts/set-service-version.sh --hosts <file with "<inventory host> <ssh target>" lines> collectory_version=6.3.1
```

It writes the `<SVC>_IMAGE` line (and the `-Dhttp.agent` version of its `JAVA_OPTS`) in the `.env` of each host that runs the service, then `docker compose pull` and `up -d --no-deps` only that service, and waits for its health. The other containers keep running untouched. Hosts without the service are skipped. **Set the same `var=value` in the inventory** (the toolkit's release, or the generated inventory): the next full deploy then renders the same image and environment and recreates nothing. If you don't, the next deploy writes the old version back.

### Applying a changed service in production

In production the deploy runs `up --no-recreate` and does not recreate a running service whose definition changed (new image, env or mounts): it ends with a warning naming those services. To apply the change to some of them, deploy with their compose service names in `docker_recreate_services`:

- `ansiblew` or the LA Toolkit's deploy line: add it to `--extra`, e.g. `--extra="auto_deploy=true docker_recreate_services=collectory,alerts"`.
- LA Toolkit: or add `docker_recreate_services=collectory,alerts` under `[all:vars]` in the portal's Ansible Extras for that deploy, and remove it afterwards.
- `ansible-playbook`: `-e docker_recreate_services=collectory,alerts`.

Only those services are recreated, each one if its definition changed, and nothing else. If one of them is still on the old definition afterwards, or a name is not a service of any host, the deploy fails. The fast deploy takes it the same way, and it does not cause a new render. The drift warning prints these lines with the service names already filled in.

The Jenkins parameter `TEST_REDEPLOY` verifies the contract end-to-end: after a
green deploy it seeds canary data, probes nginx availability every second,
re-runs the playbooks without cleaning, and fails the build on any data loss,
nginx downtime, or a container recreated without a reason. The reasons are two:
the container was unhealthy before, or its compose definition changed (its
`com.docker.compose.config-hash` label differs); each recreate is listed with
its reason. The host half is `scripts/ci/host-redeploy-probe.sh`, the rules
`scripts/ci/redeploy-judge.py`, and each host's report is archived. The build
description carries how long the deploy and the hot redeploy took
(`deploy-timings.txt`, from `scripts/ci/run-playbook.sh`). The CI-only destructive
stages (`CLEAN_MACHINE`, nuclear Docker cleanup) additionally refuse hosts not
matching `CLEAN_HOSTS_ALLOW_REGEX`.

---

## Vulnerability scanning (Trivy)

Every Docker host gets a weekly CVE scan of the images it is running (`trivy-scan.timer`, from the `docker-housekeeping` role). It is report-only and private:

- The report stays on the host, readable by root only: `/var/cache/trivy/summary.json` and one Trivy JSON per image in `/var/cache/trivy/out/`. Nothing is served by nginx and there is no Gatus check, because Gatus is usually public.
- The admin (`support_email`) gets one mail when a running image carries a [CISA KEV](https://www.cisa.gov/known-exploited-vulnerabilities-catalog) (known exploited) CVE that was not mailed before, or when the scan starts failing. The same findings the next week send nothing. The mail takes the portal's own path: mailhog in development, and in production the relay that download (`mail_smtp_host`) and account (`mail_host`) mails already use — the per-host postfix relaying via `email_sender_server`, or the external SMTP the inventory names.
- Nothing is pulled or scanned during a deploy, and the scan skips while one is in progress. Run it by hand with `sudo /usr/local/bin/trivy-scan.sh --force`; `journalctl -u trivy-scan` shows each run.

The role ships a short list of findings triaged as not exploitable (`docker_housekeeping_trivy_ignore_image`), each tied to one image and a review date: it applies to every portal running that exact image, and the alert comes back for any other tag or once the date passes.

Knobs (inventory or `[all:vars]`):

| Variable | Default | Use |
|---|---|---|
| `docker_housekeeping_trivy_enabled` | `true` | `false` on hosts with no egress to the vulnerability DBs |
| `docker_housekeeping_trivy_db_repository` / `_java_db_repository` | Trivy's | point at a mirror instead of opting out |
| `docker_housekeeping_trivy_mail_to` | `support_email` | recipients, comma-separated; empty = no mail |
| `docker_housekeeping_trivy_ignore_ids_extra` / `_ignore_pkgs_extra` | `[]` | findings that do not apply to your portal (say why in a comment) |
| `docker_housekeeping_trivy_ignore_image_extra` | `[]` | `{image, id, until, reason}`: a CVE triaged as not exploitable in one image, until a review date |
| `docker_housekeeping_trivy_min_free_gb` | `8` | below this much free disk the scan is skipped; its DBs take ~3 GB in `/var/cache/trivy` |

The CI runs the same script on its hosts in the `Trivy scan` stage (`RUN_TRIVY`, on by default) and goes UNSTABLE when it finds a KEV; the JSON reports are in the build artifacts.

## Recovering after a Docker or host restart (autoheal)

Docker does not restart an `unhealthy` container: `restart: unless-stopped` only acts when the process dies. After a restart of Docker or of the host (a docker-ce update, a kernel reboot), the stack can come back alive but broken. biocache-service can keep its JVM running with no application context after luke times out against a cold Solr, and the hubs can lose the i18n race, where every page is a 500. The hubs' healthchecks load a real page (biocache-hub runs a search), so Docker does mark them `unhealthy`. Nothing restarts them, though.

The role installs `/usr/local/sbin/la-autoheal` with a systemd timer (`la-autoheal.timer`, every minute) on every docker-compose host (`docker_autoheal`, on by default). It restarts the unhealthy `la_*` containers with these rules:

- biocache-service goes first; the hubs on the same host wait until it is healthy;
- at least 10 minutes between two restarts of one container;
- at most 3 restarts an hour for each container; after that it only logs an `ERROR`;
- nothing while a deploy is in progress: the deploy's health gate does its own restarts.

It is a script on the host, not a container with the Docker socket. Check what it would do with `sudo la-autoheal --dry-run`, and what it did with `journalctl -t la-autoheal`. `docker_autoheal: false` removes it.

To turn it off from the **LA Toolkit**:

1. Open the project's **Tune** page and switch on **Advanced options**.
2. In the **Ansible Extras** tab, add `docker_autoheal = false` under `[all:vars]`. The toolkit saves it in `<project>-local-extras.ini`. Do not put it under a `[<service>:vars]` section: that does not reach the other hosts.
3. Run a full deploy of the docker hosts.

A fast deploy neither installs nor removes it: the bundle applier does not run Ansible.

In production (`la_env=production`) a redeploy does not recreate running containers (`docker_recreate_drifted` is off), so an existing biocache-hub keeps its old healthcheck. To pick up the new one, recreate it once, in a maintenance window, by deploying with `docker_recreate_services=biocache-hub` (see [Applying a changed service in production](#applying-a-changed-service-in-production)).

| Variable | Default | |
| --- | --- | --- |
| `docker_autoheal` | `true` | `true` installs the timer; `false` removes it |
| `docker_autoheal_grace` / `docker_autoheal_max_per_hour` | `600` / `3` | seconds between restarts of a container / restarts an hour |
| `docker_autoheal_probes` | `[]` | extra `"container url"` checks: a healthy container whose URL answers 5xx three times in a row is restarted too |

### A JVM that runs out of memory

When a Java service hits an `OutOfMemoryError` inside a request thread, the JVM usually catches it there and keeps running. The process is still alive and the port still accepts connections, but nothing answers: nginx returns 504 after its read timeout. Docker's restart policy never fires, and neither does systemd's `Restart=on-failure` on a VM, because nothing has failed. A check on the port or on the process stays green the whole time. Only a check that reads the response (a healthcheck with a timeout, a Gatus condition on the body) sees it.

So every application JVM of the stack runs with `-XX:+ExitOnOutOfMemoryError` (`jvm_exit_on_oom`, on by default): the first OOM ends the process, and `restart: unless-stopped` brings it back within seconds. autoheal alone would also get there, but only once the healthcheck has failed several times, and no more than `docker_autoheal_max_per_hour` times an hour. Elasticsearch, Solr and Cassandra keep their own settings.

To find out what filled the heap, set `jvm_heap_dump_on_oom: true`. Each dump is about the size of the service's `-Xmx`, and goes to `jvm_heap_dump_path` (by default `/data/<artifact>` inside the container). The JVM does not overwrite an earlier dump, so delete it once you have read it.

On a portal deployed on VMs, the same flag belongs in the service's `JAVA_OPTS`. In production (`la_env=production`) a redeploy writes the new `.env` but does not recreate running containers, so each service picks the flag up the next time it is recreated.

| Variable | Default | |
| --- | --- | --- |
| `jvm_exit_on_oom` | `true` | `-XX:+ExitOnOutOfMemoryError` in every `<SERVICE>_JAVA_OPTS`; one service can opt out with `<service>_extra_java_opts: "-XX:-ExitOnOutOfMemoryError"` |
| `jvm_heap_dump_on_oom` / `jvm_heap_dump_path` | `false` / `""` (`/data/<artifact>`) | heap dump before exiting, and where to write it |

## Running more than one replica of a stateless service (availability, not throughput)

Every service runs a single container, so restarting any of them cuts its traffic and a crash
takes it down entirely. A read-only service can run more than one replica, and the mechanism
nginx needs for that is **already there**: the portal has no `upstream` blocks at all
(`nginx_load_balancing` is false, so ala-install's `fragment_02_upstream.j2` never renders).
What it has is ~91 locations with dynamic resolution — `resolver 127.0.0.11 valid=30s` plus a
`proxy_pass` with a variable — so nginx re-resolves the service name on every request, and
Docker's embedded DNS answers with every replica address, rotated.

**This buys availability, not capacity.** A portal's read ceiling is Solr, not these JVMs, so
nothing here promises more throughput; until there is a load test that says otherwise, do not
sell it as one.

Measured on a throwaway compose project that reproduces the rendered nginx pattern
(`scripts/replicas/measure-replica-failover.sh`, ~3 min, needs Docker, not in CI):

| | requests with an error |
| --- | --- |
| one replica, and it is wedged (where a portal is today) | 100% |
| three replicas, one wedged, nginx as it is today | 34.6% |
| the same, with the two directives below | **0 of 2076** |
| a replica stopped cleanly, with the two directives | **0 of 1292** |

"Wedged" means the container is up and answering 5xx — a JVM that lost its application context,
which is the failure `autoheal` exists for. nginx's own default `proxy_next_upstream` is
`error timeout`, which already covers a replica that **stopped**; what it does not cover is the
one that stays up and answers 5xx. Adding those codes is what takes 34.6% to 0.

### Three things have to be true

1. **`docker_nginx_replica_failover: true`.** It drops `conf.d/replica-failover.conf`, two
   http-level directives (`proxy_connect_timeout`, `proxy_next_upstream … http_502 http_503
   http_504`) inherited by every proxied location. It is **off by default** because it changes
   the behaviour of every location on the host, including the cross-host ones — so turn it on
   in staging first. It is worth having even with no replicas at all: `proxy_connect_timeout`
   otherwise defaults to 60 s, so a backend whose host drops the SYN hangs the client for a
   minute. It deliberately does **not** touch `proxy_read_timeout`: each location sets 10 m for
   the long downloads. A JVM that accepts the connection and then never answers is therefore
   not covered here — that one is autoheal's job.
2. **autoheal has to find the replicas.** A replicated service has no `container_name`, so its
   containers are `<project>-<service>-N` and no longer match the `^la_` that autoheal selected
   by. It now also takes the containers Compose labels with this stack's working directory
   (`com.docker.compose.project.working_dir`), so replicas are recovered and another Compose
   project on the same host still is not. This is not optional: with the drop-in in place nginx
   hides the wedged replica's 5xx, so without autoheal nobody notices, and the portal stays
   permanently degraded while looking perfectly healthy. `generate-compose` refuses to render
   replicas without the drop-in for the same reason.
3. **The service has to be stateless and nobody may address it by container name or host
   port.** Replicating drops both the `container_name` and the published host port (two
   replicas cannot bind it), so a consumer that uses either breaks — silently. The published
   port is how a consumer on *another* host reaches the service, through a
   `docker_extra_hosts` alias pointing at the owner's private IP, so `generate-compose`
   refuses replicas on an inventory with more than one docker-compose host.

**Turn it on with a full deploy of the docker hosts, not a fast deploy.** A fast deploy does
not run Ansible: it would scale the service without installing the autoheal that can find the
replicas, and it does not delete a file either, so turning `docker_nginx_replica_failover`
off again also needs a full deploy to remove `conf.d/replica-failover.conf`. Dropping the
`container_name` of a service that is already running needs one more step, because a redeploy
uses `--no-recreate` and so keeps the existing container on its old definition:

```bash
cd /data/docker-compose && docker compose up -d --no-deps --force-recreate namematching-service
```

### What can be replicated, and what cannot

`namematching-service` is the first candidate: every volume it mounts is `:ro`, nginx already
reaches it by its service name, and it is on the hot path, since biocache-service asks it on
every name lookup. `sensitive-data-service` is the same shape, except that one `proxy_pass` in
`generate-compose.yml` still names its container, which would have to be fixed first.

Out of scope, and not by accident:

- **the hubs and anything with a user session.** A `proxy_pass` with a variable cannot do
  `ip_hash`, and session affinity is the one case where an `upstream` block is genuinely
  needed. That is a different, more expensive change.
- **biocache-service**, although it owns 41 of the 91 locations: its replicas would share two
  *writable* directories for offline downloads (`/data/cache/downloads`, where the queue's
  `offline<ts>.json` lives, and `/data/biocache-download`, where the ZIP lands). Two replicas
  consuming one queue is worse than one replica.
- **Swarm.** Swarm balances through a VIP rather than one A record per replica, so none of the
  above was measured there.

| Variable | Default | |
| --- | --- | --- |
| `docker_nginx_replica_failover` | `false` | `true` drops `conf.d/replica-failover.conf` |
| `docker_nginx_replica_connect_timeout` | `1s` | `proxy_connect_timeout` in that drop-in |
| `namematching_service_replicas` | `1` | `1` renders exactly as before; `>1` drops the container name and host port and declares `deploy.replicas` |

## Migrating an existing portal (VMs → Docker)

Moving a Living Atlas that runs on VMs into this deployment means carrying over
the data that cannot be regenerated: the CAS user accounts, the collectory
registry, species lists, logger history, alerts, image metadata, DOIs, data
quality profiles and the spatial/geonetwork databases. Two playbooks do it, both
run by hand — nothing in a normal `ansiblew` can trigger or repeat a restore.

Occurrence data is deliberately **not** migrated. Cassandra, SOLR and
Elasticsearch content is regenerable by re-ingesting the source DwCAs with
pipelines, and is orders of magnitude too large to move as a dump.

### One database at a time, never the whole cluster

This is the rule the whole design rests on. `mysqldump --all-databases` carries
`mysql.user`, `pg_dumpall` carries roles-with-passwords, and a
mongodump/mongorestore of `admin` carries the Mongo accounts. Restoring any of
them would replace the credentials Ansible generated from the inventory, and
every service would instantly lose its own database auth. So each application
database is dumped and restored on its own, into the databases and roles
`init-databases.yml` already created. A useful side effect: the source VM's root
password is never needed on the restore side.

`apikey` is excluded for the same class of reason — the Docker services use keys
from the inventory, seeded by `seed-apikeys.yml`, so a restored `apikey` table
would hold keys nothing reads.

### 1. Deploy the Docker stack first

Migrate into a stack that is already deployed and green. The restore loads data
into databases that must already exist with the right owners.

### 2. Fetch a dump set from the source portal

Configure the source in `playbooks/vars/portal-migration.yml` (hosts,
credentials, which databases to move), then:

```bash
ansible-playbook -i <inventory> playbooks/portal-migrate-fetch.yml -e migration_portal=<portal>
```

This is **read-only on the source portal**: it runs dumps and exact `COUNT(*)`
queries, writes only under `/tmp` on the source hosts, and cleans that up on the
way out. It refuses to run against a `docker_compose` host, and source hosts must
be named explicitly — in a mixed inventory the service groups contain both the
production VMs and the Docker hosts, so deriving them with `groups[x] | first`
can silently pick the wrong machine.

The result lands on the controller as
`/data/migration/<portal>/<timestamp>/` containing `dumps/`, `counts/` and
`manifest.json`.

### 3. Restore into the Docker stack

```bash
ansible-playbook -i <inventory> playbooks/db-restore.yml -e db_restore=true -e db_restore_confirm=<portal> -e migration_src_dir=/data/migration/<portal>/<timestamp>
```

Four things stand between this command and an accident:

| Guard | Behaviour |
|---|---|
| `db_restore=true` plus the portal name typed back | The confirmation is checked against `manifest.json`, so it forces a look at *which* dump set is about to load — the mistake that actually happens is right command, wrong directory |
| Mandatory pre-restore backup | `pre-deploy-backup.yml` runs unconditionally first; if the dump fails, nothing is mutated |
| Per-dump-set marker | Re-running is a no-op, and a **second** portal cannot be stacked on top of the first without `-e db_restore_force=true` |
| Per-database restores | The generated datastore credentials are never in scope |

There is no `la_env=production` gate. Migrating into a stack that is already
production is the whole point; forcing the operator to downgrade `la_env` would
disable the safety rails at the exact moment they matter.

### 4. What the restore reconciles afterwards

A dump carries the source portal's world with it. `restore-reconcile.yml` fixes
four things, in order:

1. **PostgreSQL ownership.** `pg_restore` runs with `--no-owner` (that is what
   keeps the source roles out of this cluster), so every restored object belongs
   to the superuser and the service gets `permission denied for table ...`. Each
   object is handed to the role that owns the *database*, which
   `init-databases.yml` set at `CREATE DATABASE` time.
2. **Schema migrations.** Portals on VMs predate the `utf8mb4_unicode_ci` switch,
   so a restored `emmet` usually arrives with the old collation. Left alone, CAS's
   `sp_get_user_attributes` dies with MySQL error 1267 and hands out a principal
   with no attributes — every login succeeds and every authorisation fails.
3. **Application restart**, so services re-read the databases underneath them and
   Flyway/GORM migrate a restored schema forward to what the images expect.
4. **CAS re-registration.** The restored `cas-service-registry` holds the *source*
   portal's OIDC clients and redirect URIs, so every login would bounce.
   `init-cas-admin.yml` deletes and re-inserts one document per service, replacing
   them with the URIs generated for this deployment. Then `seed-apikeys.yml` adds
   this deployment's keys alongside any restored ones.

### 5. Verify before trusting it

```bash
scripts/verify-migration.sh /data/migration/<portal>/<timestamp>
```

Run on each Docker host that carries a datastore (engines not present on a host
are skipped). It compares the exact per-table and per-collection counts recorded
at the source against the restored stack and fails if anything that had rows lost
them. Extra rows are expected and reported as such — a deployed stack seeds its
own. It also checks that the generated MySQL and MongoDB accounts survived, which
is the regression check against a cluster-wide restore sneaking back in.

Then check by hand: log into CAS with a migrated account, confirm collectory
lists its resources, and confirm an image renders.

### What is not covered

- **Binary file trees** — the image-service store, collectory uploads and
  biocache downloads are bind mounts, not database rows, and are not yet moved by
  these playbooks. Copy them with `rsync` into `{{ data_dir }}/<service>/...` on
  the target host and `chown` them to the container UID/GID.
- **Occurrence data** — re-ingest the source DwCAs with pipelines.
- **Hostnames stored inside the data.** Service configuration is regenerated by
  Ansible, but if a restored table holds URLs pointing at the old portal, no
  restore will rewrite them.

---

## Restoring a `la_db-backup` dump

The daily `mysql-ALL-*.sql.zst` (`mysql-all-*` from 5.0.7 on) holds the application databases, without
`mysql.user`. A plain `mysql < dump` does not restore it, for three reasons:

| Error | Cause | Fix |
|---|---|---|
| `ERROR 1049 Unknown database` | the dump has `USE` but no `CREATE DATABASE` | create the databases first (`init-databases.yml` already did on a deployed stack) |
| `ASCII '\0' appeared in the statement` | `bit(1)` columns are written as raw bytes | `mysql --binary-mode=1` |
| `ERROR 1153 ... max_allowed_packet` | each table is one `INSERT`, over 200 MB on a real portal against the server's 64 MB | `--max-allowed-packet=1G` on the client and `SET GLOBAL max_allowed_packet=1073741824` on the server |

Routines and events are restored, but fail with `ERROR 1449` until their `DEFINER`
exists. Accounts are not in the dump: the deploy creates them.

`TIMESTAMP` columns come back shifted by the server's UTC offset: the dump writes them
in local time under `SET TIME_ZONE='+00:00'`. `DATETIME` columns are not affected.

To prove a dump without touching anything, load it into a throwaway offline MySQL of
the version in its header. This prints the rows of every table, the routines and the
events:

```bash
MYSQL_IMAGE=mysql:8.0.46 scripts/restore-db-backup.sh mysql-ALL-mysql-full-XXXX.sql.zst
```

## Experimental: Airflow ingestion

> **Status: experimental / work in progress.** The end-to-end ingestion harness
> works and runs in CI, but the Airflow-driven pipeline is **not yet operational**
> as a supported deployment target — treat it as a moving part. Tracking:
> [#5](https://github.com/living-atlases/la-docker-compose/issues/5).

Biodiversity data ingestion (DwCA → la-pipelines → Solr + biocache-service) can be
driven by the separate **`pipelines-airflow`** overlay. la-compose renders an
override that plugs the overlay into this stack:

- **Ingestion e2e** — `scripts/e2e-airflow-ingest.sh` ingests a tiny fixed DwCA
  (8 records, `e2e/fixtures/dr-test/`) through the **real** pipeline and asserts
  the records land in Solr + biocache-service. It runs against the
  **already-running** stack (all access via `docker exec`, no Airflow REST/public
  DNS), triggering the `Ingest_small_datasets` DAG directly with
  `run_indexing=true`. The ingested data doubles as the fixture for the Cypress
  biocache/species suites (meaningless on an empty index). Report-only by default;
  `--blocking` gates CI.
- **Cross-host wiring** — `roles/la-compose/templates/docker-compose.airflow.override.yml.j2`
  gives the overlay's Airflow containers the same `extra_hosts` map every other
  la-compose consumer gets, so DAGs reach `biocache`/`collectory` (public URLs) and
  `solr`/`zookeeper` cross-host. Single-host: the map is empty → no-op.
- **Skippable stages** — SDS is made optional at runtime via `pipelines_skip_stages`
  in the DAG run conf (defaults to skipping `sds`), so sensitive-data-service need
  not be deployed for a smoke ingest.

**What's still missing**: operational validation on a real cluster (beyond the
smoke ingest) and stabilization of the overlay startup path.

---

## Testing & local development

> **Automation-only rule.** Every change to the Docker stack must go through
> Ansible (`ansiblew`), never through manual commands. The files in
> `/data/docker-compose/` are **generated artifacts** — editing them by hand
> desynchronizes them from the source of truth, and the next Ansible run will
> overwrite the manual fix. If something is broken, fix the role/template/task in
> this repo (the source of truth), regenerate, and verify the change is
> idempotent. If you just want to experiment
> or try something custom, copy `/data/docker-compose/` elsewhere and work on the
> copy.

### Local dev loop

Three ways to deploy/iterate locally, documented in
[`scripts/README.md`](scripts/README.md) in this repo:

- **Watch + full deploy** (default, safe): `scripts/watch-and-test.sh` —
  re-runs `validate-config-gen.sh` + `ansiblew` on every detected change.
- **Fast iterate on one service**: `scripts/iterate-service.sh <service>`.
- **`ansiblew` directly**: explicit deploy, optionally scoped with `--tags`
  (`docker-compose`, `deploy`, `db-init`, `db-password-sync`, `docker-volumes`).

### Diagnosing deploy failures

On deploy failure, a `block/rescue` in `roles/la-compose/tasks/main.yml` writes:

- `/tmp/la-docker-deploy-failure.root.log` — root-cause first line per unhealthy
  container. **Read this before committing any `fix(...)`.**
- `/tmp/la-docker-deploy-failure.log` — full dump (`docker compose ps`, status,
  and `docker logs --tail 100` per container).

Further tooling: `scripts/diagnose-failure.sh --service <name>` and
`scripts/wait-for-health.sh --service <name> --verbose`.

### End-to-end verification

Beyond `docker compose config`, a green deploy is verified in **two layers**:

- **Layer 1 — deployment gate** (`scripts/verify-deployment.sh`): polls the Gatus
  API for every service (or `--direct` curl paths as a fallback) against an
  inventory-driven manifest, `e2e-targets.json`, generated by
  `roles/la-compose/tasks/generate-e2e-targets.yml` (resolves each service URL from
  its `*_base_url` / `*_context_path`, subdomain or path style). Report-only by
  default; `--blocking` returns an honest exit code.
- **Layer 2 — browser suite** (`e2e/`, Cypress): 8 specs exercising the real UIs —
  `1-homepage` (branding), `2-biocache` (occurrence search), `3-species` (BIE),
  `4-collections` (collectory), `5-spatial` (map), `6-lists`, `7-monitoring`
  (Gatus), and `8-auth` (CAS/OIDC login, gated). Queries are robust (`q=*:*`,
  `q=Acacia`) rather than pinned to fixed counts.

In CI these are controlled by the Jenkins parameters `RUN_E2E` (opt-in),
`E2E_BLOCKING` (promote failures to build failures) and `ENABLE_AUTH_TESTS`
(inject CAS credentials from the inventory for spec `8-auth`).

### Species data: the bie index is empty until you import a taxonomy

Occurrences and taxonomy are two different imports into two different Solr indexes.
The deploy creates both, and Airflow fills the occurrence one — but nothing fills the
taxonomy one. In ALA's operation that import is a manual action from bie-index's
`/admin/import`, so a freshly generated stack serves species pages over an index that
has never held a taxon.

That is a legitimate state and the deploy stays green on it. It is only worth knowing
because the symptom is invisible: on an empty index

```
GET species-ws.<domain>/search?q=Acacia
200 {"searchResults":{"totalRecords":0,"facetResults":[],"results":[],"queryTitle":"Acacia"}}
```

— a well-formed answer that every status-based check accepts. The honest signal is the
`species-ws taxon count` check in Gatus's **Data checks** group, which goes red while the
index is empty and cannot fail a deploy.

To put taxa in it:

```bash
scripts/e2e-bie-import.sh --blocking
```

Run on the host with `la_bie-index`. It stages a small committed checklist
(`e2e/fixtures/bie-taxonomy/`, 41 taxa) into `import.taxonomy.dir`, triggers the real
import through `/api/services/all`, and promotes the result. Point `FIXTURE_DIR` at your
own expanded DwC-A to import a real checklist instead; `denormalise` and
`link-identifiers` walk the whole index, so a national checklist takes hours, not seconds.

**How promotion works here, and why it is not bie-index's own.** bie-index imports into an
offline index and promotes it with a SolrCloud `SWAP` on the literal core names `bie` and
`bie-offline`. Under SolrCloud the cores are `<collection>_shard1_replica_nN`, so that call
cannot work — the `swap` step is therefore removed from the import sequence this repo
renders. Instead `bie` and `bie-offline` are **aliases** over real collections `bie-a` and
`bie-b` (the same model the `biocache` alias uses), and promoting crosses the two aliases,
which is atomic and leaves the previous live index as the next offline one.

A deployment created before this model carries real `bie` collections. An empty one is
migrated automatically on the next `ansiblew`; a populated one is left untouched and
`init-solr` prints the manual steps, because Solr cannot rename a collection and migrating
means losing the current index.

In CI this is the `RUN_BIE_IMPORT` Jenkins parameter.

---

## CI (Jenkins)

Two pipelines:

- [`Jenkinsfile.fast`](Jenkinsfile.fast), the fast lane: no hosts, every push,
  ~10 min. It runs [`scripts/ci-fast-lane.sh`](scripts/ci-fast-lane.sh) (Jinja
  parse, molecule `unit` and `multihub`, every `scripts/test-*.sh` but the
  docker-tagged ones, which only the full job runs), which you can run locally
  as is.
- The [`Jenkinsfile`](Jenkinsfile), the source of truth for testing and
  deployment in real testing VMs (wipes and redeploys three hosts, ~3.5 h).

The Jenkinsfile holds the order of the stages and when each runs, not their
shell: each stage calls a script under [`scripts/ci/`](scripts/ci/), which runs
outside Jenkins and has a `scripts/test-ci-*.sh` in the fast lane. Scripts that
act on a host are sent there by `scripts/ci/on-host.sh`.
`scripts/test-jenkinsfile-inline-shell.sh` fails when a stage grows past 5 lines
of inline shell again.

The full job's key stages are:

1. **Unit tests** — the fast lane's own script with `--docker`: Jinja parse,
   molecule `unit` and `multihub`, then every `scripts/test-*.sh` through
   `scripts/run-tests.sh`.
2. **Regenerate inventories** — `yo living-atlas --replay-dont-ask --force`
   (with a fresh `generator-living-atlas` version) produces `lademo-inventory.ini`.
3. **Run playbooks** — `site.yml` / `config-gen.yml` via `ansiblew` against the
   generated inventory (`--limit docker_compose`, `auto_deploy=...`).
4. **Validate deployment** —
   `docker compose -f /data/docker-compose/docker-compose.yml config`.
5. **Verify Gatus health** — Layer-1 gate (`scripts/verify-deployment.sh`).
6. **Hot Redeploy Test** — the non-destructive contract, end-to-end
   (`TEST_REDEPLOY`; see [Production redeploys](#production-redeploys-non-destructive-contract)).
7. **Airflow Ingest e2e** — real DwCA ingest against the running stack
   (`RUN_AIRFLOW_INGEST`; independent of redeploy, and seeds the Cypress data).
8. **E2E Smoke Tests** — the Cypress suite (`RUN_E2E` / `E2E_BLOCKING` /
   `ENABLE_AUTH_TESTS`).

Redeploy behaviour is chosen by `FORCE_REDEPLOY` (the pipeline otherwise decides
whether to redeploy from what changed).
