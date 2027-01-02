// Story 17.0f — the navigation boundary, from the router's side.
//
// ruact-router.js had no tests at all. It runs in a browser; this file runs in
// vitest's node environment with the smallest fakes of `document`, `window`,
// `location`, `history` and `HTMLFormElement` the router actually touches — no
// jsdom, which this package does not depend on. `fetch` is stubbed per test.
//
// What is pinned: a response the server marks `Ruact-Boundary: native` is handed
// to the browser (a full load, or a NATIVE form submit — the action never ran,
// so resubmitting is safe); a non-Flight response that escaped the server's
// classifier is never a silent no-op; and a Flight response still renders.

import { describe, it, expect, beforeEach, afterEach, vi } from "vitest";
import fs from "node:fs";
import path from "node:path";
import { setupRouter, teardownRouter } from "./runtime/ruact-router.js";
import { LEAVE_EVENT } from "./runtime/page-stream.js";

const ORIGIN = "http://localhost:3000";

function fakeLocation(path) {
  let url = new URL(path, ORIGIN);
  return {
    get href() { return url.href; },
    get origin() { return url.origin; },
    get pathname() { return url.pathname; },
    get search() { return url.search; },
    get hash() { return url.hash; },
    assign: vi.fn(),
    replace: vi.fn(),
    _set(next) { url = new URL(next, ORIGIN); },
  };
}

function installDom(path = "/products/1") {
  const listeners = { document: {}, window: {} };
  const on = (bucket) => (type, fn) => { (listeners[bucket][type] ||= []).push(fn); };
  const off = (bucket) => (type, fn) => {
    listeners[bucket][type] = (listeners[bucket][type] || []).filter((f) => f !== fn);
  };

  const metas = {};
  globalThis.document = {
    addEventListener: on("document"),
    removeEventListener: off("document"),
    querySelector: (selector) => {
      const name = selector.match(/meta\[name="([^"]+)"\]/)?.[1];
      return name && name in metas ? { content: metas[name] } : null;
    },
    createElement: (tag) => {
      const el = { tagName: tag.toUpperCase(), type: "", name: "", value: "", parent: null };
      el.remove = () => { if (el.parent) el.parent.children = el.parent.children.filter((c) => c !== el); };
      return el;
    },
  };
  globalThis.window = {
    addEventListener: on("window"),
    removeEventListener: off("window"),
    scrollTo: vi.fn(),
  };
  globalThis.location = fakeLocation(path);
  globalThis.history = { pushState: vi.fn((_s, _t, next) => globalThis.location._set(next)) };

  class FakeForm {
    constructor(attrs) {
      this.tagName = "FORM";
      this.attrs = { ...attrs };
      this.children = [];
    }
    getAttribute(name) { return name in this.attrs ? this.attrs[name] : null; }
    hasAttribute(name) { return name in this.attrs; }
    setAttribute(name, value) { this.attrs[name] = value; }
    removeAttribute(name) { delete this.attrs[name]; }
    appendChild(node) { node.parent = this; this.children.push(node); }
    querySelector(selector) {
      const name = selector.match(/\[name="([^"]+)"\]/)?.[1];
      return this.children.find((c) => c.name === name) ?? null;
    }
    get action() { return new URL(this.attrs.action ?? globalThis.location.href, ORIGIN).href; }
    submit() {}
  }
  globalThis.HTMLFormElement = FakeForm;
  globalThis.FormData = class { constructor() { this.entries = []; } forEach() {} };

  return { listeners, FakeForm, metas };
}

function flightBody(text) {
  return new ReadableStream({
    start(controller) {
      controller.enqueue(new TextEncoder().encode(text));
      controller.close();
    },
  });
}

function respond({ status = 200, contentType = "text/x-component", boundary = null, body = "", url = "" } = {}) {
  const headers = new Headers({ "content-type": contentType });
  if (boundary) headers.set("ruact-boundary", boundary);
  return { ok: status >= 200 && status < 300, status, statusText: String(status), url, headers, body: flightBody(body) };
}

const flush = () => new Promise((resolve) => setTimeout(resolve, 0));

async function settle() {
  for (let i = 0; i < 5; i += 1) await flush();
}

function anchor(href) {
  const el = {
    getAttribute: (name) => (name === "href" ? href : null),
    hasAttribute: () => false,
    target: "",
  };
  el.closest = () => el;
  return el;
}

function click(listeners, href) {
  const event = {
    defaultPrevented: false, metaKey: false, ctrlKey: false, shiftKey: false, altKey: false, button: 0,
    target: anchor(href),
    preventDefault() { this.defaultPrevented = true; },
  };
  listeners.document.click.forEach((fn) => fn(event));
  return event;
}

function submit(listeners, form, submitter = null) {
  const event = { defaultPrevented: false, target: form, submitter, preventDefault() { this.defaultPrevented = true; } };
  listeners.document.submit.forEach((fn) => fn(event));
  return event;
}

