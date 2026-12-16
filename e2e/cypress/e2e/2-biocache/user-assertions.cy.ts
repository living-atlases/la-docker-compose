import { serviceUrl, hasService } from "../../support/services";
import { authTestsEnabled, skipIfMissing } from "../../support/checks";

// A logged-in user flags a record ("Destacar una incidencia") through the records hub, and the
// hub's own server-side offline download keeps working with the same auth settings.
//
// Why this spec exists: biocache-service only saves a user assertion when a PRINCIPAL reaches
// /occurrences/assertions/add (AbstractSecureController.shouldPerformOperation: no role, no
// scope). The hub sends it with wsAuth=true, includeUser=true, so what arrives depends on two
// settings:
//   - hub webservice.jwt=false -> the hub's apiKey; it only yields a principal when
//     biocache-service has security.apikey.enabled=true.
//   - hub webservice.jwt=true  -> the logged-in user's own access token.
// A portal that turns the apiKey off in biocache-service (because with it on, the hub's
// server-side download is attributed to the key owner, who has no email: 412) and keeps
// webservice.jwt=false answers 403 to every assertion, silently.
//
// The download test is the other half of that trade-off: it goes through the hub's
// /download/options2 (downloads-plugin, webService.post with includeUser=true), which is the
// path that returned 412, unlike 2-biocache/download.cy.ts, which calls records-ws directly.
describe("User assertions and the hub's own download (same auth settings)", () => {
  const comment = `e2e user-assertions ${Date.now()}`;
  let recordUuid: string | undefined;

  before(function () {
    if (!authTestsEnabled()) {
      this.skip();
    }
    skipIfMissing("recordsWs", this);
    if (!hasService("records")) {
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
      // An empty index is a supported deployment; there is nothing to flag.
      this.skip();
    }
    cy.loginTo("records");
  });

  it("the hub saves a user assertion (201) and records-ws lists it", () => {
    cy.request({
      method: "POST",
      url: serviceUrl("records", "/occurrences/assertions/add"),
      form: true,
      body: {
        recordUuid,
        code: "0", // "Geospatial issue": a plain user assertion, no related record needed
        comment,
        userAssertionStatus: "",
      },
      failOnStatusCode: false,
    }).then((resp) => {
      expect(
        resp.status,
        `hub /occurrences/assertions/add -> ${resp.status} ${String(resp.body).slice(0, 200)} ` +
          "(403 = no principal reached biocache-service: hub webservice.jwt=false with the " +
          "apiKey turned off in biocache-service)"
      ).to.eq(201);
    });

    cy.request(
      serviceUrl("recordsWs", `/occurrences/${recordUuid}/assertions`)
    ).then((resp) => {
      const mine = (resp.body as Array<{ comment?: string; uuid?: string }>).find(
        (a) => a.comment === comment
      );
      expect(mine, "the new assertion is listed for the record").to.exist;
      cy.wrap(mine!.uuid).as("assertionUuid");
    });

    // Clean up through the hub, so the record is left as it was.
    cy.get<string>("@assertionUuid").then((assertionUuid) => {
      cy.request({
        method: "POST",
        url: serviceUrl("records", "/occurrences/assertions/delete"),
        form: true,
        body: { recordUuid, assertionUuid },
        failOnStatusCode: false,
      })
        .its("status")
        .should("eq", 200);
    });
  });

  it("the hub's own offline download is queued for the logged-in user (no 412)", () => {
    cy.request({
      method: "POST",
      url: serviceUrl("records", "/download/options2"),
      form: true,
      body: {
        searchParams: `?q=id:${recordUuid}`,
        targetUri: "/occurrences/search",
        downloadType: "records",
        downloadFormat: "dwc",
        fileType: "csv",
        reasonTypeId: "10", // testing
        file: "e2e-user-assertions",
      },
      failOnStatusCode: false,
    }).then((resp) => {
      // On success the confirm page embeds biocache-service's answer, which carries a
      // statusUrl. On failure DownloadService throws and the hub renders an error page.
      expect(
        resp.status,
        `hub /download/options2 -> ${resp.status} ${String(resp.body).slice(0, 300)}`
      ).to.eq(200);
      expect(String(resp.body), "biocache-service queued the download").to.contain(
        "statusUrl"
      );
    });
  });
});
