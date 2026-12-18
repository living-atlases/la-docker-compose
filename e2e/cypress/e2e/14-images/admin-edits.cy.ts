import { serviceUrl, hasService } from "../../support/services";
import { authTestsEnabled } from "../../support/checks";

// Admin and logged-in writes in image-service (4.1.0), and the "like" button of the species
// hub, which writes into image-service from bie-hub.
//
// The fixture is an image this spec uploads itself (the CI index holds none, and touching
// someone else's would mix their likes and tags with ours): a fixed 8x8 PNG through the
// admin upload form (/admin/storeImage, AdminController, @AlaSecured ROLE_ADMIN or
// ROLE_IMAGE_ADMIN). Re-uploading the same bytes undeletes the same image (matched by MD5),
// so the sequence repeats on every run.
//
// What is session-only and what is not:
//   - /ws/tag, /ws/tag/<tag>/image/<image> (attach/detach) and /ws/tag/<tag> (delete) are
//     @SSO: any logged-in user, no role. The *WS twins want an API key or a JWT with
//     image-service/write and answer 401 to a cookie, which is expected.
//   - bie-hub's like button (/imageClient/likeImage, images-client-plugin 1.2) posts to
//     image-service /ws/bulkAddUserMetadataToImage (@RequireApiKey) with NO credential, so
//     image-service answers 401 and bie-hub turns it into a 500. No scope fixes that: it
//     needs the plugin to send one (or bie-hub's address in image-service's IP allowlist,
//     property `security.ip.whitelist`, which ala-install writes under the wrong key,
//     `security.apikey.ip.whitelist`).
describe("Image service: admin upload, tags, metadata and the species hub's like button", () => {
  const stamp = Date.now();
  let imageId: string | undefined;
  let tagId: number | undefined;
  // Moving from the images origin to the species hub (the like test) makes Cypress reload the
  // spec, which resets every variable above. The image id is kept in a file between tests.
  const ID_FILE = "results/.e2e-image-id";

  before(function () {
    if (!authTestsEnabled() || !hasService("images")) {
      this.skip();
    }
  });

  beforeEach(() => {
    if (!imageId) {
      cy.exec(`cat ${ID_FILE} 2>/dev/null || true`, { log: false }).then((r) => {
        imageId = r.stdout.trim() || undefined;
      });
    }
  });

  after(() => {
    cy.exec(`cat ${ID_FILE} 2>/dev/null || true`, { log: false }).then((r) => {
      imageId = r.stdout.trim() || undefined;
    });
    cy.then(() => {
      if (!imageId) {
        return;
      }
      cleanUp();
    });
  });

  function cleanUp(): void {
    cy.loginTo("images", "/admin/dashboard");
    cy.request({
      url: serviceUrl("images", `/image/deleteImage/${imageId}`),
      failOnStatusCode: false,
    });
  }

  function imageInfo(extra: Record<string, string> = {}): Cypress.Chainable<Record<string, unknown>> {
    return cy
      .request({ url: serviceUrl("images", `/ws/image/${imageId}`), qs: extra })
      .its("body");
  }

  it("the admin uploads an image through the admin form", () => {
    imageId = undefined;
    cy.writeFile(ID_FILE, "");
    cy.loginTo("images", "/admin/dashboard");
    // The ALA admin pages load Bootstrap's JS before jQuery. Matched narrowly, as in
    // 6-lists/manage.cy.ts, so a real application error still fails the test. (Not imported
    // from support/commands: importing it into a spec registers the commands a second time.)
    cy.on("uncaught:exception", (err) => {
      const jqueryMissing =
        /(^|\s)(jQuery|\$) is not defined/.test(err.message) ||
        /Bootstrap's JavaScript requires jQuery/.test(err.message);
      return !jqueryMissing;
    });
    cy.visit(serviceUrl("images", "/admin/upload"));
    cy.get('form[action$="/admin/storeImage"]').within(() => {
      cy.get('input[name="title"]').type(`e2e image ${stamp}`);
      cy.get('input[name="image"]').selectFile("cypress/fixtures/e2e-image.png");
      cy.get('input[type="submit"]').click();
    });
    cy.location("search", { timeout: 30000 }).then((search) => {
      imageId = new URLSearchParams(search).get("newImageId") ?? undefined;
      expect(imageId, `storeImage redirected with ?newImageId= (got '${search}')`).to.be.a("string")
        .and.not.be.empty;
      cy.writeFile(ID_FILE, imageId!);
    });
    // imageId is only known once the redirect is read, so compare inside the callback.
    cy.then(() => imageInfo()).then((info) => {
      expect(info.imageIdentifier, "image-service answers the new image").to.eq(imageId);
    });
  });

  it("a logged-in user tags the image and the tag is on it", function () {
    if (!imageId) {
      this.skip();
    }
    cy.loginTo("images", "/admin/dashboard");
    cy.request({ url: serviceUrl("images", "/ws/tag"), qs: { tagPath: `e2e/${stamp}` } }).then((resp) => {
      const body = typeof resp.body === "string" ? JSON.parse(resp.body) : resp.body;
      expect(body?.success, `/ws/tag -> ${JSON.stringify(body)}`).to.eq(true);
      tagId = body.tagId;
    });
    cy.then(() =>
      cy.request({
        method: "PUT",
        url: serviceUrl("images", `/ws/tag/${tagId}/image/${imageId}`),
        failOnStatusCode: false,
      }),
    ).then((resp) => {
      expect(resp.status, `attach tag -> ${resp.status} ${JSON.stringify(resp.body).slice(0, 200)}`)
        .to.eq(200);
    });
    imageInfo({ includeTags: "true" }).then((info) => {
      expect(JSON.stringify(info.tags ?? []), "the image's tags").to.contain(String(stamp));
    });
    cy.then(() =>
      cy.request({
        method: "DELETE",
        url: serviceUrl("images", `/ws/tag/${tagId}/image/${imageId}`),
        failOnStatusCode: false,
      }),
    ).its("status").should("eq", 200);
    cy.then(() =>
      cy.request({ method: "DELETE", url: serviceUrl("images", `/ws/tag/${tagId}`), failOnStatusCode: false }),
    );
  });

  it("the admin likes the image from the species hub, and image-service records it", function () {
    if (!imageId || !hasService("species")) {
      this.skip();
    }
    cy.loginTo("species");
    cy.request({
      url: serviceUrl("species", "/imageClient/likeImage"),
      qs: { id: imageId },
      failOnStatusCode: false,
    }).then((resp) => {
      expect(
        resp.status,
        `bie-hub /imageClient/likeImage -> ${resp.status} ${JSON.stringify(resp.body).slice(0, 200)}. ` +
          "500 'An error occurred while saving metadata' = image-service refused " +
          "/ws/bulkAddUserMetadataToImage: images-client-plugin sends no credential",
      ).to.eq(200);
    });
    imageInfo({ includeMetadata: "true" }).then((info) => {
      expect(JSON.stringify(info), "a 'like' metadata entry on the image").to.match(/"like"/i);
    });
  });

  it("the admin deletes the image", function () {
    if (!imageId) {
      this.skip();
    }
    cy.loginTo("images", "/admin/dashboard");
    cy.request({ url: serviceUrl("images", `/image/deleteImage/${imageId}`), failOnStatusCode: false })
      .then((resp) => {
        const body = typeof resp.body === "string" ? JSON.parse(resp.body || "{}") : resp.body;
        expect(
          body?.success,
          `/image/deleteImage -> ${resp.status} ${JSON.stringify(body).slice(0, 200)} ` +
            "('Unable to obtain user details' = no remoteUser from the OIDC session; " +
            "'not authorised' = the admin's role did not arrive)",
        ).to.eq(true);
      });
  });
});
