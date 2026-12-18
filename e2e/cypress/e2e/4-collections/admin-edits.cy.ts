import { serviceUrl, hasService } from "../../support/services";
import { authTestsEnabled } from "../../support/checks";

// Admin edits in collectory (6.0.0).
//
// collectory's /ws writes take an API key or a JWT bearer, never the session cookie, so an
// admin's browser edits go through the UI form actions (EditRoleInterceptor: ROLE_EDITOR,
// which ROLE_ADMIN satisfies). That is what these tests drive, with cy.request and the
// session, as the forms would post.
//
// Reading a data resource back through /ws/dataResource/<uid> is the first test on its own:
// in the 6.0.0 image (commit 9330f18) CollectoryAuthService uses pac4j's FindBest without
// importing it, so every /ws/dataResource/<uid> answers 500 (MissingPropertyException in the
// log; measured on the CI stack, 2026-12-18). Upstream develop has rewritten that code, so
// it is a version to bump, not an issue to open. The edit test reads back from the edit form
// instead, so the two failures stay apart.
describe("Collectory: admin edits", () => {
  const stamp = Date.now();
  let uid: string | undefined;
  let originalDescription: string | undefined;

  before(function () {
    if (!authTestsEnabled() || !hasService("collections")) {
      this.skip();
    }
    cy.request(serviceUrl("collections", "/ws/dataResource")).then((resp) => {
      uid = (resp.body as Array<{ uid?: string }>)[0]?.uid;
    });
  });

  after(() => {
    if (!uid) {
      return;
    }
    cy.loginTo("collections", "/admin");
    if (originalDescription !== undefined) {
      cy.request({
        method: "POST",
        url: serviceUrl("collections", "/dataResource/updateDescription"),
        form: true,
        body: { uid, pubDescription: originalDescription },
        followRedirect: false,
        failOnStatusCode: false,
      });
    }
  });

  /** The pubDescription textarea of the data resource's description form. */
  function formDescription(): Cypress.Chainable<string | null> {
    return cy
      .request(serviceUrl("collections", `/dataResource/edit/${uid}?page=description`))
      .then((resp) => {
        const field = Cypress.$(String(resp.body)).find('textarea[name="pubDescription"]');
        // null, not undefined: a .then returning undefined would yield the response instead.
        return field.length ? String(field.val() ?? "") : null;
      }) as unknown as Cypress.Chainable<string | null>;
  }

  it("serves a data resource's metadata (/ws/dataResource/<uid>)", function () {
    if (!uid) {
      this.skip();
    }
    cy.request({ url: serviceUrl("collections", `/ws/dataResource/${uid}`), failOnStatusCode: false })
      .then((resp) => {
        expect(
          resp.status,
          `/ws/dataResource/${uid} -> ${resp.status}. 500 with MissingPropertyException ` +
            "FindBest in collectory.log = the 6.0.0 image bug; bump collectory",
        ).to.eq(200);
      });
  });

  it("the admin edits a data resource's public description, and the form shows it", function () {
    if (!uid) {
      this.skip();
    }
    cy.loginTo("collections", "/admin");
    formDescription().then((value) => {
      expect(value, "the description form renders for the admin").to.be.a("string");
      originalDescription = value ?? undefined;
    });
    const marker = `e2e admin-edits ${stamp}`;
    cy.request({
      method: "POST",
      url: serviceUrl("collections", "/dataResource/updateDescription"),
      form: true,
      body: { uid: uid!, pubDescription: marker },
      followRedirect: false,
      failOnStatusCode: false,
    }).then((resp) => {
      // Success redirects to the resource; a refused or invalid edit renders the form (200).
      expect(
        resp.status,
        `updateDescription -> ${resp.status} ${String(resp.body).slice(0, 200)}`,
      ).to.eq(302);
    });
    formDescription().should("eq", marker);
  });
});
