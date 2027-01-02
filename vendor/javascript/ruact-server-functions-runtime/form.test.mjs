// @vitest-environment jsdom
//
// Issue #148 — the `<Form>` component: a form that saves through a server
// function and gives its children the validation messages, the pending state
// and the failure of a request. Runs under jsdom so the submit goes through
// React's own `onSubmit`, with the browser's `FormData` and submitter.

import { describe, it, expect, beforeEach, afterEach, vi } from "vitest";
import { act, cleanup, render } from "@testing-library/react";
import { createElement as h, Fragment, useState } from "react";
import { createPortal } from "react-dom";

import { Form, RuactActionError, _makeServerFunction, configureRuactRuntime, withRefresh } from "./index.js";

let originalFetch;
let originalNavigate;

beforeEach(() => {
  originalFetch = globalThis.fetch;
  originalNavigate = globalThis.__ruact_navigate;
  delete globalThis.__ruact_navigate;
  delete globalThis.__ruact_revalidate;
});

afterEach(() => {
  cleanup();
  globalThis.fetch = originalFetch;
  if (originalNavigate === undefined) delete globalThis.__ruact_navigate;
  else globalThis.__ruact_navigate = originalNavigate;
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  vi.useRealTimers();
  delete globalThis.__ruact_revalidate;
  if (window.location.hash) history.replaceState(null, "", window.location.pathname);
});

// A promise the test settles by hand, so a request can stay in flight.
function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

function jsonResponse(body, { status = 200 } = {}) {
  return textResponse(JSON.stringify(body), { status, contentType: "application/json" });
}

// What Rails' `render json: value` sends: a String goes as is (so
// `render json: "ok"` is a bare `ok`, not JSON), anything else as `to_json`.
function railsRenderJson(value, { status = 200 } = {}) {
  const text = typeof value === "string" ? value : JSON.stringify(value);
  return textResponse(text, { status, contentType: "application/json" });
}

function emptyResponse({ status = 204 } = {}) {
  return textResponse("", { status, contentType: null });
}

// An older browser: `new FormData(form, submitter)` is `new FormData(form)`.
function stubFormDataWithoutSubmitter() {
  const NativeFormData = globalThis.FormData;
  class FormDataWithoutSubmitter extends NativeFormData {
    constructor(form) {
      super(form);
    }
  }
  vi.stubGlobal("FormData", FormDataWithoutSubmitter);
}

// A browser that fires `formdata` at the form each time a FormData is built
// from it, as the HTML spec says (jsdom fires none).
function stubFormDataFiringFormdata() {
  const NativeFormData = globalThis.FormData;
  class FormDataFiringFormdata extends NativeFormData {
    constructor(form, submitter) {
      super(form, submitter);
      if (form) {
        const event = new Event("formdata", { bubbles: true });
        event.formData = this;
        form.dispatchEvent(event);
      }
    }
  }
  vi.stubGlobal("FormData", FormDataFiringFormdata);
}

function textResponse(text, { status = 200, contentType = "text/html" } = {}) {
  return {
    ok: status >= 200 && status < 300,
    status,
    headers: { get: (n) => (n.toLowerCase() === "content-type" ? contentType : null) },
    text: () => Promise.resolve(text),
  };
}

// Records every native submit that reaches the document, and stops the ones
// left to the browser (jsdom would try to navigate).
function watchNativeSubmits() {
  const seen = [];
  const listener = (event) => {
    seen.push({ target: event.target, prevented: event.defaultPrevented });
    event.preventDefault();
  };
  document.addEventListener("submit", listener);
  return { seen, stop: () => document.removeEventListener("submit", listener) };
}

// The fields of the verification table: a text input, a textarea, a select
// and a checkbox, plus a named submit button.
function fields({ errors, processing, failure }) {
  return h(
    Fragment,
    null,
    h("input", { name: "post[title]", "data-testid": "title" }),
    h("span", { "data-testid": "title-errors" }, errors["post.title"] ?? errors.title),
    h("textarea", { name: "post[body]", "data-testid": "body" }),
    h(
      "select",
      { name: "post[kind]", "data-testid": "kind", defaultValue: "article" },
      h("option", { value: "article" }, "Article"),
      h("option", { value: "note" }, "Note"),
    ),
    h("input", { type: "checkbox", name: "post[draft]", value: "1", "data-testid": "draft" }),
    h("span", { "data-testid": "processing" }, String(processing)),
    h("span", { "data-testid": "failure" }, failure ? `${failure.status}|${failure.mayBeSaved}` : "none"),
    h("button", { name: "commit", value: "Save", "data-testid": "save" }, "Save"),
  );
}

function renderForm(props = {}, children = fields) {
  const view = render(h(Form, { "data-testid": "form", ...props }, children));
  const get = (id) => view.getByTestId(id);
  return { ...view, get, form: get("form") };
}

function fill(get) {
  get("title").value = "Hi";
  get("body").value = "Body typed";
  get("kind").value = "note";
  get("draft").checked = true;
}

function expectFilled(get) {
  expect(get("title").value).toBe("Hi");
  expect(get("body").value).toBe("Body typed");
  expect(get("kind").value).toBe("note");
  expect(get("draft").checked).toBe(true);
}

async function submit(form, submitter) {
  await act(async () => {
    form.requestSubmit(submitter);
  });
}

async function settle() {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
}

describe("Issue #148 — Form sends the form to the server function", () => {
  it("sends every named field and the clicked button as FormData, and the page does not submit itself", async () => {
    const action = vi.fn().mockResolvedValue({});
    const nativeSubmits = vi.fn();
    const { form, get } = renderForm({ action });
    document.addEventListener("submit", nativeSubmits);
    fill(get);

    await submit(form, get("save"));
    await settle();
    document.removeEventListener("submit", nativeSubmits);

    expect(action).toHaveBeenCalledTimes(1);
    const sent = action.mock.calls[0][0];
    expect(sent).toBeInstanceOf(FormData);
    expect(Object.fromEntries(sent.entries())).toEqual({
      "post[title]": "Hi",
      "post[body]": "Body typed",
      "post[kind]": "note",
      "post[draft]": "1",
      commit: "Save",
    });
    // The event reached the document already prevented: the router leaves it.
    expect(nativeSubmits.mock.calls[0][0].defaultPrevented).toBe(true);
  });

  it("sends no value for an unchecked checkbox", async () => {
    const action = vi.fn().mockResolvedValue({});
    const { form, get } = renderForm({ action });

    await submit(form, get("save"));
    await settle();

    expect(action.mock.calls[0][0].has("post[draft]")).toBe(false);
  });

  it("renders plain children as well as a children function", async () => {
    const view = render(h(Form, { action: vi.fn() }, h("input", { name: "title", "data-testid": "plain" })));
    expect(view.getByTestId("plain").tagName).toBe("INPUT");
  });

  it("throws at render when the action is not a function", () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    expect(() => render(h(Form, { action: undefined }, null))).toThrow(/needs an action/);
  });
});

