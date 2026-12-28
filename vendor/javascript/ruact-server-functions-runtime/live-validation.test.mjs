// @vitest-environment jsdom
//
// Issue #149 — `<Form liveValidation>`: when the user commits a changed field
// (the browser's `change` event, not each keystroke), the form asks the
// server function's own route for the model's messages, marked as a
// validation request, and merges them into `errors`, quietly.

import { describe, it, expect, beforeEach, afterEach, vi } from "vitest";
import { act, cleanup, render } from "@testing-library/react";
import { createElement as h, Fragment } from "react";
import { createPortal } from "react-dom";

import { Form, _makeServerFunction, configureRuactRuntime, withRefresh, __internals } from "./index.js";

let originalFetch;

beforeEach(() => {
  originalFetch = globalThis.fetch;
  delete globalThis.__ruact_navigate;
  delete globalThis.__ruact_revalidate;
});

afterEach(() => {
  cleanup();
  globalThis.fetch = originalFetch;
  configureRuactRuntime({ autoRevalidate: false, defaultHeaders: null });
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  delete globalThis.__ruact_navigate;
  delete globalThis.__ruact_revalidate;
});

function deferred() {
  let resolve;
  const promise = new Promise((res) => {
    resolve = res;
  });
  return { promise, resolve };
}

function textResponse(text, { status = 200, contentType = "application/json" } = {}) {
  return {
    ok: status >= 200 && status < 300,
    status,
    headers: { get: (n) => (n.toLowerCase() === "content-type" ? contentType : null) },
    text: () => Promise.resolve(text),
  };
}

function jsonResponse(body, options) {
  return textResponse(JSON.stringify(body), options);
}

function emptyResponse() {
  return textResponse("", { status: 204, contentType: null });
}

// A fetch that answers each call with the next queued response (a value or a
// deferred), and records the calls.
function queueFetch(...answers) {
  const calls = [];
  globalThis.fetch = vi.fn((url, init) => {
    calls.push({ url, init });
    const next = answers.shift();
    if (next && typeof next.promise?.then === "function") return next.promise;
    return Promise.resolve(next ?? jsonResponse({}));
  });
  return calls;
}

const createPost = () => _makeServerFunction({ method: "POST", path: "/posts" });

function fields({ errors, processing, failure }) {
  return h(
    Fragment,
    null,
    h("input", { name: "post[title]", "data-testid": "title" }),
    h("span", { "data-testid": "title-errors" }, (errors.title ?? []).join("|")),
    h("textarea", { name: "post[body]", "data-testid": "body" }),
    h("span", { "data-testid": "body-errors" }, (errors.body ?? []).join("|")),
    h("select", { name: "post[author_id]", "data-testid": "author", defaultValue: "" },
      h("option", { value: "" }, "None"),
      h("option", { value: "1" }, "Ann"),
    ),
    h("span", { "data-testid": "author-errors" }, (errors.author ?? []).join("|")),
    h("input", { type: "file", name: "post[cover]", "data-testid": "cover" }),
    h("span", { "data-testid": "processing" }, String(processing)),
    h("span", { "data-testid": "failure" }, failure ? failure.message : "none"),
    h("button", { name: "commit", value: "Save", "data-testid": "save" }, "Save"),
  );
}

function renderForm(props = {}, children = fields) {
  const view = render(h(Form, { "data-testid": "form", liveValidation: true, ...props }, children));
  const get = (id) => view.getByTestId(id);
  return { ...view, get, form: get("form") };
}

// The user leaves a field after changing it: the browser fires `change`. The
// value goes through the element's own setter, as typing does (React tracks
// what `element.value = …` sets).
async function commit(element, value) {
  await act(async () => {
    if (value !== undefined) {
      Object.getOwnPropertyDescriptor(Object.getPrototypeOf(element), "value").set.call(element, value);
    }
    element.dispatchEvent(new Event("change", { bubbles: true }));
  });
}

