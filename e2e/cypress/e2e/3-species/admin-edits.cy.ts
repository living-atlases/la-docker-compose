import { serviceUrl, hasService } from "../../support/services";
import { authTestsEnabled, bieHasData } from "../../support/checks";

// Admin edits on a species page: the Wikipedia URL and the preferred/hidden images.
//
// Both buttons live in ala-bie-hub (shown to ROLE_ADMIN / allowedImageEditingRoles) and both
// end in bie-index, which keeps the value in two places:
//   1. the taxon's Solr document (wikiUrl_s, image, hiddenImages_s), what the page shows now;
//   2. an item in a species list (the druids in bie-index's wiki-lists.json,
//      image-lists.json and hidden-images-lists.json), which the wiki-urls, images and
//      hidden-images import steps read back. An edit missing from the list is lost on the
//      next import.
//
// The chains, as of ala-bie-hub 4.1.3, bie-index 3.1.0, specieslist-webapp 5.3.0:
//   - Wikipedia URL: bie-hub /externalSite/setUrl -> bie-index /api/setUrl -> lists
//     /ws/deleteItem + /ws/createItem, then Solr.
//   - Hero image ("prefer"/"hide"): bie-hub /externalSite/setImages -> bie-index
//     /api/setImages -> the same list calls, then Solr.
//   - "Preferred image" from the image viewer (images-client-plugin):
//     bie-hub /imageClient/saveImageToSpeciesList -> lists POST /ws/speciesList/<druid>
//     (bie-hub speciesList.preferredSpeciesListDruid), then bie-index /api/updateImages.
//
// Credentials along the way:
//   - bie-hub -> bie-index is webService.get with the default includeApiKey=true: with
//     webservice.jwt=false it sends webservice.apiKey (or nothing at all if that is unset);
//     with webservice.jwt=true the logged-in user's token. bie-index answers 401 when no
//     credential it accepts arrives.
//   - Only the admin may edit; the first test checks that a request with no session is
//     refused.
//   - bie-index -> lists createItem/deleteItem are @RequireApiKey(scopes = ['ala/internal']),
//     and their failures are ignored: Solr is updated anyway. So a 200 from the hub and a
//     changed species page do not prove the edit was kept; the list item does.
//
// A taxon no other probe reads (from e2e/fixtures/bie-taxonomy), restored afterwards.
const TAXON_NAME = "Litoria caerulea";

type TaxonState = {
  guid: string;
  wikiUrl: string;
  imageIdentifier: string;
  hiddenImages: string;
};

function readTaxon(guid: string): Cypress.Chainable<TaxonState> {
  return cy.request(serviceUrl("speciesWs", `/species/${guid}`)).then((resp) => ({
    guid,
    wikiUrl: resp.body?.wikiUrl ?? "",
    imageIdentifier: resp.body?.imageIdentifier ?? "",
    hiddenImages: resp.body?.hiddenImages ?? "",
  }));
}

/** Every key/value an item of any species list holds for this taxon. */
function listValuesFor(guid: string): Cypress.Chainable<string[]> {
  return cy
    .request({ url: serviceUrl("lists", `/ws/species/${guid}`), failOnStatusCode: false })
    .then((resp) => {
      const items = Array.isArray(resp.body) ? resp.body : [];
      return items.flatMap((item: { kvpValues?: Array<{ value?: string }> }) =>
        (item.kvpValues ?? []).map((kvp) => String(kvp.value ?? "")),
      );
    });
}

function hubSetUrl(state: { guid: string; url: string }): Cypress.Chainable<Cypress.Response<unknown>> {
  return cy.request({
    url: serviceUrl("species", "/externalSite/setUrl"),
    qs: { guid: state.guid, name: TAXON_NAME, url: state.url },
    followRedirect: false,
    failOnStatusCode: false,
  });
}

function hubSetImages(state: {
  guid: string;
  prefer: string;
  hide: string;
}): Cypress.Chainable<Cypress.Response<unknown>> {
  return cy.request({
    url: serviceUrl("species", "/externalSite/setImages"),
    qs: { guid: state.guid, name: TAXON_NAME, prefer: state.prefer, hide: state.hide },
    followRedirect: false,
    failOnStatusCode: false,
  });
}

const NO_CREDENTIAL =
  "401 = bie-index got no credential it accepts from bie-hub: webservice.jwt=false and no " +
  "webservice.apiKey in bie-hub's config";