describe("Issue #148 — a save that fails validation", () => {
  it("keeps every field as typed and gives the children the messages by attribute", async () => {
    const action = vi.fn().mockResolvedValue({ errors: { title: ["Title is too short (minimum is 5 characters)"] } });
    const onSuccess = vi.fn();
    const { form, get } = renderForm({ action, onSuccess, resetOnSuccess: true });
    fill(get);

    await submit(form, get("save"));
    await settle();

    expect(get("title-errors").textContent).toBe("Title is too short (minimum is 5 characters)");
    expectFilled(get);
    expect(get("failure").textContent).toBe("none");
    expect(get("processing").textContent).toBe("false");
    expect(onSuccess).not.toHaveBeenCalled();
  });

  it("gives the messages as arrays, a single string wrapped, and ignores empty entries", async () => {
    const seen = [];
    const action = vi.fn().mockResolvedValue({ errors: { title: "can't be blank", body: [], base: ["Closed"] } });
    const { form } = renderForm({ action }, (state) => {
      seen.push(state.errors);
      return h("button", null, "Save");
    });

    await submit(form, form.querySelector("button"));
    await settle();

    const last = seen[seen.length - 1];
    expect(last.title).toEqual(["can't be blank"]);
    expect(last.base).toEqual(["Closed"]);
    expect(last.body).toBeUndefined();
    // Only the map's own keys: a field named like an Object member reads nothing.
    expect(last.constructor).toBeUndefined();
  });

  it("treats an empty errors map as a success", async () => {
    const onSuccess = vi.fn();
    const action = vi.fn().mockResolvedValue({ errors: {} });
    const { form, get } = renderForm({ action, onSuccess });

    await submit(form, get("save"));
    await settle();

    expect(onSuccess).toHaveBeenCalledWith({ errors: {} });
  });

  it("drops the messages of an earlier save when the next one succeeds", async () => {
    const action = vi
      .fn()
      .mockResolvedValueOnce({ errors: { title: ["Title is too short"] } })
      .mockResolvedValueOnce({ id: 1 });
    const { form, get } = renderForm({ action });

    await submit(form, get("save"));
    await settle();
    expect(get("title-errors").textContent).toBe("Title is too short");

    await submit(form, get("save"));
    await settle();
    expect(get("title-errors").textContent).toBe("");
  });

  it("shows the messages of a 422 that carries an errors map", async () => {
    const action = vi.fn().mockRejectedValue(
      new RuactActionError({ name: "/posts", status: 422, body: { errors: { title: ["is taken"] } }, response: null }),
    );
    vi.spyOn(console, "error").mockImplementation(() => {});
    const { form, get } = renderForm({ action });
    fill(get);

    await submit(form, get("save"));
    await settle();

    expect(get("title-errors").textContent).toBe("is taken");
    expect(get("failure").textContent).toBe("none");
    expectFilled(get);
  });
});

describe("Issue #148 — one request at a time", () => {
  it("reports processing and aria-busy while the request is in flight", async () => {
    const pending = deferred();
    const action = vi.fn(() => pending.promise);
    const { form, get } = renderForm({ action });

    await submit(form, get("save"));
    expect(get("processing").textContent).toBe("true");
    expect(form.getAttribute("aria-busy")).toBe("true");

    await act(async () => pending.resolve({}));
    await settle();
    expect(get("processing").textContent).toBe("false");
    expect(form.hasAttribute("aria-busy")).toBe(false);
  });

  it("sends nothing on a second submit while the first is in flight, even in the same tick", async () => {
    const pending = deferred();
    const action = vi.fn(() => pending.promise);
    const { form, get } = renderForm({ action });

    await act(async () => {
      form.requestSubmit(get("save"));
      form.requestSubmit(get("save"));
    });
    await submit(form, get("save"));
    expect(action).toHaveBeenCalledTimes(1);

    await act(async () => pending.resolve({}));
    await settle();
    await submit(form, get("save"));
    expect(action).toHaveBeenCalledTimes(2);
  });

  it("does not ask the confirmation again for a submit while one is in flight", async () => {
    const pending = deferred();
    const action = vi.fn(() => pending.promise);
    const confirm = vi.spyOn(window, "confirm").mockReturnValue(true);
    const { form, get } = renderForm({ action, "data-turbo-confirm": "Sure?" });

    await submit(form, get("save"));
    await submit(form, get("save"));

    expect(confirm).toHaveBeenCalledTimes(1);
    expect(action).toHaveBeenCalledTimes(1);
    await act(async () => pending.resolve({}));
  });
});

