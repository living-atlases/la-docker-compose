import { serviceUrl, hasService } from "../../support/services";
import { authTestsEnabled } from "../../support/checks";

// Admin verification of a user assertion through the records hub (ala-hub 8.1.0,
// biocache-service 3.8.1).
//
// Verification: an admin "verifies" a user assertion from the record page. It is the same
// hub endpoint that creates assertions, /occurrences/assertions/add, with code 50000, the
// uuid of the assertion being verified and a userAssertionStatus (50001 open issue, 50002
// verified, 50003 corrected); biocache-service stores it as a new assertion whose relatedUuid
// is the verified one and whose qaStatus is that status. The spec proves the admin path works
// end to end and removes both assertions afterwards.
describe("Records hub: admin verification of a user assertion", () => {
  let recordUuid: string | undefined;
  let baseUuid: string | undefined;
  const created: string[] = [];
  const stamp = Date.now();

  before(function () {
    if (!authTestsEnabled() || !hasService("records") || !hasService("recordsWs")) {
      this.skip();
    }
    cy.request({
      url: serviceUrl("recordsWs", "/occurrences/search?q=*:*&pageSize=1&fl=id"),
      failOnStatusCode: false,
    }).then((resp) => {
      const occ = resp.body?.occurrences?.[0];
      recordUuid = occ?.uuid || occ?.id;
    });
  });

  beforeEach(function () {
    if (!recordUuid) {
      this.skip();
    }
  });

  after(() => {
    if (!recordUuid || created.length === 0) {
      return;
    }
    cy.loginTo("records");
    // Verifications first, then the assertion they point at.
    [...created].reverse().forEach((assertionUuid) => {
      cy.request({
        method: "POST",
        url: serviceUrl("records", "/occurrences/assertions/delete"),
        form: true,
        body: { recordUuid, assertionUuid },
        failOnStatusCode: false,
      });
    });
  });

  function assertions(): Cypress.Chainable<
    Array<{ uuid: string; code: number; comment?: string; relatedUuid?: string; qaStatus?: number }>
  > {
    return cy
      .request(serviceUrl("recordsWs", `/occurrences/${recordUuid}/assertions`))
      .its("body");
  }

  function addAssertion(body: Record<string, string>): Cypress.Chainable<Cypress.Response<unknown>> {
    return cy.request({
      method: "POST",
      url: serviceUrl("records", "/occurrences/assertions/add"),
      form: true,
      body: { recordUuid: recordUuid!, userAssertionStatus: "", ...body },
      failOnStatusCode: false,
    });
  }

  it("the admin verifies a user assertion and biocache-service stores the verification", () => {
    cy.loginTo("records");
    const baseComment = `e2e admin-assertions base ${stamp}`;
    addAssertion({ code: "0", comment: baseComment }).its("status").should("eq", 201);
    assertions().then((list) => {
      const base = list.find((a) => a.comment === baseComment);
      expect(base, "the base assertion is listed").to.exist;
      baseUuid = base!.uuid;
      created.push(baseUuid);
    });

    const verifyComment = `e2e admin-assertions verify ${stamp}`;
    cy.then(() =>
      addAssertion({
        code: "50000",
        comment: verifyComment,
        assertionUuid: baseUuid!,
        userAssertionStatus: "50002",
      }),
    ).then((resp) => {
      expect(
        resp.status,
        `hub verification (code 50000) -> ${resp.status} ${String(resp.body).slice(0, 200)}`,
      ).to.eq(201);
    });
    assertions().then((list) => {
      const verification = list.find((a) => a.comment === verifyComment);
      expect(verification, "the verification is listed for the record").to.exist;
      created.push(verification!.uuid);
      expect(verification!.code, "verification code").to.eq(50000);
      expect(verification!.relatedUuid, "points at the verified assertion").to.eq(baseUuid);
      expect(verification!.qaStatus, "qaStatus = 50002 (verified)").to.eq(50002);
    });
  });
});
