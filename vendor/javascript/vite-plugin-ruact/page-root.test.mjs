// @vitest-environment jsdom
//
// Issue #161 — the page on screen, across navigations. The page root and the
// real router run in jsdom; only `fetch` is stubbed. A page reached on another
// path starts from its own values, as after a full load (the native fields
// and client component state of the page it replaced are gone); a page of the
// same path (a redirect back, revalidate(), a query string, a 422 answered in
// place) keeps what is on screen, as before.
import { describe, it, expect, beforeEach, afterEach, vi } from "vitest";
import { act, Component, createElement as h, useEffect, useLayoutEffect, useState } from "react";
import { createRoot } from "react-dom/client";
import { setModuleRegistry } from "./runtime/flight-modules.js";
import { PageRoot } from "./runtime/page-root.js";
import { onCaughtError } from "./runtime/root-boundary.js";
import { openPage } from "./runtime/page-stream.js";

globalThis.IS_REACT_ACT_ENVIRONMENT = true;

// A client component that keeps the record it was given in state, as a form
// built in React does.
function Draft({ title }) {
  const [draft, setDraft] = useState(title);
  return h("input", { "data-draft": "", value: draft, onChange: (event) => setDraft(event.target.value) });
}

function Boom() {
  throw new Error("boom");
}

// Client components whose cleanup throws when the page they are on is left.
function EffectCleanupThrows() {
  useEffect(() => () => { throw new Error("cleanup failed"); }, []);
  return h("p", null, "effect");
}

function LayoutCleanupThrows() {
  useLayoutEffect(() => () => { throw new Error("cleanup failed"); }, []);
  return h("p", null, "layout effect");
}

class UnmountThrows extends Component {
  componentWillUnmount() { throw new Error("cleanup failed"); }
  render() { return h("p", null, "class"); }
}

setModuleRegistry({
  "/Draft.jsx": { Draft },
  "/Boom.jsx": { Boom },
  "/Cleanup.jsx": { EffectCleanupThrows, LayoutCleanupThrows, UnmountThrows },
});

// The edit page of a record, as the server writes it for an ERB `form_with`
// (the field's `value` becomes `defaultValue`) and a client component.
function editPage(id, title, { extra = [] } = {}) {
  const rows = [
    '1:I["/Draft.jsx",[],"Draft"]',
    `0:${JSON.stringify(["$", "main", null, { children: [
      ["$", "a", "next", { href: `/posts/${id === 1 ? 2 : 1}/edit`, children: "other post" }],
      ["$", "a", "search", { href: `/posts/${id}/edit?tab=history`, children: "history" }],
      ["$", "form", "form", { action: `/posts/${id}`, method: "post", children: [
        ["$", "input", "title", { name: "post[title]", defaultValue: title }],
        ["$", "button", "save", { type: "submit", "data-turbo-submits-with": "Saving...", children: "Save" }],
      ] }],
      ["$", "$L1", "draft", { title }],
      ...extra,
    ] }])}`,
  ];
  return `${rows.join("\n")}\n`;
}

function body(text) {
  return new ReadableStream({
    start(controller) {
      controller.enqueue(new TextEncoder().encode(text));
      controller.close();
    },
  });
}

function respond(text, { url, status = 200, redirected = false } = {}) {
  return {
    ok: status >= 200 && status < 300,
    status,
    statusText: String(status),
    url: url ? new URL(url, location.origin).href : "",
    redirected,
    headers: new Headers({ "content-type": "text/x-component" }),
    body: body(text),
  };
}

const redirectTo = (to) => respond(`0:{"redirectUrl":"${to}","redirectType":"push"}\n`);

let container;
let root;
let onUncaughtError;

// As the bootstrap mounts it; an error no boundary caught is recorded.
async function mount(path, text, { onBoundaryError = null } = {}) {
  history.replaceState(null, "", path);
  const tree = await openPage(body(text)).root;
  container = document.createElement("div");
  document.body.appendChild(container);
  onUncaughtError = vi.fn();
  root = createRoot(container, { onCaughtError, onUncaughtError });
  await act(async () => {
    root.render(h(PageRoot, { tree, onBoundaryError }));
  });
}