describe("Issue #148 — a request that fails", () => {
  beforeEach(() => {
    vi.spyOn(console, "error").mockImplementation(() => {});
  });

  it.each([
    [500, true, "The server answered 500: it may already be saved. Check before you send it again."],
    [408, true, "The server answered 408: it may already be saved. Check before you send it again."],
    [503, true, "The server answered 503: it may already be saved. Check before you send it again."],
    [422, false, "The server rejected the request (status 422)."],
    [403, false, "The server rejected the request (status 403)."],
    [413, false, "The server rejected the request (status 413)."],
  ])("status %i: keeps the input, says whether it may be saved, and shows its own message", async (status, mayBeSaved, message) => {
    const action = vi.fn().mockRejectedValue(
      new RuactActionError({ name: "/posts", status, body: { error_class: "Boom" }, response: null }),
    );
    const { form, get, getByRole } = renderForm({ action });
    fill(get);

    await submit(form, get("save"));
    await settle();

    expectFilled(get);
    expect(get("failure").textContent).toBe(`${status}|${mayBeSaved}`);
    expect(getByRole("alert").textContent).toBe(message);
    expect(get("processing").textContent).toBe("false");
  });

  it("says the save may be done when no answer came back", async () => {
    const action = vi.fn().mockRejectedValue(new Error("ruact action :/posts request failed: Failed to fetch"));
    const { form, get, getByRole } = renderForm({ action });

    await submit(form, get("save"));
    await settle();

    expect(get("failure").textContent).toBe("null|true");
    expect(getByRole("alert").textContent).toBe(
      "The server did not confirm the save: it may already be saved. Check before you send it again.",
    );
  });

  it("treats a 2xx answer that is not JSON as unconfirmed", async () => {
    const onSuccess = vi.fn();
    const action = vi.fn().mockResolvedValue("<html>captive portal</html>");
    const { form, get, getByRole } = renderForm({ action, onSuccess });

    await submit(form, get("save"));
    await settle();

    expect(get("failure").textContent).toBe("null|true");
    expect(getByRole("alert").textContent).toMatch(/did not confirm the save/);
    expect(onSuccess).not.toHaveBeenCalled();
  });

  it("gives the failure to the children and shows no message of its own with showFailure={false}", async () => {
    const action = vi.fn().mockRejectedValue(
      new RuactActionError({ name: "/posts", status: 500, body: null, response: null }),
    );
    const { form, get, queryByRole } = renderForm({ action, showFailure: false });

    await submit(form, get("save"));
    await settle();

    expect(get("failure").textContent).toBe("500|true");
    expect(queryByRole("alert")).toBeNull();
  });

  it("drops the messages of an earlier save, and the failure once the next submit starts", async () => {
    const pending = deferred();
    const action = vi
      .fn()
      .mockResolvedValueOnce({ errors: { title: ["Title is too short"] } })
      .mockRejectedValueOnce(new Error("network"))
      .mockImplementationOnce(() => pending.promise);
    const { form, get, queryByRole } = renderForm({ action });

    await submit(form, get("save"));
    await settle();
    await submit(form, get("save"));
    await settle();
    expect(get("title-errors").textContent).toBe("");
    expect(queryByRole("alert")).not.toBeNull();

    await submit(form, get("save"));
    expect(queryByRole("alert")).toBeNull();
    await act(async () => pending.resolve({}));
  });
});

describe("Issue #148 — confirmation", () => {
  it("asks the form's data-turbo-confirm and sends nothing when cancelled", async () => {
    const action = vi.fn().mockResolvedValue({});
    const confirm = vi.spyOn(window, "confirm").mockReturnValue(false);
    const { form, get } = renderForm({ action, "data-turbo-confirm": "Delete it?" });

    await submit(form, get("save"));
    await settle();

    expect(confirm).toHaveBeenCalledWith("Delete it?");
    expect(action).not.toHaveBeenCalled();
    expect(get("processing").textContent).toBe("false");
  });

  it("sends when confirmed, and the button's question wins over the form's", async () => {
    const action = vi.fn().mockResolvedValue({});
    const confirm = vi.spyOn(window, "confirm").mockReturnValue(true);
    const { form } = renderForm({ action, "data-turbo-confirm": "Form?" }, () =>
      h("button", { "data-turbo-confirm": "Button?" }, "Go"),
    );

    await submit(form, form.querySelector("button"));
    await settle();

    expect(confirm).toHaveBeenCalledWith("Button?");
    expect(action).toHaveBeenCalledTimes(1);
  });

  it("asks nothing without the attribute", async () => {
    const confirm = vi.spyOn(window, "confirm");
    const action = vi.fn().mockResolvedValue({});
    const { form, get } = renderForm({ action });

    await submit(form, get("save"));

    expect(confirm).not.toHaveBeenCalled();
  });
});

describe("Issue #148 — success", () => {
  it("calls onSuccess with the result and keeps the fields without resetOnSuccess", async () => {
    const onSuccess = vi.fn();
    const action = vi.fn().mockResolvedValue({ comment: { id: 7 } });
    const { form, get } = renderForm({ action, onSuccess });
    fill(get);

    await submit(form, get("save"));
    await settle();

    expect(onSuccess).toHaveBeenCalledWith({ comment: { id: 7 } });
    expectFilled(get);
  });

  it("calls onSuccess with null for a 204", async () => {
    const onSuccess = vi.fn();
    const action = vi.fn().mockResolvedValue(null);
    const { form, get } = renderForm({ action, onSuccess });

    await submit(form, get("save"));
    await settle();

    expect(onSuccess).toHaveBeenCalledWith(null);
  });

  it("takes a real server function's 204 (empty body) as a success", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(emptyResponse());
    const onSuccess = vi.fn();
    const { form, get, queryByRole } = renderForm({
      action: _makeServerFunction({ method: "POST", path: "/comments", segments: [] }),
      onSuccess,
    });

    await submit(form, get("save"));
    await settle();

    expect(onSuccess).toHaveBeenCalledWith(null);
    expect(get("failure").textContent).toBe("none");
    expect(queryByRole("alert")).toBeNull();
  });

  it("restores the initial fields after a success with resetOnSuccess", async () => {
    const action = vi.fn().mockResolvedValue({});
    const { form, get } = renderForm({ action, resetOnSuccess: true }, (state) =>
      h(
        Fragment,
        null,
        h("input", { name: "title", defaultValue: "Draft", "data-testid": "title" }),
        h(
          "select",
          { name: "kind", defaultValue: "article", "data-testid": "kind" },
          h("option", { value: "article" }, "Article"),
          h("option", { value: "note" }, "Note"),
        ),
        h("input", { type: "checkbox", name: "draft", "data-testid": "draft" }),
        h("span", { "data-testid": "processing" }, String(state.processing)),
        h("button", { "data-testid": "save" }, "Save"),
      ),
    );
    get("title").value = "Typed";
    get("kind").value = "note";
    get("draft").checked = true;

    await submit(form, get("save"));
    await settle();

    expect(get("title").value).toBe("Draft");
    expect(get("kind").value).toBe("article");
    expect(get("draft").checked).toBe(false);
  });

  it("restores the fields only after onSuccess has finished, with the defaults it brought", async () => {
    // Three values: the default at mount ("Old"), the default onSuccess brings
    // ("New"), and what the user picked ("Typed"). Only a reset after
    // onSuccess, by rendering the fields anew, ends on "New": a reset before
    // onSuccess keeps "Old" (React applies a select's defaultValue at mount
    // only), form.reset() goes back to "Old", and no reset keeps "Typed".
    const done = deferred();
    let setDefault;
    function Page() {
      const [title, setTitle] = useState("Old");
      setDefault = setTitle;
      return h(
        Form,
        {
          action: () => Promise.resolve({}),
          resetOnSuccess: true,
          "data-testid": "form",
          onSuccess: () => done.promise,
        },
        ({ processing }) =>
          h(
            Fragment,
            null,
            h(
              "select",
              { name: "title", defaultValue: title, "data-testid": "kind" },
              h("option", { value: "Old" }, "Old"),
              h("option", { value: "New" }, "New"),
              h("option", { value: "Typed" }, "Typed"),
            ),
            h("span", { "data-testid": "processing" }, String(processing)),
            h("button", { "data-testid": "save" }, "Save"),
          ),
      );
    }
    const view = render(h(Page));
    const get = (id) => view.getByTestId(id);
    get("kind").value = "Typed";

    await submit(get("form"), get("save"));
    await settle();
    // onSuccess still running: still processing, fields untouched.
    expect(get("processing").textContent).toBe("true");
    expect(get("kind").value).toBe("Typed");

    // What onSuccess refreshes (a revalidate()) lands before the reset.
    await act(async () => setDefault("New"));
    expect(get("kind").value).toBe("Typed");
    await act(async () => done.resolve());
    await settle();

    expect(get("processing").textContent).toBe("false");
    expect(get("kind").value).toBe("New");
  });

  it("reports an onSuccess that throws and still finishes the save", async () => {
    const reported = vi.fn();
    const originalReport = globalThis.reportError;
    globalThis.reportError = reported;
    try {
      const boom = new Error("toast failed");
      const action = vi.fn().mockResolvedValue({});
      const { form, get, queryByRole } = renderForm({
        action,
        onSuccess: () => {
          throw boom;
        },
      });

      await submit(form, get("save"));
      await settle();

      expect(reported).toHaveBeenCalledWith(boom);
      expect(get("processing").textContent).toBe("false");
      expect(queryByRole("alert")).toBeNull();
    } finally {
      globalThis.reportError = originalReport;
    }
  });
});