async function settle() {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
}

async function submit(form, submitter) {
  await act(async () => {
    form.requestSubmit(submitter);
  });
}

function sentEntries(call) {
  return [...call.init.body.entries()].map(([name, value]) => [name, typeof value === "string" ? value : "<file>"]);
}

const titleTooShort = { errors: { title: ["Title is too short"] }, validated: ["title"] };

describe("Issue #149 — a committed field asks the model", () => {
  it("sends the form's fields, marked, to the function's route and shows the field's messages", async () => {
    const calls = queueFetch(jsonResponse(titleTooShort));
    const { get } = renderForm({ action: createPost() });

    await commit(get("title"), "Hi");
    await settle();

    expect(calls).toHaveLength(1);
    expect(calls[0].url).toBe("/posts/__ruact/validate");
    expect(calls[0].init.method).toBe("POST");
    expect(calls[0].init.headers["Ruact-Live-Validation"]).toBe("1");
    expect(calls[0].init.headers.Accept).toBe("application/json");
    expect(calls[0].init.body).toBeInstanceOf(FormData);
    expect(sentEntries(calls[0])).toEqual([
      ["post[title]", "Hi"],
      ["post[body]", ""],
      ["post[author_id]", ""],
      ["_ruact_live_validation[]", "post[title]"],
    ]);
    expect(get("title-errors").textContent).toBe("Title is too short");
  });

  it("goes to a URL an older server does not route: the function's path plus /__ruact/validate", async () => {
    const calls = queueFetch(jsonResponse({ errors: {}, validated: ["title"] }), jsonResponse({ errors: {}, validated: ["title"] }));
    const root = _makeServerFunction({ method: "POST", path: "/" });
    const first = renderForm({ action: root });
    await commit(first.get("title"), "Long enough");
    await settle();
    cleanup();
    const slash = _makeServerFunction({ method: "POST", path: "/posts/" });
    const second = renderForm({ action: slash });
    await commit(second.get("title"), "Long enough");
    await settle();

    expect(calls.map((call) => call.url)).toEqual(["/__ruact/validate", "/posts/__ruact/validate"]);
  });

  it("carries the CSRF token, the defaultHeaders and redirect: error, as a save does", async () => {
    const meta = document.createElement("meta");
    meta.setAttribute("name", "csrf-token");
    meta.setAttribute("content", "token-123");
    document.head.appendChild(meta);
    try {
      configureRuactRuntime({ defaultHeaders: () => ({ "X-Tenant": "acme" }) });
      const calls = queueFetch(jsonResponse({ errors: {}, validated: ["title"] }));
      const { get } = renderForm({ action: createPost() });

      await commit(get("title"), "Long enough");
      await settle();

      expect(calls).toHaveLength(1);
      expect(calls[0].init.headers["X-CSRF-Token"]).toBe("token-123");
      expect(calls[0].init.headers["X-Tenant"]).toBe("acme");
      expect(calls[0].init.redirect).toBe("error");
      expect(calls[0].init.credentials).toBe("same-origin");
    } finally {
      meta.remove();
    }
  });

  it("removes the messages once the field is valid", async () => {
    queueFetch(jsonResponse(titleTooShort), jsonResponse({ errors: {}, validated: ["title"] }));
    const { get } = renderForm({ action: createPost() });

    await commit(get("title"), "Hi");
    await settle();
    await commit(get("title"), "Long enough");
    await settle();

    expect(get("title-errors").textContent).toBe("");
  });

  it("names every field the user changed, and only those", async () => {
    const calls = queueFetch(jsonResponse(titleTooShort), jsonResponse({ errors: {}, validated: ["title", "author_id", "author"] }));
    const { get } = renderForm({ action: createPost() });

    await commit(get("title"), "Hi");
    await settle();
    await commit(get("author"), "1");
    await settle();

    const names = (call) => call.init.body.getAll("_ruact_live_validation[]");
    expect(names(calls[0])).toEqual(["post[title]"]);
    expect(names(calls[1])).toEqual(["post[title]", "post[author_id]"]);
  });

  it("sends nothing on a keystroke: only a committed value", async () => {
    const calls = queueFetch();
    const { get } = renderForm({ action: createPost() });

    await act(async () => {
      get("title").value = "H";
      get("title").dispatchEvent(new Event("input", { bubbles: true }));
    });
    await settle();

    expect(calls).toHaveLength(0);
  });

  it("shows the association's messages the answer gives for an id field", async () => {
    queueFetch(jsonResponse({ errors: { author: ["Author must exist"] }, validated: ["author_id", "author"] }));
    const { get } = renderForm({ action: createPost() });

    await commit(get("author"), "");
    await settle();

    expect(get("author-errors").textContent).toBe("Author must exist");
  });

  it("ignores messages of attributes the answer did not validate", async () => {
    queueFetch(jsonResponse({ errors: { title: ["short"], body: ["can't be blank"] }, validated: ["title"] }));
    const { get } = renderForm({ action: createPost() });

    await commit(get("title"), "Hi");
    await settle();

    expect(get("body-errors").textContent).toBe("");
  });
});

