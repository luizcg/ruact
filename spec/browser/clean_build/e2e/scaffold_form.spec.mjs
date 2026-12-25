// Issue #105 (BUG-04) — the scaffold's form, compiled by the production build
// and served by the production server with Vite stopped, creates a post.
// ./run checks afterwards, in the production database, that it persisted.
//
// Issue #110 — a save that fails gives the form back: both form variants (the
// default one, Post's, and the `--shadcn` one, Note's) through a create and an
// update that get no response, a response lost after the server saved, a 503,
// a request the server rejects, and a validation failure.
import { expect, test } from "@playwright/test";

const title = process.env.POST_TITLE ?? "Built from a clean checkout";

test("the scaffold form persists a post from the production build", async ({ page }) => {
  const fromVite = [];
  const errors = [];
  page.on("request", (request) => {
    if (new URL(request.url()).port === "5173") fromVite.push(request.url());
  });
  page.on("pageerror", (error) => errors.push(error.message));

  await page.goto("/posts/new");
  await page.getByLabel("Title").fill(title);
  await page.getByLabel("Body").fill("No development boot, no manifest beforehand.");
  await page.getByRole("button", { name: "Create post" }).click();

  // The controller redirects to the post: the runtime follows the $redirect.
  await expect(page).toHaveURL(/\/posts\/\d+$/);
  await expect(page.getByText(title)).toBeVisible();

  await page.goto("/posts");
  await expect(page.getByRole("cell", { name: title })).toBeVisible();

  expect(fromVite, "requests to a Vite dev server").toEqual([]);
  expect(errors, "uncaught errors in the page").toEqual([]);
});

const variants = [
  { form: "default", singular: "post", plural: "posts" },
  { form: "shadcn", singular: "note", plural: "notes" },
];

let serial = 0;
const unique = (label) => `${label} ${Date.now()}-${++serial}`;

