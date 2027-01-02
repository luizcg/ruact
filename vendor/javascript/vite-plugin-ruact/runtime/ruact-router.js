/**
 * RSC client-side router.
 *
 * Intercepts same-origin <a> clicks and <form> submits, fetches the Flight
 * payload for the new URL, decodes it with React's Flight client (Story 18-1),
 * and:
 *   1. Calls onNavigate(tree) as soon as row 0 arrives (shows Suspense fallback)
 *   2. Lets the client resolve deferred Suspense rows as they stream in
 *
 * Also handles popstate for browser back/forward.
 */

import { setBoundaryErrorHandler } from "./suspense-boundary.js";
import { LEAVE_EVENT, openPage } from "./page-stream.js";

// Errors already reported once (by a Suspense boundary) that navigate() must
// not report again on their way out to a revalidate() caller.
const _alreadyReported = new WeakSet();

let _onNavigate     = null;
let _onError        = null;
let _currentAbort   = null;

// Story 19-2 — whether the page on screen is a document the router stopped
// and has not replaced yet (a new tree, a full load, a native submit), or a
// page it showed whose rows' stream a later navigation cut (Issue #161); and
// the address (path and query string) the page on screen was shown under,
// which a `#anchor` does not leave.
let _pageStopped    = false;
let _renderedPath   = null;

// Issue #161 — the signal of the navigation whose page is on screen while its
// rows still stream: aborting it cuts them.
let _streaming      = null;

// Issue #161 — the navigation Back or Forward started, until its page is on
// screen: the address coming back to the page on screen first cancels it.
let _traversal      = null;

// Issue #146 — the forms with a submission in flight, each with what puts its
// submitter and its `aria-busy` back as they were.
const _submissions  = new Map();

// Issue #146 — how long a form handed to the browser (a native submit, a full
// load) stays busy when the page is still there: the answer was a download or
// a `204`, which leave the page in place.
const _HANDED_OFF_MS = 10_000;

/**
 * @param {object}   opts
 * @param {function} opts.onNavigate     - called with the new React element tree and
 *                                         `{ path }`, the path of the URL the tree came
 *                                         from; `{}` for a 422 answered in place, the
 *                                         page the form was on (Issue #161)
 * @param {function} [opts.onError]      - called with an Error when navigation fails,
 *                                         or when a Suspense child's row is an error
 * @param {function} [opts.onBoundaryError] - called, too, when a Suspense child's
 *                                         row is an error (the bootstrap's development
 *                                         overlay — Story 19-1); not for a navigation
 */
export function setupRouter({ onNavigate, onError = null, onBoundaryError = null }) {
  _onNavigate     = onNavigate;
  _onError        = onError;
  _pageStopped    = false;
  _streaming      = null;
  _renderedPath   = typeof location === "undefined" ? null : location.pathname + location.search;
  setBoundaryErrorHandler((error) => {
    console.error(error.message);
    onBoundaryError?.(error);
    _onError?.(error);
  });

  // Bubble phase, on the document: the app's own handlers (React's, which
  // listen on the root container, and any other) run first, so an
  // `onSubmit`/`onClick` that calls preventDefault() keeps the event. In the
  // capture phase the router decided before them: a React form that handles
  // its own submit (the scaffold's) also got a router fetch of its URL.
  document.addEventListener("click",  handleClick);
  document.addEventListener("submit", handleSubmit);
  window.addEventListener("popstate", handlePopstate);
  window.addEventListener("pageshow", handlePageshow);

  // Story 8.2 — publish the revalidate handle the runtime helper reads.
  // `push: false` so a revalidate does NOT add a history entry —
  // semantically it's a refetch-in-place, not a navigation.
  // `scroll: false` keeps the viewport stable after the React tree swap.
  // `throwOnError: true` (Story 8.2 review patch R7, 2026-05-17) makes
  // `await revalidate()` reject on a failed Flight fetch — the
  // default navigate() path swallows-and-forwards to onError, which is
  // what link clicks and form submits want, but a programmatic
  // `revalidate()` caller HAS to be able to branch on success vs.
  // failure.
  // `leave: false` (Story 19-2): revalidate() stays on the page, so a
  // document still streaming is not stopped — stopping it would also fail the
  // page's other requests in flight (a server function, a useQuery).
  globalThis.__ruact_revalidate = (target) =>
    navigate(target ?? location.pathname + location.search, {
      push: false,
      scroll: false,
      throwOnError: true,
      leave: false,
    });
}

