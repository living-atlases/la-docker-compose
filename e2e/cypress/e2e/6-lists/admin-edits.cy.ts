import { serviceUrl } from "../../support/services";
import { authTestsEnabled, skipIfMissing } from "../../support/checks";
import { TEST_LIST_NAME } from "../../support/lists";

// The admin edits a species list's metadata in specieslist-webapp (5.3.0).
//
// The list is the one manage.cy.ts seeds (RUN_LISTS_SEED in the CI); without it there is
// nothing of ours to edit and the spec skips. The edit is the list page's "edit list info"
// form: POST /editor/editSpeciesList with the list's database id, allowed to the list owner
// or ROLE_ADMIN (localAuthService.isAdmin). The database id is not in the /ws answers; the
// list page carries it as data-id on its delete button.
//
// lists' /ws writes (createItem, deleteItem, saveList) want an API key or a JWT and answer
// 401 to a session cookie, which is expected; the form actions are what a browser uses.
//
// Restores the original description afterwards.
describe("Species list: the admin edits a list's description", () => {
  let druid: string | undefined;
  let listId: string | undefined;
  let original: string | undefined;

  before(function () {
    skipIfMissing("lists", this);
    if (!authTestsEnabled()) {
      this.skip();
    }
    cy.request(serviceUrl("lists", "/ws/speciesList?max=1000")).then((resp) => {
      const list = (resp.body?.lists ?? []).find(
        (l: { listName?: string }) => l.listName === TEST_LIST_NAME,
      );
      druid = list?.dataResourceUid;
      original = list?.description ?? "";
    });
  });

  beforeEach(function () {
    if (!druid) {
      this.skip();
    }
  });

  after(() => {
    if (!listId || original === undefined) {
      return;
    }
    cy.loginTo("lists", "/admin/speciesLists");
    cy.request({
      method: "POST",
      url: serviceUrl("lists", "/editor/editSpeciesList"),
      form: true,
      body: { id: listId, description: original },
      failOnStatusCode: false,
    });
  });

  it("saves a new description, and the webservice answers it", () => {
    cy.loginTo("lists", "/admin/speciesLists");
    cy.request(serviceUrl("lists", `/speciesListItem/list/${druid}`)).then((resp) => {
      listId = Cypress.$(String(resp.body)).find("#deleteSpeciesList").attr("data-id");
      expect(listId, "the list's database id (data-id of #deleteSpeciesList)").to.be.a("string");
    });

    const marker = `e2e admin-edits ${Date.now()}`;
    cy.then(() =>
      cy.request({
        method: "POST",
        url: serviceUrl("lists", "/editor/editSpeciesList"),
        form: true,
        body: { id: listId!, description: marker },
        failOnStatusCode: false,
      }),
    ).then((resp) => {
      expect(
        resp.status,
        `editSpeciesList -> ${resp.status} ${String(resp.body).slice(0, 200)} ` +
          "(403 'not authorised' = the admin's ROLE_ADMIN did not reach lists)",
      ).to.eq(200);
    });
    cy.request(serviceUrl("lists", `/ws/speciesList/${druid}`))
      .its("body")
      .then((body) => {
        // /ws/speciesList/<druid> answers the list itself; older builds wrap it in lists[].
        const list = body?.lists ? body.lists.find((l: { dataResourceUid?: string }) => l.dataResourceUid === druid) : body;
        expect(list?.description, "description read back").to.eq(marker);
      });
  });
});