describe("Species page admin edits (bie-hub -> bie-index -> lists)", () => {
  let original: TaxonState | undefined;
  let changed = false;

  before(function () {
    if (!hasService("species") || !hasService("speciesWs") || !hasService("lists")) {
      this.skip();
    }
    if (!authTestsEnabled() || !bieHasData()) {
      this.skip();
    }
    cy.request(
      serviceUrl(
        "speciesWs",
        `/search?q=${encodeURIComponent(`"${TAXON_NAME}"`)}&fq=idxtype:TAXON&pageSize=5`,
      ),
    ).then((resp) => {
      const hit = (resp.body?.searchResults?.results ?? []).find(
        (r: { scientificName?: string }) => r.scientificName === TAXON_NAME,
      );
      expect(hit?.guid, `${TAXON_NAME} in the bie index (fixture taxonomy)`).to.be.a("string");
      readTaxon(hit.guid).then((state) => {
        original = state;
      });
    });
  });

  after(() => {
    if (!original || !changed) {
      return;
    }
    const o = original;
    cy.loginTo("species");
    hubSetUrl({ guid: o.guid, url: o.wikiUrl });
    hubSetImages({ guid: o.guid, prefer: o.imageIdentifier, hide: o.hiddenImages });
  });

  // Runs first, while nothing is logged in.
  it("an anonymous request cannot change a taxon through the hub", () => {
    hubSetUrl({ guid: "e2e-anonymous-probe", url: "https://example.org/e2e-anonymous" }).then(
      (resp) => {
        expect(
          resp.status,
          `bie-hub /externalSite/setUrl without a session -> ${resp.status}; ` +
            "expected a refusal",
        ).not.to.be.within(200, 299);
      },
    );
  });

  it("an admin sets the Wikipedia URL, and it is kept in the index and in the wiki list", () => {
    const url = `https://example.org/e2e-wiki-${Date.now()}`;
    cy.loginTo("species");
    hubSetUrl({ guid: original!.guid, url }).then((resp) => {
      if (resp.status === 200) changed = true;
      expect(resp.status, `bie-hub /externalSite/setUrl as admin -> ${resp.status} (${NO_CREDENTIAL})`)
        .to.eq(200);
    });
    readTaxon(original!.guid).its("wikiUrl").should("eq", url);
    listValuesFor(original!.guid).then((values) => {
      expect(
        values,
        "the URL is in a species list item for the taxon. Missing = bie-index's lists " +
          "createItem failed (no credential with ala/internal, or a wiki-lists.json druid " +
          "that does not exist here) and the next wiki-urls import drops the edit",
      ).to.include(url);
    });
  });

  it("an admin sets the preferred image, and it is kept in the index and in the image list", () => {
    const imageId = `e2e-image-${Date.now()}`;
    cy.loginTo("species");
    hubSetImages({ guid: original!.guid, prefer: imageId, hide: original!.hiddenImages }).then(
      (resp) => {
        if (resp.status === 200) changed = true;
        expect(
          resp.status,
          `bie-hub /externalSite/setImages as admin -> ${resp.status} (${NO_CREDENTIAL})`,
        ).to.eq(200);
      },
    );
    readTaxon(original!.guid).its("imageIdentifier").should("eq", imageId);
    listValuesFor(original!.guid).then((values) => {
      expect(
        values,
        "the image id is in a species list item for the taxon (image-lists.json). Missing = " +
          "the images import step drops the edit",
      ).to.include(imageId);
    });
  });

  it("an admin saves a preferred image from the image viewer (images-client-plugin)", () => {
    const imageId = `e2e-viewer-${Date.now()}`;
    cy.loginTo("species");
    cy.request({
      method: "POST",
      url: serviceUrl("species", "/imageClient/saveImageToSpeciesList"),
      form: true,
      body: { id: imageId, scientificName: TAXON_NAME },
      failOnStatusCode: false,
    }).then((resp) => {
      // The controller always answers 200; the outcome of the lists and bie-index calls is
      // in the body: {status, text}.
      const body = typeof resp.body === "string" ? JSON.parse(resp.body || "{}") : resp.body;
      if (body?.status >= 200 && body?.status < 300) changed = true;
      expect(
        body?.status,
        `bie-hub /imageClient/saveImageToSpeciesList -> ${resp.status} ` +
          `${JSON.stringify(body).slice(0, 300)}. It POSTs to lists /ws/speciesList/<bie-hub ` +
          "speciesList.preferredSpeciesListDruid> with speciesList.apiKey as a bare " +
          "Authorization header, then to bie-index /api/updateImages with bieService.apiKey",
      ).to.be.within(200, 202);
    });
    readTaxon(original!.guid).its("imageIdentifier").should("eq", imageId);
  });
});