export function teardownRouter() {
  document.removeEventListener("click",  handleClick);
  document.removeEventListener("submit", handleSubmit);
  window.removeEventListener("popstate", handlePopstate);
  window.removeEventListener("pageshow", handlePageshow);
  for (const release of Array.from(_submissions.values())) release();
  _onNavigate     = null;
  _onError        = null;
  _currentAbort   = null;
  _traversal      = null;
  _streaming      = null;
  setBoundaryErrorHandler(null);
  // Story 8.2 — tear down the revalidate handle so a subsequent
  // setupRouter()-less code path (e.g., SSR) fails LOUDLY at the first
  // revalidate() call instead of using a stale handle.
  if (globalThis.__ruact_revalidate) delete globalThis.__ruact_revalidate;
}

// ---------------------------------------------------------------------------
// Link interception
// ---------------------------------------------------------------------------

export function shouldIntercept(anchor) {
  if (!anchor) return false;
  if (anchor.getAttribute("data-ruact") === "false") return false;
  if (anchor.target && anchor.target !== "_self") return false;
  if (anchor.hasAttribute("download")) return false;

  const href = anchor.getAttribute("href") || "";
  if (!href || href.startsWith("#")) return false;
  if (/^(mailto:|tel:|javascript:)/i.test(href)) return false;

  try {
    const url = new URL(href, location.href);
    if (url.origin !== location.origin) return false;
  } catch {
    return false;
  }

  return true;
}

function handleClick(event) {
  if (event.defaultPrevented) return;
  if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
  if (event.button !== 0) return;

  const anchor = event.target.closest("a[href]");
  if (!shouldIntercept(anchor)) return;

  const url = new URL(anchor.getAttribute("href"), location.href);
  // Story 19-2 — this page with a `#anchor`: the browser scrolls; nothing to
  // fetch, and a page still streaming is not left.
  if (url.hash && url.pathname + url.search === location.pathname + location.search) return;

  event.preventDefault();
  navigate(url.pathname + url.search + url.hash);
}

// ---------------------------------------------------------------------------
// Form interception
// ---------------------------------------------------------------------------

/**
 * Returns true if the form submission should be intercepted by the RSC router.
 *
 * Story 8.2 review patches R5 + R6 (2026-05-17) + R15 (2026-05-17):
 *   - R5: `<button formAction=...>` overrides the form's `action`. Empty
 *     `formaction=""` is a VALID override (submit to current URL); only
 *     the absence of the attribute falls through to `form.action`.
 *   - R6: `<form method="dialog">` AND `<button formmethod="dialog">`
 *     are browser primitives that close the enclosing `<dialog>` — the
 *     router has no business fetching anything for either.
 *   - R15: `<button formtarget="_blank">` overrides the form's `target`.
 *     Effective method/target/action are resolved BEFORE the guard so
 *     every native override participates in the interception decision.
 */
export function shouldInterceptForm(form, submitter = null) {
  if (!form || form.tagName !== "FORM") return false;
  if (form.getAttribute("data-ruact") === "false") return false;

  // R15: resolve effective method/target/action HONORING submitter
  // overrides BEFORE the guard, so dialog/cross-origin checks see what
  // the browser would actually use.
  const { method, target, action, actionExplicitlyEmpty } = _effectiveSubmission(form, submitter);

  // R6 + R15: method="dialog" — either at the form level or via the
  // submitter's `formmethod` — closes the enclosing <dialog>; don't
  // fetch anything.
  if (method === "dialog") return false;

  // R15: native target check uses the effective target so a
  // `<button formtarget="_blank">` opt-out is honored.
  if (target && target !== "_self") return false;

  // R5 + R15: empty-string action ("") is a VALID native override
  // meaning "submit to current URL" — only the missing-attribute path
  // falls through to "submit to current URL" via the same default. A
  // truly missing action (null + no submitter override) also means
  // current-URL, so both paths return true here.
  if (action === "" || action == null) return true;
  if (actionExplicitlyEmpty) return true;

  try {
    const url = new URL(action, location.href);
    if (url.origin !== location.origin) return false;
  } catch {
    return false;
  }

  return true;
}

/**
 * R15: resolves the EFFECTIVE method / target / action of a submit
 * event, honoring submitter overrides per the browser-native algorithm.
 * Centralized so `shouldInterceptForm` and `_submitForm` see the same
 * resolution — pre-R15 they computed each piece in separate places and
 * drifted (e.g. submitter `formmethod` was used at request time but
 * not at guard time).
 *
 * `actionExplicitlyEmpty` distinguishes `formaction=""` (a valid native
 * override) from "submitter present but no formaction attribute" (fall
 * through to `form.action`). The empty-string override means "submit to
 * the current URL" regardless of what the form's `action` says.
 */
