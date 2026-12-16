# Inventory overlays (CI)

An overlay is a small `.ini` with only `[group:vars]` sections. A manual build with `INVENTORY_OVERLAY=<name>` adds `inventories/testing/overlays/<name>.ini` as the last inventory (`scripts/ci/run-playbook.sh`), so its values beat the portal inventory's `[all:vars]` for those services only. Everything else deploys as in the default build. That makes it the way to reproduce a portal whose services are configured differently from each other, and to compare a fix against the default build.

Rules, checked by `scripts/test-inventory-overlays.sh`:

- only `[group:vars]`, for groups the portal inventory defines;
- every host of those groups gets the values, and no other host changes.

SCM-triggered builds refuse an overlay, as they refuse a non-default `TOPOLOGY`.

| Overlay | What it reproduces |
|---|---|
| `auth-apikey-off` | biocache-service with the apiKey check off and the hub still on `webservice.jwt=false`: user assertions get 403 (`e2e/cypress/e2e/2-biocache/user-assertions.cy.ts` fails on purpose). |
| `auth-hub-jwt` | The same biocache-service with the hub on `webservice.jwt=true`: the user's own token reaches biocache-service, so assertions and the hub's download work. |
