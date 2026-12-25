// Issue #116 — the paged lists, `--per-page=3`, in both variants (the default
// one, Article's, and the `--shadcn` one, Memo's), compiled by the production
// build and served by the production server: the index page holds the first
// page's records only, and no search response more than three rows; Next and
// Previous walk the index and a search, forward and back, every record once,
// highest id first; a row deleted on the first page or on a later one, of the
// index or of a search among other records, leaves the other records reachable
// once; a new term or a clearing goes back to the first page, sending no blank
// search; a failed page shows the alert and Retry of #111 and no rows, also
// while a retry, another page or a new term is in flight; a double click while
// a page loads moves one page; a column sort orders the page shown; a reload
// goes back to the first page.
//
// And the documentation's steps to leave a large column out of the list,
// applied by ./run to Brief (unpaged), Report (paged) and Bulletin (paged,
// `--shadcn`): the body is absent from the index and the search, present on
// show and edit. Issue #115 — and to Gazette (unpaged) and Journal (paged),
// whose body is the only column the search matches: a term answers no rows.
//
// Issue #115 — the list's row is defined once, in the query's row method: a
// field ./run added there for Card (unpaged) and Ticket (paged, `--shadcn`)
// reaches the index page and each search response.
import { execFileSync } from "node:child_process";
import { expect, test } from "@playwright/test";

const PER_PAGE = 3;

const variants = [
  { form: "default", model: "Article", plural: "articles", Plural: "Articles", dialog: "dialog" },
  { form: "shadcn", model: "Memo", plural: "memos", Plural: "Memos", dialog: "alertdialog" },
];

let serial = 0;
const unique = () => `${Date.now().toString(36)}${++serial}`;

// Ruby run in the app against the production database the server uses; the
// last line it prints is JSON.
function rails(code) {
  const out = execFileSync("bin/rails", ["runner", code], {
    cwd: process.env.APP_DIR,
    env: { ...process.env, RAILS_ENV: "production", SECRET_KEY_BASE: "0".repeat(128) },
    encoding: "utf8",
  });
  return JSON.parse(out.trim().split("\n").at(-1));
}