describe("Issue #149 — live messages and the last submit's", () => {
  it("replaces a field's submit messages with its live result and keeps the other fields'", async () => {
    const save = vi.fn().mockResolvedValue({ errors: { title: ["submit title"], body: ["submit body"] } });
    const action = createPost();
    // The generated function's validator, on a save that is mocked.
    const calls = queueFetch(jsonResponse({ errors: {}, validated: ["title"] }));
    const { get, form } = renderForm({ action: Object.assign(save, liveOf(action)) });

    await submit(form, get("save"));
    await settle();
    expect(get("title-errors").textContent).toBe("submit title");

    await commit(get("title"), "Long enough");
    await settle();

    expect(calls).toHaveLength(1);
    expect(get("title-errors").textContent).toBe("");
    expect(get("body-errors").textContent).toBe("submit body");
  });

  it("starts over after a save that succeeded: the next request names only the new change", async () => {
    const calls = queueFetch(
      jsonResponse({ errors: {}, validated: ["title"] }),
      emptyResponse(),
      jsonResponse({ errors: {}, validated: ["body"] }),
    );
    const { get, form } = renderForm({ action: createPost() });

    await commit(get("title"), "Long enough");
    await settle();
    await submit(form, get("save"));
    await settle();
    await commit(get("body"), "Body");
    await settle();

    expect(calls[2].init.body.getAll("_ruact_live_validation[]")).toEqual(["post[body]"]);
  });
});

// The validator of a generated function, to put on a mocked save.
function liveOf(accessor) {
  const copy = {};
  for (const symbol of Object.getOwnPropertySymbols(accessor)) {
    Object.defineProperty(copy, symbol, { value: accessor[symbol], enumerable: true });
  }
  return copy;
}

