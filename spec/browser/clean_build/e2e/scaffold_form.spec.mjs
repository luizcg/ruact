// Issue #105 (BUG-04) — the scaffold's form, compiled by the production build
// and served by the production server with Vite stopped, creates a post.
// ./run checks afterwards, in the production database, that it persisted.
//
// Issue #110 — a save that fails gives the form back: both form variants (the
// default one, Post's, and the `--shadcn` one, Note's) through a create and an
// update that get no response, a response lost after the server saved, a 503,
// a 2xx that is not JSON, a request the server rejects, and a validation
// failure; and a scaffold of each variant whose columns are named like the
// form's own state (Incident's and Outage's), through a failed save.
//
// Issue #114 — a validation message, in both variants: on a line of its own,
// apart from the label and the control; tied to its field and the field marked
// invalid, as Chromium's accessibility tree reports them; cleared when the
// field passes; and, for a required `belongs_to`, shown at the association's
// field (Entry's default form, Review's `--shadcn` one).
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
      const link = alert.getByRole("link", { name: `list of ${v.plural}` });
      await expect(link).toHaveAttribute("href", `/${v.plural}`);
      await expect(link).toHaveAttribute("target", "_blank");
      await expect(alert).toContainText("opens in a new tab");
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
      // The link the message gives opens the index in a new tab, which shows
      // the record the server saved; the form keeps the draft meanwhile.
      const [index] = await Promise.all([
        page.context().waitForEvent("page"),
        page.getByRole("link", { name: `list of ${v.plural}` }).click(),
      ]);
      await expect(index).toHaveURL(new RegExp(`/${v.plural}$`));
      await expect(index.getByRole("cell", { name: recordTitle, exact: true })).toHaveCount(1);
      await index.close();
      await expect(page).toHaveURL(new RegExp(`/${v.plural}/new$`));
      await expect(page.getByRole("alert")).toContainText(`the ${v.singular} may already be saved`);
      await expectDraft(page, recordTitle, body, createButton(page));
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

    test("a create answered 200 with a page that is not JSON (a proxy's) says it may be saved", async ({ page }) => {
      const errors = trackErrors(page);
      const recordTitle = unique("Captive portal");
      const body = "A proxy answers in the server's place.";
      await fillNew(page, recordTitle, body);
      await failWrites(page, "POST", isCollection, (route) =>
        route.fulfill({ status: 200, contentType: "text/html", body: "<html><body>Sign in to the Wi-Fi</body></html>" }),
      );

      await createButton(page).click();

      const alert = page.getByRole("alert");
      await expect(alert).toContainText("The server did not confirm the save");
      await expect(alert).toContainText(`the ${v.singular} may already be saved`);
      await expect(alert).not.toContainText("Sign in to the Wi-Fi");
      await expectDraft(page, recordTitle, body, createButton(page));
      expect(errors.uncaught, "uncaught errors in the page").toEqual([]);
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
      // A resent update does not duplicate a record: no list to check.
      await expect(page.getByRole("alert").getByRole("link")).toHaveCount(0);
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

// Issue #110 — a column becomes a state variable of the same camelCase name
// (`save_failure` → `saveFailure`). Incident (default form) and Outage
// (`--shadcn`) have columns named `failure`, `save_failure` and `console`: the
// production build compiled their forms, and a failed save is reported.
for (const v of [
  { form: "default", singular: "incident", plural: "incidents" },
  { form: "shadcn", singular: "outage", plural: "outages" },
]) {
  test(`the ${v.form} form with columns named failure, save_failure and console reports a failed save`, async ({ page }) => {
    const uncaught = [];
    page.on("pageerror", (error) => uncaught.push(error.message));
    await page.goto(`/${v.plural}/new`);
    await page.getByLabel("Failure", { exact: true }).fill("disk full");
    await page.getByLabel("Save failure").fill("retried twice");
    await page.getByLabel("Console", { exact: true }).fill("tty0");
    await page.route(`**/${v.plural}`, (route) =>
      route.request().method() === "POST" ? route.abort("internetdisconnected") : route.fallback(),
    );

    await page.getByRole("button", { name: `Create ${v.singular}` }).click();

    await expect(page.getByRole("alert")).toContainText(`the ${v.singular} may already be saved`);
    await expect(page.getByRole("button", { name: `Create ${v.singular}` })).toBeEnabled();
    await expect(page.getByLabel("Failure", { exact: true })).toHaveValue("disk full");
    await expect(page.getByLabel("Save failure")).toHaveValue("retried twice");
    await expect(page.getByLabel("Console", { exact: true })).toHaveValue("tty0");
    expect(uncaught, "uncaught errors in the page").toEqual([]);
  });
}

// Issue #114 — the node Chromium's accessibility tree holds for the control
// with this role and name: whether it is invalid, and its description (the
// text of what it is described by). null while there is not exactly one.
async function axField(page, role, name) {
  const cdp = await page.context().newCDPSession(page);
  try {
    const { nodes } = await cdp.send("Accessibility.getFullAXTree");
    const found = nodes.filter((node) => !node.ignored && node.role?.value === role && node.name?.value === name);
    if (found.length !== 1) return null;
    const invalid = found[0].properties?.find((property) => property.name === "invalid")?.value.value;
    return { invalid: invalid ?? "false", description: found[0].description?.value ?? "" };
  } finally {
    await cdp.detach();
  }
}

const invalid = (description) => ({ invalid: "true", description });
const valid = { invalid: "false", description: "" };

// The message's text is drawn below both the label and the control, not beside
// them. Its glyphs are measured, not its element's box: an inline element that
// starts with a line break begins on the line before its text. A message with
// no glyph drawn (hidden, or empty) fails: there is no line to measure.
async function expectOwnLine(page, message, label, control) {
  const [top, l, c] = await Promise.all([
    page.getByText(message, { exact: true }).evaluate((element) => {
      const walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT);
      const range = document.createRange();
      let top = Infinity;
      for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        range.selectNodeContents(node);
        for (const rect of range.getClientRects()) if (rect.width > 0) top = Math.min(top, rect.top);
      }
      return top;
    }),
    label.boundingBox(),
    control.boundingBox(),
  ]);
  expect(Number.isFinite(top), `"${message}" is drawn`).toBe(true);
  expect(top, `"${message}" below its label`).toBeGreaterThanOrEqual(l.y + l.height);
  expect(top, `"${message}" below its control`).toBeGreaterThanOrEqual(c.y + c.height);
}