describe("ruact-router — the navigation boundary (Story 17.0f)", () => {
  let dom;
  let onNavigate;
  let onError;

  beforeEach(() => {
    dom = installDom();
    onNavigate = vi.fn();
    onError = vi.fn();
    globalThis.fetch = vi.fn();
    vi.spyOn(console, "error").mockImplementation(() => {});
    setupRouter({ onNavigate, moduleRegistry: {}, onError });
  });

  afterEach(() => {
    teardownRouter();
    vi.restoreAllMocks();
  });

  describe("a link the server marks Ruact-Boundary: native", () => {
    it("is handed to the browser as a full load — no render, no pushState", async () => {
      fetch.mockResolvedValue(respond({ contentType: "text/plain", boundary: "native", url: `${ORIGIN}/people/1` }));

      click(dom.listeners, "/people/1");
      await settle();

      expect(location.assign).toHaveBeenCalledWith(`${ORIGIN}/people/1`);
      expect(onNavigate).not.toHaveBeenCalled();
      expect(history.pushState).not.toHaveBeenCalled();
      expect(onError).not.toHaveBeenCalled();
    });

    // Back/forward: `assign` would push a NEW entry in the middle of the history
    // the user is walking through.
    it("uses location.replace when it came from popstate", async () => {
      fetch.mockResolvedValue(respond({ contentType: "text/plain", boundary: "native", url: `${ORIGIN}/people/1` }));
      location._set("/people/1");

      dom.listeners.window.popstate.forEach((fn) => fn({}));
      await settle();

      expect(location.replace).toHaveBeenCalledWith(`${ORIGIN}/people/1`);
      expect(location.assign).not.toHaveBeenCalled();
    });
  });

  describe("a non-Flight answer that escaped the server's classifier", () => {
    // The 2026-09-12 spike's S2: a Rails controller answers 200 text/html, the
    // line parser returns null for every HTML line, nothing renders, the URL does
    // not change, and nothing reports an error. A dead click.
    it("on a GET, becomes a full load instead of a dead click", async () => {
      fetch.mockResolvedValue(respond({ contentType: "text/html; charset=utf-8", body: "<h1>person</h1>\n", url: `${ORIGIN}/people/1` }));

      click(dom.listeners, "/people/1");
      await settle();

      expect(location.assign).toHaveBeenCalledWith(`${ORIGIN}/people/1`);
      expect(onNavigate).not.toHaveBeenCalled();
    });

    // The action already ran: resubmitting would run it twice. Say so instead.
    it("on a non-GET form, reports an error naming the form and the fix — never silent, never resubmitted", async () => {
      const form = new dom.FakeForm({ action: "/people", method: "post" });
      const nativeSubmit = vi.spyOn(HTMLFormElement.prototype, "submit");
      fetch.mockResolvedValue(respond({ status: 422, contentType: "text/html", body: "<p>invalid</p>" }));

      submit(dom.listeners, form);
      await settle();

      expect(onError).toHaveBeenCalledTimes(1);
      const message = onError.mock.calls[0][0].message;
      expect(message).toContain("POST /people");
      expect(message).toContain("422");
      expect(message).toContain('data-ruact="false"');
      expect(nativeSubmit).not.toHaveBeenCalled();
      expect(location.assign).not.toHaveBeenCalled();
    });
  });

  describe("a form the server marks Ruact-Boundary: native", () => {
    it("is submitted NATIVELY — the action never ran, so this is its one run", async () => {
      const form = new dom.FakeForm({ action: "/people", method: "post" });
      const nativeSubmit = vi.spyOn(HTMLFormElement.prototype, "submit");
      fetch.mockResolvedValue(respond({ contentType: "text/plain", boundary: "native" }));

      submit(dom.listeners, form);
      await settle();

      expect(nativeSubmit).toHaveBeenCalledTimes(1);
      expect(nativeSubmit.mock.contexts[0]).toBe(form);
      expect(fetch).toHaveBeenCalledTimes(1);
      expect(onError).not.toHaveBeenCalled();
    });

    // A native submit loses the submitter unless it is carried over: the
    // browser only includes `name=value` of the button that was clicked.
    it("carries the submitter's name/value and overrides DURING the submit, and takes them back after", async () => {
      const form = new dom.FakeForm({ action: "/people", method: "post" });
      const submitter = {
        name: "op", value: "archive",
        hasAttribute: (n) => ["formAction", "formMethod", "formaction", "formmethod", "formenctype"].includes(n),
        getAttribute: (n) => ({
          formAction: "/people/archive", formaction: "/people/archive",
          formMethod: "post", formmethod: "post", formenctype: "multipart/form-data",
        })[n] ?? null,
      };
      let during;
      vi.spyOn(HTMLFormElement.prototype, "submit").mockImplementation(function () {
        during = { action: this.getAttribute("action"), enctype: this.getAttribute("enctype"), fields: this.children.map((c) => [c.name, c.value]) };
      });
      fetch.mockResolvedValue(respond({ contentType: "text/plain", boundary: "native" }));

      submit(dom.listeners, form, submitter);
      await settle();

      expect(during).toEqual({ action: "/people/archive", enctype: "multipart/form-data", fields: [["op", "archive"]] });
      // Taken back: a page that survives the submit keeps its form as it was.
      expect(form.getAttribute("action")).toBe("/people");
      expect(form.hasAttribute("enctype")).toBe(false);
      expect(form.children).toEqual([]);
    });

    // Review round 1 — a form a React component rendered has no token field;
    // the router's fetch sent it as a header, a native submit cannot.
    it("adds the CSRF token from the meta tags when the form has no token field", async () => {
      dom.metas["csrf-param"] = "authenticity_token";
      dom.metas["csrf-token"] = "tok-123";
      const form = new dom.FakeForm({ action: "/people", method: "post" });
      let fields;
      vi.spyOn(HTMLFormElement.prototype, "submit").mockImplementation(function () {
        fields = this.children.map((c) => [c.name, c.value]);
      });
      fetch.mockResolvedValue(respond({ contentType: "text/plain", boundary: "native" }));

      submit(dom.listeners, form);
      await settle();

      expect(fields).toEqual([["authenticity_token", "tok-123"]]);
    });

    // Review round 1 — a native answer at the END of a redirect the fetch
    // followed means the action already ran. Resubmitting would run it twice.
    it("loads the redirect target instead of resubmitting when the fetch was redirected", async () => {
      const form = new dom.FakeForm({ action: "/people", method: "post" });
      const nativeSubmit = vi.spyOn(HTMLFormElement.prototype, "submit");
      fetch.mockResolvedValue({ ...respond({ contentType: "text/plain", boundary: "native", url: `${ORIGIN}/people/3` }), redirected: true });

      submit(dom.listeners, form);
      await settle();

      expect(nativeSubmit).not.toHaveBeenCalled();
      expect(location.assign).toHaveBeenCalledWith(`${ORIGIN}/people/3`);
    });
  });

  describe("review round 1 — errors stay errors", () => {
    // Review round 2 — the default app passes no onError: an error page kept
    // on the error path is a console line and a dead click. Load it, so the
    // user sees it; repeating a GET is harmless.
    it("loads a GET error page (500 HTML) in full so the user sees it", async () => {
      fetch.mockResolvedValue(respond({ status: 500, contentType: "text/html", body: "<h1>oops</h1>", url: `${ORIGIN}/products/9` }));

      click(dom.listeners, "/products/9");
      await settle();

      expect(location.assign).toHaveBeenCalledWith(`${ORIGIN}/products/9`);
    });

    it("rejects revalidate() when the server says the page is not ruact's", async () => {
      fetch.mockResolvedValue(respond({ contentType: "text/plain", boundary: "native" }));

      await expect(globalThis.__ruact_revalidate()).rejects.toThrow("is not a ruact page");
      expect(location.assign).not.toHaveBeenCalled();
    });

    it("rejects revalidate() on a non-Flight answer instead of reloading", async () => {
      fetch.mockResolvedValue(respond({ contentType: "text/html", body: "<h1>html</h1>" }));

      await expect(globalThis.__ruact_revalidate()).rejects.toThrow("did not answer with a ruact response");
      expect(location.assign).not.toHaveBeenCalled();
    });

    // A 403 is a CSRF rejection: the action did NOT run, and telling the
    // developer it did (and to add data-ruact="false") points the wrong way.
    it("does not call a 403 on a form 'not a ruact page'", async () => {
      const form = new dom.FakeForm({ action: "/people", method: "post" });
      fetch.mockResolvedValue(respond({ status: 403, contentType: "text/html", body: "forbidden" }));

      submit(dom.listeners, form);
      await settle();

      expect(onError.mock.calls[0][0].message).not.toContain("data-ruact");
      expect(onError.mock.calls[0][0].message).toContain("403");
    });

    // Fetch drops the #fragment from response.url.
    it("keeps the link's #fragment on a full load", async () => {
      fetch.mockResolvedValue(respond({ contentType: "text/plain", boundary: "native", url: `${ORIGIN}/docs/guide` }));

      click(dom.listeners, "/docs/guide#install");
      await settle();

      expect(location.assign).toHaveBeenCalledWith(`${ORIGIN}/docs/guide#install`);
    });
  });

  // Story 17.0i — `render :new, status: :unprocessable_entity` on a ruact page
  // answers Flight with a 422: the validation errors are the page's content,
  // not a transport failure.
  describe("a Flight answer with a 422", () => {
    const tree = '0:["$","p",null,{"children":"Title can\'t be blank"}]\n';

    it("renders a form's re-render and keeps the form's URL — the POST URL is not replayable", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      fetch.mockResolvedValue(respond({ status: 422, body: tree, url: `${ORIGIN}/posts` }));
      globalThis.location._set("/posts/new");

      submit(dom.listeners, form);
      await settle();

      expect(onNavigate).toHaveBeenCalledTimes(1);
      expect(onError).not.toHaveBeenCalled();
      expect(history.pushState).not.toHaveBeenCalled();
      expect(location.pathname).toBe("/posts/new");
    });

    it("renders a navigation's 422 too", async () => {
      fetch.mockResolvedValue(respond({ status: 422, body: tree, url: `${ORIGIN}/posts/new` }));

      click(dom.listeners, "/posts/new");
      await settle();

      expect(onNavigate).toHaveBeenCalledTimes(1);
      expect(onError).not.toHaveBeenCalled();
    });

    // Issue #161 — only a form's 422 is answered in place: a GET asked for
    // that page, which is another one.
    it("pushes a GET navigation's 422 and gives its path", async () => {
      fetch.mockResolvedValue(respond({ status: 422, body: tree, url: `${ORIGIN}/posts/new` }));

      click(dom.listeners, "/posts/new");
      await settle();

      expect(history.pushState).toHaveBeenCalledWith(null, "", "/posts/new");
      expect(onNavigate.mock.calls[0][1]).toEqual({ path: "/posts/new" });
    });

    it("resolves revalidate() — a 422 is content, not a failure", async () => {
      fetch.mockResolvedValue(respond({ status: 422, body: tree }));

      await expect(globalThis.__ruact_revalidate()).resolves.not.toThrow();
      expect(onNavigate).toHaveBeenCalledTimes(1);
    });

    // Review R1 — only a FLIGHT 422 is a page. Rails' own HTML 422 error page
    // (RecordInvalid) on a revalidate is a failure to report, as before.
    it("still rejects revalidate() on a 422 that is not Flight", async () => {
      fetch.mockResolvedValue(respond({ status: 422, contentType: "text/html", body: "<h1>Unprocessable</h1>" }));

      await expect(globalThis.__ruact_revalidate()).rejects.toThrow();
      expect(onNavigate).not.toHaveBeenCalled();
    });

    // Review R1 — a POST the fetch followed through a redirect ended on a GET:
    // that URL can be asked for again, and it is the page being shown.
    it("pushes the URL a form's redirect ended on", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      const response = respond({ status: 422, body: tree, url: `${ORIGIN}/drafts/9/edit` });
      response.redirected = true;
      fetch.mockResolvedValue(response);
      globalThis.location._set("/posts/new");

      submit(dom.listeners, form);
      await settle();

      expect(onNavigate).toHaveBeenCalledTimes(1);
      expect(history.pushState).toHaveBeenCalledWith(null, "", "/drafts/9/edit");
    });

    it("still rejects revalidate() on any other failing Flight status", async () => {
      for (const status of [404, 500]) {
        fetch.mockResolvedValue(respond({ status, body: tree }));
        await expect(globalThis.__ruact_revalidate()).rejects.toThrow(`Request failed: ${status}`);
      }
      expect(onNavigate).not.toHaveBeenCalled();
    });

    it("keeps every other non-2xx Flight answer on the error path", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      fetch.mockResolvedValue(respond({ status: 500, body: tree }));

      submit(dom.listeners, form);
      await settle();

      expect(onNavigate).not.toHaveBeenCalled();
      expect(onError).toHaveBeenCalledTimes(1);
      expect(onError.mock.calls[0][0].message).toContain("Request failed: 500");
    });
  });

  describe("a Flight answer", () => {
    // Issue #161 — the page root keys the page by the path of the URL its tree
    // came from.
    it("gives the path of the URL the tree came from", async () => {
      fetch.mockResolvedValue(respond({ body: '0:["$","h1",null,{"children":"hi"}]\n', url: `${ORIGIN}/products/2?tab=a#top` }));

      click(dom.listeners, "/products/2?tab=a#top");
      await settle();

      expect(onNavigate.mock.calls[0][1]).toEqual({ path: "/products/2" });
    });

    it("gives that path, not the address, when the address does not move", async () => {
      fetch.mockResolvedValue(respond({ body: '0:["$","h1",null,{"children":"all"}]\n', url: `${ORIGIN}/products?page=2` }));

      await globalThis.__ruact_revalidate();

      expect(location.pathname).toBe("/products/1");
      expect(onNavigate.mock.calls[0][1]).toEqual({ path: "/products" });
    });

    it("gives the path of the URL asked for when the answer has none", async () => {
      fetch.mockResolvedValue(respond({ body: '0:["$","h1",null,{"children":"hi"}]\n' }));

      await globalThis.__ruact_revalidate("/products/3?tab=a");

      expect(onNavigate.mock.calls[0][1]).toEqual({ path: "/products/3" });
    });

    // The page the form was on: it keeps the key of the page on screen.
    it("gives no path for a 422 answered in place", async () => {
      const form = new dom.FakeForm({ action: "/products", method: "post" });
      fetch.mockResolvedValue(respond({ status: 422, body: '0:["$","p",null,{"children":"no"}]\n', url: `${ORIGIN}/products` }));
      globalThis.location._set("/products/new");

      submit(dom.listeners, form);
      await settle();

      expect(onNavigate.mock.calls[0][1]).toEqual({});
    });

    it("gives the path of the page a 422 came from after a redirect", async () => {
      const form = new dom.FakeForm({ action: "/products", method: "post" });
      fetch.mockResolvedValue({
        ...respond({ status: 422, body: '0:["$","p",null,{"children":"no"}]\n', url: `${ORIGIN}/products/7/edit` }),
        redirected: true,
      });
      globalThis.location._set("/products/new");

      submit(dom.listeners, form);
      await settle();

      expect(onNavigate.mock.calls[0][1]).toEqual({ path: "/products/7/edit" });
    });

    it("still renders in place, as before", async () => {
      fetch.mockResolvedValue(respond({ body: '0:["$","h1",null,{"children":"hi"}]\n', url: `${ORIGIN}/products/2` }));

      click(dom.listeners, "/products/2");
      await settle();

      expect(onNavigate).toHaveBeenCalledTimes(1);
      expect(history.pushState).toHaveBeenCalled();
      expect(location.assign).not.toHaveBeenCalled();
    });
  });
});