describe("Issue #149 — an answer older than a later request is ignored", () => {
  it("ignores the first answer when it comes after the second", async () => {
    const first = deferred();
    const second = deferred();
    queueFetch(first, second);
    const { get } = renderForm({ action: createPost() });

    await commit(get("title"), "Hi");
    await commit(get("title"), "Long enough");
    await act(async () => second.resolve(jsonResponse({ errors: {}, validated: ["title"] })));
    await settle();
    await act(async () => first.resolve(jsonResponse(titleTooShort)));
    await settle();

    expect(get("title-errors").textContent).toBe("");
  });

  it("ignores an answer that comes after a submit started", async () => {
    const live = deferred();
    const saved = deferred();
    queueFetch(live, saved);
    const { get, form } = renderForm({ action: createPost() });

    await commit(get("title"), "Hi");
    await submit(form, get("save"));
    await act(async () => saved.resolve(jsonResponse({ errors: { body: ["can't be blank"] } })));
    await settle();
    await act(async () => live.resolve(jsonResponse(titleTooShort)));
    await settle();

    expect(get("title-errors").textContent).toBe("");
    expect(get("body-errors").textContent).toBe("can't be blank");
  });

  it("asks about a field committed during a save once the save comes back with messages", async () => {
    const saved = deferred();
    const calls = queueFetch(saved, jsonResponse({ errors: {}, validated: ["title"] }));
    const { get, form } = renderForm({ action: createPost() });

    await submit(form, get("save"));
    await commit(get("title"), "Long enough");
    await settle();
    expect(calls).toHaveLength(1);

    await act(async () =>
      saved.resolve(jsonResponse({ errors: { title: ["Title is too short"], body: ["can't be blank"] } })),
    );
    await settle();

    expect(calls).toHaveLength(2);
    expect(calls[1].url).toBe("/posts/__ruact/validate");
    expect(calls[1].init.body.getAll("_ruact_live_validation[]")).toEqual(["post[title]"]);
    expect(calls[1].init.body.get("post[title]")).toBe("Long enough");
    expect(get("title-errors").textContent).toBe("");
    expect(get("body-errors").textContent).toBe("can't be blank");
  });

  it("asks about it after a 422 with messages too", async () => {
    const saved = deferred();
    const calls = queueFetch(saved, jsonResponse({ errors: {}, validated: ["title"] }));
    const { get, form } = renderForm({ action: createPost() });

    await submit(form, get("save"));
    await commit(get("title"), "Long enough");
    await act(async () => saved.resolve(jsonResponse({ errors: { title: ["Title is too short"] } }, { status: 422 })));
    await settle();

    expect(calls).toHaveLength(2);
    expect(get("title-errors").textContent).toBe("");
  });

  it("asks nothing after a save that succeeded, nor when nothing changed during the save", async () => {
    const first = deferred();
    const second = deferred();
    const calls = queueFetch(first, second);
    const { get, form } = renderForm({ action: createPost() });

    await submit(form, get("save"));
    await commit(get("title"), "Long enough");
    await act(async () => first.resolve(emptyResponse()));
    await settle();
    expect(calls).toHaveLength(1);

    await submit(form, get("save"));
    await act(async () => second.resolve(jsonResponse({ errors: { body: ["can't be blank"] } })));
    await settle();
    expect(calls).toHaveLength(2);
    expect(calls[1].init.headers["Ruact-Live-Validation"]).toBeUndefined();
  });

  it("asks nothing for a field committed while onSuccess runs, and a reset form forgets it", async () => {
    const afterSave = deferred();
    const calls = queueFetch(emptyResponse(), jsonResponse({ errors: {}, validated: ["body"] }));
    const { get, form } = renderForm({
      action: createPost(),
      resetOnSuccess: true,
      onSuccess: () => afterSave.promise,
    });

    await submit(form, get("save"));
    await settle();
    await commit(get("title"), "Hi");
    await act(async () => afterSave.resolve());
    await settle();
    expect(calls).toHaveLength(1);

    await commit(get("body"), "Body");
    await settle();
    expect(calls[1].init.body.getAll("_ruact_live_validation[]")).toEqual(["post[body]"]);
  });

  it("asks after the render that gives the form back: a field disabled while saving is sent", async () => {
    // The record's id lives in a fieldset disabled while the save is in
    // flight. Asked before React re-renders, the FormData would lack it and
    // the edit's path could not be built.
    const saved = deferred();
    const calls = queueFetch(saved, jsonResponse({ errors: {}, validated: ["title"] }));
    const update = _makeServerFunction({ method: "PATCH", path: "/posts/:id", segments: ["id"] });
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const { get, form } = renderForm({ action: update }, ({ errors, processing }) =>
      h(
        Fragment,
        null,
        h("input", { name: "post[title]", "data-testid": "title" }),
        h("span", { "data-testid": "title-errors" }, (errors.title ?? []).join("|")),
        h(
          "fieldset",
          { disabled: processing },
          h("input", { type: "hidden", name: "id", value: "5" }),
          h("button", { "data-testid": "save" }, "Save"),
        ),
      ),
    );

    await submit(form, get("save"));
    await commit(get("title"), "Long enough");
    await act(async () => saved.resolve(jsonResponse({ errors: { title: ["Title is too short"] } }, { status: 422 })));
    await settle();

    expect(warn).not.toHaveBeenCalled();
    expect(calls).toHaveLength(2);
    expect(calls[1].url).toBe("/posts/5/__ruact/validate");
    expect(calls[1].init.body.get("id")).toBe("5");
    expect(get("title-errors").textContent).toBe("");
  });

  it("asks about a field committed during a save that failed", async () => {
    const saved = deferred();
    const calls = queueFetch(saved, jsonResponse(titleTooShort));
    vi.spyOn(console, "error").mockImplementation(() => {});
    const { get, form } = renderForm({ action: createPost() });

    await submit(form, get("save"));
    await commit(get("title"), "Hi");
    await act(async () => saved.resolve(textResponse("boom", { status: 500, contentType: "text/plain" })));
    await settle();

    expect(get("failure").textContent).not.toBe("none");
    expect(calls).toHaveLength(2);
    expect(calls[1].url).toBe("/posts/__ruact/validate");
    expect(calls[1].init.body.getAll("_ruact_live_validation[]")).toEqual(["post[title]"]);
    expect(get("title-errors").textContent).toBe("Title is too short");
  });

  for (const [label, wrap] of [
    ["withRefresh", (fn) => withRefresh(fn)],
    ["autoRevalidate", (fn) => (configureRuactRuntime({ autoRevalidate: true }), fn)],
  ]) {
    it(`asks about it when the save answers with messages and the refresh then throws (${label})`, async () => {
      globalThis.__ruact_revalidate = vi.fn().mockRejectedValue(new Error("refresh failed"));
      vi.spyOn(console, "error").mockImplementation(() => {});
      const saved = deferred();
      const calls = queueFetch(saved, jsonResponse({ errors: {}, validated: ["title"] }));
      const { get, form } = renderForm({ action: wrap(createPost()) });

      await submit(form, get("save"));
      await commit(get("title"), "Long enough");
      await act(async () =>
        saved.resolve(jsonResponse({ errors: { title: ["Title is too short"], body: ["can't be blank"] } })),
      );
      await settle();
      await settle();

      expect(globalThis.__ruact_revalidate).toHaveBeenCalledTimes(1);
      expect(calls).toHaveLength(2);
      expect(calls[1].url).toBe("/posts/__ruact/validate");
      expect(calls[1].init.headers["Ruact-Live-Validation"]).toBe("1");
      expect(get("title-errors").textContent).toBe("");
      expect(get("body-errors").textContent).toBe("can't be blank");
    });
  }

  it("asks nothing for a field committed while the page leaves for a redirect, nor once it is given back", async () => {
    const saved = deferred();
    const calls = queueFetch(saved);
    const { get, form } = renderForm({ action: createPost() });

    try {
      await submit(form, get("save"));
      await commit(get("title"), "Long enough");
      // Without a router the runtime loads the target in full: the form stays
      // busy while the page leaves.
      await act(async () => saved.resolve(jsonResponse({ $redirect: "#saved" })));
      await settle();
      expect(get("processing").textContent).toBe("true");
      await commit(get("body"), "Body");
      await settle();
      expect(calls).toHaveLength(1);

      // Back from the back-forward cache: the form is given back, and asks
      // on the next commit only.
      await act(async () => {
        window.dispatchEvent(Object.assign(new Event("pageshow"), { persisted: true }));
      });
      await settle();
      expect(get("processing").textContent).toBe("false");
      expect(calls).toHaveLength(1);
    } finally {
      history.replaceState(null, "", window.location.pathname);
    }
  });

  it("sends nothing while a save is in flight", async () => {
    const saved = deferred();
    const calls = queueFetch(saved);
    const { get, form } = renderForm({ action: createPost() });

    await submit(form, get("save"));
    await commit(get("title"), "Hi");
    await settle();

    expect(calls).toHaveLength(1);
    expect(calls[0].init.headers["Ruact-Live-Validation"]).toBeUndefined();
    await act(async () => saved.resolve(emptyResponse()));
    await settle();
  });
});

