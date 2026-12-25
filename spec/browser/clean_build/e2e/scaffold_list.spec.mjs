// Issue #111 — a failed search says so, in both list variants (the default
// one, Post's, and the `--shadcn` one, Note's), compiled by the production
// build and served by the production server: an alert and no rows when the
// first search fails or one fails after a success, nothing of an earlier
// search while a retry or the next term is in flight, "No … match" only for a
// search that succeeded, Retry sending the same term again, clearing the box
// returning to the server-rendered rows without the error, no alert naming a
// new term before its own search failed, and none of the server's message.
//
// Issue #112 — the list sends no blank search: none when the index opens, none
// for a term of spaces, none when the box is cleared, one request per term
// value, and the server-rendered rows (without the rows deleted in the page)
// while a term's first response is pending.
//
// Issue #113 — the index and a search that keeps the same records list them in
// one order, highest id first, and clearing the box returns to it with the
// records the search left out; a column sort applies over that order, rows with
// equal values keeping it.
import { expect, test } from "@playwright/test";

const variants = [
  { form: "default", singular: "post", plural: "posts", Plural: "Posts", dialog: "dialog" },
  { form: "shadcn", singular: "note", plural: "notes", Plural: "Notes", dialog: "alertdialog" },
];

let serial = 0;
const unique = () => `${Date.now().toString(36)}${++serial}`;

