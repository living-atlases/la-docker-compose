import { serviceUrl, hasService } from "../../support/services";
import { authTestsEnabled } from "../../support/checks";

// The CAS admin reaches the admin area of every service that has one.
//
// Every admin action (editing a species page, a collection, a list, an image, an alert) starts
// with the service recognising the admin as ROLE_ADMIN. Each service is its own OIDC client: the
// role arrives only if that client asks for the `roles` scope and CAS releases the claim to it.
// A service that misses it bounces the admin back to CAS (302) or refuses them (403), and every
// admin button on it is dead. login.cy.ts checks this for collectory only; this does the rest.
//
// A request, not a visit, for the same reason as there: the redirect carries the answer and
// following it lands on the CAS login page, which renders fine.
//
// Paths: the ones that, without a session, redirect to the CAS authorize endpoint (checked
// against the CI stack on 2026-12-18), so they exist and are protected. /alaAdmin is
// ala-admin-plugin (ROLE_ADMIN); /admin is each app's own admin controller (lists and
// image-service redirect it to the sub-page used here). collectory is in login.cy.ts.

// [service, admin path, path loginTo validates the session against]. The last differs only
// where the admin path itself is what is broken (bie-index /admin, below), so the failure is
// reported by the assertion with its meaning, not by the login.
const ADMIN_AREAS: Array<[service: string, path: string, loginPath: string]> = [
  ["records", "/alaAdmin", "/alaAdmin"],
  ["species", "/alaAdmin", "/alaAdmin"],
  // bie-index 3.1.0 /admin (AdminController.index) renders info.response.status.bie.index and
  // ['bie-offline']: CoreAdmin STATUS keyed by standalone core names. On SolrCloud the cores
  // are bie-a_shard1_replica_n1 and so on, the lookup is null and the page is a 500 for the
  // admin (measured on the CI stack, 2026-12-18). An app bug, not configuration.
  ["speciesWs", "/admin", "/alaAdmin/viewConfig"],
  ["lists", "/admin/speciesLists", "/admin/speciesLists"],
  ["alerts", "/admin", "/admin"],
  ["images", "/admin/dashboard", "/admin/dashboard"],
  ["doi", "/admin", "/admin"],
  ["logger", "/admin", "/admin"],
  ["regions", "/alaAdmin", "/alaAdmin"],
  ["spatial", "/alaAdmin", "/alaAdmin"],
  ["dashboard", "/alaAdmin", "/alaAdmin"],
  ["userdetails", "/admin", "/admin"],
];

describe("The CAS admin reaches every service's admin area (ROLE_ADMIN per OIDC client)", () => {
  before(function () {
    if (!authTestsEnabled()) {
      this.skip();
    }
  });

  ADMIN_AREAS.forEach(([service, path, loginPath]) => {
    it(`${service} ${path} answers 200 to the admin`, function () {
      if (!hasService(service)) {
        this.skip();
      }
      // loginTo validates its cached session against loginPath; when the role is missing it
      // fails there, with the same meaning as the assertion below.
      cy.loginTo(service, loginPath);
      cy.request({
        url: serviceUrl(service, path),
        followRedirect: false,
        failOnStatusCode: false,
      }).then((resp) => {
        expect(
          resp.status,
          `${service}${path} with the admin's session -> ${resp.status}` +
            `${resp.redirectedToUrl ? ` to ${resp.redirectedToUrl.slice(0, 120)}` : ""}. ` +
            "302 to CAS or 403 = this service's OIDC client gets no ROLE_ADMIN (no `roles` " +
            "scope requested, or the claim not released to it); 500 = the admin page itself " +
            "breaks (bie-index on SolrCloud, see ADMIN_AREAS)",
        ).to.eq(200);
      });
    });
  });
});