describe("Issue #148 — a save that redirects", () => {
  function redirectingFetch(target) {
    globalThis.fetch = vi.fn().mockResolvedValue(jsonResponse({ $redirect: target }));
  }

  it("follows the redirect and stays busy while the page leaves", async () => {
    redirectingFetch("#saved");
    const createPost = _makeServerFunction({ method: "POST", path: "/posts", segments: [] });
    const onSuccess = vi.fn();
    const { form, get } = renderForm({ action: createPost, onSuccess, resetOnSuccess: true });
    fill(get);

    await submit(form, get("save"));
    await settle();

    // Without a router the runtime loads the target in full.
    expect(window.location.hash).toBe("#saved");
    expect(onSuccess).toHaveBeenCalledWith(null);
    expect(get("processing").textContent).toBe("true");
    // Not reset: the next page replaces this one.
    expectFilled(get);

    await submit(form, get("save"));
    expect(globalThis.fetch).toHaveBeenCalledTimes(1);
  });

  it("gives the form back when the page comes back from the back-forward cache", async () => {
    redirectingFetch("#saved");
    const createPost = _makeServerFunction({ method: "POST", path: "/posts", segments: [] });
    const { form, get } = renderForm({ action: createPost });

    await submit(form, get("save"));
    await settle();
    expect(get("processing").textContent).toBe("true");

    await act(async () => {
      window.dispatchEvent(Object.assign(new Event("pageshow"), { persisted: true }));
    });
    expect(get("processing").textContent).toBe("false");
  });

  it("gives the form back when the page is still there after the hand-off delay", async () => {
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    redirectingFetch("#saved");
    const createPost = _makeServerFunction({ method: "POST", path: "/posts", segments: [] });
    const { form, get } = renderForm({ action: createPost });

    await submit(form, get("save"));
    await act(async () => {
      await vi.advanceTimersByTimeAsync(0);
    });
    expect(get("processing").textContent).toBe("true");

    await act(async () => {
      await vi.advanceTimersByTimeAsync(10_000);
    });
    expect(get("processing").textContent).toBe("false");
  });

  it("finishes as a plain success when a router followed the redirect in place", async () => {
    redirectingFetch("/posts/1");
    const navigate = vi.fn();
    globalThis.__ruact_navigate = navigate;
    const createPost = _makeServerFunction({ method: "POST", path: "/posts", segments: [] });
    const { form, get } = renderForm({ action: createPost });

    await submit(form, get("save"));
    await settle();

    expect(navigate).toHaveBeenCalledWith("/posts/1");
    expect(get("processing").textContent).toBe("false");
  });
});

describe("Issue #148 — a dialog submit is the browser's", () => {
  it("leaves a formmethod=dialog button to the browser: nothing sent, nothing asked, not prevented", async () => {
    const action = vi.fn().mockResolvedValue({});
    const confirm = vi.spyOn(window, "confirm").mockReturnValue(true);
    const native = watchNativeSubmits();
    const { form, get } = renderForm({ action, "data-turbo-confirm": "Sure?" }, (state) =>
      h(
        Fragment,
        null,
        fields(state),
        h("button", { formMethod: "dialog", value: "cancel", "data-testid": "cancel" }, "Cancel"),
      ),
    );

    await submit(form, get("cancel"));
    await settle();
    native.stop();

    expect(action).not.toHaveBeenCalled();
    expect(confirm).not.toHaveBeenCalled();
    expect(native.seen).toHaveLength(1);
    expect(native.seen[0].prevented).toBe(false);
    expect(get("processing").textContent).toBe("false");

    // The save button of the same form still saves.
    await submit(form, get("save"));
    await settle();
    expect(action).toHaveBeenCalledTimes(1);
  });

  it("leaves a formmethod=dialog Cancel to the browser while a save is in flight", async () => {
    const pending = deferred();
    const action = vi.fn(() => pending.promise);
    const { form, get } = renderForm({ action }, (state) =>
      h(
        Fragment,
        null,
        fields(state),
        h("button", { formMethod: "dialog", value: "cancel", "data-testid": "cancel" }, "Cancel"),
      ),
    );

    await submit(form, get("save"));
    expect(get("processing").textContent).toBe("true");
    const native = watchNativeSubmits();
    await submit(form, get("cancel"));
    native.stop();

    expect(action).toHaveBeenCalledTimes(1);
    expect(native.seen).toHaveLength(1);
    expect(native.seen[0].prevented).toBe(false);

    await act(async () => pending.resolve({}));
    await settle();
  });

  it("leaves every submit of a method=dialog form to the browser", async () => {
    const action = vi.fn().mockResolvedValue({});
    const native = watchNativeSubmits();
    const { form, get } = renderForm({ action, method: "dialog" });

    await submit(form, get("save"));
    await settle();
    native.stop();

    expect(action).not.toHaveBeenCalled();
    expect(native.seen[0].prevented).toBe(false);
  });

  it("saves when a button's formmethod overrides a method=dialog form", async () => {
    const action = vi.fn().mockResolvedValue({});
    const { form } = renderForm({ action, method: "dialog" }, () =>
      h("button", { formMethod: "post", "data-testid": "post" }, "Save"),
    );

    await submit(form, form.querySelector("button"));
    await settle();

    expect(action).toHaveBeenCalledTimes(1);
  });
});

