import { serviceUrl } from "../../support/services";
import { skipIfMissing } from "../../support/checks";

// The legacy dashboard war (atlas-index's dashboard-ui replaces it once it has an image).
// It only exists in the topologies that enable it: skipIfMissing keeps the default build green.
describe("Dashboard (portal stats)", () => {
  it("renders its stats page through its vhost", function () {
    skipIfMissing("dashboard", this);
    cy.request({ url: serviceUrl("dashboard", "/"), failOnStatusCode: false }).then((resp) => {
      // The body goes into the message: a red build is read after its cluster is wiped, and only
      // the page says who answered the 5xx (the war's error page or the proxy in front of it).
      const head = String(resp.body ?? "").replace(/\s+/g, " ").slice(0, 600);
      expect(resp.status, `dashboard / (body: ${head})`).to.eq(200);
      // Not just any 200: #totalRecords is the first panel of the page itself, so a branding
      // or proxy page answering in its place fails here instead of passing as the dashboard.
      expect(resp.body, "dashboard page body").to.contain('id="totalRecords"');
    });
  });
});