function _effectiveSubmission(form, submitter) {
  const hasAttr = (el, name) =>
    el && typeof el.hasAttribute === "function" && el.hasAttribute(name);

  const submitterHasAction = hasAttr(submitter, "formAction");
  const submitterHasMethod = hasAttr(submitter, "formMethod");
  const submitterHasTarget = hasAttr(submitter, "formTarget");
  const submitterAction = submitterHasAction ? submitter.getAttribute("formAction") : null;
  const submitterMethod = submitterHasMethod ? submitter.getAttribute("formMethod") : null;
  const submitterTarget = submitterHasTarget ? submitter.getAttribute("formTarget") : null;

  // R15: empty `formaction=""` IS a valid override (submit to current
  // URL). Use the `hasAttribute` check to disambiguate "explicit empty"
  // from "absent attribute" — only the latter falls through to
  // `form.action`.
  const action = submitterHasAction ? submitterAction : form.getAttribute("action");
  const actionExplicitlyEmpty = submitterHasAction && submitterAction === "";

  // R18 (2026-05-17): same fix for `formtarget`. A present-but-empty
  // submitter `formtarget=""` is a VALID override that resets the
  // effective target to the default (same-window, equivalent to `_self`).
  // Previously the `||` fallthrough discarded the empty submitter
  // override and let the form-level `target="_blank"` win, causing the
  // router to skip an opt-in same-window submission.
  // `formmethod=""` follows the same rule for consistency.
  const target = submitterHasTarget ? submitterTarget : form.getAttribute("target");
  const method = submitterHasMethod
    ? submitterMethod
    : form.getAttribute("method");

  return {
    method: (method || "get").toLowerCase(),
    target: target || null, // empty string normalizes to null (default same-window)
    action,
    actionExplicitlyEmpty,
  };
}

// A submit the app's own handler prevented (a React form that handles its own
// submit, a function `action`) never reaches past the first line: that code owns
// the submit, and any question to ask before it.
function handleSubmit(event) {
  if (event.defaultPrevented) return;

  const form = event.target;
  const submitter = event.submitter ?? null;
  // Issue #146 — a second click, or Enter, while this form's request is in
  // flight: nothing is sent, and nothing is asked again. Whichever button it
  // came through: one the router would leave to the browser (`formtarget`,
  // another `formaction`) would otherwise send the form a second time. A button
  // that only closes the form's <dialog> sends nothing, and still closes it.
  if (_submissions.has(form)) {
    if (_effectiveSubmission(form, submitter).method !== "dialog") event.preventDefault();
    return;
  }
  // R5: pass `event.submitter` so the guard inspects the button's
  // `formAction` override when one was clicked. React 19 sets
  // `event.submitter.formAction` to its `javascript:throw` placeholder
  // for function-action buttons; the URL-origin check in
  // `shouldInterceptForm` rejects it cleanly, preventing a double-fire
  // when the form's own `action` is still a parseable same-origin URL.
  if (!shouldInterceptForm(form, submitter)) {
    // Issue #146 — the browser submits this one (`data-ruact="false"`, another
    // origin, another target). Nothing else on a ruact page asks its
    // `data-turbo-confirm`, unless a layout of the app's own loads Turbo and
    // Turbo takes the form: Turbo then asks, and asking here too would ask twice.
    if (!_asksBeforeTheBrowser(form, submitter)) return;
    if (!_confirmed(form, submitter)) event.preventDefault();
    return;
  }

  event.preventDefault();
  if (!_confirmed(form, submitter)) return;
  // R11: forward the submitter to `_submitForm` so the actual fetch
  // honors the submitter's `formaction` / `formmethod` overrides AND
  // includes the submitter's name/value in the FormData payload — the
  // browser's default form-submit behaviour. Without this, a same-
  // origin `<button formaction="/other">` would pass interception but
  // the router would still fetch the form's own `action`, and a
  // `<button name="op" value="delete">` clicked submitter would be
  // dropped from the body.
  _submitForm(form, submitter);
}

// ---------------------------------------------------------------------------
// Issue #146 — Turbo's form attributes, on a page that does not load Turbo
// ---------------------------------------------------------------------------

// `data-turbo-confirm`, the submitter's ahead of the form's, as Turbo reads it.
// An empty value still asks, as in Turbo.
function _confirmation(form, submitter) {
  for (const element of [submitter, form]) {
    if (element?.hasAttribute?.("data-turbo-confirm")) return element.getAttribute("data-turbo-confirm");
  }
  return null;
}

// The browser's own dialog, as Turbo's default is. It is modal: no other submit
// is handled while it is open.
function _confirmed(form, submitter) {
  const message = _confirmation(form, submitter);
  return message === null || window.confirm(message);
}

function _asksBeforeTheBrowser(form, submitter) {
  if (!form || form.tagName !== "FORM") return false;
  // A <dialog> form sends nothing: it closes the dialog. Turbo does not ask either.
  if (_effectiveSubmission(form, submitter).method === "dialog") return false;
  return !_turboTakes(form, submitter);
}