for (const v of variants) {
  test.describe(`the paged ${v.form} list (${v.plural}, ${PER_PAGE} a page), issue #116`, () => {
    const isSearch = (url) => url.pathname === `/q/search${v.Plural}`;
    const searchBox = (page) => page.getByRole("searchbox");
    const alert = (page) => page.getByRole("alert");
    const retryButton = (page) => page.getByRole("button", { name: "Retry" });
    const next = (page) => page.getByRole("button", { name: "Next", exact: true });
    const previous = (page) => page.getByRole("button", { name: "Previous", exact: true });
    const busy = (page) => page.getByText(/^(Loading|Searching)…$/);

    // Every search response's row count, checked after each case: at most a page.
    let responseRows;
    test.beforeEach(async ({ page }) => {
      responseRows = [];
      page.on("response", async (response) => {
        if (!isSearch(new URL(response.url())) || !response.ok()) return;
        try {
          responseRows.push((await response.json()).rows.length);
        } catch {
          // The page moved on before the body was read.
        }
      });
    });
    test.afterEach(() => {
      for (const count of responseRows) expect(count).toBeLessThanOrEqual(PER_PAGE);
    });

    // Removes every record and creates these, in order; returns their ids.
    function seed(records) {
      const literal = JSON.stringify(records);
      return rails(`${v.model}.delete_all
        ids = JSON.parse(${JSON.stringify(literal)}).map { |title, body| ${v.model}.create!(title: title, body: body).id }
        puts ids.to_json`);
    }

    // The ids of the rows shown, in order, once nothing loads.
    async function shown(page) {
      await expect(busy(page)).toHaveCount(0);
      return page
        .locator("tbody tr")
        .evaluateAll((rows) => rows.map((row) => Number(row.querySelector("td")?.textContent?.trim())));
    }

    // The cursor and term of every search the page sends from here on.
    function trackSearches(page) {
      const sent = [];
      page.on("request", (request) => {
        const url = new URL(request.url());
        if (isSearch(url)) sent.push({ q: url.searchParams.get("q"), cursor: url.searchParams.get("cursor") });
      });
      return sent;
    }

    // Lets the page finish what the last input set off, then proves the
    // network saw it (as in scaffold_list.spec.mjs): a request for a marker
    // URL, sent after two frames and a task, is reported after any search
    // the input sent.
    async function letEffectsRun(page) {
      const marker = `/up?settle=${unique()}`;
      const seen = page.waitForRequest((request) => request.url().endsWith(marker));
      await page.evaluate(async (url) => {
        await new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => setTimeout(resolve, 0))));
        await fetch(url);
      }, marker);
      await seen;
    }

    async function openIndex(page) {
      await page.goto(`/${v.plural}`);
      await expect(searchBox(page)).toBeVisible();
      await page.waitForLoadState("networkidle");
      await letEffectsRun(page);
    }

    // Clicks Next (or Previous) and waits for the page it asked for.
    async function go(page, button) {
      await button(page).click();
      await expect(busy(page)).toHaveCount(0);
      await expect(alert(page)).toHaveCount(0);
      return shown(page);
    }

    // Next until it is disabled: the ids of each page, the shown one first.
    async function walkForward(page) {
      const pages = [await shown(page)];
      while (await next(page).isEnabled()) pages.push(await go(page, next));
      return pages;
    }

    async function walkBack(page) {
      const pages = [await shown(page)];
      while (await previous(page).isEnabled()) pages.push(await go(page, previous));
      return pages;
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

    const failSearches = (page) => page.route(isSearch, (route) => route.abort("internetdisconnected"));

    async function deleteRow(page, id) {
      const row = page.locator("tbody tr").filter({ has: page.getByRole("link", { name: String(id), exact: true }) });
      await row.getByRole("button", { name: "Delete" }).first().click();
      await page.getByRole(v.dialog).getByRole("button", { name: "Delete" }).click();
      await expect(page.getByRole("link", { name: String(id), exact: true })).toHaveCount(0);
    }

    const records = (count, title) => Array.from({ length: count }, (_, n) => [`${title} ${n + 1}`, `Body ${n + 1}.`]);
    const pagesOf = (ids) => {
      const out = [];
      for (let i = 0; i < ids.length; i += PER_PAGE) out.push(ids.slice(i, i + PER_PAGE));
      return out;
    };

    test("the index sends a page, and Next and Previous walk every record once, highest id first", async ({ page }) => {
      const token = unique();
      const ids = seed(records(8, `Walk ${token}`)).reverse();

      // The index response itself: the first page's records, none of the others.
      const index = await page.request.get(`/${v.plural}`);
      expect(index.ok()).toBe(true);
      const html = await index.text();
      for (const n of [8, 7, 6]) expect(html).toContain(`Walk ${token} ${n}`);
      for (const n of [5, 4, 3, 2, 1]) expect(html).not.toContain(`Walk ${token} ${n}`);

      const sent = trackSearches(page);
      await openIndex(page);

      await expect(page.locator("tbody tr")).toHaveCount(PER_PAGE);
      await expect(previous(page)).toBeDisabled();
      expect(sent).toEqual([]); // the first page is server-rendered: no request

      const forward = await walkForward(page);
      expect(forward).toEqual(pagesOf(ids));
      // Each later page asked from the last id of the page before, as a string.
      expect(sent).toEqual([
        { q: "", cursor: String(ids[2]) },
        { q: "", cursor: String(ids[5]) },
      ]);
      await expect.poll(() => responseRows).toEqual([3, 2]);

      const back = await walkBack(page);
      expect(back).toEqual([...pagesOf(ids)].reverse());
      // Back on the first page: the server-rendered rows, without a request.
      expect(sent.slice(2)).toEqual([{ q: "", cursor: String(ids[2]) }]);
      await expect(previous(page)).toBeDisabled();
    });

    test("a search walks its own pages; a new term and a clearing go back to the first page without a blank search", async ({ page }) => {
      const token = unique();
      const matching = seed([...records(7, `Match ${token}`), ["Other", "Not this one."], ["Other", "Nor this."]]);
      const ids = matching.slice(0, 7).reverse();
      const others = matching.slice(7).reverse();
      const sent = trackSearches(page);
      await openIndex(page);

      await searchBox(page).fill(token);
      expect(await shown(page)).toEqual(ids.slice(0, 3));
      expect(await walkForward(page)).toEqual(pagesOf(ids));
      expect(sent.map((s) => s.cursor)).toEqual([null, String(ids[2]), String(ids[5])]);

      // And back: each page of the term from its own cursor, the first one
      // asked again (only a blank box has a server-rendered first page).
      expect(await walkBack(page)).toEqual([...pagesOf(ids)].reverse());
      expect(sent.slice(3)).toEqual([
        { q: token, cursor: String(ids[2]) },
        { q: token, cursor: null },
      ]);
      await expect(previous(page)).toBeDisabled();
      expect(await walkForward(page)).toEqual(pagesOf(ids));

      // On the last page: a new term goes back to its first page.
      await searchBox(page).fill(`${token} 1`); // "Match <token> 1" only
      expect(await shown(page)).toEqual([ids[6]]);
      expect(sent.at(-1)).toEqual({ q: `${token} 1`, cursor: null });
      await expect(previous(page)).toHaveCount(0); // a single page: no controls

      // Back to the term, to its second page, then spaces after it: the same
      // term, the same page.
      await searchBox(page).fill(token);
      expect(await shown(page)).toEqual(ids.slice(0, 3));
      expect(await go(page, next)).toEqual(ids.slice(3, 6));
      const before = sent.length;
      await searchBox(page).fill(`${token}   `);
      await letEffectsRun(page);
      expect(await shown(page)).toEqual(ids.slice(3, 6));
      expect(sent.length).toBe(before);

      // Clearing on a later page: the server-rendered first page, no request.
      await searchBox(page).fill("");
      await letEffectsRun(page);
      expect(await shown(page)).toEqual([...others, ...ids].slice(0, 3));
      await expect(previous(page)).toBeDisabled();
      expect(sent.length).toBe(before);
      expect(sent.filter((s) => s.q.trim() === "" && s.cursor === null)).toEqual([]);
    });

    test("a row deleted on a later page leaves the others reachable once, moving on and back", async ({ page }) => {
      const ids = seed(records(8, "Gap")).reverse();
      const deleted = ids[4]; // the middle of page 2
      const rest = ids.filter((id) => id !== deleted);
      await openIndex(page);

      expect(await go(page, next)).toEqual(ids.slice(3, 6));
      await deleteRow(page, deleted);
      expect(await shown(page)).toEqual([ids[3], ids[5]]);

      // On: page 3 starts after page 2's last row, as it was cut.
      expect(await go(page, next)).toEqual(ids.slice(6, 8));
      // And back: page 2 again from its own cursor, now with the row after it.
      expect(await go(page, previous)).toEqual(rest.slice(3, 6));
      expect(await go(page, previous)).toEqual(rest.slice(0, 3));
      expect((await walkForward(page)).flat()).toEqual(rest);
    });

    test("a row deleted on the first page: Next goes on after it, Previous comes back to the rows left", async ({ page }) => {
      const ids = seed(records(7, "First")).reverse();
      const sent = trackSearches(page);
      await openIndex(page);

      await deleteRow(page, ids[1]);
      expect(await shown(page)).toEqual([ids[0], ids[2]]);
      expect(await go(page, next)).toEqual(ids.slice(3, 6));
      expect(await go(page, previous)).toEqual([ids[0], ids[2]]);
      expect(sent).toEqual([{ q: "", cursor: String(ids[2]) }]);
      expect((await walkForward(page)).flat()).toEqual(ids.filter((id) => id !== ids[1]));
    });

    test("a search among other records: a match deleted on page 2 leaves every other match reachable once", async ({ page }) => {
      const token = unique();
      // Matches with other records between them: the search's pages hold
      // matches only, cut by the matches' ids.
      const seeded = [];
      for (let n = 1; n <= 8; n++) {
        seeded.push([`Match ${token} ${n}`, `Body ${n}.`]);
        if (n % 2 === 0) seeded.push([`Other ${n}`, "Not one of them."]);
      }
      const created = seed(seeded);
      const matches = created.filter((_, i) => seeded[i][0].startsWith("Match")).reverse();
      const deleted = matches[4]; // the middle of page 2
      const rest = matches.filter((id) => id !== deleted);
      await openIndex(page);

      await searchBox(page).fill(token);
      expect(await shown(page)).toEqual(matches.slice(0, 3));
      expect(await go(page, next)).toEqual(matches.slice(3, 6));
      await deleteRow(page, deleted);
      expect(await shown(page)).toEqual([matches[3], matches[5]]);

      // On from page 2, then back to the first page and the whole walk again:
      // every remaining match once, no other record.
      expect((await walkForward(page)).flat()).toEqual([matches[3], matches[5], ...matches.slice(6)]);
      await walkBack(page);
      await expect(previous(page)).toBeDisabled();
      const walked = (await walkForward(page)).flat();
      expect(walked).toEqual(rest);
      expect(new Set(walked).size).toBe(walked.length);
    });

    test("after a failed page, another page and a new term in flight show none of the stale rows", async ({ page }) => {
      const token = unique();
      const ids = seed([...records(8, "Stale"), [`Fresh ${token}`, "Found."]]).reverse(); // ids[0] is Fresh
      await openIndex(page);
      expect(await go(page, next)).toEqual(ids.slice(3, 6));

      await failSearches(page);
      await next(page).click();
      await expect(alert(page)).toBeVisible();
      await expect(page.getByRole("table")).toHaveCount(0);

      // Previous, held: page 2 again is in flight, and page 2's rows (the last
      // that arrived) stay hidden.
      await page.unrouteAll();
      const hold = await holdSearches(page);
      await previous(page).click();
      await expect.poll(() => hold.held.length).toBe(1);
      await expect(busy(page)).toBeVisible();
      await expect(alert(page)).toHaveCount(0);
      await expect(page.locator("tbody tr")).toHaveCount(0);

      // A new term while that page is held, itself held: still none of them.
      await searchBox(page).fill(token);
      await expect.poll(() => hold.held.length).toBe(2);
      await expect(busy(page)).toBeVisible();
      await expect(page.locator("tbody tr")).toHaveCount(0);
      for (const id of ids.slice(1)) {
        await expect(page.getByRole("link", { name: String(id), exact: true })).toHaveCount(0);
      }

      hold.release();
      expect(await shown(page)).toEqual([ids[0]]);
      await expect(alert(page)).toHaveCount(0);
    });

    test("a later page left empty by deletions says so and keeps Next and Previous", async ({ page }) => {
      const ids = seed(records(7, "Empty")).reverse();
      await openIndex(page);
      expect(await go(page, next)).toEqual(ids.slice(3, 6));

      for (const id of ids.slice(3, 6)) await deleteRow(page, id);

      await expect(page.getByText(`No ${v.plural} left on this page.`)).toBeVisible();
      await expect(page.getByText(`No ${v.plural} yet`)).toHaveCount(0);
      await expect(next(page)).toBeEnabled();
      await expect(previous(page)).toBeEnabled();
      expect(await go(page, next)).toEqual([ids[6]]);
      await expect(next(page)).toBeDisabled();
      expect(await go(page, previous)).toEqual([ids[6]]);
      expect(await go(page, previous)).toEqual(ids.slice(0, 3));
    });

    test("a failed page shows the alert and Retry and no rows, also while a retry or another page is in flight", async ({ page }) => {
      const ids = seed(records(8, "Fail")).reverse();
      await openIndex(page);

      // From the first page.
      await failSearches(page);
      await next(page).click();
      await expect(alert(page)).toHaveText(`Could not load the ${v.plural}.`);
      await expect(retryButton(page)).toBeVisible();
      await expect(page.getByRole("table")).toHaveCount(0);
      await expect(next(page)).toBeDisabled();
      await expect(previous(page)).toBeEnabled();
      // Previous: the server-rendered first page, without the error.
      expect(await go(page, previous)).toEqual(ids.slice(0, 3));

      // From page 2: the failure hides page 2's rows, through a held retry.
      await page.unrouteAll();
      expect(await go(page, next)).toEqual(ids.slice(3, 6));
      await failSearches(page);
      await next(page).click();
      await expect(alert(page)).toContainText(`Could not load the ${v.plural}`);
      await expect(page.getByRole("table")).toHaveCount(0);

      await page.unrouteAll();
      let hold = await holdSearches(page);
      await retryButton(page).click();
      await expect.poll(() => hold.held.length).toBe(1);
      await expect(busy(page)).toBeVisible();
      await expect(alert(page)).toHaveCount(0);
      await expect(page.getByRole("table")).toHaveCount(0);
      await expect(next(page)).toBeDisabled();
      hold.release();
      expect(await shown(page)).toEqual(ids.slice(6, 8));

      // Failed again, then Previous while held: still none of the stale rows.
      await page.unrouteAll();
      await failSearches(page);
      await previous(page).click();
      await expect(alert(page)).toBeVisible();
      await expect(page.getByRole("table")).toHaveCount(0);
      await page.unrouteAll();
      hold = await holdSearches(page);
      await retryButton(page).click();
      await expect.poll(() => hold.held.length).toBe(1);
      await expect(page.getByRole("table")).toHaveCount(0);
      await expect(alert(page)).toHaveCount(0);
      hold.release();
      expect(await shown(page)).toEqual(ids.slice(3, 6));
    });

    test("a failed page of a search names the term, and shows none of its rows", async ({ page }) => {
      const token = unique();
      const ids = seed(records(5, `Term ${token}`)).reverse();
      await openIndex(page);
      await searchBox(page).fill(token);
      expect(await shown(page)).toEqual(ids.slice(0, 3));

      await failSearches(page);
      await next(page).click();
      await expect(alert(page)).toHaveText(`Could not load the ${v.plural} matching “${token}”.`);
      await expect(page.getByRole("table")).toHaveCount(0);
      await page.unrouteAll();
      await retryButton(page).click();
      expect(await shown(page)).toEqual(ids.slice(3, 5));
    });

    test("a double click on Next or Previous while a page loads moves one page", async ({ page }) => {
      const ids = seed(records(9, "Double")).reverse();
      const sent = trackSearches(page);
      await openIndex(page);

      let hold = await holdSearches(page);
      await next(page).dblclick();
      await expect.poll(() => hold.held.length).toBe(1);
      // Still loading: both disabled, and a forced double click does nothing.
      await expect(next(page)).toBeDisabled();
      await expect(previous(page)).toBeDisabled();
      await next(page).dblclick({ force: true });
      await previous(page).dblclick({ force: true });
      hold.release();
      expect(await shown(page)).toEqual(ids.slice(3, 6));

      await page.unrouteAll();
      hold = await holdSearches(page);
      await next(page).dblclick();
      await expect.poll(() => hold.held.length).toBe(1);
      hold.release();
      expect(await shown(page)).toEqual(ids.slice(6, 9));

      await page.unrouteAll();
      hold = await holdSearches(page);
      await previous(page).dblclick();
      await expect.poll(() => hold.held.length).toBe(1);
      hold.release();
      expect(await shown(page)).toEqual(ids.slice(3, 6));
      expect(sent.map((s) => s.cursor)).toEqual([String(ids[2]), String(ids[5]), String(ids[2])]);
    });

    test("a column sort orders the page shown, and a reload goes back to the first page", async ({ page }) => {
      // Titles out of id order: each page's rows sort among themselves.
      const ids = seed([
        ["Kilo", "1"], ["Alpha", "2"], ["Mike", "3"], ["Echo", "4"], ["Zulu", "5"], ["Bravo", "6"], ["Lima", "7"],
      ]).reverse(); // Lima, Bravo, Zulu | Echo, Mike, Alpha | Kilo
      const [lima, bravo, zulu, echo, mike, alpha] = ids;
      await openIndex(page);
      expect(await go(page, next)).toEqual([echo, mike, alpha]);

      await page.getByRole("button", { name: "Title", exact: true }).click();
      expect(await shown(page)).toEqual([alpha, echo, mike]);
      expect(await go(page, previous)).toEqual([bravo, lima, zulu]);
      await page.getByRole("button", { name: "Title", exact: true }).click();
      expect(await shown(page)).toEqual([zulu, lima, bravo]);

      expect(await go(page, next)).toEqual([mike, echo, alpha]);
      await page.reload();
      await expect(searchBox(page)).toBeVisible();
      await page.waitForLoadState("networkidle");
      expect(await shown(page)).toEqual([lima, bravo, zulu]);
      await expect(previous(page)).toBeDisabled();
    });
  });
}