async function settle() {
  for (let i = 0; i < 10; i += 1) {
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  }
}

const title = () => container.querySelector('input[name="post[title]"]');
const draft = () => container.querySelector("input[data-draft]");

// What a user does to a field: the value changes, then React hears of it.
function type(input, value) {
  const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value").set;
  act(() => {
    setter.call(input, value);
    input.dispatchEvent(new Event("input", { bubbles: true }));
  });
}

async function follow(selector, scope = container) {
  await act(async () => {
    scope.querySelector(selector).dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true, button: 0 }));
  });
  await settle();
}

const form = () => container.querySelector("form");
const button = () => form().querySelector('button[type="submit"]');

// A click on the form's submit button.
async function save() {
  await act(async () => {
    form().requestSubmit(button());
  });
  await settle();
}

// A promise for `fetch` to return, answered later.
function deferred() {
  let resolve;
  const promise = new Promise((r) => { resolve = r; });
  return { promise, resolve };
}

// A `fetch` that answers when told, or fails as an aborted fetch does.
function pendingFetch() {
  const pending = {};
  pending.impl = (_url, { signal }) => new Promise((resolve, reject) => {
    pending.signal = signal;
    pending.answer = resolve;
    signal.addEventListener("abort", () => reject(new DOMException("aborted", "AbortError")));
  });
  return pending;
}

// Back or Forward, once the browser has moved.
async function traverse(step) {
  await act(async () => {
    const moved = new Promise((resolve) => window.addEventListener("popstate", resolve, { once: true }));
    step();
    await moved;
  });
}

beforeEach(() => {
  globalThis.fetch = vi.fn();
  vi.spyOn(window, "scrollTo").mockImplementation(() => {});
  vi.spyOn(console, "error").mockImplementation(() => {});
});

afterEach(() => {
  act(() => root.unmount());
  container.remove();
  vi.restoreAllMocks();
});

describe("a page on another path (Issue #161)", () => {
  it("shows the fields and component state of the record it links to", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    expect(title().value).toBe("Post 1");
    expect(draft().value).toBe("Post 1");

    fetch.mockResolvedValueOnce(respond(editPage(2, "Post 2"), { url: "/posts/2/edit" }));
    await follow('a[href="/posts/2/edit"]');

    expect(location.pathname).toBe("/posts/2/edit");
    expect(container.querySelector("form").getAttribute("action")).toBe("/posts/2");
    expect(title().value).toBe("Post 2");
    expect(draft().value).toBe("Post 2");
  });

  it("drops what was typed on the page it leaves", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    type(title(), "typed on post 1");
    type(draft(), "draft of post 1");

    fetch.mockResolvedValueOnce(respond(editPage(2, "Post 2"), { url: "/posts/2/edit" }));
    await follow('a[href="/posts/2/edit"]');

    expect(title().value).toBe("Post 2");
    expect(draft().value).toBe("Post 2");
  });

  it("starts the page a form redirects to from that page's values", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    type(title(), "Post 1, saved");

    fetch
      .mockResolvedValueOnce(redirectTo("/posts/2/edit"))
      .mockResolvedValueOnce(respond(editPage(2, "Post 2"), { url: "/posts/2/edit" }));
    await save();

    expect(location.pathname).toBe("/posts/2/edit");
    expect(title().value).toBe("Post 2");
    expect(draft().value).toBe("Post 2");
    // Issue #146 — the busy state of the form that was sent is not carried over.
    expect(container.querySelector("form").hasAttribute("aria-busy")).toBe(false);
    expect(container.querySelector("button").disabled).toBe(false);
    expect(container.querySelector("button").textContent).toBe("Save");
  });

  it("starts a page reached with Back from that page's values", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    fetch.mockResolvedValueOnce(respond(editPage(2, "Post 2"), { url: "/posts/2/edit" }));
    await follow('a[href="/posts/2/edit"]');
    type(title(), "typed on post 2");

    fetch.mockResolvedValueOnce(respond(editPage(1, "Post 1"), { url: "/posts/1/edit" }));
    await act(async () => {
      history.back();
      await new Promise((resolve) => window.addEventListener("popstate", resolve, { once: true }));
    });
    await settle();

    expect(location.pathname).toBe("/posts/1/edit");
    expect(title().value).toBe("Post 1");
    expect(draft().value).toBe("Post 1");
  });

  it("shows the page after one whose render failed", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1", { extra: [["$", "$L9", "boom", {}]] }).replace(
      "0:", '9:I["/Boom.jsx",[],"Boom"]\n0:',
    ));
    expect(container.querySelector("[data-ruact-error]")).not.toBeNull();

    // A link of the layout, outside the page.
    const nav = document.createElement("nav");
    nav.innerHTML = '<a href="/posts/2/edit">post 2</a>';
    document.body.appendChild(nav);
    fetch.mockResolvedValueOnce(respond(editPage(2, "Post 2"), { url: "/posts/2/edit" }));
    await follow('a[href="/posts/2/edit"]', nav);
    nav.remove();

    expect(container.querySelector("[data-ruact-error]")).toBeNull();
    expect(title().value).toBe("Post 2");
  });
});