// Whether Turbo, started on this page, will submit the form itself. The router
// decides first (Turbo adds its bubbling listener again on every capture, so it
// runs after this one), so Turbo only ever sees the forms the router leaves.
function _turboTakes(form, submitter) {
  const session = globalThis.Turbo?.session;
  if (!session?.started || typeof session.willSubmitForm !== "function") return false;
  try {
    return Boolean(session.willSubmitForm(form, submitter ?? undefined));
  } catch {
    return false;
  }
}

// While the request runs: the submitter disabled, and relabelled with its
// `data-turbo-submits-with` (as text: the attribute may carry what a user
// typed); the form `aria-busy`. The button's label is put back as the very
// nodes React rendered, so the component keeps updating it.
//
// Returns how the submission ends, each at most once:
//   shown()   — its answer is on screen: put everything back;
//   left()    — the page leaves for the answer (a native submit, a full load):
//               stay busy until the page is gone, comes back from the
//               back-forward cache, or is still there after _HANDED_OFF_MS;
//   settled() — the request is over: put everything back, unless it was left.
function _markBusy(form, submitter) {
  const hadBusy = form.hasAttribute("aria-busy");
  const busyBefore = form.getAttribute("aria-busy");
  form.setAttribute("aria-busy", "true");

  let wasDisabled = false;
  let restoreLabel = null;
  if (submitter) {
    wasDisabled = submitter.disabled;
    submitter.disabled = true;
    const text = submitter.getAttribute?.("data-turbo-submits-with");
    if (text != null && submitter.tagName === "BUTTON") {
      const label = Array.from(submitter.childNodes);
      submitter.textContent = text;
      restoreLabel = () => submitter.replaceChildren(...label);
    } else if (text != null && submitter.tagName === "INPUT") {
      const value = submitter.value;
      submitter.value = text;
      restoreLabel = () => { submitter.value = value; };
    }
  }

  let released = false;
  let handedOff = null;
  const release = () => {
    if (released) return;
    released = true;
    if (handedOff !== null) clearTimeout(handedOff);
    if (_submissions.get(form) === release) _submissions.delete(form);
    if (hadBusy) form.setAttribute("aria-busy", busyBefore);
    else form.removeAttribute("aria-busy");
    if (submitter) {
      submitter.disabled = wasDisabled;
      restoreLabel?.();
    }
  };
  _submissions.set(form, release);
  return {
    shown: release,
    left() {
      if (released || handedOff !== null) return;
      handedOff = setTimeout(release, _HANDED_OFF_MS);
    },
    settled() {
      if (handedOff === null) release();
    },
  };
}

// The page left for a native submit (or a full load) kept its forms busy, so a
// second click did not post again while the browser loaded the answer. Brought
// back from the back-forward cache, the page gets them back.
function handlePageshow(event) {
  if (!event?.persisted) return;
  for (const release of Array.from(_submissions.values())) release();
}

// R11 + R15: resolves the EFFECTIVE submission action/method for the
// REQUEST (separate from `_effectiveSubmission` which is the resolver
// used by `shouldInterceptForm`). The two are aligned but the request
// resolver normalizes against `form.action` (absolute URL from the IDL
// property when both submitter and attribute are absent) and uppercases
// the method for the dispatch switch.
function _resolveSubmission(form, submitter) {
  const eff = _effectiveSubmission(form, submitter);
  // R15: an explicit empty action ("") means "submit to the current
  // URL" — translate to location.href so the fetch has a valid URL.
  // Same for an absent action: the IDL property `form.action` reflects
  // the page URL when the attribute is missing.
  const action =
    eff.action == null
      ? form.action || location.href
      : eff.action === ""
        ? location.href
        : eff.action;
  return {
    action,
    method: eff.method.toUpperCase(),
  };
}

// R11: builds the FormData payload that mirrors what a native browser
// submit would send. `new FormData(form, submitter)` is the second-
// argument shape standardised in 2021 — it includes the submitter's
// `name=value` pair so a `<button name="op" value="delete">` round-
// trips correctly. Falls back to single-arg construction if the
// browser doesn't accept the submitter parameter (older test
// environments / jsdom < 22).
function _buildFormData(form, submitter) {
  try {
    return submitter ? new FormData(form, submitter) : new FormData(form);
  } catch {
    return new FormData(form);
  }
}

// ---------------------------------------------------------------------------
// Story 17.0f — the navigation boundary
// ---------------------------------------------------------------------------

function _isNativeBoundary(response) {
  return response.headers?.get("ruact-boundary") === "native";
}

function _isFlight(response) {
  return (response.headers?.get("content-type") || "").includes("text/x-component");
}