describe("Issue #148 — only the submitted form acts", () => {
  it("leaves a plain form portaled out of its children alone", async () => {
    const action = vi.fn().mockResolvedValue({});
    const native = watchNativeSubmits();
    const { form, get, getByTestId } = renderForm({ action }, (state) =>
      h(
        Fragment,
        null,
        fields(state),
        createPortal(
          h(
            "form",
            { "data-testid": "inner" },
            h("input", { name: "q", defaultValue: "search" }),
            h("button", { "data-testid": "inner-save" }, "Search"),
          ),
          document.body,
        ),
      ),
    );
    fill(get);

    await submit(getByTestId("inner"), getByTestId("inner-save"));
    await settle();
    native.stop();

    expect(action).not.toHaveBeenCalled();
    expect(native.seen).toHaveLength(1);
    expect(native.seen[0].target).toBe(getByTestId("inner"));
    expect(native.seen[0].prevented).toBe(false);
    expect(get("processing").textContent).toBe("false");
    expect(form.hasAttribute("aria-busy")).toBe(false);
  });

  it("lets a Form portaled out of another Form's children send only its own fields", async () => {
    const outer = vi.fn().mockResolvedValue({});
    const inner = vi.fn().mockResolvedValue({});
    const { get, getByTestId } = renderForm({ action: outer }, (state) =>
      h(
        Fragment,
        null,
        fields(state),
        createPortal(
          h(
            Form,
            { action: inner, "data-testid": "inner" },
            h("input", { name: "comment[body]", defaultValue: "Nice" }),
            h("button", { "data-testid": "inner-save" }, "Comment"),
          ),
          document.body,
        ),
      ),
    );
    fill(get);

    await submit(getByTestId("inner"), getByTestId("inner-save"));
    await settle();

    expect(outer).not.toHaveBeenCalled();
    expect(inner).toHaveBeenCalledTimes(1);
    expect(Object.fromEntries(inner.mock.calls[0][0].entries())).toEqual({ "comment[body]": "Nice" });
  });
});