// Story 17-0d — a navigation reads the same byte parser as the initial load.
// The stream is cut inside a `T` length, inside a multibyte code point and
// inside a text body; the page must still render with the exact text.
describe("ruact-router — long text in a streamed navigation (Story 17-0d)", () => {
  const FIXTURES = path.join(import.meta.dirname, "../../../spec/fixtures/flight");
  let dom;
  let onNavigate;
  let onError;

  beforeEach(() => {
    dom = installDom();
    onNavigate = vi.fn();
    onError = vi.fn();
    globalThis.fetch = vi.fn();
    vi.spyOn(console, "error").mockImplementation(() => {});
    setupRouter({ onNavigate, moduleRegistry: {}, onError });
  });

  afterEach(() => {
    teardownRouter();
    vi.restoreAllMocks();
  });

  it("renders every framed string, whatever the chunk boundaries", async () => {
    const bytes = new Uint8Array(fs.readFileSync(path.join(FIXTURES, "text_framing.txt")));
    const expected = JSON.parse(fs.readFileSync(path.join(FIXTURES, "text_framing_expected.json"), "utf8"));
    const firstLength = Buffer.from(bytes).indexOf(":T") + 3;      // inside the first hex length
    const multibyte = Buffer.from(bytes).indexOf(Buffer.from("ç")) + 1; // between the two bytes of "ç"
    const cuts = [0, firstLength, multibyte, multibyte + 700, bytes.length];
    const body = new ReadableStream({
      start(controller) {
        for (let i = 0; i < cuts.length - 1; i += 1) controller.enqueue(bytes.slice(cuts[i], cuts[i + 1]));
        controller.close();
      },
    });
    const headers = new Headers({ "content-type": "text/x-component" });
    fetch.mockResolvedValue({ ok: true, status: 200, statusText: "200", url: `${ORIGIN}/posts`, headers, body });

    click(dom.listeners, "/posts");
    await settle();

    expect(onError).not.toHaveBeenCalled();
    expect(onNavigate).toHaveBeenCalledTimes(1);
    expect(onNavigate.mock.calls[0][0]).toEqual(expected);
  });
});

// Story 18-1 review round 3 — a connection that drops after the page is on
// screen is reported once (by the Suspense boundary that is missing its row),
// not again by the router; revalidate() still rejects.
describe("ruact-router — a response cut after the page is on screen (Story 18-1)", () => {
  const FIXTURES = path.join(import.meta.dirname, "../../../spec/fixtures/flight");
  let dom;
  let onNavigate;
  let onError;

  beforeEach(() => {
    dom = installDom();
    onNavigate = vi.fn();
    onError = vi.fn();
    globalThis.fetch = vi.fn();
    vi.spyOn(console, "error").mockImplementation(() => {});
    setupRouter({ onNavigate, moduleRegistry: {}, onError });
  });

  afterEach(() => {
    teardownRouter();
    vi.restoreAllMocks();
  });

  const cutResponse = () => {
    const head = fs.readFileSync(path.join(FIXTURES, "conformance_suspense_timeout.txt"), "utf8")
      .replace(/^1:E.*\n?/m, "");
    const body = new ReadableStream({
      start(controller) {
        controller.enqueue(new TextEncoder().encode(head));
        setTimeout(() => controller.error(new TypeError("Failed to fetch")), 5);
      },
    });
    const headers = new Headers({ "content-type": "text/x-component" });
    return { ok: true, status: 200, statusText: "200", url: `${ORIGIN}/posts`, headers, body };
  };

  it("renders the page and leaves the report to the Suspense boundary", async () => {
    fetch.mockResolvedValue(cutResponse());
    click(dom.listeners, "/posts");
    await settle();
    await new Promise((resolve) => setTimeout(resolve, 20));

    expect(onNavigate).toHaveBeenCalledTimes(1);
    expect(onError).not.toHaveBeenCalled();
  });

  it("still rejects revalidate()", async () => {
    fetch.mockResolvedValue(cutResponse());
    await expect(globalThis.__ruact_revalidate("/posts")).rejects.toThrow(/Failed to fetch/);
    expect(onError).not.toHaveBeenCalled();
  });
});

// Story 17-0c — a navigation decodes dates and big integers like the first load.
describe("ruact-router — dates and big integers in a navigation (Story 17-0c)", () => {
  const FIXTURES = path.join(import.meta.dirname, "../../../spec/fixtures/flight");
  let dom;
  let onNavigate;

  beforeEach(() => {
    dom = installDom();
    onNavigate = vi.fn();
    globalThis.fetch = vi.fn();
    vi.spyOn(console, "error").mockImplementation(() => {});
    setupRouter({ onNavigate, moduleRegistry: {}, onError: vi.fn() });
  });

  afterEach(() => {
    teardownRouter();
    vi.restoreAllMocks();
  });

  it("hands the component a Date and a BigInt", async () => {
    const body = fs.readFileSync(path.join(FIXTURES, "scalar_round_trip.txt"), "utf8");
    fetch.mockResolvedValue(respond({ body, url: `${ORIGIN}/events` }));

    click(dom.listeners, "/events");
    await settle();

    const tree = onNavigate.mock.calls[0][0];
    expect(tree.time).toBeInstanceOf(Date);
    expect(tree.time.toISOString()).toBe("2026-09-08T12:30:45.123Z");
    expect(tree.big).toBe(9007199254740993n);
    expect(tree.nested.ids).toEqual([1152921504606846976n, 7]);
  });
});


// Story 19-2 — leaving a page whose document is still arriving (a page that
// streams) stops loading it, so the server starts no further block for it.
describe("leaving a document that is still loading", () => {
  let dom;

  beforeEach(() => {
    dom = installDom();
    globalThis.fetch = vi.fn().mockResolvedValue(respond({ body: '0:"next"\n' }));
    globalThis.window.stop = vi.fn();
    globalThis.__FLIGHT_DATA = Object.assign([], { streaming: true });
    vi.spyOn(console, "error").mockImplementation(() => {});
    setupRouter({ onNavigate: vi.fn(), moduleRegistry: {}, onError: vi.fn() });
  });

  afterEach(() => {
    teardownRouter();
    delete globalThis.__FLIGHT_DATA;
    vi.restoreAllMocks();
  });

  // A slow network, a long layout: the rest of the document after `#root`
  // (which a navigation does not replace) still has to arrive.
  it("leaves a loading document alone when it does not stream, or its rows are all in", async () => {
    globalThis.document.readyState = "loading";
    globalThis.__FLIGHT_DATA = [];
    click(dom.listeners, "/products/2");
    await settle();
    globalThis.__FLIGHT_DATA = Object.assign([], { streaming: false });
    click(dom.listeners, "/products/3");
    await settle();
    expect(window.stop).not.toHaveBeenCalled();
    expect(fetch).toHaveBeenCalledTimes(2);
  });

  it("stops the document before it fetches the next page", async () => {
    globalThis.document.readyState = "loading";
    let stoppedBeforeFetch = null;
    globalThis.fetch.mockImplementation(async () => {
      stoppedBeforeFetch = window.stop.mock.calls.length === 1;
      return respond({ body: '0:"next"\n' });
    });
    click(dom.listeners, "/products/2");
    await settle();
    expect(stoppedBeforeFetch).toBe(true);
  });

  it("leaves a document that has finished alone", async () => {
    globalThis.document.readyState = "complete";
    click(dom.listeners, "/products/2");
    await settle();
    expect(window.stop).not.toHaveBeenCalled();
    expect(fetch).toHaveBeenCalled();
  });

  it("stops it for a form the router submits", async () => {
    globalThis.document.readyState = "loading";
    let stoppedBeforeFetch = null;
    globalThis.fetch.mockImplementation(async () => {
      stoppedBeforeFetch = window.stop.mock.calls.length === 1;
      return respond({ body: '0:"next"\n' });
    });
    submit(dom.listeners, new dom.FakeForm({ action: "/people", method: "post" }));
    await settle();
    expect(stoppedBeforeFetch).toBe(true);
  });

  // Review 19-2a R3/R4 — a `#anchor` on the page on screen: the browser
  // scrolls; nothing is fetched, and the document is not left.
  it("leaves a popstate that only changes the hash to the browser", async () => {
    globalThis.document.readyState = "loading";
    location._set("/products/1#reviews");
    dom.listeners.window.popstate.forEach((fn) => fn({}));
    await settle();
    expect(window.stop).not.toHaveBeenCalled();
    expect(fetch).not.toHaveBeenCalled();
  });

  it("leaves a link to this page's #anchor to the browser", async () => {
    globalThis.document.readyState = "loading";
    const event = click(dom.listeners, "/products/1#reviews");
    await settle();
    expect(event.defaultPrevented).toBe(false);
    expect(window.stop).not.toHaveBeenCalled();
    expect(fetch).not.toHaveBeenCalled();
  });

  // Review 19-2a R4 — as a browser does: once stopped, the document no longer
  // loads, so a later navigation does not stop it again.
  function stopForReal() {
    globalThis.document.readyState = "loading";
    window.stop.mockImplementation(() => { globalThis.document.readyState = "complete"; });
  }

  it("fetches the page again when the navigation that superseded the one that stopped it fails", async () => {
    stopForReal();
    const html500 = respond({ status: 500, contentType: "text/html", body: "<p>boom</p>" });
    globalThis.fetch
      .mockImplementationOnce((_url, { signal }) => new Promise((_resolve, reject) => {
        signal.addEventListener("abort", () => reject(new DOMException("aborted", "AbortError")));
      }))
      .mockResolvedValueOnce(html500)
      .mockResolvedValue(respond({ body: '0:"again"\n' }));
    // Two forms: a second submit of the SAME form while it is in flight sends
    // nothing (Issue #146).
    submit(dom.listeners, new dom.FakeForm({ action: "/people", method: "post" }));
    submit(dom.listeners, new dom.FakeForm({ action: "/people", method: "post" }));
    await settle();
    await settle();
    expect(window.stop).toHaveBeenCalledTimes(1);
    expect(fetch.mock.calls.map((call) => call[0])).toEqual(["/people", "/people", "/products/1"]);
  });

  it("fetches the page again when the redirect a form was answered with fails", async () => {
    stopForReal();
    globalThis.fetch
      .mockResolvedValueOnce(respond({ body: '0:{"redirectUrl":"/people/9","redirectType":"push"}\n' }))
      .mockRejectedValueOnce(new TypeError("Failed to fetch"))
      .mockResolvedValue(respond({ body: '0:"again"\n' }));
    submit(dom.listeners, new dom.FakeForm({ action: "/people", method: "post" }));
    await settle();
    await settle();
    expect(fetch.mock.calls.map((call) => call[0])).toEqual(["/people", "/people/9", "/products/1"]);
  });

  it("does not fetch the page again once a navigation replaced it", async () => {
    stopForReal();
    globalThis.fetch.mockResolvedValue(respond({ body: '0:"next"\n' }));
    click(dom.listeners, "/products/2");
    await settle();
    globalThis.fetch.mockRejectedValue(new TypeError("Failed to fetch"));
    click(dom.listeners, "/products/3");
    await settle();
    await settle();
    expect(fetch.mock.calls.map((call) => call[0])).toEqual(["/products/2", "/products/3"]);
  });

  // Review 19-2a R3 — the navigation that stopped the document failed: the user
  // is still on that page, whose boundaries would keep their fallback.
  it("fetches the page again when the navigation that stopped it fails", async () => {
    globalThis.document.readyState = "loading";
    globalThis.fetch
      .mockRejectedValueOnce(new TypeError("Failed to fetch"))
      .mockResolvedValue(respond({ body: '0:"again"\n' }));
    submit(dom.listeners, new dom.FakeForm({ action: "/people", method: "post" }));
    await settle();
    await settle();
    expect(window.stop).toHaveBeenCalledTimes(1);
    expect(fetch).toHaveBeenCalledTimes(2);
    expect(fetch.mock.calls[1][0]).toBe("/products/1");
  });

  it("does not fetch the page again after a failure when nothing was stopped", async () => {
    globalThis.document.readyState = "complete";
    globalThis.fetch.mockRejectedValue(new TypeError("Failed to fetch"));
    submit(dom.listeners, new dom.FakeForm({ action: "/people", method: "post" }));
    await settle();
    await settle();
    expect(fetch).toHaveBeenCalledTimes(1);
  });

  // revalidate() stays on the page: stopping the document would also fail the
  // page's other requests in flight (a server function, a useQuery).
  it("leaves the document loading for revalidate()", async () => {
    globalThis.document.readyState = "loading";
    await globalThis.__ruact_revalidate();
    expect(window.stop).not.toHaveBeenCalled();
    expect(fetch).toHaveBeenCalledTimes(1);
  });

  // Stopped, the document's rows would read as a response cut short, which
  // the page being left reports: they are told first.
  it("tells the document's rows it is left before it stops it", async () => {
    globalThis.document.readyState = "loading";
    const told = [];
    globalThis.document.dispatchEvent = vi.fn((event) => {
      told.push([event.type, window.stop.mock.calls.length]);
      return true;
    });
    click(dom.listeners, "/products/2");
    await settle();
    expect(told).toEqual([[LEAVE_EVENT, 0]]);
    expect(window.stop).toHaveBeenCalledTimes(1);
  });
});