describe("Back, then Forward before the page arrives (Issue #161)", () => {
  // The address goes back to the page on screen: the page Back asked for is no
  // longer wanted, and must not show under this page's address (saving would
  // write what was typed here into the other record).
  it("keeps the page on screen, under its own address, and the page Back asked for never shows", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    fetch.mockResolvedValueOnce(respond(editPage(2, "Post 2"), { url: "/posts/2/edit" }));
    await follow('a[href="/posts/2/edit"]');
    type(title(), "typed on post 2");

    const back = deferred();
    fetch.mockReturnValueOnce(back.promise);
    await traverse(() => history.back());
    expect(location.pathname).toBe("/posts/1/edit");
    await traverse(() => history.forward());
    expect(location.pathname).toBe("/posts/2/edit");

    back.resolve(respond(editPage(1, "Post 1"), { url: "/posts/1/edit" }));
    await settle();

    expect(fetch.mock.calls[1][1].signal.aborted).toBe(true);
    expect(form().getAttribute("action")).toBe("/posts/2");
    expect(title().value).toBe("typed on post 2");
    expect(draft().value).toBe("Post 2");

    // Back still leads to the page before.
    fetch.mockResolvedValueOnce(respond(editPage(1, "Post 1"), { url: "/posts/1/edit" }));
    await traverse(() => history.back());
    await settle();
    expect(location.pathname).toBe("/posts/1/edit");
    expect(form().getAttribute("action")).toBe("/posts/1");
    expect(title().value).toBe("Post 1");
  });

  // The page is keyed by where its tree came from, not by the address when it
  // arrives: post 1's tree shows as post 1's page, never in post 2's fields.
  it("shows a revalidate() started meanwhile as the page it fetched, not in the fields on screen", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    fetch.mockResolvedValueOnce(respond(editPage(2, "Post 2"), { url: "/posts/2/edit" }));
    await follow('a[href="/posts/2/edit"]');
    type(title(), "typed on post 2");
    type(draft(), "draft of post 2");

    const back = pendingFetch();
    fetch.mockImplementationOnce(back.impl);
    await traverse(() => history.back());
    const refresh = deferred();
    fetch.mockReturnValueOnce(refresh.promise);
    let revalidated;
    act(() => { revalidated = globalThis.__ruact_revalidate(); });
    expect(fetch.mock.calls[2][0]).toBe("/posts/1/edit");
    await traverse(() => history.forward());
    expect(location.pathname).toBe("/posts/2/edit");

    refresh.resolve(respond(editPage(1, "Post 1"), { url: "/posts/1/edit" }));
    await act(async () => { await revalidated; });
    await settle();

    expect(form().getAttribute("action")).toBe("/posts/1");
    expect(title().value).toBe("Post 1");
    expect(draft().value).toBe("Post 1");

    // It was shown under post 2's address: Back to post 1's fetches that page,
    // which is post 1's again and keeps what is on screen.
    type(title(), "typed on post 1");
    const field = title();
    fetch.mockResolvedValueOnce(respond(editPage(1, "Post 1"), { url: "/posts/1/edit" }));
    await traverse(() => history.back());
    await settle();
    expect(location.pathname).toBe("/posts/1/edit");
    expect(fetch).toHaveBeenCalledTimes(4);
    expect(fetch.mock.calls[3][0]).toBe("/posts/1/edit");
    expect(title()).toBe(field);
    expect(title().value).toBe("typed on post 1");
  });

  // The form on screen is post 2's: its 422 is post 2's page again, whatever
  // the address says by then.
  it("keeps the page on screen when its form is answered 422 in place while Back is pending", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    fetch.mockResolvedValueOnce(respond(editPage(2, "Post 2"), { url: "/posts/2/edit" }));
    await follow('a[href="/posts/2/edit"]');
    type(title(), "typed on post 2");
    type(draft(), "draft of post 2");
    const field = title();

    const back = pendingFetch();
    fetch.mockImplementationOnce(back.impl);
    await traverse(() => history.back());
    fetch.mockResolvedValueOnce(respond(editPage(2, "Post 2"), { url: "/posts/2", status: 422 }));
    await save();

    expect(back.signal.aborted).toBe(true);
    expect(form().getAttribute("action")).toBe("/posts/2");
    expect(title()).toBe(field);
    expect(title().value).toBe("typed on post 2");
    expect(draft().value).toBe("draft of post 2");

    // Forward to post 2's address: that page is on screen already.
    await traverse(() => history.forward());
    await settle();
    expect(location.pathname).toBe("/posts/2/edit");
    expect(fetch).toHaveBeenCalledTimes(3);
    expect(title()).toBe(field);
    expect(title().value).toBe("typed on post 2");
    expect(draft().value).toBe("draft of post 2");
  });
});