for (const v of variants) {
  test.describe(`the ${v.form} list (${v.plural}), issues #111, #112 and #113`, () => {
    const isSearch = (url) => url.pathname === `/q/search${v.Plural}`;
    const searchBox = (page) => page.getByRole("searchbox");
    const alert = (page) => page.getByRole("alert");
    const retryButton = (page) => page.getByRole("button", { name: "Retry" });
    const cell = (page, text) => page.getByRole("cell", { name: text, exact: true });
    const noMatch = (page) => page.getByText(`No ${v.plural} match`);

    // Creates a record through the form and returns its id.
    async function create(page, recordTitle, body = "A row for the search.") {
      await page.goto(`/${v.plural}/new`);
      await page.getByLabel("Title").fill(recordTitle);
      await page.getByLabel("Body").fill(body);
      await page.getByRole("button", { name: `Create ${v.singular}` }).click();
      await expect(page).toHaveURL(new RegExp(`/${v.plural}/\\d+$`));
      return Number(new URL(page.url()).pathname.split("/").pop());
    }

    // The ids the table lists, in order, keeping only `ids`: other cases
    // create rows too.
    async function idsListed(page, ids) {
      const listed = await page
        .locator("tbody tr")
        .evaluateAll((rows) => rows.map((row) => Number(row.querySelector("td")?.textContent?.trim())));
      return listed.filter((id) => ids.includes(id));
    }

    // Lets the page finish what the last input set off, then proves the
    // network saw it. React renders the input and runs its effects; a search
    // they send leaves within the next microtasks. Two frames and a task
    // later, the page requests a marker URL: Playwright reports a page's
    // requests in the order they were sent, so once the marker is seen, a
    // stray search sent before it has been counted too.
    async function letEffectsRun(page) {
      const marker = `/up?settle=${unique()}`;
      const seen = page.waitForRequest((request) => request.url().endsWith(marker));
      await page.evaluate(async (url) => {
        await new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => setTimeout(resolve, 0))));
        await fetch(url);
      }, marker);
      await seen;
    }

    // The index, rendered in the browser and with nothing left on the network.
    async function openIndex(page) {
      await page.goto(`/${v.plural}`);
      await expect(searchBox(page)).toBeVisible();
      await page.waitForLoadState("networkidle");
      await letEffectsRun(page);
    }

    // The term of every search the page sends from here on, in order.
    function trackAllSearches(page) {
      const terms = [];
      page.on("request", (request) => {
        const url = new URL(request.url());
        if (isSearch(url)) terms.push(url.searchParams.get("q") ?? "");
      });
      return terms;
    }

    // The searches the page sends for a term.
    function trackSearches(page, term) {
      const sent = [];
      page.on("request", (request) => {
        const url = new URL(request.url());
        if (isSearch(url) && url.searchParams.get("q") === term) sent.push(request.url());
      });
      return sent;
    }

    async function failSearches(page) {
      await page.route(isSearch, (route) => route.abort("internetdisconnected"));
    }

    // Searches wait at the network until `release()`.
    async function holdSearches(page) {
      let release;
      const gate = new Promise((resolve) => {
        release = resolve;
      });
      const held = [];
      await page.route(isSearch, async (route) => {
        held.push(route.request().url());
        await gate;
        await route.continue();
      });
      return { held, release };
    }

    // Every role="alert" node added to the page, or whose text or role changes,
    // from here on: one shown for a single render counts too. Read it with
    // `alertsSeen`.
    async function watchAlerts(page) {
      await page.evaluate(() => {
        const seen = [];
        window.__alertsSeen = seen;
        const note = (node) => {
          const element = node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement;
          if (!element) return;
          const alerts = [element.closest("[role=alert]"), ...element.querySelectorAll("[role=alert]")];
          for (const a of alerts) if (a) seen.push(a.textContent);
        };
        new MutationObserver((records) => {
          for (const r of records) {
            if (r.type === "childList") r.addedNodes.forEach(note);
            else note(r.target);
          }
        }).observe(document.body, {
          subtree: true,
          childList: true,
          characterData: true,
          attributes: true,
          attributeFilter: ["role"],
        });
      });
    }
    const alertsSeen = (page) => page.evaluate(() => window.__alertsSeen);

    async function expectFailed(page, term) {
      await expect(alert(page)).toContainText(`Could not load the ${v.plural} matching “${term}”`);
      await expect(retryButton(page)).toBeVisible();
      await expect(page.getByRole("table")).toHaveCount(0);
      await expect(noMatch(page)).toHaveCount(0);
    }

    test("the first search fails: an alert, no rows, no empty result", async ({ page }) => {
      const recordTitle = `Livro ${unique()}`;
      await create(page, recordTitle);
      await openIndex(page);
      await expect(cell(page, recordTitle)).toBeVisible();
      await failSearches(page);

      await searchBox(page).fill("xyz");

      await expectFailed(page, "xyz");
      await expect(cell(page, recordTitle)).toHaveCount(0);
    });

    test("a search fails after one that succeeded: the earlier rows are gone, and stay gone while the next term is in flight", async ({ page }) => {
      const token = unique();
      const alpha = `Alpha ${token}`;
      await create(page, alpha);
      await openIndex(page);

      await searchBox(page).fill(alpha);
      await expect(cell(page, alpha)).toBeVisible();
      await expect(page.getByRole("row")).toHaveCount(2); // the header and the match

      await failSearches(page);
      await searchBox(page).fill(`Beta ${token}`);
      await expectFailed(page, `Beta ${token}`);
      await expect(cell(page, alpha)).toHaveCount(0);

      await page.unrouteAll();
      await watchAlerts(page);
      const hold = await holdSearches(page);
      await searchBox(page).fill(`Gamma ${token}`);
      await expect.poll(() => hold.held.length).toBe(1);
      await expect(page.getByText("Searching…")).toBeVisible();
      await expect(alert(page)).toHaveCount(0);
      await expect(page.getByRole("table")).toHaveCount(0);
      await expect(noMatch(page)).toHaveCount(0);

      hold.release();
      await expect(noMatch(page)).toContainText(`No ${v.plural} match “Gamma ${token}”`);
      await expect(alert(page)).toHaveCount(0);
      await expect(page.getByRole("table")).toHaveCount(0);
      expect(await alertsSeen(page)).toEqual([]);
    });

    test("a term that matches nothing shows the empty result, without an error", async ({ page }) => {
      await openIndex(page);
      const term = `nothing-${unique()}`;

      await searchBox(page).fill(term);

      await expect(noMatch(page)).toContainText(`No ${v.plural} match “${term}”`);
      await expect(alert(page)).toHaveCount(0);
      await expect(retryButton(page)).toHaveCount(0);
      await expect(page.getByRole("table")).toHaveCount(0);
    });

    test("Retry sends the same term again: shown failing again, then in flight without rows, then the match", async ({ page }) => {
      const recordTitle = `Retry ${unique()}`;
      await create(page, recordTitle);
      await openIndex(page);
      const sent = trackSearches(page, recordTitle);
      await failSearches(page);

      await searchBox(page).fill(recordTitle);
      await expectFailed(page, recordTitle);
      expect(sent).toHaveLength(1);

      // Still unreachable: a second request, the same alert again.
      await retryButton(page).click();
      await expect.poll(() => sent.length).toBe(2);
      await expectFailed(page, recordTitle);

      await page.unrouteAll();
      const hold = await holdSearches(page);
      await retryButton(page).click();
      await expect.poll(() => sent.length).toBe(3);
      await expect(page.getByText("Searching…")).toBeVisible();
      await expect(alert(page)).toHaveCount(0);
      await expect(page.getByRole("table")).toHaveCount(0);

      hold.release();
      await expect(cell(page, recordTitle)).toBeVisible();
      await expect(page.getByRole("row")).toHaveCount(2);
      await expect(alert(page)).toHaveCount(0);
      expect(sent).toHaveLength(3);
      await expect(searchBox(page)).toHaveValue(recordTitle);
    });

    test("clearing a failed search returns to every row, without the error and without a search", async ({ page }) => {
      const recordTitle = `Clear ${unique()}`;
      await create(page, recordTitle);
      const terms = trackAllSearches(page);
      await openIndex(page);
      await failSearches(page);
      await searchBox(page).fill("zzz");
      await expectFailed(page, "zzz");

      // Searches still fail: the unfiltered view is the server-rendered rows,
      // and clearing the box asks for nothing.
      await searchBox(page).fill("");
      await letEffectsRun(page);

      await expect(cell(page, recordTitle)).toBeVisible();
      await expect(alert(page)).toHaveCount(0);
      await expect(retryButton(page)).toHaveCount(0);
      await expect(page.getByText(`No ${v.plural} yet`)).toHaveCount(0);
      expect(terms).toEqual(["zzz"]);
    });

    test("after a failed search and a clearing, typing a term while back online shows the server-rendered rows, never an alert", async ({ page }) => {
      const recordTitle = `Online ${unique()}`;
      await create(page, recordTitle);
      const terms = trackAllSearches(page);
      await openIndex(page);
      await failSearches(page);
      await searchBox(page).fill("xyz");
      await expectFailed(page, "xyz");
      await searchBox(page).fill("");
      await expect(cell(page, recordTitle)).toBeVisible();
      await expect(alert(page)).toHaveCount(0);

      await watchAlerts(page);
      await page.unrouteAll();
      const hold = await holdSearches(page);
      await searchBox(page).pressSequentially(recordTitle);
      await expect.poll(() => hold.held.length).toBeGreaterThan(0);
      await expect(page.getByText("Searching…")).toBeVisible();
      // The first response is pending: the rows the index rendered, not none.
      await expect(cell(page, recordTitle)).toBeVisible();

      hold.release();
      await expect(page.getByText("Searching…")).toHaveCount(0);
      await expect(cell(page, recordTitle)).toBeVisible();
      await expect(page.getByRole("row")).toHaveCount(2);
      expect(await alertsSeen(page)).toEqual([]);
      expect(terms.filter((term) => term.trim() === "")).toEqual([]);
    });

    test("a search answered with a 500 shows the generic alert, never the server's message", async ({ page }) => {
      const marker = `server-secret-${unique()}`;
      await openIndex(page);
      await page.route(isSearch, (route) =>
        route.fulfill({
          status: 500,
          contentType: "application/json",
          body: JSON.stringify({ error: marker, message: marker }),
        }),
      );

      await searchBox(page).fill("xyz");

      await expectFailed(page, "xyz");
      await expect(page.locator("body")).not.toContainText(marker);
      expect(await page.content()).not.toContain(marker);
    });

    test("a row deleted from the results stays deleted through a failed search and its clearing", async ({ page }) => {
      const token = unique();
      const kept = `Kept ${token}`;
      const deleted = `Deleted ${token}`;
      await create(page, kept);
      await create(page, deleted);
      await openIndex(page);

      await searchBox(page).fill(token);
      await expect(cell(page, kept)).toBeVisible();
      await expect(cell(page, deleted)).toBeVisible();
      await page.getByRole("row").filter({ hasText: deleted }).getByRole("button", { name: "Delete" }).first().click();
      await page.getByRole(v.dialog).getByRole("button", { name: "Delete" }).click();
      await expect(cell(page, deleted)).toHaveCount(0);
      await expect(cell(page, kept)).toBeVisible();
      await expect(alert(page)).toHaveCount(0);

      await failSearches(page);
      await searchBox(page).fill(`${token} again`);
      await expectFailed(page, `${token} again`);
      await expect(cell(page, kept)).toHaveCount(0);

      await searchBox(page).fill("");
      await expect(cell(page, kept)).toBeVisible();
      await expect(cell(page, deleted)).toHaveCount(0);
      await expect(alert(page)).toHaveCount(0);
    });

    // Issue #112 — no blank search.

    test("opening the index shows the server-rendered rows and sends no search", async ({ page }) => {
      const recordTitle = `Inline ${unique()}`;
      await create(page, recordTitle);
      const terms = trackAllSearches(page);

      await openIndex(page);

      await expect(cell(page, recordTitle)).toBeVisible();
      expect(terms).toEqual([]);
    });

    test("a term of spaces sends no search, also after a term", async ({ page }) => {
      const recordTitle = `Spaces ${unique()}`;
      await create(page, recordTitle);
      const terms = trackAllSearches(page);
      await openIndex(page);

      await searchBox(page).fill("   ");
      await letEffectsRun(page);
      await expect(cell(page, recordTitle)).toBeVisible();
      await expect(page.getByText("Searching…")).toHaveCount(0);
      await expect(noMatch(page)).toHaveCount(0);
      expect(terms).toEqual([]);

      await searchBox(page).fill(recordTitle);
      await expect(page.getByRole("row")).toHaveCount(2);
      await searchBox(page).fill("   ");
      await letEffectsRun(page);
      await expect(cell(page, recordTitle)).toBeVisible();
      await expect(page.getByText("Searching…")).toHaveCount(0);
      expect(terms).toEqual([recordTitle]);
    });

    test("a term sends one request per value, and the server-rendered rows stay with Searching… until it answers", async ({ page }) => {
      const token = unique();
      const match = `Match ${token}`;
      const other = `Other ${token}`;
      await create(page, match);
      await create(page, other);
      const terms = trackAllSearches(page);
      const hold = await holdSearches(page);
      await page.goto(`/${v.plural}`);
      await expect(cell(page, other)).toBeVisible();

      await searchBox(page).pressSequentially(`${match} `);
      await expect.poll(() => hold.held.length).toBeGreaterThan(0);
      await expect(page.getByText("Searching…")).toBeVisible();
      await expect(cell(page, match)).toBeVisible();
      await expect(cell(page, other)).toBeVisible();
      await expect(alert(page)).toHaveCount(0);
      await expect(noMatch(page)).toHaveCount(0);

      hold.release();
      await expect(cell(page, other)).toHaveCount(0);
      await expect(cell(page, match)).toBeVisible();
      await expect(page.getByRole("row")).toHaveCount(2);
      await expect(page.getByText("Searching…")).toHaveCount(0);

      // Each value the box held once, trimmed: never blank, never twice.
      expect(terms.length).toBeGreaterThan(0);
      expect(new Set(terms).size).toBe(terms.length);
      for (const term of terms) {
        expect(term).toBe(term.trim());
        expect(term).not.toBe("");
        expect(match.startsWith(term)).toBe(true);
      }
      expect(terms.at(-1)).toBe(match);
    });

    test("a row deleted from the server-rendered rows stays out after a search and its clearing, without a blank search", async ({ page }) => {
      const token = unique();
      const kept = `Kept ${token}`;
      const deleted = `Gone ${token}`;
      // Without the token: only the server-rendered rows show it, never the
      // result of a search for the token.
      const bystander = `Bystander ${[...token].reverse().join("")}z`;
      await create(page, kept);
      await create(page, deleted);
      await create(page, bystander);
      const terms = trackAllSearches(page);
      await openIndex(page);
      await expect(cell(page, bystander)).toBeVisible();

      await page.getByRole("row").filter({ hasText: deleted }).getByRole("button", { name: "Delete" }).first().click();
      await page.getByRole(v.dialog).getByRole("button", { name: "Delete" }).click();
      await expect(cell(page, deleted)).toHaveCount(0);
      await expect(cell(page, kept)).toBeVisible();

      // While the search is held: the server-rendered rows, without the deleted one.
      let hold = await holdSearches(page);
      await searchBox(page).fill(token);
      await expect.poll(() => hold.held.length).toBe(1);
      await expect(page.getByText("Searching…")).toBeVisible();
      await expect(cell(page, kept)).toBeVisible();
      await expect(cell(page, deleted)).toHaveCount(0);
      await expect(cell(page, bystander)).toBeVisible();
      hold.release();
      await expect(page.getByText("Searching…")).toHaveCount(0);
      await expect(page.getByRole("row")).toHaveCount(2); // the header and the match
      await expect(cell(page, kept)).toBeVisible();
      await expect(cell(page, deleted)).toHaveCount(0);
      await expect(cell(page, bystander)).toHaveCount(0);

      await searchBox(page).fill("");
      await letEffectsRun(page);
      await expect(cell(page, kept)).toBeVisible();
      await expect(cell(page, deleted)).toHaveCount(0);
      await expect(cell(page, bystander)).toBeVisible();
      expect(terms).toEqual([token]);

      // A search after the clearing starts again from those rows, still
      // without the deleted one, while it is held: the bystander shows, which
      // the token's earlier result did not hold.
      await page.unrouteAll();
      hold = await holdSearches(page);
      await searchBox(page).fill(kept);
      await expect.poll(() => hold.held.length).toBe(1);
      await expect(page.getByText("Searching…")).toBeVisible();
      await expect(cell(page, kept)).toBeVisible();
      await expect(cell(page, deleted)).toHaveCount(0);
      await expect(cell(page, bystander)).toBeVisible();
      hold.release();
      await expect(page.getByText("Searching…")).toHaveCount(0);
      await expect(page.getByRole("row")).toHaveCount(2);
      await expect(cell(page, kept)).toBeVisible();
      await expect(cell(page, bystander)).toHaveCount(0);
      expect(terms).toEqual([token, kept]);
    });

    // Issue #113 — one row order for the index and the search.

    // Searches for `term` and waits for its response: `count` rows, no
    // "Searching…".
    async function searchFor(page, term, count) {
      await searchBox(page).fill(term);
      await expect(page.getByText("Searching…")).toHaveCount(0);
      await expect(page.getByRole("row")).toHaveCount(count + 1); // the header and the matches
    }

    async function clearSearch(page) {
      await searchBox(page).fill("");
      await letEffectsRun(page);
      await expect(page.getByText("Searching…")).toHaveCount(0);
    }

    // A record no search term of these cases matches (each term ends with the
    // digits of `unique()`; this text has none): listed on opening the index and
    // after clearing, never while searching.
    const createOutsider = (page) => create(page, "Outside the search", "No term here.");

    test("opening the index, a search keeping the same records and its clearing list them highest id first", async ({ page }) => {
      const token = unique();
      const first = await create(page, `Café ${token}`, `Primeira nota ${token}`);
      const second = await create(page, `Livro ${token}`, `Segunda nota ${token}`);
      const outsider = await createOutsider(page);
      const ids = [first, second, outsider];
      expect(second).toBeGreaterThan(first);
      expect(outsider).toBeGreaterThan(second);

      await openIndex(page);
      await expect.poll(() => idsListed(page, ids)).toEqual([outsider, second, first]);

      await searchFor(page, `nota ${token}`, 2);
      expect(await idsListed(page, ids)).toEqual([second, first]);

      await clearSearch(page);
      await expect.poll(() => idsListed(page, ids)).toEqual([outsider, second, first]);
    });

    test("a column sort applies over the default order through a search and its clearing, ties highest id first", async ({ page }) => {
      const token = unique();
      // Created out of title order, two with the same title.
      const betaFirst = await create(page, `Beta ${token}`, "The first beta.");
      const alpha = await create(page, `Alpha ${token}`, "The alpha.");
      const betaSecond = await create(page, `Beta ${token}`, "The second beta.");
      const outsider = await createOutsider(page);
      const ids = [betaFirst, alpha, betaSecond, outsider];
      const without = (list) => list.filter((id) => id !== outsider);
      const sortByTitle = () => page.getByRole("button", { name: "Title", exact: true }).click();

      await openIndex(page);
      await expect.poll(() => idsListed(page, ids)).toEqual([outsider, betaSecond, alpha, betaFirst]);

      // "Outside the search" sorts after the "Beta" titles.
      await sortByTitle();
      const ascending = [alpha, betaSecond, betaFirst, outsider];
      await expect.poll(() => idsListed(page, ids)).toEqual(ascending);
      await searchFor(page, token, 3);
      expect(await idsListed(page, ids)).toEqual(without(ascending));
      await clearSearch(page);
      await expect.poll(() => idsListed(page, ids)).toEqual(ascending);

      await sortByTitle();
      const descending = [outsider, betaSecond, betaFirst, alpha];
      await expect.poll(() => idsListed(page, ids)).toEqual(descending);
      await searchFor(page, token, 3);
      expect(await idsListed(page, ids)).toEqual(without(descending));
      await clearSearch(page);
      await expect.poll(() => idsListed(page, ids)).toEqual(descending);
    });
  });
}