// Issue #161 — Back starts a navigation; the address coming back to the page on
// screen before it is answered (Forward, or an `#anchor` of this page) makes it
// unwanted: shown, the other page would sit under this page's address.
describe("the address returning to the page on screen while a navigation is pending", () => {
  let dom;
  let onNavigate;

  // A fetch that answers when told, or fails as an aborted fetch does.
  function pendingFetch() {
    const pending = {};
    pending.impl = (_url, { signal }) => new Promise((resolve, reject) => {
      pending.signal = signal;
      pending.answer = resolve;
      signal.addEventListener("abort", () => reject(new DOMException("aborted", "AbortError")));
    });
    return pending;
  }

  function popstate(path) {
    location._set(path);
    dom.listeners.window.popstate.forEach((fn) => fn({}));
  }

  beforeEach(() => {
    dom = installDom();
    onNavigate = vi.fn();
    globalThis.fetch = vi.fn();
    globalThis.window.stop = vi.fn();
    vi.spyOn(console, "error").mockImplementation(() => {});
    setupRouter({ onNavigate, moduleRegistry: {}, onError: vi.fn() });
  });

  afterEach(() => {
    teardownRouter();
    delete globalThis.__FLIGHT_DATA;
    delete globalThis.document.readyState;
    vi.restoreAllMocks();
  });

  it("cancels the navigation Back started when Forward comes back to the page", async () => {
    const back = pendingFetch();
    fetch.mockImplementationOnce(back.impl);
    popstate("/products/0");
    await settle();
    popstate("/products/1");
    await settle();

    expect(back.signal.aborted).toBe(true);
    expect(fetch).toHaveBeenCalledTimes(1);
    expect(onNavigate).not.toHaveBeenCalled();
  });

  it("cancels it when the address comes back to the page with an #anchor", async () => {
    const back = pendingFetch();
    fetch.mockImplementationOnce(back.impl);
    popstate("/products/0");
    await settle();
    popstate("/products/1#reviews");
    await settle();

    expect(back.signal.aborted).toBe(true);
    expect(onNavigate).not.toHaveBeenCalled();
  });

  // A fragment navigation does not cancel a page load in a browser either.
  it("leaves a link's navigation going when an #anchor of the page is clicked meanwhile", async () => {
    const link = pendingFetch();
    fetch.mockImplementationOnce(link.impl);
    click(dom.listeners, "/products/2");
    await settle();
    popstate("/products/1#reviews");
    await settle();
    expect(link.signal.aborted).toBe(false);

    link.answer(respond({ body: '0:"two"\n', url: `${ORIGIN}/products/2` }));
    await settle();
    expect(history.pushState).toHaveBeenCalledWith(null, "", "/products/2");
    expect(onNavigate).toHaveBeenCalledWith("two", { path: "/products/2" });
  });

  // The server may already have run it, and the form is busy until it answers.
  it("leaves a form submission going when an #anchor of the page is clicked meanwhile", async () => {
    const post = pendingFetch();
    fetch.mockImplementationOnce(post.impl);
    const form = new dom.FakeForm({ action: "/people", method: "post" });
    submit(dom.listeners, form);
    await settle();
    popstate("/products/1#reviews");
    await settle();
    expect(post.signal.aborted).toBe(false);
    expect(form.getAttribute("aria-busy")).toBe("true");

    post.answer(respond({ body: '0:"created"\n', url: `${ORIGIN}/people/9` }));
    await settle();
    expect(onNavigate).toHaveBeenCalledWith("created", { path: "/people/9" });
    expect(form.hasAttribute("aria-busy")).toBe(false);
  });

  it("does not cancel a page Back brought that is on screen and still streaming", async () => {
    let rows;
    fetch.mockResolvedValueOnce({
      ...respond({ url: `${ORIGIN}/products/0` }),
      body: new ReadableStream({ start(controller) { rows = controller; } }),
    });
    const signal = () => fetch.mock.calls[0][1].signal;
    popstate("/products/0");
    rows.enqueue(new TextEncoder().encode('0:"zero"\n'));
    await settle();
    expect(onNavigate).toHaveBeenCalledWith("zero", { path: "/products/0" });

    popstate("/products/0#reviews");
    await settle();
    expect(signal().aborted).toBe(false);
    rows.close();
    await settle();
  });

  // The page on screen is told by the address it is shown under: revalidate()
  // does not move the address, whatever URL its answer came from, so a later
  // `#anchor` is still this page's and the form in flight is left going.
  it("leaves an #anchor to the browser after a revalidate() answered by a redirect", async () => {
    fetch.mockResolvedValueOnce({
      ...respond({ body: '0:"nine"\n', url: `${ORIGIN}/products/9` }),
      redirected: true,
    });
    await globalThis.__ruact_revalidate();
    expect(onNavigate).toHaveBeenLastCalledWith("nine", { path: "/products/9" });

    const post = pendingFetch();
    fetch.mockImplementationOnce(post.impl);
    const form = new dom.FakeForm({ action: "/people", method: "post" });
    submit(dom.listeners, form);
    await settle();
    popstate("/products/1#reviews");
    await settle();

    expect(fetch.mock.calls.map((call) => call[0])).toEqual(["/products/1", "/people"]);
    expect(post.signal.aborted).toBe(false);
    expect(form.getAttribute("aria-busy")).toBe("true");
    post.answer(respond({ body: '0:"created"\n', url: `${ORIGIN}/people/9` }));
    await settle();
  });

  it("leaves an #anchor to the browser after a revalidate() of another query string", async () => {
    fetch.mockResolvedValueOnce(respond({ body: '0:"page two"\n', url: `${ORIGIN}/products/1?page=2` }));
    await globalThis.__ruact_revalidate("/products/1?page=2");

    popstate("/products/1#reviews");
    await settle();

    expect(fetch).toHaveBeenCalledTimes(1);
    expect(onNavigate).toHaveBeenCalledTimes(1);
  });

  // Story 19-2 — the Back stopped a document still streaming: the page on
  // screen, whose boundaries would keep their fallback, is fetched again.
  it("fetches the page again when the navigation it cancels had stopped it", async () => {
    globalThis.document.readyState = "loading";
    globalThis.__FLIGHT_DATA = Object.assign([], { streaming: true });
    window.stop.mockImplementation(() => { globalThis.document.readyState = "complete"; });
    const back = pendingFetch();
    fetch.mockImplementationOnce(back.impl).mockResolvedValue(respond({ body: '0:"again"\n', url: `${ORIGIN}/products/1` }));

    popstate("/products/0");
    await settle();
    expect(window.stop).toHaveBeenCalledTimes(1);
    popstate("/products/1");
    await settle();
    await settle();

    expect(back.signal.aborted).toBe(true);
    expect(fetch.mock.calls.map((call) => call[0])).toEqual(["/products/0", "/products/1"]);
    expect(window.stop).toHaveBeenCalledTimes(1);
    expect(onNavigate).toHaveBeenCalledWith("again", { path: "/products/1" });
    expect(history.pushState).not.toHaveBeenCalled();
  });

  // The server answered Back with a redirect instruction: the navigation to
  // where it leads is still Back's, and Forward cancels it too.
  it("cancels the page a redirect answering Back leads to when Forward comes back to the page", async () => {
    const redirected = pendingFetch();
    fetch
      .mockResolvedValueOnce(respond({ body: '0:{"redirectUrl":"/products/5","redirectType":"push"}\n', url: `${ORIGIN}/products/0` }))
      .mockImplementationOnce(redirected.impl);
    popstate("/products/0");
    await settle();
    expect(fetch.mock.calls.map((call) => call[0])).toEqual(["/products/0", "/products/5"]);

    popstate("/products/1");
    await settle();

    expect(redirected.signal.aborted).toBe(true);
    expect(onNavigate).not.toHaveBeenCalled();
    expect(history.pushState).not.toHaveBeenCalled();
  });

  // A page the router showed whose rows are still streaming: Back cuts its
  // stream (its fetch is aborted), so its boundaries would keep their fallback.
  function streamingPage(path) {
    return (_url, { signal }) => Promise.resolve({
      ...respond({ url: `${ORIGIN}${path}` }),
      body: new ReadableStream({
        start(controller) {
          controller.enqueue(new TextEncoder().encode('0:"streaming"\n'));
          signal.addEventListener("abort", () => controller.error(new DOMException("aborted", "AbortError")));
        },
      }),
    });
  }

  it("fetches the page again when Back cut its stream and Forward cancelled Back", async () => {
    const back = pendingFetch();
    fetch
      .mockImplementationOnce(streamingPage("/products/2"))
      .mockImplementationOnce(back.impl)
      .mockResolvedValue(respond({ body: '0:"again"\n', url: `${ORIGIN}/products/2` }));
    click(dom.listeners, "/products/2");
    await settle();
    expect(onNavigate).toHaveBeenCalledWith("streaming", { path: "/products/2" });

    popstate("/products/1");
    await settle();
    popstate("/products/2");
    await settle();
    await settle();

    expect(back.signal.aborted).toBe(true);
    expect(fetch.mock.calls.map((call) => call[0])).toEqual(["/products/2", "/products/1", "/products/2"]);
    expect(onNavigate).toHaveBeenLastCalledWith("again", { path: "/products/2" });
    expect(history.pushState).toHaveBeenCalledTimes(1);
    expect(window.stop).not.toHaveBeenCalled();
  });

  it("fetches the page again when a link that cut its stream fails", async () => {
    fetch
      .mockImplementationOnce(streamingPage("/products/2"))
      .mockRejectedValueOnce(new TypeError("Failed to fetch"))
      .mockResolvedValue(respond({ body: '0:"again"\n', url: `${ORIGIN}/products/2` }));
    click(dom.listeners, "/products/2");
    await settle();

    click(dom.listeners, "/products/3");
    await settle();
    await settle();

    expect(fetch.mock.calls.map((call) => call[0])).toEqual(["/products/2", "/products/3", "/products/2"]);
    expect(onNavigate).toHaveBeenLastCalledWith("again", { path: "/products/2" });
  });

  it("fetches the page again when a form that cut its stream fails", async () => {
    fetch
      .mockImplementationOnce(streamingPage("/products/2"))
      .mockRejectedValueOnce(new TypeError("Failed to fetch"))
      .mockResolvedValue(respond({ body: '0:"again"\n', url: `${ORIGIN}/products/2` }));
    click(dom.listeners, "/products/2");
    await settle();

    submit(dom.listeners, new dom.FakeForm({ action: "/people", method: "post" }));
    await settle();
    await settle();

    expect(fetch.mock.calls.map((call) => call[0])).toEqual(["/products/2", "/people", "/products/2"]);
    expect(onNavigate).toHaveBeenLastCalledWith("again", { path: "/products/2" });
  });

  // The address is Back's, the page on screen is still the one Back left: that
  // page is what is fetched again, not a retry of Back, which Forward could no
  // longer cancel.
  it("fetches the page on screen, not Back's address, when a Back that cut its stream fails", async () => {
    const again = pendingFetch();
    fetch
      .mockImplementationOnce(streamingPage("/products/2"))
      .mockRejectedValueOnce(new TypeError("Failed to fetch"))
      .mockImplementationOnce(again.impl);
    click(dom.listeners, "/products/2");
    await settle();

    popstate("/products/1");
    await settle();
    await settle();
    expect(fetch.mock.calls.map((call) => call[0])).toEqual(["/products/2", "/products/1", "/products/2"]);

    popstate("/products/2");
    await settle();
    again.answer(respond({ body: '0:"again"\n', url: `${ORIGIN}/products/2` }));
    await settle();

    expect(fetch).toHaveBeenCalledTimes(3);
    expect(onNavigate).toHaveBeenLastCalledWith("again", { path: "/products/2" });
    expect(history.pushState).toHaveBeenCalledTimes(1);
  });

  it("fetches the page on screen when a form submitted while Back is pending fails", async () => {
    const back = pendingFetch();
    fetch
      .mockImplementationOnce(streamingPage("/products/2"))
      .mockImplementationOnce(back.impl)
      .mockRejectedValueOnce(new TypeError("Failed to fetch"))
      .mockResolvedValue(respond({ body: '0:"again"\n', url: `${ORIGIN}/products/2` }));
    click(dom.listeners, "/products/2");
    await settle();

    popstate("/products/1");
    await settle();
    submit(dom.listeners, new dom.FakeForm({ action: "/people", method: "post" }));
    await settle();
    await settle();

    expect(back.signal.aborted).toBe(true);
    expect(fetch.mock.calls.map((call) => call[0])).toEqual(["/products/2", "/products/1", "/people", "/products/2"]);
    expect(onNavigate).toHaveBeenLastCalledWith("again", { path: "/products/2" });
  });

  // The page fetched again arrives while the address is still Back's: it is the
  // page that was on screen, still shown under its own address, so Forward to
  // that address has nothing to fetch.
  it("keeps the page's own address when the page fetched again arrives under Back's", async () => {
    fetch
      .mockImplementationOnce(streamingPage("/products/2"))
      .mockRejectedValueOnce(new TypeError("Failed to fetch"))
      .mockResolvedValue(respond({ body: '0:"again"\n', url: `${ORIGIN}/products/2` }));
    click(dom.listeners, "/products/2");
    await settle();

    popstate("/products/1");
    await settle();
    await settle();
    expect(fetch.mock.calls.map((call) => call[0])).toEqual(["/products/2", "/products/1", "/products/2"]);
    expect(onNavigate).toHaveBeenLastCalledWith("again", { path: "/products/2" });
    expect(onNavigate).toHaveBeenCalledTimes(2);

    popstate("/products/2");
    await settle();

    expect(fetch).toHaveBeenCalledTimes(3);
    expect(onNavigate).toHaveBeenCalledTimes(2);
  });

  it("fetches the page on screen again when a later navigation fails after it was fetched again", async () => {
    fetch
      .mockImplementationOnce(streamingPage("/products/2"))
      .mockRejectedValueOnce(new TypeError("Failed to fetch"))
      .mockImplementationOnce(streamingPage("/products/2"))
      .mockRejectedValueOnce(new TypeError("Failed to fetch"))
      .mockResolvedValue(respond({ body: '0:"again"\n', url: `${ORIGIN}/products/2` }));
    click(dom.listeners, "/products/2");
    await settle();

    popstate("/products/1");
    await settle();
    await settle();

    click(dom.listeners, "/products/3");
    await settle();
    await settle();

    expect(fetch.mock.calls.map((call) => call[0])).toEqual([
      "/products/2", "/products/1", "/products/2", "/products/3", "/products/2",
    ]);
    expect(onNavigate).toHaveBeenLastCalledWith("again", { path: "/products/2" });
  });

  it("does not fetch the page again after a failed link when its stream was all in", async () => {
    fetch
      .mockResolvedValueOnce(respond({ body: '0:"two"\n', url: `${ORIGIN}/products/2` }))
      .mockRejectedValueOnce(new TypeError("Failed to fetch"));
    click(dom.listeners, "/products/2");
    await settle();

    click(dom.listeners, "/products/3");
    await settle();
    await settle();

    expect(fetch.mock.calls.map((call) => call[0])).toEqual(["/products/2", "/products/3"]);
  });

  // revalidate() stays on the page, and its caller learns it failed.
  it("does not fetch the page again when a revalidate() that cut its stream fails", async () => {
    fetch
      .mockImplementationOnce(streamingPage("/products/2"))
      .mockRejectedValueOnce(new TypeError("Failed to fetch"));
    click(dom.listeners, "/products/2");
    await settle();

    await expect(globalThis.__ruact_revalidate()).rejects.toThrow("Failed to fetch");
    await settle();

    expect(fetch.mock.calls.map((call) => call[0])).toEqual(["/products/2", "/products/2"]);
  });
});