// A full document load of the final URL (after any redirect the fetch
// followed). `replace` for back/forward, so no entry is pushed mid-history.
//
// `response.url` never carries the #fragment (Fetch strips it), so the one
// the link asked for is put back.
//
// `busy` (Issue #146): the form whose answer this is stays busy while the
// browser loads it.
function _fullLoad(response, targetUrl, { replace = false, busy = null } = {}) {
  _pageStopped = false;
  busy?.left();
  const requested = new URL(targetUrl, location.href);
  const destination = new URL(response.url || requested.href);
  if (!destination.hash && requested.hash) destination.hash = requested.hash;
  if (replace) location.replace(destination.href);
  else location.assign(destination.href);
}

function _escapedFormMessage(method, targetUrl, response) {
  const path = new URL(targetUrl, location.href).pathname;
  const type = response.headers?.get("content-type") || "no content type";
  return `[ruact] ${method} ${path} answered ${response.status} with ${type}, not a ruact page. ` +
    "The action already ran, so ruact will not submit the form again. " +
    'Add data-ruact="false" to this <form> to let the browser submit it, ' +
    "or have the action answer through ruact.";
}

// Submits the form as the browser would, WITHOUT dispatching a `submit` event —
// so neither this router nor Turbo intercepts it again. The browser only sends
// the clicked button's `name=value` (and honours its `formaction` / `formmethod`
// / `formtarget`) when that button is the submitter, which `submit()` has no way
// to express: both are carried over onto the form first.
//
// Everything added to the form is taken back right after: `submit()` builds its
// entry list synchronously, and a page that survives the submit (a download, a
// 204, a return from the back-forward cache) must not keep the last button's
// overrides and value for the next one.
//
// A form rendered by a React component has no `authenticity_token` field — the
// router's own fetch sent the token as a header. A native submit cannot, so the
// token from `<meta name="csrf-token">` goes in as a field, the way rails-ujs
// does it.
const _SUBMITTER_OVERRIDES = [
  ["formaction", "action"], ["formmethod", "method"], ["formtarget", "target"], ["formenctype", "enctype"],
];

// `value` is the submitter's own: an `<input>` shows its `data-turbo-submits-with`
// text by now (Issue #146).
function _nativeSubmit(form, submitter, value = submitter?.value) {
  _pageStopped = false;
  const restore = [];
  const added = [];

  if (submitter) {
    for (const [override, attribute] of _SUBMITTER_OVERRIDES) {
      if (!submitter.hasAttribute(override)) continue;
      restore.push([attribute, form.hasAttribute(attribute) ? form.getAttribute(attribute) : null]);
      form.setAttribute(attribute, submitter.getAttribute(override));
    }
    if (submitter.name) added.push(_hiddenField(submitter.name, value));
  }

  const csrfParam = document.querySelector('meta[name="csrf-param"]')?.content;
  const csrfToken = document.querySelector('meta[name="csrf-token"]')?.content;
  if (csrfParam && csrfToken && !_hasField(form, csrfParam)) added.push(_hiddenField(csrfParam, csrfToken));

  added.forEach((field) => form.appendChild(field));
  try {
    HTMLFormElement.prototype.submit.call(form);
  } finally {
    added.forEach((field) => field.remove?.());
    restore.forEach(([attribute, value]) => {
      if (value === null) form.removeAttribute?.(attribute);
      else form.setAttribute(attribute, value);
    });
  }
}

function _hiddenField(name, value) {
  const field = document.createElement("input");
  field.type = "hidden";
  field.name = name;
  field.value = value;
  return field;
}