describe("Issue #149 — quiet", () => {
  it("does not set processing while it asks", async () => {
    const live = deferred();
    queueFetch(live);
    const { get, form } = renderForm({ action: createPost() });

    await commit(get("title"), "Hi");

    expect(get("processing").textContent).toBe("false");
    expect(form.getAttribute("aria-busy")).toBeNull();
    await act(async () => live.resolve(jsonResponse(titleTooShort)));
    await settle();
  });

  it("follows no redirect (a before_action sending to the login page)", async () => {
    const navigate = vi.fn();
    globalThis.__ruact_navigate = navigate;
    const assign = vi.fn();
    vi.spyOn(window, "location", "get").mockReturnValue({ ...window.location, assign });
    queueFetch(jsonResponse({ $redirect: "/login" }));
    const { get } = renderForm({ action: createPost() });

    await commit(get("title"), "Hi");
    await settle();

    expect(navigate).not.toHaveBeenCalled();
    expect(assign).not.toHaveBeenCalled();
    expect(get("failure").textContent).toBe("none");
  });

  it("shows no failure when the request fails, and keeps the messages it had", async () => {
    vi.spyOn(console, "warn").mockImplementation(() => {});
    queueFetch(jsonResponse(titleTooShort), textResponse("boom", { status: 500, contentType: "text/html" }));
    const { get, container } = renderForm({ action: createPost() });

    await commit(get("title"), "Hi");
    await settle();
    await commit(get("title"), "Hey");
    await settle();

    expect(get("failure").textContent).toBe("none");
    expect(container.querySelector("[role=alert]")).toBeNull();
    expect(get("title-errors").textContent).toBe("Title is too short");
    expect(console.warn).toHaveBeenCalled();
  });

  it("changes nothing on an answer that is not a validation (204 from an undeclared controller)", async () => {
    queueFetch(emptyResponse());
    const { get } = renderForm({ action: createPost() });

    await commit(get("title"), "Hi");
    await settle();

    expect(get("title-errors").textContent).toBe("");
    expect(get("failure").textContent).toBe("none");
  });

  it("sends no file, and does not validate a file field", async () => {
    const calls = queueFetch(jsonResponse({ errors: {}, validated: ["title"] }));
    const { get } = renderForm({ action: createPost() });
    const file = new File(["x"], "cover.png", { type: "image/png" });
    Object.defineProperty(get("cover"), "files", { value: [file] });

    await commit(get("cover"));
    await settle();
    expect(calls).toHaveLength(0);

    await commit(get("title"), "Long enough");
    await settle();
    expect(calls).toHaveLength(1);
    for (const value of calls[0].init.body.values()) expect(typeof value).toBe("string");
    expect(calls[0].init.body.has("post[cover]")).toBe(false);
  });

  it("drops a field of the form named like the marker", async () => {
    const calls = queueFetch(jsonResponse({ errors: {}, validated: ["title"] }));
    const { get } = renderForm({ action: createPost() }, (state) =>
      h(Fragment, null, h("input", { type: "hidden", name: "_ruact_live_validation[]", value: "post[body]" }), fields(state)),
    );

    await commit(get("title"), "Long enough");
    await settle();

    expect(calls[0].init.body.getAll("_ruact_live_validation[]")).toEqual(["post[title]"]);
  });
});