for (const v of variants) {
  test.describe(`the ${v.form} form (${v.singular}), issue #114`, () => {
    const createButton = (page) => page.getByRole("button", { name: `Create ${v.singular}` });
    const isCreate = (response) =>
      response.request().method() === "POST" && new URL(response.url()).pathname === `/${v.plural}`;

    async function submit(page) {
      await Promise.all([page.waitForResponse(isCreate), createButton(page).click()]);
    }

    async function expectSaved(page, recordTitle, body) {
      await expect(page).toHaveURL(new RegExp(`/${v.plural}/\\d+$`));
      await page.goto(`${new URL(page.url()).pathname}/edit`);
      await expect(page.getByLabel("Title")).toHaveValue(recordTitle);
      await expect(page.getByLabel("Body")).toHaveValue(body);
    }

    test("a title Rails rejects is shown apart from its label, tied to the field and marked invalid, and the draft is saved once corrected", async ({ page }) => {
      const uncaught = [];
      page.on("pageerror", (error) => uncaught.push(error.message));
      const body = unique("A body typed before the title");
      await page.goto(`/${v.plural}/new`);
      await page.getByLabel("Body").fill(body);

      await submit(page);

      await expect(page.getByText("Title can't be blank", { exact: true })).toBeVisible();
      // What the issue saw: the label's text and the message run together.
      expect(await page.locator("form").innerText()).not.toContain("TitleTitle");
      await expect(page.locator('label[for="title"]')).toHaveText("Title");
      await expectOwnLine(page, "Title can't be blank", page.locator('label[for="title"]'), page.getByLabel("Title"));
      await expect.poll(() => axField(page, "textbox", "Title")).toEqual(invalid("Title can't be blank"));
      await expect.poll(() => axField(page, "textbox", "Body")).toEqual(valid);
      await expect(page.getByLabel("Body")).toHaveValue(body);

      const recordTitle = unique("Titled at last");
      await page.getByLabel("Title").fill(recordTitle);
      await createButton(page).click();
      await expectSaved(page, recordTitle, body);
      expect(uncaught, "uncaught errors in the page").toEqual([]);
    });

    test("correcting one of two rejected fields clears its invalid state and keeps what was typed", async ({ page }) => {
      await page.goto(`/${v.plural}/new`);
      await submit(page);

      // Each field is described by its own message only.
      await expect.poll(() => axField(page, "textbox", "Title")).toEqual(invalid("Title can't be blank"));
      await expect.poll(() => axField(page, "textbox", "Body")).toEqual(invalid("Body can't be blank"));
      await expectOwnLine(page, "Body can't be blank", page.locator('label[for="body"]'), page.getByLabel("Body"));

      const recordTitle = unique("Corrected first");
      await page.getByLabel("Title").fill(recordTitle);
      await submit(page);

      await expect.poll(() => axField(page, "textbox", "Body")).toEqual(invalid("Body can't be blank"));
      await expect.poll(() => axField(page, "textbox", "Title")).toEqual(valid);
      // No description in the tree could also be a reference to a missing
      // element: the control names none.
      await expect(page.getByLabel("Title")).not.toHaveAttribute("aria-describedby");
      await expect(page.getByText("Title can't be blank", { exact: true })).toHaveCount(0);
      await expect(page.getByLabel("Title")).toHaveValue(recordTitle);

      const body = "Typed after the title passed.";
      await page.getByLabel("Body").fill(body);
      await createButton(page).click();
      await expectSaved(page, recordTitle, body);
    });
  });
}