function _hasField(form, name) {
  const quoted = name.replace(/["\\]/g, "\\$&");
  return Boolean(form.elements?.namedItem?.(name) ?? form.querySelector?.(`[name="${quoted}"]`));
}

async function _submitForm(form, submitter = null) {
  // R11: resolve the effective action and method from the submitter's
  // overrides before falling back to the form's attributes. The
  // previous implementation always read `form.action` and the form's
  // `method`, ignoring `<button formaction>` / `<button formmethod>`.
  const { action, method: htmlMethod } = _resolveSubmission(form, submitter);
  // Issue #146 — the body is read before the submitter is disabled and
  // relabelled: a disabled button's name/value is left out of a form's entries,
  // and an `<input>`'s relabelled value would be sent in place of its own.
  let body;
  try {
    body = _buildFormData(form, submitter);
  } catch (err) {
    _reportSubmissionError(err);
    return;
  }
  const submitterValue = submitter?.value;
  const busy = _markBusy(form, submitter);

  if (htmlMethod === "GET") {
    // Serialize form fields to query string and navigate as GET.
    // R11: also pull the submitter's name/value into the query string
    // via `new FormData(form, submitter)` so the navigated URL
    // matches what a native browser submit would produce.
    const url = new URL(action, location.href);
    body.forEach((v, k) =>
      url.searchParams.append(k, String(v)),
    );
    try {
      await navigate(url.pathname + url.search + url.hash, { busy });
    } finally {
      busy.settled();
    }
    return;
  }

  // POST/PUT/PATCH/DELETE: always send as POST.
  // Rails _method hidden field is included in FormData automatically;
  // Rack::MethodOverride reads it and routes to the correct action.
  _leaveStreamingPage();
  _currentAbort?.abort();
  _leaveOpenDocument();
  const controller = (_currentAbort = new AbortController());

  const headers = { Accept: "text/x-component", "Ruact-Request": "1" };
  const csrfToken = document.querySelector('meta[name="csrf-token"]')?.content;
  if (csrfToken) headers["X-CSRF-Token"] = csrfToken;

  // Issue #146 — when the page leaves for the answer (a native submit, a full
  // load, here or after a redirect), the form stays busy: see _markBusy.
  try {
    const response = await fetch(action, {
      method:  "POST",
      // R11: include the submitter's name/value in the payload (browser
      // default for native submits). Single-arg fallback if the
      // environment doesn't accept the submitter parameter.
      body,
      headers,
      signal:  controller.signal,
    });
    // Story 17.0f — not a ruact page, and the action did NOT run: this native
    // submit is its one and only run, and its real response (a 422 with the
    // validation errors included) is what the user sees.
    if (_isNativeBoundary(response)) {
      // The boundary answer came at the END of a redirect the fetch followed:
      // the form's action already ran (a real 3xx, e.g. to another scheme), and
      // resubmitting would run it twice. Load where it redirected to instead.
      if (response.redirected) {
        _fullLoad(response, action, { busy });
      } else {
        _nativeSubmit(form, submitter, submitterValue);
        busy.left();
      }
      return;
    }
    await _processFlightResponse(response, {
      push: true, targetUrl: action, method: htmlMethod, signal: controller.signal, busy,
    });
  } catch (err) {
    if (err.name === "AbortError") return;
    _reportSubmissionError(err);
  } finally {
    busy.settled();
    _recoverStoppedPage(controller);
  }
}

function _reportSubmissionError(err) {
  console.error("[ruact-router] Form submission error:", err);
  _onError?.(err);
}

// ---------------------------------------------------------------------------
// Popstate (Back / Forward)
// ---------------------------------------------------------------------------

function handlePopstate() {
  // Story 19-2 — only the hash changed (a `#anchor`, Back over one): the page
  // on screen is this one, and the browser scrolls.
  if (location.pathname + location.search === _renderedPath) {
    _cancelTraversal();
    return;
  }
  // Story 17.0f — `replace`: if this entry turns out not to be a ruact page, the
  // full load must not push a NEW entry into the history being walked.
  navigate(location.pathname + location.search + location.hash, {
    push: false, scroll: false, replace: true, traversal: true,
  });
}

// Issue #161 — Back, then Forward (or an `#anchor` of this page) before Back's
// page arrived: the address is the page on screen's again, and Back's page,
// shown now, would sit under it (what was typed here would be saved into the
// other record). Only a navigation Back or Forward started is cancelled: a
// fragment navigation does not cancel a link's page load in a browser either,
// and a form's request may already have run on the server, its form busy until
// the answer is on screen.
function _cancelTraversal() {
  const traversal = _traversal;
  if (traversal === null || traversal !== _currentAbort) return;
  _traversal = null;
  _currentAbort = null;
  traversal.abort();
  // Story 19-2 — the Back stopped this page's document while it streamed: its
  // boundaries would keep their fallback. Fetched again, as when a navigation
  // that stopped it fails (_recoverStoppedPage, which skips an aborted one).
  if (_pageStopped) {
    _pageStopped = false;
    navigate(location.pathname + location.search, { push: false, scroll: false, leave: false });
  }
}

// ---------------------------------------------------------------------------
// Navigation
// ---------------------------------------------------------------------------

/**
 * Story 19-2 — the page being left may be a document still arriving: a page
 * that streams, whose <Suspense> rows are still to come. Nobody will see them,
 * so stop loading it: the connection closes, and the server, which asks before
 * each block, starts no further block for it. Only a document that streams
 * and has rows still to come (the server marks it, `__FLIGHT_DATA.streaming`):
 * any other document still being parsed — a slow network, a long layout — is
 * left to load, the part of its layout after `#root` included.
 */
function _leaveOpenDocument() {
  if (typeof document === "undefined" || document.readyState !== "loading") return;
  if (globalThis.__FLIGHT_DATA?.streaming !== true) return;
  // First its rows' stream ends as an aborted navigation: stopped, it would
  // read as a response cut short, which the page being left reports.
  if (typeof document.dispatchEvent === "function") document.dispatchEvent(new Event(LEAVE_EVENT));
  if (typeof window !== "undefined" && typeof window.stop === "function") window.stop();
  _pageStopped = true;
}

/**
 * Issue #161 — the page being left may be one the router showed whose
 * <Suspense> rows are still streaming: aborting its navigation, as the next
 * one does, cuts them. Marked as a stopped document is, so the page is fetched
 * again if the user stays on it (the next navigation fails, or Forward cancels
 * the Back that cut it). Not for revalidate(), which stays on the page, and
 * whose caller learns it failed.
 */
function _leaveStreamingPage() {
  if (_streaming !== null && _currentAbort?.signal === _streaming) _pageStopped = true;
}

/**
 * Story 19-2 — a navigation ended without replacing a page the router had
 * stopped (a failed fetch, a 403 or a 500 to a form — this navigation's, or a
 * later one's that superseded the one that stopped it): the user is still on
 * that page, whose boundaries would keep their fallback. Fetch it again,
 * without stopping anything, once. Not when a newer navigation took over.
 */
function _recoverStoppedPage(controller) {
  if (!_pageStopped || controller.signal.aborted) return;
  _pageStopped = false;
  // Issue #161 — the page on screen, under the address it was shown under, not
  // the address now: after a Back that failed (or a form that failed while Back
  // was pending) that is Back's, and fetching it would retry Back where Forward
  // can no longer cancel it. Shown, it keeps that address (_processFlightResponse).
  navigate(_renderedPath, { push: false, scroll: false, leave: false, recovery: true });
}

/**
 * Story 8.2 review patch R7 (2026-05-17) — `throwOnError` opts a caller
 * out of the swallow-and-forward error mode. The default (false) is the
 * Phase 1 contract: navigation errors are logged + forwarded to the
 * onError callback, then the promise resolves. The opt-in (true) is
 * used by the `revalidate()` runtime helper so `await revalidate()`
 * REJECTS on a failed Flight fetch — without this, callers cannot
 * branch on success vs. failure of a programmatic refetch.
 */
async function navigate(url, {
  push = true, scroll = true, throwOnError = false, replace = false, leave = true, busy = null,
  traversal = false, recovery = false,
} = {}) {
  if (leave) _leaveStreamingPage();
  // Abort any in-flight fetch so we don't apply a stale response
  _currentAbort?.abort();
  if (leave) _leaveOpenDocument();
  const controller = (_currentAbort = new AbortController());
  _traversal = traversal ? controller : null;

  try {
    const response = await fetch(url, {
      headers: { Accept: "text/x-component", "Ruact-Request": "1" },
      signal:  controller.signal,
    });
    // Story 17.0f — the server said the destination is not a ruact page, and
    // ran nothing to say so. The browser takes it from here.
    if (_isNativeBoundary(response)) {
      // A caller that asked to be told (revalidate) refetches the page it is
      // ON; "not a ruact page" there is a failure to report, not a reload.
      if (throwOnError) throw new Error(`[ruact] ${url} is not a ruact page`);
      _fullLoad(response, url, { replace, busy });
      return;
    }
    await _processFlightResponse(response, {
      push,
      targetUrl: url,
      scroll,
      throwOnError,
      replace,
      signal: controller.signal,
      busy,
      traversal,
      recovery,
    });
  } catch (err) {
    if (err.name === "AbortError") {
      if (throwOnError) throw err;
      return;
    }
    if (_alreadyReported.has(err)) {
      if (throwOnError) throw err;
      return;
    }
    console.error("[ruact-router] Navigation error:", err);
    _onError?.(err);
    if (throwOnError) throw err;
  } finally {
    if (_traversal === controller) _traversal = null;
    _recoverStoppedPage(controller);
  }
}

// ---------------------------------------------------------------------------
// Shared Flight response processor (used by navigate + _submitForm)
// ---------------------------------------------------------------------------

// `busy` (Issue #146) is the busy state of the form this answers (_markBusy),
// through every redirect: it ends once the page is on screen, not when the
// page's last streamed row is in, and lasts while the page leaves for a full load.
async function _processFlightResponse(response, {
  push, targetUrl, scroll = true, throwOnError = false, replace = false, method = "GET", signal = null,
  busy = null, traversal = false, recovery = false,
}) {
  // Story 17.0f — a response that is not Flight escaped the server's boundary
  // classifier. Feeding it to the line parser was the old dead click: every HTML
  // line parses to null, nothing renders, nothing reports.
  //
  // A non-Flight GET — a page, or an error page (404, 500, a 401 from auth) —
  // is loaded in full so the user SEES it: the default app passes no onError,
  // and a console line is a dead click by another name. Repeating a GET is
  // harmless. A caller that asked to be told (`throwOnError`: revalidate)
  // gets the error instead of a reload.
  if (!_isFlight(response)) {
    if (method === "GET" && !throwOnError) {
      _fullLoad(response, targetUrl, { replace, busy });
      return;
    }
    // A form whose action answered HTML — it ran, so it will not be resubmitted.
    // Only a 2xx or a 422 is that; a 403 (CSRF) or a 500 is a failure, below.
    if (method !== "GET" && (response.ok || response.status === 422)) {
      const err = new Error(_escapedFormMessage(method, targetUrl, response));
      console.error(err.message);
      _onError?.(err);
      if (throwOnError) throw err;
      return;
    }
    if (response.ok) {
      const err = new Error(`[ruact] ${targetUrl} did not answer with a ruact response`);
      console.error(err.message);
      _onError?.(err);
      if (throwOnError) throw err;
      return;
    }
  }

  // Story 17.0i — a Flight 422 is a page: `render :new, status:
  // :unprocessable_entity` re-rendering a form with its validation errors. The
  // errors are the content, not a transport failure. Every other non-2xx stays
  // a failure — an HTML 422 (Rails' own error page) included.
  const unprocessable = response.status === 422 && _isFlight(response);
  // Issue #161 — the page the form was on, whatever the address says by now
  // (Back, then the form of the page still on screen).
  const inPlace = unprocessable && method !== "GET" && !response.redirected;
  if (!response.ok && !unprocessable) {
    const msg = `[ruact] Request failed: ${response.status} ${response.statusText}`;
    console.error(msg);
    const err = new Error(msg);
    _onError?.(err);
    // R7: surface non-ok responses to revalidate()'s awaiter so callers
    // can branch on failure instead of seeing a silently-resolved promise.
    if (throwOnError) throw err;
    return;
  }

  // Story 17.0i — a form's 422 re-render keeps the form's URL: the POST URL is
  // not one a reload or Back can ask for again (a reload of `/posts` would be
  // the index). Unless the fetch followed a redirect: it then ended on a GET,
  // and that URL is the page being shown.
  const pushEntry = push && !inPlace;

  // Use final URL after any redirects (response.url is the resolved URL).
  const finalPath = response.url
    ? (() => { const u = new URL(response.url); return u.pathname + u.search + u.hash; })()
    : targetUrl;
  // Issue #161 — the URL the tree came from: the page it is, whatever the
  // address bar says when it arrives (it may not move: revalidate(), Back, a
  // redirect of type replace; or may have moved meanwhile: Back, then Forward).
  const source = new URL(response.url || targetUrl, location.href);

  // Resolves when row 0 arrives; deferred Suspense rows keep streaming into it.
  // `page.end` settles when the last row is in — `revalidate()` resolves then,
  // as it always has.
  const page = openPage(response.body);
  const root = await page.root;

  // A newer navigation started while this one was in flight: it owns the page.
  if (signal?.aborted) return;

  // Flight redirect instruction — delegate to navigate() and bail out.
  if (root != null && typeof root === "object" && root.redirectUrl) {
    // Validate redirect is same-origin before following
    try {
      const rurl = new URL(root.redirectUrl, location.href);
      if (rurl.origin !== location.origin) return;
    } catch { return; }
    // Issue #161 — a redirect answering Back or Forward is still that
    // navigation: the address coming back to the page on screen cancels it too.
    const redirected = navigate(root.redirectUrl, { push: root.redirectType !== "replace", busy, traversal });
    // Issue #146 — a form stays busy until the page it was redirected to is on
    // screen, however many redirects lead there: a click in between would send
    // it a second time. A link or revalidate() does not wait, as before.
    if (busy) await redirected;
    return;
  }

  if (pushEntry) history.pushState(null, "", finalPath);
  // Issue #161 — on screen now: an `#anchor` of it no longer cancels anything.
  if (_traversal?.signal === signal) _traversal = null;
  _pageStopped = false;
  _streaming = signal;
  // Issue #161 — another path is another page, whose state starts afresh
  // (./page-root.js): the key is the path the tree came from. The page on
  // screen is told by the address it is shown under, which revalidate() does
  // not move whatever URL answered it, so a later `#anchor` stays this page's.
  // A 422 answered in place is the page the form was on: it keeps the key, and
  // the address, of the page on screen; so does the page on screen fetched
  // again (_recoverStoppedPage), which the address may have left for Back's.
  if (!inPlace && !recovery) _renderedPath = location.pathname + location.search;
  _onNavigate(root, inPlace ? {} : { path: source.pathname });
  busy?.shown();
  if (scroll) window.scrollTo(0, 0);

  try {
    await page.end;
  } catch (err) {
    // The page is on screen. A row that never arrived was reported by its
    // Suspense boundary; a revalidate() caller still learns it failed.
    if (err?.name !== "AbortError") _alreadyReported.add(err);
    throw err;
  } finally {
    if (_streaming === signal) _streaming = null;
  }
}