describe("Issue #149 — only the generated function's own request", () => {
  it("sends nothing when the action is a function of the app", async () => {
    vi.spyOn(console, "warn").mockImplementation(() => {});
    const generated = createPost();
    const calls = queueFetch();
    const { get } = renderForm({ action: async (data) => generated(data) });

    await commit(get("title"), "Hi");
    await settle();

    expect(calls).toHaveLength(0);
  });

  it("asks through withRefresh(fn), and refreshes nothing", async () => {
    const revalidate = vi.fn().mockResolvedValue(undefined);
    globalThis.__ruact_revalidate = revalidate;
    configureRuactRuntime({ autoRevalidate: true });
    const calls = queueFetch(jsonResponse(titleTooShort));
    const { get } = renderForm({ action: withRefresh(createPost()) });

    await commit(get("title"), "Hi");
    await settle();

    expect(calls).toHaveLength(1);
    expect(calls[0].init.headers["Ruact-Live-Validation"]).toBe("1");
    expect(revalidate).not.toHaveBeenCalled();
    expect(get("title-errors").textContent).toBe("Title is too short");
  });

  it("puts the record's id from the fields into an edit's path", async () => {
    const calls = queueFetch(jsonResponse({ errors: {}, validated: ["title"] }));
    const update = _makeServerFunction({ method: "PATCH", path: "/posts/:id", segments: ["id"] });
    const { get } = renderForm({ action: update }, (state) =>
      h(Fragment, null, h("input", { type: "hidden", name: "id", value: "5" }), fields(state)),
    );

    await commit(get("title"), "Long enough");
    await settle();

    expect(calls[0].url).toBe("/posts/5/__ruact/validate");
    expect(calls[0].init.method).toBe("PATCH");
  });

  it("sends nothing without liveValidation", async () => {
    const calls = queueFetch();
    const { get } = renderForm({ action: createPost(), liveValidation: false });

    await commit(get("title"), "Hi");
    await settle();

    expect(calls).toHaveLength(0);
  });

  it("does not let defaultHeaders mark a save", () => {
    configureRuactRuntime({ defaultHeaders: { "ruact-live-validation": "1", "X-App": "a" } });
    const init = __internals.buildFetchInit(new FormData(), "POST");
    expect(Object.keys(init.headers).map((k) => k.toLowerCase())).not.toContain("ruact-live-validation");
    expect(init.headers["X-App"]).toBe("a");
  });

  it("passes no liveValidation attribute to the form element", () => {
    queueFetch();
    const { form } = renderForm({ action: createPost() });
    expect(form.hasAttribute("livevalidation")).toBe(false);
    expect(form.hasAttribute("liveValidation")).toBe(false);
  });
});