// The address stays, the page is another one: it starts from its own values.
describe("a page of another path shown under the same address (Issue #161)", () => {
  it("starts afresh when revalidate() is answered by a redirect to another path", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    type(title(), "typed on post 1");
    type(draft(), "draft of post 1");

    fetch.mockResolvedValueOnce(respond(editPage(2, "Post 2"), { url: "/posts/2/edit", redirected: true }));
    await act(async () => {
      await globalThis.__ruact_revalidate();
    });

    expect(location.pathname).toBe("/posts/1/edit");
    expect(form().getAttribute("action")).toBe("/posts/2");
    expect(title().value).toBe("Post 2");
    expect(draft().value).toBe("Post 2");
  });

  it("starts afresh when a save is answered with a redirect instruction of type replace", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    type(title(), "typed on post 1");
    type(draft(), "draft of post 1");

    fetch
      .mockResolvedValueOnce(respond('0:{"redirectUrl":"/posts/2/edit","redirectType":"replace"}\n'))
      .mockResolvedValueOnce(respond(editPage(2, "Post 2"), { url: "/posts/2/edit" }));
    await save();

    expect(form().getAttribute("action")).toBe("/posts/2");
    expect(title().value).toBe("Post 2");
    expect(draft().value).toBe("Post 2");
    expect(form().hasAttribute("aria-busy")).toBe(false);
  });
});

describe("a render error on the same path (Issue #161)", () => {
  it("is cleared when revalidate() brings the page again", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1", { extra: [["$", "$L9", "boom", {}]] }).replace(
      "0:", '9:I["/Boom.jsx",[],"Boom"]\n0:',
    ));
    expect(container.querySelector("[data-ruact-error]")).not.toBeNull();

    fetch.mockResolvedValueOnce(respond(editPage(1, "Post 1"), { url: "/posts/1/edit" }));
    await act(async () => {
      await globalThis.__ruact_revalidate();
    });

    expect(location.pathname).toBe("/posts/1/edit");
    expect(container.querySelector("[data-ruact-error]")).toBeNull();
    expect(title().value).toBe("Post 1");
  });
});

