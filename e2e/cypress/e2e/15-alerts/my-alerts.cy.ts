import { serviceUrl, hasService } from "../../support/services";
import { authTestsEnabled } from "../../support/checks";

// Subscribing to and unsubscribing from an alert, as the admin, in alerts (5.3.1).
//
// The alerts app keeps its own user table, filled from the OIDC session: /ws/getUserAlerts
// creates the row for the logged-in user and answers their alert configuration (the queries
// they can switch on, disabledQueries, and the ones they have, enabledQueries).
//
// For an admin, NotificationController.getUser() takes the user from params.userId instead
// of the session, so the admin actions (/admin/user/addMyAlert/<query>, deleteMyAlert) need
// the admin's own userId passed explicitly; without it they answer 404 "Unrecognised user".
// That is the app's behaviour, not a configuration gap.
//
// Restores what it changed: the query is switched off again at the end (and in after(), if
// the test failed half way).
describe("Alerts: the admin subscribes to an alert and unsubscribes again", () => {
  let userId: string | undefined;
  let queryId: number | undefined;
  let subscribed = false;

  type AlertsConfig = {
    user?: { userId?: string };
    disabledQueries?: Array<{ id: number }>;
    enabledQueries?: Array<{ id: number }>;
  };

  before(function () {
    if (!authTestsEnabled() || !hasService("alerts")) {
      this.skip();
    }
  });

  after(() => {
    if (!subscribed || !userId || !queryId) {
      return;
    }
    cy.loginTo("alerts", "/admin");
    cy.request({
      url: serviceUrl("alerts", `/admin/user/deleteMyAlert/${queryId}`),
      qs: { userId },
      failOnStatusCode: false,
    });
  });

  function config(): Cypress.Chainable<AlertsConfig> {
    return cy.request(serviceUrl("alerts", "/ws/getUserAlerts")).its("body");
  }

  it("switches an alert on, sees it among the admin's alerts, and switches it off", () => {
    cy.loginTo("alerts", "/admin");
    config().then((cfg) => {
      userId = cfg.user?.userId;
      queryId = cfg.disabledQueries?.[0]?.id;
      expect(userId, "the alerts app knows the logged-in admin (user row from the session)")
        .to.be.a("string");
      expect(queryId, "a query the admin is not subscribed to").to.be.a("number");
    });

    cy.then(() =>
      cy.request({
        url: serviceUrl("alerts", `/admin/user/addMyAlert/${queryId}`),
        qs: { userId },
        failOnStatusCode: false,
      }),
    ).then((resp) => {
      if (resp.status === 200) subscribed = true;
      expect(resp.status, `addMyAlert -> ${resp.status} ${JSON.stringify(resp.body).slice(0, 200)}`)
        .to.eq(200);
    });
    config().then((cfg) => {
      expect(cfg.enabledQueries?.map((q) => q.id), "the admin's alerts now include it")
        .to.include(queryId);
    });

    cy.then(() =>
      cy.request({
        url: serviceUrl("alerts", `/admin/user/deleteMyAlert/${queryId}`),
        qs: { userId },
        failOnStatusCode: false,
      }),
    ).then((resp) => {
      expect(resp.status, `deleteMyAlert -> ${resp.status}`).to.eq(200);
      subscribed = false;
    });
    config().then((cfg) => {
      expect(cfg.enabledQueries?.map((q) => q.id) ?? [], "and no longer after unsubscribing")
        .not.to.include(queryId);
    });
  });
});