// The documentation's steps to leave a large column out of the list.
for (const resource of [
  { model: "Brief", plural: "briefs", Plural: "Briefs" },
  { model: "Report", plural: "reports", Plural: "Reports" },
  { model: "Bulletin", plural: "bulletins", Plural: "Bulletins" },
]) {
  test(`${resource.model}: the body left out of the index and the search, kept on show and edit (issue #116)`, async ({ page }) => {
    const token = unique();
    const body = `Large body ${token} `.repeat(50);
    const [id] = rails(`r = ${resource.model}.create!(title: "Brief ${token}", body: ${JSON.stringify(body)})
      puts [r.id].to_json`);

    const index = await page.request.get(`/${resource.plural}`);
    expect(index.ok()).toBe(true);
    const html = await index.text();
    expect(html).toContain(`Brief ${token}`);
    expect(html).not.toContain(`Large body ${token}`);

    await page.goto(`/${resource.plural}`);
    await expect(page.getByRole("cell", { name: `Brief ${token}`, exact: true })).toBeVisible();
    await expect(page.getByRole("button", { name: "Body", exact: true })).toHaveCount(0);
    const response = page.waitForResponse((r) => new URL(r.url()).pathname === `/q/search${resource.Plural}`);
    await page.getByRole("searchbox").fill(token);
    const json = await (await response).json();
    const rows = Array.isArray(json) ? json : json.rows;
    expect(rows.map((row) => row.id)).toEqual([id]);
    expect(Object.keys(rows[0])).not.toContain("body");
    expect(JSON.stringify(json)).not.toContain("Large body");

    await page.goto(`/${resource.plural}/${id}`);
    await expect(page.locator("body")).toContainText(`Large body ${token}`);
    await page.goto(`/${resource.plural}/${id}/edit`);
    await expect(page.getByLabel("Body")).toHaveValue(body);
  });
}