describe("Issue #149 — change events that are not this form's", () => {
  it("ignores a field of a form nested in this one", async () => {
    const calls = queueFetch();
    const { getByTestId } = renderForm({ action: createPost() }, (state) =>
      h(Fragment, null, fields(state), h("form", null, h("input", { name: "q", "data-testid": "nested" }))),
    );

    await commit(getByTestId("nested"), "x");
    await settle();

    expect(calls).toHaveLength(0);
  });

  it("ignores a field rendered in a portal", async () => {
    const calls = queueFetch();
    const { getByTestId } = renderForm({ action: createPost() }, (state) =>
      h(Fragment, null, fields(state), createPortal(h("input", { name: "post[title]", "data-testid": "portaled" }), document.body)),
    );

    await commit(getByTestId("portaled"), "x");
    await settle();

    expect(calls).toHaveLength(0);
  });

  it("keeps the app's own ref and onChange", async () => {
    queueFetch(jsonResponse({ errors: {}, validated: ["title"] }));
    const ref = { current: null };
    const onChange = vi.fn();
    const { get } = renderForm({ action: createPost(), ref, onChange });

    await commit(get("title"), "Long enough");
    await settle();

    expect(ref.current).toBe(get("form"));
    expect(onChange).toHaveBeenCalled();
  });
});