for (const v of variants) {
  test.describe(`the ${v.form} form (${v.singular}), issue #110`, () => {
    const createButton = (page) => page.getByRole("button", { name: `Create ${v.singular}` });
    const updateButton = (page) => page.getByRole("button", { name: `Update ${v.singular}` });
    const isCollection = (url) => url.pathname === `/${v.plural}`;
    const isMember = (url) => new RegExp(`^/${v.plural}/\\d+$`).test(url.pathname);

    // Every write the page itself sends (not the ones a route handler makes).
    function trackWrites(page, method, matches) {
      const writes = [];
      page.on("request", (request) => {
        if (request.method() === method && matches(new URL(request.url()))) writes.push(request.url());
      });
      return writes;
    }

    function trackErrors(page) {
      const uncaught = [];
      const logged = [];
      page.on("pageerror", (error) => uncaught.push(error.message));
      page.on("console", (message) => {
        if (message.type() === "error") logged.push(message.text());
      });
      return { uncaught, logged };
    }

    // Only the page's write fails; its other requests go through.
    async function failWrites(page, method, matches, handler) {
      await page.route(matches, (route) => (route.request().method() === method ? handler(route) : route.fallback()));
    }

    async function fillNew(page, recordTitle, body) {
      await page.goto(`/${v.plural}/new`);
      await page.getByLabel("Title").fill(recordTitle);
      await page.getByLabel("Body").fill(body);
    }

    // The draft is there, and every control can be used again.
    async function expectDraft(page, recordTitle, body, button) {
      await expect(button).toBeEnabled();
      await expect(page.getByLabel("Title")).toBeEnabled();
      await expect(page.getByLabel("Body")).toBeEnabled();
      await expect(page.getByLabel("Title")).toHaveValue(recordTitle);
      await expect(page.getByLabel("Body")).toHaveValue(body);
    }

    async function expectListedOnce(page, recordTitle) {
      await page.goto(`/${v.plural}`);
      await expect(page.getByRole("cell", { name: recordTitle, exact: true })).toHaveCount(1);
    }

    async function create(page, recordTitle) {
      await fillNew(page, recordTitle, "Saved before the edit.");
      await createButton(page).click();
      await expect(page).toHaveURL(new RegExp(`/${v.plural}/\\d+$`));
      return new URL(page.url()).pathname;
    }

    test("a create that gets no response keeps the draft, says it may be saved, and is retried once", async ({ page }) => {
      const errors = trackErrors(page);
      const writes = trackWrites(page, "POST", isCollection);
      const recordTitle = unique("Offline");
      const body = "Typed before the network went away.";
      await fillNew(page, recordTitle, body);
      await failWrites(page, "POST", isCollection, (route) => route.abort("internetdisconnected"));

      await createButton(page).click();

      const alert = page.getByRole("alert");
      await expect(alert).toContainText(`the ${v.singular} may already be saved`);
      await expect(alert.getByRole("link", { name: `list of ${v.plural}` })).toHaveAttribute("href", `/${v.plural}`);
      await expect(createButton(page)).toHaveText(`Create ${v.singular}`);
      await expectDraft(page, recordTitle, body, createButton(page));
      // The raw error is for the developer: in the console, not on the page.
      await expect(alert).not.toContainText("Failed to fetch");
      expect(errors.logged.some((text) => text.includes("request failed")), "the error in the console").toBe(true);
      // The form waits for the user: it does not send the create again.
      await page.waitForTimeout(1000);
      expect(writes, "creates sent by the page").toHaveLength(1);

      await page.unrouteAll();
      await createButton(page).click();
      await expect(page).toHaveURL(new RegExp(`/${v.plural}/\\d+$`));
      expect(writes, "creates sent by the page").toHaveLength(2);
      await expectListedOnce(page, recordTitle);
      expect(errors.uncaught, "uncaught errors in the page").toEqual([]);
    });

    test("a create whose response is lost after the server saved it says it may be saved, and sends nothing more", async ({ page }) => {
      const errors = trackErrors(page);
      const writes = trackWrites(page, "POST", isCollection);
      const recordTitle = unique("Saved, answer lost");
      const body = "The server commits; the answer never arrives.";
      await fillNew(page, recordTitle, body);
      await failWrites(page, "POST", isCollection, async (route) => {
        await route.fetch();
        await route.abort("connectionreset");
      });

      await createButton(page).click();

      await expect(page.getByRole("alert")).toContainText(`the ${v.singular} may already be saved`);
      await expectDraft(page, recordTitle, body, createButton(page));
      await page.waitForTimeout(1000);
      expect(writes, "creates sent by the page").toHaveLength(1);
      // The link the message gives shows the record the server saved.
      await page.getByRole("link", { name: `list of ${v.plural}` }).click();
      await expect(page.getByRole("cell", { name: recordTitle, exact: true })).toHaveCount(1);
      expect(errors.uncaught, "uncaught errors in the page").toEqual([]);
    });

    test("a create answered 503 says it may be saved, with the status", async ({ page }) => {
      const recordTitle = unique("Busy");
      await fillNew(page, recordTitle, "The server is busy.");
      await failWrites(page, "POST", isCollection, (route) =>
        route.fulfill({ status: 503, contentType: "text/plain", body: "busy" }),
      );

      await createButton(page).click();

      const alert = page.getByRole("alert");
      await expect(alert).toContainText("503");
      await expect(alert).toContainText(`the ${v.singular} may already be saved`);
      await expectDraft(page, recordTitle, "The server is busy.", createButton(page));
    });

    test("a create the server rejects (an invalid CSRF token) says it was rejected, with the status", async ({ page }) => {
      const recordTitle = unique("Forged");
      const body = "Sent with a token the server refuses.";
      await fillNew(page, recordTitle, body);
      await page.evaluate(() => document.querySelector('meta[name="csrf-token"]').setAttribute("content", "invalid"));

      await createButton(page).click();

      const alert = page.getByRole("alert");
      await expect(alert).toContainText("rejected");
      await expect(alert).toContainText("403");
      await expect(alert).not.toContainText("may already be saved");
      await expectDraft(page, recordTitle, body, createButton(page));
      await page.goto(`/${v.plural}`);
      await expect(page.getByRole("cell", { name: recordTitle, exact: true })).toHaveCount(0);
    });

    test("an update that gets no response keeps the edit, says it may be saved, and is retried", async ({ page }) => {
      const errors = trackErrors(page);
      const path = await create(page, unique("Before the edit"));
      const writes = trackWrites(page, "PATCH", isMember);
      const edited = unique("Edited offline");
      await page.goto(`${path}/edit`);
      await page.getByLabel("Title").fill(edited);
      await failWrites(page, "PATCH", isMember, (route) => route.abort("internetdisconnected"));

      await updateButton(page).click();

      await expect(page.getByRole("alert")).toContainText("your changes may already be saved");
      await expect(updateButton(page)).toHaveText(`Update ${v.singular}`);
      await expectDraft(page, edited, "Saved before the edit.", updateButton(page));
      await page.waitForTimeout(1000);
      expect(writes, "updates sent by the page").toHaveLength(1);

      await page.unrouteAll();
      await updateButton(page).click();
      await expect(page).toHaveURL(new RegExp(`${path}$`));
      await expect(page.getByText(edited)).toBeVisible();
      expect(errors.uncaught, "uncaught errors in the page").toEqual([]);
    });

    test("a validation failure after a failed request clears its message and shows the field's error", async ({ page }) => {
      const recordTitle = unique("Valid at last");
      const body = "Kept through every attempt.";
      await fillNew(page, recordTitle, body);
      await failWrites(page, "POST", isCollection, (route) => route.abort("internetdisconnected"));
      await createButton(page).click();
      await expect(page.getByRole("alert")).toBeVisible();
      await page.unrouteAll();

      await page.getByLabel("Title").fill("");
      await createButton(page).click();

      await expect(page.getByText("can't be blank")).toBeVisible();
      await expect(page.getByRole("alert")).toHaveCount(0);
      await expectDraft(page, "", body, createButton(page));

      await page.getByLabel("Title").fill(recordTitle);
      await createButton(page).click();
      await expect(page).toHaveURL(new RegExp(`/${v.plural}/\\d+$`));
      await expectListedOnce(page, recordTitle);
    });
  });
}