describe("Issue #148 — what the form knows of its own call", () => {
  beforeEach(() => {
    vi.spyOn(console, "error").mockImplementation(() => {});
  });

  // Each server function answers by path: `/posts` is the save.
  function answerByPath(answers) {
    globalThis.fetch = vi.fn((url) => {
      const answer = answers[url];
      return typeof answer === "function" ? answer() : Promise.resolve(answer);
    });
  }
  const makeCreatePost = () => _makeServerFunction({ method: "POST", path: "/posts", segments: [] });
  const makeAudit = () => _makeServerFunction({ method: "POST", path: "/audit", segments: [] });
  const makeArchive = () => _makeServerFunction({ method: "POST", path: "/archive", segments: [] });
  const prepare = () => new Promise((resolve) => setTimeout(resolve, 0));

  it("finishes and resets when another call redirects while its own save is in flight", async () => {
    const own = deferred();
    answerByPath({ "/posts": () => own.promise, "/archive": jsonResponse({ $redirect: "#elsewhere" }) });
    const createPost = makeCreatePost();
    const archive = makeArchive();
    const onSuccess = vi.fn();
    const { form, get } = renderForm({ action: createPost, onSuccess, resetOnSuccess: true });
    fill(get);

    await submit(form, get("save"));
    expect(get("processing").textContent).toBe("true");
    // Another component's call redirects (in full) meanwhile.
    await act(async () => {
      await archive({});
    });
    expect(window.location.hash).toBe("#elsewhere");

    await act(async () => own.resolve(jsonResponse({ id: 1 })));
    await settle();

    expect(onSuccess).toHaveBeenCalledWith({ id: 1 });
    expect(get("processing").textContent).toBe("false");
    // resetOnSuccess ran: its own save did not redirect.
    expect(get("title").value).toBe("");
    expect(get("draft").checked).toBe(false);
  });

  it("knows its own save inside an async wrapper: another call's redirect does not hold the form", async () => {
    const own = deferred();
    answerByPath({ "/posts": () => own.promise, "/archive": jsonResponse({ $redirect: "#elsewhere" }) });
    globalThis.__ruact_revalidate = vi.fn().mockResolvedValue(undefined);
    const createPost = makeCreatePost();
    const archive = makeArchive();
    const action = async (data) => {
      await prepare();
      return withRefresh(createPost)(data);
    };
    const onSuccess = vi.fn();
    const { form, get } = renderForm({ action, onSuccess, resetOnSuccess: true });
    fill(get);

    await submit(form, get("save"));
    await settle();
    await act(async () => {
      await archive({});
    });
    expect(window.location.hash).toBe("#elsewhere");
    await act(async () => own.resolve(jsonResponse({ id: 1 })));
    await settle();

    expect(onSuccess).toHaveBeenCalledWith({ id: 1 });
    expect(get("processing").textContent).toBe("false");
    expect(get("title").value).toBe("");
  });

  it("stays busy when the wrapper's own save redirects", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(jsonResponse({ $redirect: "#saved" }));
    const createPost = makeCreatePost();
    const action = async (formData) => {
      await prepare();
      return createPost(formData);
    };
    const { form, get } = renderForm({ action });

    await submit(form, get("save"));
    await settle();
    await settle();

    expect(window.location.hash).toBe("#saved");
    expect(get("processing").textContent).toBe("true");
  });

  it("takes a JSON-encoded string answer as a success inside an async wrapper", async () => {
    // `render json: "ok".to_json` sends `"ok"`.
    globalThis.fetch = vi.fn().mockResolvedValue(railsRenderJson(JSON.stringify("ok")));
    globalThis.__ruact_revalidate = vi.fn().mockResolvedValue(undefined);
    const createPost = makeCreatePost();
    const action = async (data) => {
      await prepare();
      return withRefresh(createPost)(data);
    };
    const onSuccess = vi.fn();
    const { form, get, queryByRole } = renderForm({ action, onSuccess });

    await submit(form, get("save"));
    await settle();
    await settle();

    expect(onSuccess).toHaveBeenCalledWith("ok");
    expect(get("failure").textContent).toBe("none");
    expect(queryByRole("alert")).toBeNull();
  });

  it("keeps the messages of the wrapper's own save when the refresh after it fails", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(jsonResponse({ errors: { title: ["Title is too short"] } }));
    globalThis.__ruact_revalidate = vi.fn().mockRejectedValue(new Error("refresh failed"));
    const createPost = makeCreatePost();
    const action = async (data) => {
      await prepare();
      return withRefresh(createPost)(data);
    };
    const { form, get, queryByRole } = renderForm({ action });
    fill(get);

    await submit(form, get("save"));
    await settle();
    await settle();

    expect(get("title-errors").textContent).toBe("Title is too short");
    expect(get("failure").textContent).toBe("none");
    expect(queryByRole("alert")).toBeNull();
    expectFilled(get);
  });

  it("judges the call that sent the form's data, not a server function the wrapper called first", async () => {
    answerByPath({ "/audit": jsonResponse({ ok: true }), "/posts": textResponse("<html>captive portal</html>") });
    const audit = makeAudit();
    const createPost = makeCreatePost();
    const action = async (data) => {
      await audit({ step: "before" });
      return createPost(data);
    };
    const onSuccess = vi.fn();
    const { form, get, getByRole } = renderForm({ action, onSuccess });

    await submit(form, get("save"));
    await settle();
    await settle();

    expect(onSuccess).not.toHaveBeenCalled();
    expect(get("failure").textContent).toBe("null|true");
    expect(getByRole("alert").textContent).toMatch(/did not confirm the save/);
  });

  it("keeps the fallback when the action converts the FormData into something else", async () => {
    const own = deferred();
    answerByPath({ "/posts": () => own.promise, "/archive": jsonResponse({ $redirect: "#elsewhere" }) });
    const createPost = makeCreatePost();
    const archive = makeArchive();
    const action = (data) => createPost(Object.fromEntries(data));
    const onSuccess = vi.fn();
    const { form, get, getByRole } = renderForm({ action, onSuccess });

    // Unseen, a string is taken as the text it most likely is.
    globalThis.fetch = vi.fn().mockResolvedValue(railsRenderJson(JSON.stringify("ok")));
    await submit(form, get("save"));
    await settle();
    expect(onSuccess).not.toHaveBeenCalled();
    expect(getByRole("alert").textContent).toMatch(/did not confirm the save/);

    // Unseen, any full-load redirect during the save holds the form.
    answerByPath({ "/posts": () => own.promise, "/archive": jsonResponse({ $redirect: "#elsewhere" }) });
    await submit(form, get("save"));
    await act(async () => {
      await archive({});
    });
    await act(async () => own.resolve(jsonResponse({ id: 1 })));
    await settle();
    expect(onSuccess).toHaveBeenCalledWith({ id: 1 });
    expect(get("processing").textContent).toBe("true");
  });

  it("keeps the fallback when one action sends the same FormData twice", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(jsonResponse({ id: 1 }));
    globalThis.__ruact_revalidate = vi.fn().mockRejectedValue(new Error("refresh failed"));
    const createPost = makeCreatePost();
    const action = async (data) => {
      await createPost(data);
      return withRefresh(createPost)(data);
    };
    const onSuccess = vi.fn();
    const { form, get, getByRole } = renderForm({ action, onSuccess });
    fill(get);

    await submit(form, get("save"));
    await settle();
    await settle();

    // Which call was the save is not known: no success is claimed.
    expect(globalThis.fetch).toHaveBeenCalledTimes(2);
    expect(onSuccess).not.toHaveBeenCalled();
    expect(get("failure").textContent).toBe("null|true");
    expect(getByRole("alert").textContent).toMatch(/may already be saved/);
    expectFilled(get);
  });

  it("leaves what any other caller of the server function receives as it was", async () => {
    const createPost = makeCreatePost();
    globalThis.fetch = vi.fn().mockResolvedValue(railsRenderJson(JSON.stringify("ok")));
    await expect(createPost({})).resolves.toBe("ok");
    globalThis.fetch = vi.fn().mockResolvedValue(textResponse("<html>portal</html>"));
    await expect(createPost({})).resolves.toBe("<html>portal</html>");
    globalThis.fetch = vi.fn().mockResolvedValue(jsonResponse({ errors: { title: ["short"] } }));
    globalThis.__ruact_revalidate = vi.fn().mockRejectedValue(new Error("refresh failed"));
    await expect(withRefresh(createPost)({})).rejects.toThrow("refresh failed");
    globalThis.fetch = vi.fn().mockResolvedValue(jsonResponse({ id: 1 }));
    await expect(withRefresh(createPost)(new FormData())).rejects.toThrow("refresh failed");
  });

  it("shows the messages of an answer whose refresh then fails (withRefresh)", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(jsonResponse({ errors: { title: ["Title is too short"] } }));
    globalThis.__ruact_revalidate = vi.fn().mockRejectedValue(new Error("refresh failed"));
    const createPost = withRefresh(makeCreatePost());
    const onSuccess = vi.fn();
    const { form, get, queryByRole } = renderForm({ action: createPost, onSuccess });
    fill(get);

    await submit(form, get("save"));
    await settle();

    expect(globalThis.__ruact_revalidate).toHaveBeenCalledTimes(1);
    expect(get("title-errors").textContent).toBe("Title is too short");
    expect(get("failure").textContent).toBe("none");
    expect(queryByRole("alert")).toBeNull();
    expect(onSuccess).not.toHaveBeenCalled();
    expectFilled(get);
    expect(get("processing").textContent).toBe("false");
  });

  it("treats a 500 whose body carries an errors map as a failure, not as messages", async () => {
    const action = vi.fn().mockRejectedValue(
      new RuactActionError({ name: "/posts", status: 500, body: { errors: { title: ["is taken"] } }, response: null }),
    );
    const { form, get, getByRole } = renderForm({ action });
    fill(get);

    await submit(form, get("save"));
    await settle();

    expect(get("title-errors").textContent).toBe("");
    expect(get("failure").textContent).toBe("500|true");
    expect(getByRole("alert").textContent).toBe(
      "The server answered 500: it may already be saved. Check before you send it again.",
    );
    expectFilled(get);
  });
});