// The page being left is removed under the root's error boundary: an error its
// client components throw on the way out (an effect's cleanup,
// componentWillUnmount) is caught there, as any render error, and does not
// take the React root (and the router with it) down.
describe("a client component whose cleanup throws, on the page being left (Issue #161)", () => {
  function pageWith(name) {
    return editPage(1, "Post 1", { extra: [["$", "$L9", "cleanup", {}]] }).replace(
      "0:", `9:I["/Cleanup.jsx",[],"${name}"]\n0:`,
    );
  }

  it.each(["EffectCleanupThrows", "LayoutCleanupThrows", "UnmountThrows"])(
    "%s: the root stays, and the next navigation shows a whole page",
    async (name) => {
      await mount("/posts/1/edit", pageWith(name));
      fetch.mockResolvedValueOnce(respond(editPage(2, "Post 2"), { url: "/posts/2/edit" }));
      await follow('a[href="/posts/2/edit"]');

      expect(onUncaughtError).not.toHaveBeenCalled();
      expect(container.querySelector("[data-ruact-error]")?.textContent).toContain("cleanup failed");

      // A link of the layout, outside the page: the router is still there.
      const nav = document.createElement("nav");
      nav.innerHTML = '<a href="/posts/1/edit">post 1</a>';
      document.body.appendChild(nav);
      fetch.mockResolvedValueOnce(respond(editPage(1, "Post 1"), { url: "/posts/1/edit" }));
      await follow('a[href="/posts/1/edit"]', nav);
      nav.remove();

      expect(fetch).toHaveBeenCalledTimes(2);
      expect(location.pathname).toBe("/posts/1/edit");
      expect(container.querySelector("[data-ruact-error]")).toBeNull();
      expect(title().value).toBe("Post 1");
      expect(onUncaughtError).not.toHaveBeenCalled();
    },
  );
});

// Issue #146 — the form sent shows it is busy until its answer is on screen.
describe("the busy state of the form being saved (Issue #146)", () => {
  async function expectBusyWhileInFlight() {
    expect(form().getAttribute("aria-busy")).toBe("true");
    expect(button().disabled).toBe(true);
    expect(button().textContent).toBe("Saving...");
    // A second click, or Enter in a field: nothing more is sent.
    await act(async () => {
      form().requestSubmit(button());
      form().requestSubmit();
    });
    await settle();
    expect(fetch).toHaveBeenCalledTimes(1);
  }

  function expectIdle() {
    expect(form().hasAttribute("aria-busy")).toBe(false);
    expect(button().disabled).toBe(false);
    expect(button().textContent).toBe("Save");
  }

  it("holds while the request runs, and ends on the page a redirect leads to", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    const sent = button();
    const answer = deferred();
    fetch
      .mockReturnValueOnce(answer.promise)
      .mockResolvedValueOnce(respond(editPage(2, "Post 2"), { url: "/posts/2/edit" }));
    await save();
    await expectBusyWhileInFlight();

    answer.resolve(redirectTo("/posts/2/edit"));
    await settle();

    expect(location.pathname).toBe("/posts/2/edit");
    expect(form().getAttribute("action")).toBe("/posts/2");
    expectIdle();
    expect(sent.disabled).toBe(false);
    // The new page's form is sent as any other.
    fetch.mockResolvedValueOnce(respond(editPage(2, "Post 2"), { url: "/posts/2", status: 422 }));
    await save();
    expect(fetch).toHaveBeenCalledTimes(3);
  });

  it("holds while the request runs, and ends when a 422 answers in place", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    const sent = button();
    const answer = deferred();
    fetch.mockReturnValueOnce(answer.promise);
    await save();
    await expectBusyWhileInFlight();

    answer.resolve(respond(editPage(1, "Post 1"), { url: "/posts/1", status: 422 }));
    await settle();

    expect(location.pathname).toBe("/posts/1/edit");
    expect(button()).toBe(sent);
    expectIdle();
    fetch.mockResolvedValueOnce(respond(editPage(1, "Post 1"), { url: "/posts/1", status: 422 }));
    await save();
    expect(fetch).toHaveBeenCalledTimes(2);
  });
});