// The same steps when the body is the only column the search matches: the
// guide's branch in place of the match, so a term answers no rows.
for (const resource of [
  { model: "Gazette", plural: "gazettes", Plural: "Gazettes" },
  { model: "Journal", plural: "journals", Plural: "Journals" },
]) {
  test(`${resource.model}: the only searched column left out, a term answers no rows (issue #115)`, async ({ page }) => {
    const token = unique();
    const body = `Large body ${token} `.repeat(50);
    const [id] = rails(`r = ${resource.model}.create!(body: ${JSON.stringify(body)}, published: true)
      puts [r.id].to_json`);

    const index = await page.request.get(`/${resource.plural}`);
    expect(index.ok()).toBe(true);
    expect(await index.text()).not.toContain(`Large body ${token}`);

    await page.goto(`/${resource.plural}`);
    await expect(page.getByRole("button", { name: "Body", exact: true })).toHaveCount(0);
    const response = page.waitForResponse((r) => new URL(r.url()).pathname === `/q/search${resource.Plural}`);
    await page.getByRole("searchbox").fill(token);
    const answer = await response;
    expect(answer.ok()).toBe(true);
    const json = await answer.json();
    expect(Array.isArray(json) ? json : json.rows).toEqual([]);
    await expect(page.getByRole("alert")).toHaveCount(0);

    await page.goto(`/${resource.plural}/${id}`);
    await expect(page.locator("body")).toContainText(`Large body ${token}`);
  });
}