describe("Issue #148 — a save whose refresh then fails", () => {
  let logged;
  beforeEach(() => {
    logged = vi.spyOn(console, "error").mockImplementation(() => {});
  });

  it.each([
    ["withRefresh", (fn) => withRefresh(fn), () => {}],
    ["autoRevalidate", (fn) => fn, () => configureRuactRuntime({ autoRevalidate: true })],
    [
      "an async wrapper with withRefresh",
      (fn) => async (data) => {
        await new Promise((resolve) => setTimeout(resolve, 0));
        return withRefresh(fn)(data);
      },
      () => {},
    ],
  ])("%s: the save succeeded, so onSuccess and the reset run, the refresh error is logged, no failure shows", async (_name, wrap, setup) => {
    setup();
    try {
      const refreshError = new Error("refresh failed");
      globalThis.fetch = vi.fn().mockResolvedValue(jsonResponse({ id: 1 }));
      globalThis.__ruact_revalidate = vi.fn().mockRejectedValue(refreshError);
      const action = wrap(_makeServerFunction({ method: "POST", path: "/posts", segments: [] }));
      const onSuccess = vi.fn();
      const { form, get, queryByRole } = renderForm({ action, onSuccess, resetOnSuccess: true });
      fill(get);

      await submit(form, get("save"));
      await settle();
      await settle();

      expect(globalThis.__ruact_revalidate).toHaveBeenCalledTimes(1);
      expect(onSuccess).toHaveBeenCalledWith({ id: 1 });
      expect(get("failure").textContent).toBe("none");
      expect(queryByRole("alert")).toBeNull();
      expect(get("title").value).toBe("");
      expect(get("processing").textContent).toBe("false");
      expect(logged).toHaveBeenCalledWith(refreshError);
    } finally {
      configureRuactRuntime({ autoRevalidate: false });
    }
  });

  it("is a failure when the action fails on its own after the save", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(jsonResponse({ id: 1 }));
    const createPost = _makeServerFunction({ method: "POST", path: "/posts", segments: [] });
    const action = async (data) => {
      await createPost(data);
      throw new Error("the wrapper failed");
    };
    const onSuccess = vi.fn();
    const { form, get, getByRole } = renderForm({ action, onSuccess });

    await submit(form, get("save"));
    await settle();

    expect(onSuccess).not.toHaveBeenCalled();
    expect(getByRole("alert").textContent).toMatch(/did not confirm the save/);
  });

  it("is unconfirmed when the answer was not JSON, refresh or not", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(textResponse("<html>captive portal</html>"));
    globalThis.__ruact_revalidate = vi.fn().mockRejectedValue(new Error("refresh failed"));
    const action = withRefresh(_makeServerFunction({ method: "POST", path: "/posts", segments: [] }));
    const onSuccess = vi.fn();
    const { form, get, getByRole } = renderForm({ action, onSuccess });

    await submit(form, get("save"));
    await settle();

    expect(onSuccess).not.toHaveBeenCalled();
    expect(get("failure").textContent).toBe("null|true");
    expect(getByRole("alert").textContent).toMatch(/did not confirm the save/);
  });
});

describe("Issue #148 — what Rails' render json: sends", () => {
  beforeEach(() => {
    vi.spyOn(console, "error").mockImplementation(() => {});
  });

  it("takes render json: \"ok\".to_json (a JSON string) as a success", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(railsRenderJson(JSON.stringify("ok")));
    const onSuccess = vi.fn();
    const { form, get, queryByRole } = renderForm({
      action: _makeServerFunction({ method: "POST", path: "/posts", segments: [] }),
      onSuccess,
    });

    await submit(form, get("save"));
    await settle();

    expect(onSuccess).toHaveBeenCalledWith("ok");
    expect(queryByRole("alert")).toBeNull();
  });

  it("cannot read render json: \"ok\": Rails sends the bare ok, which is not JSON", async () => {
    const response = railsRenderJson("ok");
    expect(await response.text()).toBe("ok");
    globalThis.fetch = vi.fn().mockResolvedValue(railsRenderJson("ok"));
    const onSuccess = vi.fn();
    const { form, get, getByRole } = renderForm({
      action: _makeServerFunction({ method: "POST", path: "/posts", segments: [] }),
      onSuccess,
    });
    fill(get);

    await submit(form, get("save"));
    await settle();

    expect(onSuccess).not.toHaveBeenCalled();
    expect(get("failure").textContent).toBe("null|true");
    expect(getByRole("alert").textContent).toBe(
      "The server did not confirm the save: it may already be saved. Check before you send it again.",
    );
    expectFilled(get);
  });

  it("takes a 2xx answer that is not JSON as unconfirmed", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(textResponse("<html>captive portal</html>"));
    const onSuccess = vi.fn();
    const { form, get, getByRole } = renderForm({
      action: _makeServerFunction({ method: "POST", path: "/posts", segments: [] }),
      onSuccess,
    });

    await submit(form, get("save"));
    await settle();

    expect(onSuccess).not.toHaveBeenCalled();
    expect(get("failure").textContent).toBe("null|true");
    expect(getByRole("alert").textContent).toMatch(/did not confirm the save/);
  });
});

describe("Issue #148 — the clicked button goes with the fields", () => {
  it("sends the button's name and value once where FormData takes the submitter", async () => {
    const action = vi.fn().mockResolvedValue({});
    const { form, get } = renderForm({ action });

    await submit(form, get("save"));
    await settle();

    expect(action.mock.calls[0][0].getAll("commit")).toEqual(["Save"]);
  });

  it("sends them once where FormData ignores the submitter argument (an older browser)", async () => {
    stubFormDataWithoutSubmitter();
    const action = vi.fn().mockResolvedValue({});
    const { form, get } = renderForm({ action }, (state) =>
      h(
        Fragment,
        null,
        fields(state),
        h("button", { name: "intent", value: "publish", "data-testid": "publish" }, "Publish"),
      ),
    );
    fill(get);

    await submit(form, get("publish"));
    await settle();

    const sent = action.mock.calls[0][0];
    expect(sent.getAll("intent")).toEqual(["publish"]);
    expect(sent.has("commit")).toBe(false);
    expect(sent.get("post[title]")).toBe("Hi");
  });

  it("sends a hidden field and the button that share a name both, on an older browser", async () => {
    stubFormDataWithoutSubmitter();
    const action = vi.fn().mockResolvedValue({});
    const { form, get } = renderForm({ action }, () =>
      h(
        Fragment,
        null,
        h("input", { type: "hidden", name: "intent", value: "draft" }),
        h("button", { name: "intent", value: "publish", "data-testid": "publish" }, "Publish"),
      ),
    );

    await submit(form, get("publish"));
    await settle();

    expect(action.mock.calls[0][0].getAll("intent")).toEqual(["draft", "publish"]);
  });

  it.each([
    ["where FormData takes the submitter", () => {}],
    ["on an older browser", stubFormDataWithoutSubmitter],
  ])("adds no bare entry for an image button %s", async (_name, setup) => {
    setup();
    const action = vi.fn().mockResolvedValue({});
    const { form } = renderForm({ action }, () =>
      h(Fragment, null, h("input", { name: "q", defaultValue: "x" }), h("input", { type: "image", name: "go", alt: "Go" })),
    );

    await submit(form, form.querySelector('input[type="image"]'));
    await settle();

    const names = [...action.mock.calls[0][0].keys()];
    expect(names).not.toContain("go");
    expect(names).toContain("q");
  });

  it("builds the FormData from the form once, so a formdata listener runs once and adds no duplicate", async () => {
    stubFormDataFiringFormdata();
    const action = vi.fn().mockResolvedValue({});
    const listener = vi.fn((event) => event.formData.set("commit", "Save"));
    const onDocument = vi.fn();
    document.addEventListener("formdata", onDocument);
    try {
      const { form, get } = renderForm({ action });
      form.addEventListener("formdata", listener);

      await submit(form, get("save"));
      await settle();

      expect(action.mock.calls[0][0].getAll("commit")).toEqual(["Save"]);
      expect(listener).toHaveBeenCalledTimes(1);
      expect(onDocument).toHaveBeenCalledTimes(1);
    } finally {
      document.removeEventListener("formdata", onDocument);
    }
  });
});