describe("a page that streams, on another path (Issue #161)", () => {
  // The edit page of post 2 with a <Suspense> whose content comes later.
  function streamingPage({ signal = null } = {}) {
    let controller;
    const stream = new ReadableStream({ start(c) { controller = c; } });
    // As a fetch's body: aborting the fetch cuts it.
    signal?.addEventListener("abort", () => controller.error(new DOMException("aborted", "AbortError")));
    const rows = editPage(2, "Post 2", { extra: [
      ["$", "$4", "late", { fallback: ["$", "p", null, { children: "loading" }], children:
        ["$", "$L3", null, { fallback: ["$", "p", null, { children: "loading" }], children: "$L5" }] }],
    ] }).replace("0:", '3:I["ruact:boundary",[],"SuspenseBoundary"]\n4:"$Sreact.suspense"\n0:');
    controller.enqueue(new TextEncoder().encode(rows));
    return {
      response: { ...respond("", { url: "/posts/2/edit" }), body: stream },
      finish() {
        controller.enqueue(new TextEncoder().encode('5:["$","p",null,{"children":"history of post 2"}]\n'));
        controller.close();
      },
      fail() {
        controller.enqueue(new TextEncoder().encode(
          '5:E{"digest":"ruact:suspense-timeout","name":"Error","message":"Suspense timeout exceeded","stack":[],"env":"Server"}\n',
        ));
        controller.close();
      },
    };
  }

  it("fills in the content that arrives after the page is on screen", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    type(title(), "typed on post 1");
    const page = streamingPage();
    fetch.mockResolvedValueOnce(page.response);
    await follow('a[href="/posts/2/edit"]');

    expect(title().value).toBe("Post 2");
    expect(container.textContent).toContain("loading");

    await act(async () => page.finish());
    await settle();
    expect(container.textContent).toContain("history of post 2");
    expect(container.textContent).not.toContain("loading");
    expect(title().value).toBe("Post 2");
  });

  // Story 19-1 — the bootstrap hands PageRoot the development overlay.
  it("hands a <Suspense> that failed to the onBoundaryError it was given", async () => {
    const onBoundaryError = vi.fn();
    await mount("/posts/1/edit", editPage(1, "Post 1"), { onBoundaryError });
    const page = streamingPage();
    fetch.mockResolvedValueOnce(page.response);
    await follow('a[href="/posts/2/edit"]');

    await act(async () => page.fail());
    await settle();

    expect(onBoundaryError).toHaveBeenCalledTimes(1);
    expect(onBoundaryError.mock.calls[0][0].message).toContain("Suspense timeout exceeded");
    expect(container.textContent).toContain("loading");
    expect(title().value).toBe("Post 2");
  });

  // Back cuts the stream of the page on screen; Forward before Back's page
  // arrives cancels Back, and the page is fetched again to fill its boundary.
  it("fills the content Back cut off when Forward cancels Back", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    fetch.mockImplementationOnce((_url, { signal }) => Promise.resolve(streamingPage({ signal }).response));
    await follow('a[href="/posts/2/edit"]');
    type(title(), "typed on post 2");
    expect(container.textContent).toContain("loading");

    const back = pendingFetch();
    const again = streamingPage();
    fetch.mockImplementationOnce(back.impl).mockResolvedValueOnce(again.response);
    await traverse(() => history.back());
    await traverse(() => history.forward());
    await settle();
    await act(async () => again.finish());
    await settle();

    expect(back.signal.aborted).toBe(true);
    expect(fetch.mock.calls.map((call) => call[0])).toEqual(["/posts/2/edit", "/posts/1/edit", "/posts/2/edit"]);
    expect(container.textContent).toContain("history of post 2");
    expect(container.textContent).not.toContain("loading");
    expect(title().value).toBe("typed on post 2");
  });

  it("shows only the newer page when a second navigation supersedes one in flight", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    let answerFirst;
    fetch
      .mockReturnValueOnce(new Promise((resolve) => { answerFirst = resolve; }))
      .mockResolvedValueOnce(respond(editPage(1, "Post 1, history"), { url: "/posts/1/edit?tab=history" }));
    type(title(), "typed");

    await follow('a[href="/posts/2/edit"]');
    await follow('a[href="/posts/1/edit?tab=history"]');
    answerFirst(respond(editPage(2, "Post 2"), { url: "/posts/2/edit" }));
    await settle();

    // The link to post 2 was superseded: the page is post 1's, as typed.
    expect(location.pathname + location.search).toBe("/posts/1/edit?tab=history");
    expect(title().value).toBe("typed");
  });
});