// Issue #146 — a ruact page does not load Turbo, so the router reads Turbo's own
// form attributes: `data-turbo-confirm` asks before anything is sent, and a form
// is sent once at a time, its submitter disabled (and relabelled with
// `data-turbo-submits-with`) and the form `aria-busy` while the request runs.
describe("ruact-router — confirmation and one submission at a time (Issue #146)", () => {
  let dom;
  let onNavigate;
  let onError;
  let built;

  // A submit button the way the router sees one: attributes, a label made of
  // child nodes (a React-rendered button's text nodes), `disabled`.
  class FakeButton {
    constructor(attrs = {}, { tag = "BUTTON", label = "Create", name = "", value = "" } = {}) {
      this.tagName = tag;
      this.attrs = { ...attrs };
      this.name = name;
      this.value = tag === "INPUT" ? label : value;
      this.disabled = false;
      this.childNodes = tag === "BUTTON" ? [{ nodeValue: label }] : [];
    }
    getAttribute(n) { return n in this.attrs ? this.attrs[n] : null; }
    hasAttribute(n) { return n in this.attrs; }
    // Markup assigned here would be parsed by a browser: recorded, so a test can
    // tell it from text.
    set innerHTML(html) { this.markup = html; this.childNodes = [{ nodeValue: html }]; }
    set textContent(text) { this.childNodes = [{ nodeValue: String(text) }]; }
    replaceChildren(...nodes) { this.childNodes = nodes; }
    get label() { return this.tagName === "INPUT" ? this.value : this.childNodes.map((n) => n.nodeValue).join(""); }
  }

  function deferred() {
    let resolve;
    let reject;
    const promise = new Promise((res, rej) => { resolve = res; reject = rej; });
    return { promise, resolve, reject };
  }

  const page = '0:["$","p",null,{"children":"ok"}]\n';

  beforeEach(() => {
    dom = installDom("/posts/new");
    onNavigate = vi.fn();
    onError = vi.fn();
    globalThis.fetch = vi.fn();
    globalThis.window.confirm = vi.fn(() => true);
    // What the request body saw: built before the submitter is disabled or
    // relabelled, or the browser would leave its name/value out.
    built = [];
    globalThis.FormData = class {
      constructor(_form, submitter) {
        built.push(submitter ? { disabled: submitter.disabled, value: submitter.value } : null);
      }
      forEach() {}
    };
    vi.spyOn(console, "error").mockImplementation(() => {});
    setupRouter({ onNavigate, moduleRegistry: {}, onError });
  });

  afterEach(() => {
    teardownRouter();
    delete globalThis.Turbo;
    vi.restoreAllMocks();
  });

  describe("data-turbo-confirm", () => {
    it("asks the form's confirmation before the request, and sends it once accepted", async () => {
      const form = new dom.FakeForm({ action: "/posts/1", method: "post", "data-turbo-confirm": "Sure?" });
      let askedBeforeFetch = null;
      fetch.mockImplementation(async () => {
        askedBeforeFetch = window.confirm.mock.calls.length === 1;
        return respond({ body: page });
      });

      submit(dom.listeners, form);
      await settle();

      expect(window.confirm).toHaveBeenCalledTimes(1);
      expect(window.confirm).toHaveBeenCalledWith("Sure?");
      expect(askedBeforeFetch).toBe(true);
      expect(fetch).toHaveBeenCalledTimes(1);
    });

    // Turbo's order: the submitter's attribute first, then the form's.
    it("asks the submitter's confirmation, ahead of the form's", async () => {
      const form = new dom.FakeForm({ action: "/posts/1", method: "post", "data-turbo-confirm": "Form?" });
      const button = new FakeButton({ "data-turbo-confirm": "Button?" });
      fetch.mockResolvedValue(respond({ body: page }));

      submit(dom.listeners, form, button);
      await settle();

      expect(window.confirm).toHaveBeenCalledTimes(1);
      expect(window.confirm).toHaveBeenCalledWith("Button?");
    });

    it("sends nothing when the confirmation is cancelled, and leaves the form usable", async () => {
      const form = new dom.FakeForm({ action: "/posts/1", method: "post", "data-turbo-confirm": "Sure?" });
      const button = new FakeButton();
      const nativeSubmit = vi.spyOn(HTMLFormElement.prototype, "submit");
      window.confirm.mockReturnValue(false);

      const event = submit(dom.listeners, form, button);
      await settle();

      expect(event.defaultPrevented).toBe(true);
      expect(fetch).not.toHaveBeenCalled();
      expect(nativeSubmit).not.toHaveBeenCalled();
      expect(button.disabled).toBe(false);
      expect(form.hasAttribute("aria-busy")).toBe(false);

      window.confirm.mockReturnValue(true);
      fetch.mockResolvedValue(respond({ body: page }));
      submit(dom.listeners, form, button);
      await settle();
      expect(fetch).toHaveBeenCalledTimes(1);
    });

    it("asks nothing of a form without the attribute", async () => {
      fetch.mockResolvedValue(respond({ body: page }));
      submit(dom.listeners, new dom.FakeForm({ action: "/posts", method: "post" }), new FakeButton());
      await settle();
      expect(window.confirm).not.toHaveBeenCalled();
      expect(fetch).toHaveBeenCalledTimes(1);
    });

    // The forms the router leaves to the browser: nothing else on a ruact page
    // would ask.
    it.each([
      ["data-ruact=\"false\"", { action: "/posts/1", method: "post", "data-ruact": "false" }],
      ["another origin", { action: "https://elsewhere.example/posts/1", method: "post" }],
      ["target=\"_blank\"", { action: "/posts/1", method: "post", target: "_blank" }],
    ])("asks before the browser submits a form with %s, and stops it when cancelled", async (_label, attrs) => {
      const form = new dom.FakeForm({ ...attrs, "data-turbo-confirm": "Sure?" });

      const accepted = submit(dom.listeners, form);
      expect(window.confirm).toHaveBeenCalledWith("Sure?");
      expect(accepted.defaultPrevented).toBe(false);

      window.confirm.mockReturnValue(false);
      const cancelled = submit(dom.listeners, form);
      expect(cancelled.defaultPrevented).toBe(true);
      expect(fetch).not.toHaveBeenCalled();
    });

    // A <dialog> form sends nothing: it closes the dialog. Turbo does not ask either.
    it("does not ask on a method=\"dialog\" form", () => {
      const form = new dom.FakeForm({ method: "dialog", "data-turbo-confirm": "Sure?" });
      const event = submit(dom.listeners, form);
      expect(window.confirm).not.toHaveBeenCalled();
      expect(event.defaultPrevented).toBe(false);
    });

    // The server's navigation boundary: the router asked, then the browser
    // submits through form.submit(), which fires no submit event — no second dialog.
    it("asks once when the server hands the form back to a native submit", async () => {
      const form = new dom.FakeForm({ action: "/posts/1", method: "post", "data-turbo-confirm": "Sure?" });
      const nativeSubmit = vi.spyOn(HTMLFormElement.prototype, "submit");
      fetch.mockResolvedValue(respond({ contentType: "text/plain", boundary: "native" }));

      submit(dom.listeners, form);
      await settle();

      expect(nativeSubmit).toHaveBeenCalledTimes(1);
      expect(window.confirm).toHaveBeenCalledTimes(1);
    });

    // A React form handling its own submit called preventDefault() before the
    // router saw the event: the form's own code owns the submit and any question.
    it("leaves a submit the app prevented alone", () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post", "data-turbo-confirm": "Sure?" });
      const event = { defaultPrevented: true, target: form, submitter: null, preventDefault() {} };
      dom.listeners.document.submit.forEach((fn) => fn(event));
      expect(window.confirm).not.toHaveBeenCalled();
      expect(fetch).not.toHaveBeenCalled();
    });

    // A layout of the app's own may load Turbo on a ruact page. A form the
    // router leaves to the browser and Turbo takes is Turbo's to confirm.
    it("leaves the question to Turbo when Turbo is on the page and takes the form", () => {
      globalThis.Turbo = { session: { started: true, willSubmitForm: vi.fn(() => true) } };
      const form = new dom.FakeForm({ action: "/posts/1", method: "post", "data-ruact": "false", "data-turbo-confirm": "Sure?" });

      const event = submit(dom.listeners, form);

      expect(globalThis.Turbo.session.willSubmitForm).toHaveBeenCalledWith(form, undefined);
      expect(window.confirm).not.toHaveBeenCalled();
      expect(event.defaultPrevented).toBe(false);
    });

    it("still asks when Turbo is on the page but does not take the form", () => {
      globalThis.Turbo = { session: { started: true, willSubmitForm: () => false } };
      const form = new dom.FakeForm({ action: "/posts/1", method: "post", "data-ruact": "false", "data-turbo-confirm": "Sure?" });
      submit(dom.listeners, form);
      expect(window.confirm).toHaveBeenCalledTimes(1);
    });

    // The router decides before Turbo's listener (Turbo re-adds it at every
    // capture): a form the router sends is never Turbo's, so Turbo is not asked.
    it("asks itself for a form it sends, even with Turbo on the page", async () => {
      globalThis.Turbo = { session: { started: true, willSubmitForm: vi.fn(() => true) } };
      fetch.mockResolvedValue(respond({ body: page }));
      submit(dom.listeners, new dom.FakeForm({ action: "/posts/1", method: "post", "data-turbo-confirm": "Sure?" }));
      await settle();
      expect(window.confirm).toHaveBeenCalledTimes(1);
      expect(globalThis.Turbo.session.willSubmitForm).not.toHaveBeenCalled();
    });
  });

  describe("one submission at a time", () => {
    it("sends a form once while its request is in flight, and does not ask again", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post", "data-turbo-confirm": "Sure?" });
      const button = new FakeButton();
      const answer = deferred();
      fetch.mockReturnValue(answer.promise);

      submit(dom.listeners, form, button);
      const second = submit(dom.listeners, form, button);
      // Enter in a field: no submitter.
      const third = submit(dom.listeners, form, null);
      await settle();

      expect(fetch).toHaveBeenCalledTimes(1);
      expect(window.confirm).toHaveBeenCalledTimes(1);
      // Prevented, or the browser would submit it natively instead.
      expect(second.defaultPrevented).toBe(true);
      expect(third.defaultPrevented).toBe(true);

      answer.resolve(respond({ body: page }));
      await settle();
      submit(dom.listeners, form, button);
      await settle();
      expect(fetch).toHaveBeenCalledTimes(2);
    });

    it("guards a form submitted with Enter and no submit button", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      const answer = deferred();
      fetch.mockReturnValue(answer.promise);

      submit(dom.listeners, form, null);
      expect(form.getAttribute("aria-busy")).toBe("true");
      submit(dom.listeners, form, null);
      await settle();
      expect(fetch).toHaveBeenCalledTimes(1);

      answer.resolve(respond({ body: page }));
      await settle();
      expect(form.hasAttribute("aria-busy")).toBe(false);
    });

    it("keeps another form free to submit", async () => {
      fetch.mockReturnValue(new Promise(() => {}));
      submit(dom.listeners, new dom.FakeForm({ action: "/posts", method: "post" }));
      submit(dom.listeners, new dom.FakeForm({ action: "/comments", method: "post" }));
      await settle();
      expect(fetch).toHaveBeenCalledTimes(2);
    });

    it("disables the submitter and marks the form aria-busy while the request runs", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      const button = new FakeButton({}, { name: "commit", value: "Create" });
      const answer = deferred();
      fetch.mockReturnValue(answer.promise);

      submit(dom.listeners, form, button);
      await flush();

      expect(button.disabled).toBe(true);
      expect(form.getAttribute("aria-busy")).toBe("true");
      // The body was built while the button was still enabled: the browser drops
      // a disabled submitter's name/value from the entry list.
      expect(built).toEqual([{ disabled: false, value: "Create" }]);

      answer.resolve(respond({ body: page }));
      await settle();
      expect(button.disabled).toBe(false);
      expect(form.hasAttribute("aria-busy")).toBe(false);
    });

    it("guards a GET form too", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "get" });
      const button = new FakeButton();
      const answer = deferred();
      fetch.mockReturnValue(answer.promise);

      submit(dom.listeners, form, button);
      submit(dom.listeners, form, button);
      await settle();
      expect(fetch).toHaveBeenCalledTimes(1);
      expect(button.disabled).toBe(true);

      answer.resolve(respond({ body: page }));
      await settle();
      expect(button.disabled).toBe(false);
    });

    // `redirect_to` after a save: the form stays busy until the page it
    // redirects to is on screen, or a click in between would create a second record.
    it("stays busy through the redirect the action answered with", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      const button = new FakeButton();
      const destination = deferred();
      fetch
        .mockResolvedValueOnce(respond({ body: '0:{"redirectUrl":"/posts/9","redirectType":"push"}\n' }))
        .mockReturnValueOnce(destination.promise);

      submit(dom.listeners, form, button);
      await settle();
      expect(fetch.mock.calls.map((c) => c[0])).toEqual(["/posts", "/posts/9"]);
      submit(dom.listeners, form, button);
      await settle();
      expect(fetch).toHaveBeenCalledTimes(2);
      expect(button.disabled).toBe(true);

      destination.resolve(respond({ body: page, url: `${ORIGIN}/posts/9` }));
      await settle();
      expect(onNavigate).toHaveBeenCalledTimes(1);
      expect(button.disabled).toBe(false);
    });
  });

  describe("data-turbo-submits-with", () => {
    it("shows the button's text while the request runs and puts its own label back", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      const button = new FakeButton({ "data-turbo-submits-with": "Saving..." }, { label: "Create" });
      const original = button.childNodes[0];
      const answer = deferred();
      fetch.mockReturnValue(answer.promise);

      submit(dom.listeners, form, button);
      await flush();
      expect(button.label).toBe("Saving...");

      answer.resolve(respond({ body: page }));
      await settle();
      expect(button.label).toBe("Create");
      // The very nodes React rendered, not a copy of their text.
      expect(button.childNodes[0]).toBe(original);
    });

    it("relabels an <input type=submit> through its value, after the body took the real one", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      const input = new FakeButton({ "data-turbo-submits-with": "Saving..." }, { tag: "INPUT", label: "Create", name: "commit" });
      const answer = deferred();
      fetch.mockReturnValue(answer.promise);

      submit(dom.listeners, form, input);
      await flush();
      expect(input.value).toBe("Saving...");
      expect(built).toEqual([{ disabled: false, value: "Create" }]);

      answer.resolve(respond({ body: page }));
      await settle();
      expect(input.value).toBe("Create");
    });
  });

  describe("the form is usable again once the request settles", () => {
    const tree422 = '0:["$","p",null,{"children":"Title can\'t be blank"}]\n';
    it.each([
      ["a page", () => respond({ body: page })],
      ["a Flight 422", () => respond({ status: 422, body: tree422 })],
      ["a 500", () => respond({ status: 500, body: page })],
      ["an HTML answer to the form", () => respond({ status: 422, contentType: "text/html", body: "<p>x</p>" })],
      ["a network failure", () => Promise.reject(new TypeError("Failed to fetch"))],
    ])("after %s", async (_label, answer) => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      const button = new FakeButton({ "data-turbo-submits-with": "Saving..." });
      fetch.mockImplementationOnce(answer);

      submit(dom.listeners, form, button);
      await settle();

      expect(button.disabled).toBe(false);
      expect(button.label).toBe("Create");
      expect(form.hasAttribute("aria-busy")).toBe(false);

      fetch.mockResolvedValue(respond({ body: page }));
      submit(dom.listeners, form, button);
      await settle();
      expect(fetch).toHaveBeenCalledTimes(2);
    });

    it("after a newer navigation took over", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      const button = new FakeButton();
      fetch
        .mockImplementationOnce((_url, { signal }) => new Promise((_resolve, reject) => {
          signal.addEventListener("abort", () => reject(new DOMException("aborted", "AbortError")));
        }))
        .mockResolvedValue(respond({ body: page }));

      submit(dom.listeners, form, button);
      click(dom.listeners, "/posts");
      await settle();
      expect(button.disabled).toBe(false);
    });

    // The page leaves for a native submit: the button stays disabled, so a
    // second click does not post again while the browser loads the answer. A
    // page brought back from the back-forward cache gets the button back.
    it("keeps a native hand-off busy until the page comes back from the back-forward cache", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      const button = new FakeButton({ "data-turbo-submits-with": "Saving..." });
      vi.spyOn(HTMLFormElement.prototype, "submit").mockImplementation(() => {});
      fetch.mockResolvedValue(respond({ contentType: "text/plain", boundary: "native" }));

      submit(dom.listeners, form, button);
      await settle();
      expect(button.disabled).toBe(true);
      submit(dom.listeners, form, button);
      await settle();
      expect(fetch).toHaveBeenCalledTimes(1);

      dom.listeners.window.pageshow.forEach((fn) => fn({ persisted: false }));
      expect(button.disabled).toBe(true);
      dom.listeners.window.pageshow.forEach((fn) => fn({ persisted: true }));
      expect(button.disabled).toBe(false);
      expect(button.label).toBe("Create");
      expect(form.hasAttribute("aria-busy")).toBe(false);
    });

    // The submitter's name/value still reaches the native submit, although the
    // button is disabled by then.
    it("still sends the disabled submitter's name/value on a native hand-off", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      const button = new FakeButton({}, { name: "op", value: "archive" });
      let fields;
      vi.spyOn(HTMLFormElement.prototype, "submit").mockImplementation(function () {
        fields = this.children.map((c) => [c.name, c.value]);
      });
      fetch.mockResolvedValue(respond({ contentType: "text/plain", boundary: "native" }));

      submit(dom.listeners, form, button);
      await settle();
      expect(button.disabled).toBe(true);
      expect(fields).toEqual([["op", "archive"]]);
    });

    // An <input type=submit> relabelled with data-turbo-submits-with: its own
    // value is sent, not the "Saving..." it shows.
    it("sends a relabelled input's own value on a native hand-off", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      const input = new FakeButton({ "data-turbo-submits-with": "Saving..." }, { tag: "INPUT", label: "Create", name: "commit" });
      let fields;
      vi.spyOn(HTMLFormElement.prototype, "submit").mockImplementation(function () {
        fields = this.children.map((c) => [c.name, c.value]);
      });
      fetch.mockResolvedValue(respond({ contentType: "text/plain", boundary: "native" }));

      submit(dom.listeners, form, input);
      await settle();
      expect(input.value).toBe("Saving...");
      expect(fields).toEqual([["commit", "Create"]]);
    });
  });

  // Every way a form's answer can end, each hop of a redirect included.
  describe("busy until the answer is on screen, or the page is left", () => {
    const redirect = (to) => respond({ body: `0:{"redirectUrl":"${to}","redirectType":"push"}\n` });

    it("stays busy through two redirects, until the last page is on screen", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      const button = new FakeButton();
      const destination = deferred();
      fetch
        .mockResolvedValueOnce(redirect("/posts/9"))
        .mockResolvedValueOnce(redirect("/posts/9/edit"))
        .mockReturnValueOnce(destination.promise);

      submit(dom.listeners, form, button);
      await settle();
      expect(fetch.mock.calls.map((c) => c[0])).toEqual(["/posts", "/posts/9", "/posts/9/edit"]);
      expect(button.disabled).toBe(true);
      submit(dom.listeners, form, button);
      await settle();
      expect(fetch).toHaveBeenCalledTimes(3);

      destination.resolve(respond({ body: page, url: `${ORIGIN}/posts/9/edit` }));
      await settle();
      expect(onNavigate).toHaveBeenCalledTimes(1);
      expect(button.disabled).toBe(false);
      expect(form.hasAttribute("aria-busy")).toBe(false);
    });

    it("keeps a GET form busy through the redirect it is answered with", async () => {
      const form = new dom.FakeForm({ action: "/search", method: "get" });
      const button = new FakeButton();
      const destination = deferred();
      fetch
        .mockResolvedValueOnce(redirect("/results"))
        .mockReturnValueOnce(destination.promise);

      submit(dom.listeners, form, button);
      await settle();
      expect(fetch.mock.calls.map((c) => c[0])).toEqual(["/search", "/results"]);
      expect(button.disabled).toBe(true);
      submit(dom.listeners, form, button);
      await settle();
      expect(fetch).toHaveBeenCalledTimes(2);

      destination.resolve(respond({ body: page, url: `${ORIGIN}/results` }));
      await settle();
      expect(onNavigate).toHaveBeenCalledTimes(1);
      expect(button.disabled).toBe(false);
    });

    // The old document stays on screen until the browser has the next one: a
    // second click there would send the form again.
    it.each([
      ["a POST redirected to a page that is not ruact's", "post",
        [redirect("/posts/9"), respond({ contentType: "text/html", boundary: "native", url: `${ORIGIN}/posts/9` })]],
      ["a POST redirected to a non-Flight page", "post",
        [redirect("/posts/9"), respond({ contentType: "text/html", body: "<p>x</p>", url: `${ORIGIN}/posts/9` })]],
      ["a POST whose fetch was redirected to a page that is not ruact's", "post",
        [{ ...respond({ contentType: "text/html", boundary: "native", url: `${ORIGIN}/posts/9` }), redirected: true }]],
      ["a GET answered by a page that is not ruact's", "get",
        [respond({ contentType: "text/html", boundary: "native", url: `${ORIGIN}/search` })]],
      ["a GET answered with a non-Flight page", "get",
        [respond({ contentType: "text/html", body: "<p>x</p>", url: `${ORIGIN}/search` })]],
    ])("stays busy when %s loads the page in full", async (_label, method, answers) => {
      const form = new dom.FakeForm({ action: "/search", method });
      const button = new FakeButton({ "data-turbo-submits-with": "Saving..." });
      answers.forEach((answer) => fetch.mockResolvedValueOnce(answer));

      submit(dom.listeners, form, button);
      await settle();
      expect(location.assign).toHaveBeenCalledTimes(1);
      expect(button.disabled).toBe(true);
      expect(button.label).toBe("Saving...");
      expect(form.getAttribute("aria-busy")).toBe("true");

      submit(dom.listeners, form, button);
      await settle();
      expect(fetch).toHaveBeenCalledTimes(answers.length);
    });

    it("gets a streamed page's form back with the first rows, while the stream is still open", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      const button = new FakeButton({ "data-turbo-submits-with": "Saving..." });
      let stream;
      const body = new ReadableStream({
        start(controller) {
          stream = controller;
          controller.enqueue(new TextEncoder().encode(page));
        },
      });
      fetch.mockResolvedValue({ ...respond({ body: page }), body });

      submit(dom.listeners, form, button);
      await settle();
      expect(onNavigate).toHaveBeenCalledTimes(1);
      expect(button.disabled).toBe(false);
      expect(button.label).toBe("Create");
      expect(form.hasAttribute("aria-busy")).toBe(false);
      stream.close();
      await settle();
    });
  });

  // A request in flight: the form sends nothing more, whichever button the
  // second submit came through, the router's or the browser's to send.
  describe("a second submit through a button the router leaves to the browser", () => {
    it("is stopped while the form's request is in flight", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post", "data-turbo-confirm": "Sure?" });
      fetch.mockReturnValue(new Promise(() => {}));

      submit(dom.listeners, form, new FakeButton());
      const blank = new FakeButton({ formTarget: "_blank", formtarget: "_blank" });
      const second = submit(dom.listeners, form, blank);
      const elsewhere = new FakeButton({ formAction: "https://elsewhere.example/posts", formaction: "https://elsewhere.example/posts" });
      const third = submit(dom.listeners, form, elsewhere);
      await settle();

      expect(second.defaultPrevented).toBe(true);
      expect(third.defaultPrevented).toBe(true);
      expect(window.confirm).toHaveBeenCalledTimes(1);
      expect(fetch).toHaveBeenCalledTimes(1);
    });

    it("still lets a button that closes the dialog close it", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      fetch.mockReturnValue(new Promise(() => {}));

      submit(dom.listeners, form, new FakeButton());
      const close = submit(dom.listeners, form, new FakeButton({ formMethod: "dialog", formmethod: "dialog" }));

      expect(close.defaultPrevented).toBe(false);
      expect(fetch).toHaveBeenCalledTimes(1);
    });

    it("is the browser's again once the request settled", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      fetch.mockResolvedValue(respond({ body: page }));

      submit(dom.listeners, form, new FakeButton());
      await settle();
      const blank = submit(dom.listeners, form, new FakeButton({ formTarget: "_blank", formtarget: "_blank" }));

      expect(blank.defaultPrevented).toBe(false);
      expect(fetch).toHaveBeenCalledTimes(1);
    });
  });

  // A download or a 204 leaves the page in place after a native submit: the
  // form comes back after a while, without a reload.
  describe("a form handed to the browser", () => {
    const fakeSettle = async () => {
      for (let i = 0; i < 5; i += 1) await vi.advanceTimersByTimeAsync(0);
    };

    beforeEach(() => {
      vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
      vi.spyOn(HTMLFormElement.prototype, "submit").mockImplementation(() => {});
    });

    afterEach(() => {
      vi.useRealTimers();
    });

    it.each([
      ["a native submit", [respond({ contentType: "text/plain", boundary: "native" })]],
      ["a full load", [{ ...respond({ contentType: "text/html", boundary: "native", url: `${ORIGIN}/posts/9` }), redirected: true }]],
    ])("is released after 10 seconds when the page is still there after %s", async (_label, answers) => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      const button = new FakeButton({ "data-turbo-submits-with": "Saving..." });
      answers.forEach((answer) => fetch.mockResolvedValueOnce(answer));

      submit(dom.listeners, form, button);
      await fakeSettle();
      await vi.advanceTimersByTimeAsync(9_999);
      expect(button.disabled).toBe(true);

      await vi.advanceTimersByTimeAsync(1);
      expect(button.disabled).toBe(false);
      expect(button.label).toBe("Create");
      expect(form.hasAttribute("aria-busy")).toBe(false);
    });

    it("does not release a newer submission of the same form", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      const button = new FakeButton();
      fetch
        .mockResolvedValueOnce(respond({ contentType: "text/plain", boundary: "native" }))
        .mockReturnValueOnce(new Promise(() => {}));

      submit(dom.listeners, form, button);
      await fakeSettle();
      await vi.advanceTimersByTimeAsync(4_000);
      // Back from the back-forward cache, and submitted again.
      dom.listeners.window.pageshow.forEach((fn) => fn({ persisted: true }));
      submit(dom.listeners, form, button);
      await fakeSettle();
      expect(fetch).toHaveBeenCalledTimes(2);

      await vi.advanceTimersByTimeAsync(6_000);
      expect(button.disabled).toBe(true);
      expect(form.getAttribute("aria-busy")).toBe("true");
    });

    it("leaves no timer behind after teardown", async () => {
      const form = new dom.FakeForm({ action: "/posts", method: "post" });
      const button = new FakeButton();
      fetch.mockResolvedValueOnce(respond({ contentType: "text/plain", boundary: "native" }));

      submit(dom.listeners, form, button);
      await fakeSettle();
      expect(vi.getTimerCount()).toBe(1);

      teardownRouter();
      expect(vi.getTimerCount()).toBe(0);
      expect(button.disabled).toBe(false);
      setupRouter({ onNavigate, moduleRegistry: {}, onError });
    });
  });

  it("shows data-turbo-submits-with on a <button> as text, never as markup", async () => {
    const form = new dom.FakeForm({ action: "/posts", method: "post" });
    const text = '<img src=x onerror="alert(1)">';
    const button = new FakeButton({ "data-turbo-submits-with": text }, { label: "Create" });
    const original = button.childNodes[0];
    const answer = deferred();
    fetch.mockReturnValue(answer.promise);

    submit(dom.listeners, form, button);
    await flush();
    expect(button.markup).toBeUndefined();
    expect(button.label).toBe(text);

    answer.resolve(respond({ body: page }));
    await settle();
    expect(button.childNodes[0]).toBe(original);
  });

  // A body that cannot be built is reported like any other failure to send the
  // form, and leaves the form as it was.
  it.each(["post", "get"])("reports a %s form whose body cannot be built, and leaves it usable", async (method) => {
    const form = new dom.FakeForm({ action: "/posts", method });
    const button = new FakeButton();
    const failure = new TypeError("not a form");
    globalThis.FormData = class { constructor() { throw failure; } };
    const unhandled = [];
    const onUnhandled = (reason) => unhandled.push(reason);
    process.on("unhandledRejection", onUnhandled);
    try {
      submit(dom.listeners, form, button);
      await settle();
    } finally {
      process.off("unhandledRejection", onUnhandled);
    }

    expect(unhandled).toEqual([]);
    expect(console.error).toHaveBeenCalledWith("[ruact-router] Form submission error:", failure);
    expect(onError).toHaveBeenCalledWith(failure);
    expect(fetch).not.toHaveBeenCalled();
    expect(button.disabled).toBe(false);
    expect(form.hasAttribute("aria-busy")).toBe(false);
  });

  describe("data-turbo-confirm on the submitter alone", () => {
    it("asks for a form the router sends", async () => {
      const form = new dom.FakeForm({ action: "/posts/1", method: "post" });
      fetch.mockResolvedValue(respond({ body: page }));

      submit(dom.listeners, form, new FakeButton({ "data-turbo-confirm": "Button?" }));
      await settle();

      expect(window.confirm).toHaveBeenCalledWith("Button?");
      expect(fetch).toHaveBeenCalledTimes(1);
    });

    it("asks for a form the browser submits, and stops it when cancelled", () => {
      const form = new dom.FakeForm({ action: "/posts/1", method: "post", "data-ruact": "false" });
      const button = new FakeButton({ "data-turbo-confirm": "Button?" });
      window.confirm.mockReturnValue(false);

      const event = submit(dom.listeners, form, button);

      expect(window.confirm).toHaveBeenCalledWith("Button?");
      expect(event.defaultPrevented).toBe(true);
    });

    it("asks an empty one, ahead of the form's", async () => {
      const form = new dom.FakeForm({ action: "/posts/1", method: "post", "data-turbo-confirm": "Form?" });
      fetch.mockResolvedValue(respond({ body: page }));

      submit(dom.listeners, form, new FakeButton({ "data-turbo-confirm": "" }));
      await settle();

      expect(window.confirm).toHaveBeenCalledTimes(1);
      expect(window.confirm).toHaveBeenCalledWith("");
    });

    it("asks nothing for a <button formmethod=\"dialog\">", () => {
      const form = new dom.FakeForm({ action: "/posts/1", method: "post", "data-turbo-confirm": "Form?" });
      const button = new FakeButton({ formMethod: "dialog", formmethod: "dialog", "data-turbo-confirm": "Button?" });

      const event = submit(dom.listeners, form, button);

      expect(window.confirm).not.toHaveBeenCalled();
      expect(event.defaultPrevented).toBe(false);
      expect(fetch).not.toHaveBeenCalled();
    });
  });
});