// One row definition: a field added to the query's row method.
for (const resource of [
  { model: "Card", plural: "cards", Plural: "Cards" },
  { model: "Ticket", plural: "tickets", Plural: "Tickets" },
]) {
  test(`${resource.model}: a field added to the row method reaches the index and the search (issue #115)`, async ({ page }) => {
    const token = unique();
    const [id] = rails(`r = ${resource.model}.create!(title: "Row ${token}", body: "Body ${token}")
      puts [r.id].to_json`);
    const shout = `ROW ${token.toUpperCase()}`;

    const index = await page.request.get(`/${resource.plural}`);
    expect(index.ok()).toBe(true);
    const html = await index.text();
    expect(html).toContain(`Row ${token}`);
    expect(html).toContain(shout);

    await page.goto(`/${resource.plural}`);
    await expect(page.getByRole("cell", { name: `Row ${token}`, exact: true })).toBeVisible();
    const response = page.waitForResponse((r) => new URL(r.url()).pathname === `/q/search${resource.Plural}`);
    await page.getByRole("searchbox").fill(token);
    const json = await (await response).json();
    const rows = Array.isArray(json) ? json : json.rows;
    expect(rows).toEqual([{ id, title: `Row ${token}`, body: `Body ${token}`, shout }]);
  });
}