// Issue #114 — a required `belongs_to` reports on the association (`author`),
// not on the column the form sends (`author_id`): the message is shown at the
// association's field, in the default form (Entry's native <select>) and the
// `--shadcn` one (Review's <SelectTrigger>, a button on the local stand-in).
for (const v of [
  { form: "default", singular: "entry", plural: "entries", text: "Name", role: "combobox" },
  { form: "shadcn", singular: "review", plural: "reviews", text: "Title", role: "button" },
]) {
  test(`the ${v.form} form shows a required belongs_to's message at the association's field, issue #114`, async ({ page }) => {
    const uncaught = [];
    page.on("pageerror", (error) => uncaught.push(error.message));
    const createButton = page.getByRole("button", { name: `Create ${v.singular}` });
    const isCreate = (response) =>
      response.request().method() === "POST" && new URL(response.url()).pathname === `/${v.plural}`;
    await page.goto(`/${v.plural}/new`);
    await page.getByLabel(v.text, { exact: true }).fill("Left without an author");

    await Promise.all([page.waitForResponse(isCreate), createButton.click()]);

    await expect(page.getByText("Author must exist", { exact: true })).toBeVisible();
    await expect.poll(() => axField(page, v.role, "Author")).toEqual(invalid("Author must exist"));
    await expectOwnLine(page, "Author must exist", page.locator('label[for="author_id"]'), page.locator("#author_id"));
    await expect(page.getByLabel(v.text, { exact: true })).toHaveValue("Left without an author");

    if (v.form === "default") {
      await expect.poll(() => axField(page, "combobox", "Post")).toEqual(invalid("Post must exist"));
      // Picking the author clears its field once the server accepts it; the
      // post, still empty, stays invalid.
      await page.getByLabel("Author").selectOption({ label: "Ada" });
      await Promise.all([page.waitForResponse(isCreate), createButton.click()]);
      await expect.poll(() => axField(page, "combobox", "Post")).toEqual(invalid("Post must exist"));
      await expect.poll(() => axField(page, "combobox", "Author")).toEqual(valid);
      await expect(page.locator("#author_id")).not.toHaveAttribute("aria-describedby");
      await expect(page.getByText("Author must exist", { exact: true })).toHaveCount(0);
      await expect(page.getByLabel("Name", { exact: true })).toHaveValue("Left without an author");
    }
    expect(uncaught, "uncaught errors in the page").toEqual([]);
  });
}