describe("Issue #148 — answers that are not the value the action resolves", () => {
  beforeEach(() => {
    vi.spyOn(console, "error").mockImplementation(() => {});
  });

  const makeCreatePost = () => _makeServerFunction({ method: "POST", path: "/posts", segments: [] });

  it("takes a 204 whose refresh then fails as a success", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(emptyResponse());
    globalThis.__ruact_revalidate = vi.fn().mockRejectedValue(new Error("refresh failed"));
    const onSuccess = vi.fn();
    const { form, get, queryByRole } = renderForm({
      action: withRefresh(makeCreatePost()),
      onSuccess,
      resetOnSuccess: true,
    });
    fill(get);

    await submit(form, get("save"));
    await settle();
    await settle();

    expect(onSuccess).toHaveBeenCalledWith(null);
    expect(queryByRole("alert")).toBeNull();
    expect(get("title").value).toBe("");
  });

  // A wrapper with a block body and no `return` resolves undefined: what the
  // save answered is read from its own call.
  it("shows the messages of a save whose wrapper returns nothing", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(jsonResponse({ errors: { title: ["Title is too short"] } }));
    const createPost = makeCreatePost();
    const onSuccess = vi.fn();
    const { form, get } = renderForm({
      action: async (data) => {
        await createPost(data);
      },
      onSuccess,
      resetOnSuccess: true,
    });
    fill(get);

    await submit(form, get("save"));
    await settle();

    expect(get("title-errors").textContent).toBe("Title is too short");
    expect(onSuccess).not.toHaveBeenCalled();
    expectFilled(get);
  });

  it("is unconfirmed when the wrapper returns nothing and the answer was not JSON", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(textResponse("<html>captive portal</html>"));
    const createPost = makeCreatePost();
    const onSuccess = vi.fn();
    const { form, get, getByRole } = renderForm({
      action: async (data) => {
        await createPost(data);
      },
      onSuccess,
    });

    await submit(form, get("save"));
    await settle();

    expect(onSuccess).not.toHaveBeenCalled();
    expect(get("failure").textContent).toBe("null|true");
    expect(getByRole("alert").textContent).toMatch(/did not confirm the save/);
  });

  it("drops the earlier messages when a later save succeeds and only its refresh fails", async () => {
    globalThis.fetch = vi
      .fn()
      .mockResolvedValueOnce(jsonResponse({ errors: { title: ["Title is too short"] } }))
      .mockResolvedValueOnce(jsonResponse({ id: 1 }));
    globalThis.__ruact_revalidate = vi
      .fn()
      .mockResolvedValueOnce(undefined)
      .mockRejectedValueOnce(new Error("refresh failed"));
    const onSuccess = vi.fn();
    const { form, get } = renderForm({ action: withRefresh(makeCreatePost()), onSuccess });

    await submit(form, get("save"));
    await settle();
    await settle();
    expect(get("title-errors").textContent).toBe("Title is too short");

    await submit(form, get("save"));
    await settle();
    await settle();

    expect(onSuccess).toHaveBeenCalledWith({ id: 1 });
    expect(get("title-errors").textContent).toBe("");
  });

  it("sends the fields of a submit that has no submitter", async () => {
    const action = vi.fn().mockResolvedValue({});
    const { form, get } = renderForm({ action });
    fill(get);

    await submit(form);
    await settle();

    expect(action).toHaveBeenCalledTimes(1);
    expect(action.mock.calls[0][0].get("post[title]")).toBe("Hi");
    expect(action.mock.calls[0][0].has("commit")).toBe(false);
  });
});

// Issue #157 — what a server function call that renders the page again
// answers without messages: the render's status, an empty body, and the
// JSON content type of a function call.
describe("Issue #157 — an empty JSON answer of a page render", () => {
  const createPost = () => _makeServerFunction({ method: "POST", path: "/posts", segments: [] });

  it.each([200, 201])("resolves a direct call with null on a %i", async (status) => {
    globalThis.fetch = vi.fn().mockResolvedValue(textResponse("", { status, contentType: "application/json" }));

    await expect(createPost()(new FormData())).resolves.toBeNull();
  });

  it.each([200, 201])("takes a %i as a success: onSuccess(null), no alert", async (status) => {
    globalThis.fetch = vi.fn().mockResolvedValue(textResponse("", { status, contentType: "application/json" }));
    const onSuccess = vi.fn();
    const { form, get, queryByRole } = renderForm({ action: createPost(), onSuccess });
    fill(get);

    await submit(form, get("save"));
    await settle();

    expect(onSuccess).toHaveBeenCalledWith(null);
    expect(get("failure").textContent).toBe("none");
    expect(queryByRole("alert")).toBeNull();
  });

  it("shows a 422 without an errors map as a rejected request", async () => {
    globalThis.fetch = vi.fn().mockResolvedValue(textResponse("", { status: 422, contentType: "application/json" }));
    const onSuccess = vi.fn();
    const { form, get, getByRole } = renderForm({ action: createPost(), onSuccess });
    fill(get);

    await submit(form, get("save"));
    await settle();

    expectFilled(get);
    expect(get("failure").textContent).toBe("422|false");
    expect(getByRole("alert").textContent).toBe("The server rejected the request (status 422).");
    expect(onSuccess).not.toHaveBeenCalled();
  });
});