describe("a page on the same path, as before (Issue #161)", () => {
  it("keeps what was typed through revalidate(), and the focus", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    type(title(), "typed");
    type(draft(), "drafted");
    title().focus();
    const field = title();

    fetch.mockResolvedValueOnce(respond(editPage(1, "Post 1, elsewhere"), { url: "/posts/1/edit" }));
    await act(async () => {
      await globalThis.__ruact_revalidate();
    });

    expect(title()).toBe(field);
    expect(title().value).toBe("typed");
    expect(draft().value).toBe("drafted");
    expect(document.activeElement).toBe(field);
  });

  it("keeps the page through revalidate() on an address with a trailing slash", async () => {
    await mount("/posts/1/edit/", editPage(1, "Post 1"));
    type(title(), "typed");

    // Not redirected, a fetch answers from the URL it asked for.
    fetch.mockResolvedValueOnce(respond(editPage(1, "Post 1"), { url: "/posts/1/edit/" }));
    await act(async () => {
      await globalThis.__ruact_revalidate();
    });

    expect(fetch.mock.calls[0][0]).toBe("/posts/1/edit/");
    expect(location.pathname).toBe("/posts/1/edit/");
    expect(title().value).toBe("typed");
  });

  it("keeps what was typed when only the query string changes", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    type(title(), "typed");

    fetch.mockResolvedValueOnce(respond(editPage(1, "Post 1"), { url: "/posts/1/edit?tab=history" }));
    await follow('a[href="/posts/1/edit?tab=history"]');

    expect(location.search).toBe("?tab=history");
    expect(title().value).toBe("typed");
  });

  it("keeps what was typed when a save redirects back to the page", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    type(title(), "typed");
    type(draft(), "drafted");

    fetch.mockResolvedValueOnce(respond(editPage(1, "typed"), { url: "/posts/1/edit", redirected: true }));
    await save();

    expect(location.pathname).toBe("/posts/1/edit");
    expect(title().value).toBe("typed");
    expect(draft().value).toBe("drafted");
  });

  it("keeps what was typed when the server's redirect instruction leads back to the page", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    type(title(), "typed");
    type(draft(), "drafted");

    fetch
      .mockResolvedValueOnce(redirectTo("/posts/1/edit"))
      .mockResolvedValueOnce(respond(editPage(1, "typed"), { url: "/posts/1/edit" }));
    await save();

    expect(location.pathname).toBe("/posts/1/edit");
    expect(title().value).toBe("typed");
    expect(draft().value).toBe("drafted");
    expect(container.querySelector("form").hasAttribute("aria-busy")).toBe(false);
  });

  it("keeps what was typed when a 422 answers the save in place", async () => {
    await mount("/posts/1/edit", editPage(1, "Post 1"));
    type(title(), "");
    type(draft(), "drafted");
    const field = title();

    fetch.mockResolvedValueOnce(respond(editPage(1, "Post 1"), { url: "/posts/1", status: 422 }));
    await save();

    // The address stays the form's page: the POST URL is not one to go back to.
    expect(location.pathname).toBe("/posts/1/edit");
    expect(title()).toBe(field);
    expect(title().value).toBe("");
    expect(draft().value).toBe("drafted");
  });
});
