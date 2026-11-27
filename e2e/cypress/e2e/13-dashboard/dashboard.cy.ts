import { hasService, serviceUrl } from "../../support/services";
import { skipIfMissing } from "../../support/checks";

// The legacy dashboard war (atlas-index's dashboard-ui replaces it once it has an image).
// It only exists in the topologies that enable it: skipIfMissing keeps the default build green.
//
// Its "Records by life form" panel renders 7 rows of biocache's species_group facet without
// checking how many there are: an index with records in fewer than 7 groups answers 500 on /
// (NPE "Cannot get property 'label' on null object", index.gsp:73), an empty index renders.
// The CI ingests a many-taxa dataset for that reason (scripts/fetch-medium-dwca.sh, TASK-122),
// and a red here says how many groups the index had.
const LIFE_FORM_ROWS = 7;

describe("Dashboard (portal stats)", () => {
  it("renders its stats page through its vhost", function () {
    skipIfMissing("dashboard", this);
    cy.request({ url: serviceUrl("dashboard", "/"), failOnStatusCode: false }).then((resp) => {
      // The body goes into the message: a red build is read after its cluster is wiped, and only
      // the page says who answered the 5xx (the war's error page or the proxy in front of it).
      const head = String(resp.body ?? "").replace(/\s+/g, " ").slice(0, 600);
      speciesGroups().then((groups) => {
        const note =
          groups === null
            ? ""
            : `; records-ws has ${groups} species_group values` +
              (groups > 0 && groups < LIFE_FORM_ROWS
                ? ` (< ${LIFE_FORM_ROWS}: the life-form panel of dashboard 2.6 throws on that)`
                : "");
        expect(resp.status, `dashboard / (body: ${head}${note})`).to.eq(200);
        // Not just any 200: #totalRecords is the first panel of the page itself, so a branding
        // or proxy page answering in its place fails here instead of passing as the dashboard.
        expect(resp.body, "dashboard page body").to.contain('id="totalRecords"');
      });
    });
  });
});

// The number of species groups the dashboard's life-form panel will get, or null when
// records-ws is not deployed or does not answer. Diagnostics only: it never fails the test.
function speciesGroups(): Cypress.Chainable<number | null> {
  if (!hasService("recordsWs")) return cy.wrap<number | null>(null);
  return cy
    .request({
      url: serviceUrl(
        "recordsWs",
        "/occurrences/search?pageSize=0&q=*:*&facets=species_group&flimit=200"
      ),
      failOnStatusCode: false,
    })
    .then((r) => {
      const field = r.status === 200 ? r.body?.facetResults?.[0]?.fieldResult : undefined;
      return cy.wrap<number | null>(Array.isArray(field) ? field.length : null);
    });
}
