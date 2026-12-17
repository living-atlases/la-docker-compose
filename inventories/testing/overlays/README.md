# Inventory overlays (CI)

An overlay is a small `.ini` with only `[group:vars]` sections. A manual build with `INVENTORY_OVERLAY=<name>` adds `inventories/testing/overlays/<name>.ini` as the last inventory (`scripts/ci/run-playbook.sh`), so its values beat the portal inventory's `[all:vars]` and `../ci-defaults.ini` for those services only. Everything else deploys as in the default build. That makes it the way to reproduce a portal whose services are configured differently from each other, and to compare a fix against the default build.

Every build, with or without an overlay, also loads `../ci-defaults.ini`, right before the overlay: the per-service values the CI tests by default when the replayed la-toolkit inventory gives something that is known not to work. It follows the same rules.

Rules, checked by `scripts/test-inventory-overlays.sh`:

- only `[group:vars]`, for groups the portal inventory defines;
- every host of those groups gets the values, and no other host changes.

SCM-triggered builds refuse an overlay, as they refuse a non-default `TOPOLOGY`.

## Auth between the records hub and biocache-service

The default build (`../ci-defaults.ini`) runs biocache-service with the apiKey check off and the hubs on `webservice.jwt=true`: user assertions and the hub's own download work (build #583). The overlays reproduce the other combinations; `e2e/cypress/e2e/2-biocache/user-assertions.cy.ts` tells them apart.

| Overlay | biocache-service apiKey | hub `webservice.jwt` | What it reproduces |
|---|---|---|---|
| (none) | off | true | The combination that works: assertions 201, download queued (#583). |
| `auth-apikey-off` | off | false | Assertions get 403, the download works (#582). |
| `auth-apikey-on` | on | false | What a new portal gets from the LA Toolkit today: assertions work, the hub's download gets 412 (#580, #584). |
| `auth-apikey-on-hub-jwt` | on | true | What a new portal would get with the toolkit's `jwt_out_use` on by default. Not measured yet. |
