import { serviceUrl, hasService } from "../../support/services";
import { authTestsEnabled } from "../../support/checks";

// A logged-in user saves a preference in the records hub and reads it back.
//
// Why this spec exists: the hub keeps user preferences (the data-quality profile, the user's
// charts) in userdetails. UserController.set -> UserDataService.set -> webService.post to
// userdetails /property/saveProperty with includeApiKey=true, includeUser=false: a
// server-to-server call made with the hub's OWN credential, not the user's.
//   - hub webservice.jwt=true  -> a client_credentials token of the hub's OIDC client.
//     saveProperty is @PreAuthorise(requiredScope = 'users/write'); with a bearer present
//     userdetails checks the scope and does not fall back to the apiKey. The token only
//     carries users/write if the hub's client is registered with it in CAS (extra_scopes in
//     roles/la-compose/tasks/init-cas-admin.yml). Without it: 403 from userdetails.
//   - reading back goes through /property/getProperty, which needs users/read.
//
// Status alone proves nothing on the read: UserDataService.get swallows every failure and
// the hub answers 200 `{}`. So the spec writes a value unique to this run and expects to
// read exactly that value back.
//
// It uses its own preference type, not the real ones (dqUserProfile, chart): same controller
// and same userdetails calls, but it does not change the data-quality profile the shared
// admin account sees in later specs.

// Measured on the CI stack (2026-12-18): the save answered 200 after 18-35 s, 11-15 s of it
// inside userdetails /property/saveProperty (getProperty takes ~50 ms). Cypress' default 30 s cut it off as "no response", which
// reads as a hang, not as the slow success it is. Generous on purpose; the slowness is its own
// finding, not this spec's.
const SLOW_S2S_MS = 120000;

describe("User preferences saved through the records hub (userdetails saveProperty)", () => {
  const type = "e2eProbe";
  const marker = `e2e user-preferences ${Date.now()}`;

  before(function () {
    if (!authTestsEnabled()) {
      this.skip();
    }
    if (!hasService("records")) {
      this.skip();
    }
  });

  beforeEach(() => {
    cy.loginTo("records");
  });

  it("the hub saves a preference (200) and reads the same value back", () => {
    cy.request({
      method: "POST",
      url: serviceUrl("records", `/user/${type}`),
      body: { marker },
      failOnStatusCode: false,
      timeout: SLOW_S2S_MS,
    }).then((resp) => {
      expect(
        resp.status,
        `hub POST /user/${type} -> ${resp.status} ${JSON.stringify(resp.body).slice(0, 200)} ` +
          "(500 = userdetails refused /property/saveProperty: the hub's client_credentials " +
          "token lacks users/write, or the hub found no userId in the session)",
      ).to.eq(200);
    });

    cy.request({ url: serviceUrl("records", `/user/${type}`), timeout: SLOW_S2S_MS }).then((resp) => {
      expect(
        resp.body?.marker,
        `hub GET /user/${type} -> ${JSON.stringify(resp.body).slice(0, 200)} ` +
          "({} = the write never reached userdetails, or /property/getProperty was refused: " +
          "users/read)",
      ).to.eq(marker);
    });
  });
});
