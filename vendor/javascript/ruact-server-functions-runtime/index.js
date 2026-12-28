// Server-functions runtime (route-driven, v2).
//
// Each export of the generated module `app/javascript/.ruact/server-functions.ts`
// is built by `_makeServerFunction({ method, path, segments })` (mutations) or
// `_makeQuery({ path, kind: "query" })` (reads), targeting the REAL Rails route
// + verb. Story 9.9 demolished the v1 `_makeRef` accessor + the synthetic
// endpoint it POSTed to.
//
// Wire contract: mutations send the args as JSON or FormData over the route's
// real verb; reads issue a GET with params serialized into the query string;
// responses are JSON. CSRF (mutations only) — the runtime forwards the
// `<meta name="csrf-token">` value as `X-CSRF-Token` if the meta tag is present
// (the gem does not impose its own CSRF; the host's `protect_from_forgery`
// enforces). Reads are CSRF-free (GET semantics).
//
// The export surface (`_makeServerFunction`, `_makeQuery`, `useQuery`,
// `revalidate`, `withRefresh`, `configureRuactRuntime`, `RuactActionError`,
// `Form`) and
// the `"ruact/server-functions-runtime"` import path are part of the locked API —
// do NOT change without coordinated codegen + Vite-plugin updates. (Story 15.6
// added `withRefresh` — a runtime-only wrapper; it is NOT re-exported through the
// generated `.ruact/server-functions.ts` barrel, so codegen output is unchanged.)

// Story 9.5 — `useQuery` is a React hook, so the runtime now depends on React.
// React is declared as a `peerDependency` (every host already has it; the
// runtime never bundles its own copy). The mutation path
// (`_makeServerFunction`) stays React-free.
// Issue #148 — so does the `<Form>` component (built with `createElement`: this
// file is plain JavaScript, served as is).
import { createElement, Fragment, useCallback, useEffect, useMemo, useRef, useState } from "react";

const RUNTIME_VERSION = 1;

// Re-run-5 (2026-05-15) — module-level runtime configuration. Hosts
// in API mode (no session cookie / no CSRF meta tag) need a way to
// inject auth headers (`Authorization: Bearer …`) on every call.
// the accessor signatures are locked by the codegen so we don't widen
// them; instead, hosts call `configureRuactRuntime` once at app boot
// to register a headers-producing function. The function runs on
// every fetch so dynamic tokens (refreshed at runtime) are picked up.
// Story 15.6 (FR110) — `autoRevalidate` is the app-wide default for the
// auto-revalidate opt-in: when `true`, every successful, NON-redirecting mutation
// (`_makeServerFunction` accessor) `await`s an in-place Flight refresh of the
// current path (via the existing `revalidate()`) BEFORE resolving with the
// action's JSON result. Default `false` → today's behavior, byte-identical. A
// per-call `withRefresh(accessor)` wrapper forces the refresh for a single call
// and WINS over this global (D5: per-call explicit beats the global default).
const runtimeOptions = {
  defaultHeaders: null,
  autoRevalidate: false,
};
export function configureRuactRuntime(options) {
  if (options && Object.prototype.hasOwnProperty.call(options, "defaultHeaders")) {
    const value = options.defaultHeaders;
    if (value === null || typeof value === "function" || (typeof value === "object" && value !== null)) {
      runtimeOptions.defaultHeaders = value;
    } else {
      throw new TypeError(
        "configureRuactRuntime: defaultHeaders must be a plain object or a () => object function",
      );
    }
  }
  if (options && Object.prototype.hasOwnProperty.call(options, "autoRevalidate")) {
    const value = options.autoRevalidate;
    if (typeof value !== "boolean") {
      throw new TypeError(
        "configureRuactRuntime: autoRevalidate must be a boolean",
      );
    }
    runtimeOptions.autoRevalidate = value;
  }
}

/**
 * Re-run-4 (2026-05-15) — structured error class for 4xx/5xx responses.
 *
 * Pre-batch the runtime threw a plain `Error` whose message embedded
 * the status + body. Callers wanting to branch on status (`error.status
 * === 422`) or parse the body had to scrape the message — fragile and
 * not the AC4/AC10 contract. `RuactActionError` exposes the structured
 * fields directly while still carrying a human-readable `message`.
 *
 * The constructor accepts the parsed body (already JSON-decoded if the
 * Content-Type said so) so callers don't re-parse.
 */
export class RuactActionError extends Error {
  constructor({ name, status, body, response }) {
    const bodyForMessage = typeof body === "string" ? body : JSON.stringify(body);
    super(`ruact action :${name} failed: ${status} ${bodyForMessage}`);
    this.name = "RuactActionError";
    this.actionName = name;
    this.status = status;
    this.body = body;
    this.response = response;
  }
}

/**
 * Story 9.3 — the route-driven (v2) accessor. The codegen emits
 * `_makeServerFunction({ method, path, segments })` for every non-GET routed
 * action on a `Ruact::Server` controller. The returned callable targets the
 * REAL Rails route + verb (e.g. `POST /posts`, `PUT /posts/:id`).
 *
 * Story 8.2 — the returned function accepts up to TWO positional arguments to
 * support React 19's `useActionState` shape: `useActionState(action,
 * initialState)` calls `action(prevState, formData)` on every submit. The
 * accessor picks the FormData-typed candidate from the call and discards the
 * prevState argument silently — prev-state is a client-only concern, never
 * transmitted to the server. The single-arg shape (`fn(args)` from event
 * handlers; `<form action={fn}>` passing FormData directly) is preserved.
 *
 * It uses the shared fetch core (`ruactInvoke`) — FormData branching, CSRF
 * meta injection, text-first parsing, `RuactActionError`, `redirect: "error"`
 * — so all the salvaged 8.1/8.2 behaviors are preserved.
 * Two additions over v1:
 *   - **Path-param interpolation (D7):** dynamic `:id`-style segments are read
 *     BY NAME from the single call argument (FormData.get / object property) and
 *     substituted into the path; the full argument is still sent as the body
 *     (Rails reads `params[:id]` from the path, ignores the duplicate). The
 *     single-arg shape (8.2 `<form action>` / `useActionState`) is unchanged.
 *   - **`$redirect` follow (9.2 → 9.3):** when the Bucket-2 response is
 *     `{ "$redirect": "<path>" }`, the runtime navigates via the router handoff
 *     (`globalThis.__ruact_navigate`, `window.location.assign` fallback) and
 *     resolves `null`.
 *
 * Story 15.6 (FR110) — auto-revalidate opt-in. When the call opts in — via the
 * app-wide `configureRuactRuntime({ autoRevalidate: true })` default OR the
 * per-call `withRefresh(accessor)` wrapper — a SUCCESSFUL, NON-redirecting
 * mutation `await`s an in-place Flight refresh of the current path (the existing
 * `revalidate()`) BEFORE the promise resolves, then resolves with the action's
 * JSON result. This is pure client-side COMPOSITION of the two requests that
 * already exist (POST-JSON mutation + GET-Flight refresh) — no new wire shape, no
 * inbound Flight deserialization (serialize-only invariant intact). A `$redirect`
 * WINS: the redirect is followed and the refresh is SKIPPED (refreshing the old
 * path would be wrong). A failed mutation throws before the refresh runs, so no
 * refresh happens. If the refresh is requested with no router installed, the
 * descriptive `revalidate()` error surfaces (it is not swallowed).
 *
 * @param {{ method: string, path: string, segments?: string[] }} descriptor
 * @returns {(arg1?: Record<string, unknown> | FormData, arg2?: FormData | Record<string, unknown>) => Promise<unknown>}
 */
export function _makeServerFunction(descriptor) {
  const { method, path, segments = [] } = descriptor || {};
  // The core invoker takes the raw call-args plus a `refreshOverride`:
  //   undefined → fall back to the app-wide `runtimeOptions.autoRevalidate`;
  //   true/false → an explicit per-call decision that WINS over the global (D5).
  const invoke = async function (callArgs, refreshOverride) {
    if (callArgs.length > 2) {
      throw new TypeError(
        `ruact server function ${method} ${path} called with ${callArgs.length} arguments — ` +
          "expected 0, 1, or 2 (the useActionState shape)",
      );
    }
    const args = pickWirePayload(callArgs);
    // Issue #148 — the call that sends a <Form>'s own FormData is its save:
    // it writes there what only it knows (see `formSaves`).
    const formSave = typeof FormData !== "undefined" && args instanceof FormData ? formSaves.get(args) : undefined;
    if (formSave) formSave.calls += 1;
    const url = interpolatePath(path, segments, args);
    // AC4 — a failed mutation throws HERE, before any refresh is sequenced.
    const { value: parsed, json } = await ruactInvoke({ method, url, args, label: path });
    const { value, redirected, fullLoad } = followRedirect(parsed);
    if (formSave) {
      formSave.answered = true;
      formSave.value = value;
      formSave.json = json;
      formSave.fullLoad = fullLoad;
    }
    // AC2 — redirect wins: the destination already re-renders; skip the refresh.
    if (redirected) return value;
    const refresh =
      refreshOverride === undefined ? runtimeOptions.autoRevalidate === true : refreshOverride === true;
    if (refresh) {
      // AC1 — refresh the current path in place BEFORE resolving. AC5 — if no
      // router is installed, `revalidate()`'s descriptive error surfaces here
      // (D3: a mutation that succeeded but whose refresh rejects rejects the
      // promise — consistent with `revalidate()`'s loud-by-default stance).
      try {
        await revalidate();
      } catch (error) {
        if (formSave) formSave.refreshError = error;
        throw error;
      }
    }
    return value;
  };
  const accessor = function ruactServerFunctionCall(...callArgs) {
    return invoke(callArgs, undefined);
  };
  // Stash the core invoker on the accessor (non-enumerable) so `withRefresh` can
  // force a refresh for a single call WITHOUT the codegen emitting a different
  // accessor shape — the generated `.ruact/server-functions.ts` stays byte-
  // identical (AC6). Keyed by a module-private Symbol so host code can't collide.
  Object.defineProperty(accessor, REFRESH_INVOKER, { value: invoke, enumerable: false });
  // Issue #149 — the function's own validation request, for <Form liveValidation>.
  Object.defineProperty(accessor, LIVE_VALIDATOR, {
    value: (formData, names) => askForValidation({ method, path, segments }, formData, names),
    enumerable: false,
  });
  return accessor;
}

// Story 15.6 (FR110) — module-private handle used by `withRefresh` to reach a
// server-function accessor's core invoker (see `_makeServerFunction`).
const REFRESH_INVOKER = Symbol("ruactRefreshInvoker");

// Issue #149 — module-private handle to a server function's own validation
// request (see `askForValidation`). Only `_makeServerFunction` and
// `withRefresh` put it on a function, so an action of the app's own never has
// one, and <Form liveValidation> sends nothing through it.
const LIVE_VALIDATOR = Symbol("ruactLiveValidator");

// Issue #149 — what marks a validation request. It goes to the function's
// path plus LIVE_VALIDATION_SUFFIX, a URL an older ruact does not route (a
// 404 there, never a save during a rolling deploy); the server takes the
// suffix off and answers in place of the action. The header and the field (the
// changed names) go with it: the server refuses any one of the three without
// the others with a 400.
const LIVE_VALIDATION_SUFFIX = "/__ruact/validate";
const LIVE_VALIDATION_HEADER = "Ruact-Live-Validation";
const LIVE_VALIDATION_FIELD = "_ruact_live_validation[]";

/**
 * Issue #149 — asks the function's route whether the fields are valid, in
 * place of the action. Sends the form's fields without any file to the
 * function's path plus `/__ruact/validate`, marked (the header and the changed
 * field names), with the CSRF token and the `defaultHeaders` a save has.
 * Follows no redirect (an HTTP one fails the request) and refreshes nothing.
 * Resolves `{ errors, validated }` (the messages by attribute and the
 * attributes the answer covers), or null when the answer is not a validation
 * (a `204` from a controller that did not declare it, a `$redirect` of a
 * `before_action`). Rejects as a save would on an error status.
 */
async function askForValidation({ method, path, segments = [] }, formData, names) {
  const body = new FormData();
  for (const [name, value] of formData.entries()) {
    if (typeof value !== "string") continue; // a file: never sent
    if (name === LIVE_VALIDATION_FIELD || name.startsWith("_ruact_live_validation")) continue;
    body.append(name, value);
  }
  for (const name of names) body.append(LIVE_VALIDATION_FIELD, name);
  const url = interpolatePath(path, segments, body).replace(/\/+$/, "") + LIVE_VALIDATION_SUFFIX;
  const init = buildFetchInit(body, method);
  init.headers[LIVE_VALIDATION_HEADER] = "1";
  let response;
  try {
    response = await fetch(url, init);
  } catch (err) {
    throw new Error(`ruact live validation ${path} request failed: ${err?.message ?? err}`);
  }
  if (!response.ok) {
    const answer = await safeParseBody(response);
    throw new RuactActionError({ name: path, status: response.status, body: answer, response });
  }
  const { value } = await readResponse(response);
  return validationAnswerOf(value);
}

// `{ errors, validated }` from a validation answer, or null.
function validationAnswerOf(answer) {
  if (answer == null || typeof answer !== "object" || Array.isArray(answer)) return null;
  const { validated } = answer;
  if (!Array.isArray(validated) || !validated.every((name) => typeof name === "string")) return null;
  const errors = errorsOf(answer) ?? NO_ERRORS;
  const messages = Object.create(null);
  for (const attribute of validated) {
    if (errors[attribute]) messages[attribute] = errors[attribute];
  }
  return { errors: messages, validated };
}

/**
 * Story 15.6 (FR110) — per-call auto-revalidate wrapper. Wraps a generated
 * server-function accessor and returns a NEW accessor that forces the in-place
 * Flight refresh after a successful, non-redirecting call — regardless of the
 * app-wide `autoRevalidate` default (D5: per-call explicit wins). Runtime-only:
 * it does not change the codegen or the wire.
 *
 *   import { createPost } from "@/.ruact/server-functions";
 *   import { withRefresh } from "ruact/server-functions-runtime";
 *   await withRefresh(createPost)(formData); // mutation + refresh in one await
 *
 * @param {Function} accessor A `_makeServerFunction`-produced accessor.
 * @returns {(...args: unknown[]) => Promise<unknown>} A refreshing accessor.
 */
export function withRefresh(accessor) {
  const invoke = typeof accessor === "function" ? accessor[REFRESH_INVOKER] : undefined;
  if (typeof invoke !== "function") {
    throw new TypeError(
      "ruact withRefresh() expects a server-function accessor produced by the ruact codegen " +
        "(imported from @/.ruact/server-functions)",
    );
  }
  const refreshing = function ruactRefreshingCall(...callArgs) {
    return invoke(callArgs, true);
  };
  // Issue #149 — still the generated function: <Form liveValidation> asks its
  // route. The validation request never refreshes.
  Object.defineProperty(refreshing, LIVE_VALIDATOR, { value: accessor[LIVE_VALIDATOR], enumerable: false });
  return refreshing;
}

/**
 * Story 9.5 — the read-side (query) accessor. The codegen emits
 * `_makeQuery({ path, kind: "query" })` for every method on a mounted
 * `Ruact::Query` subclass. The returned callable issues a **GET** to the
 * named query route (`GET /q/<jsId>`), serializing `params` into the query
 * string.
 *
 * Reads are CSRF-free (NFR27 / the 2026-06-02 ADR addendum restored HTTP GET
 * semantics for queries): no request body, no `X-CSRF-Token`. It shares
 * `parseResponse` /
 * `RuactActionError` / `redirect: "error"` with the mutation path so the
 * success + failure shapes are identical.
 *
 * Usually consumed through {useQuery}, but the returned function is a plain
 * `(params?) => Promise<unknown>` so it also works in imperative code.
 *
 * FR88 wire format: only primitives (string / number / boolean / null) are
 * encoded into the query string; arrays and objects throw a `TypeError`
 * client-side too — though the server-side sanitization is authoritative.
 *
 * @param {{ path: string, kind?: string }} descriptor
 * @returns {(params?: Record<string, unknown>) => Promise<unknown>}
 */
export function _makeQuery(descriptor) {
  const { path } = descriptor || {};
  return function ruactQueryCall(params) {
    const url = buildQueryUrl(path, params);
    return ruactQueryGet(url, path);
  };
}

// Story 9.6 — in-flight request de-duplication for `useQuery`. Identical
// concurrent calls (same query reference + same params) share ONE network
// request instead of each firing its own GET. The registry maps a query
// reference (the codegen-emitted `_makeQuery` accessor — stable module identity,
// so the same import is the same key) to a `Map` of canonical-params-key →
// in-flight Promise. Each promise is removed the instant it settles, so dedup is
// strictly IN-FLIGHT-ONLY: no TTL, no stale-while-revalidate (Story 9.7 documents
// that scope). A mount AFTER the previous request settled always refetches.
//
// Keyed by the reference FUNCTION via a WeakMap so dynamically-created references
// can be GC'd; the inner `Map` self-empties as requests settle. `let` (not
// `const`) so the test-only `__resetQueryDedup` can swap a fresh registry in
// between cases — `dedupedQuery` closes over the binding, so the swap is seen.
let inflightQueries = new WeakMap();

// Order-independent dedup key, used BOTH as the registry key and as the
// `useEffect` dependency. It mirrors the WIRE output of `buildQueryUrl` exactly
// (the per-param tokens, sorted so order doesn't matter), so two param objects
// share a request IFF they produce the SAME query string — the true "same
// network request" equivalence. Building from the wire (not `JSON.stringify`)
// is deliberate: `JSON.stringify` maps `NaN`/`Infinity`/`-Infinity` to `null`,
// which would collide those distinct wire values (`?q=NaN` vs bare `?q`) onto
// one key. Mirrors `buildQueryUrl`'s rules: `undefined` skipped, `null` → bare
// key, string/number/boolean → `key=String(value)`.
//
// Returns `null` to signal a NON-SHAREABLE shape (a non-object/array top level,
// or an array/object VALUE) — exactly the inputs `buildQueryUrl` rejects with a
// `TypeError`. `dedupedQuery` bypasses the registry for those so the reference
// is still invoked and the error surfaces (Story 9.5 behavior), instead of an
// invalid call wrongly joining an in-flight no-param request. `null`/no params
// both serialize to "".
// Story 17-0c — a query param as it goes on the wire, or `undefined` when it
// cannot be one. Pages now hand components a `BigInt` (an id beyond JS's safe
// range) and a `Date` (a Ruby Time); both must be able to go back as params.
function wireParam(value) {
  if (typeof value === "string" || typeof value === "number" || typeof value === "boolean") return String(value);
  if (typeof value === "bigint") return value.toString();
  if (value instanceof Date && !Number.isNaN(value.getTime())) return value.toISOString();
  return undefined;
}

function canonicalParamsKey(params) {
  if (params == null) return "";
  if (typeof params !== "object" || Array.isArray(params)) return null;
  const tokens = [];
  for (const key of Object.keys(params)) {
    const value = params[key];
    if (value === undefined) continue;
    if (value === null) {
      tokens.push(encodeURIComponent(key)); // bare key — mirrors buildQueryUrl
    } else if (wireParam(value) !== undefined) {
      tokens.push(`${encodeURIComponent(key)}=${encodeURIComponent(wireParam(value))}`);
    } else {
      return null; // array/object value — buildQueryUrl throws; non-shareable
    }
  }
  tokens.sort();
  return tokens.join("&");
}

// Share the in-flight request for (reference, canonical params). The first
// caller creates the promise and registers it; concurrent callers with the same
// key get the SAME promise back — one fetch, shared resolution, shared error.
// The settle handler removes the entry, guarded by promise identity so a newer
// in-flight request for the same key (started after this one settled but before
// its handler ran) is never clobbered. A rejected promise is removed the same
// way, so a failed shared request does not poison the key — the next mount
// retries fresh.
function dedupedQuery(reference, params) {
  const key = canonicalParamsKey(params);
  // A `null` key marks a non-shareable shape (the inputs `buildQueryUrl`
  // rejects). Bypass the registry entirely so the reference is invoked and its
  // `TypeError` surfaces on the error path — never share onto another request.
  if (key === null) {
    return Promise.resolve().then(() => reference(params));
  }
  let perRef = inflightQueries.get(reference);
  if (perRef) {
    const existing = perRef.get(key);
    if (existing) return existing;
  } else {
    perRef = new Map();
    inflightQueries.set(reference, perRef);
  }
  // Wrap in Promise.resolve so a SYNCHRONOUS throw inside `reference` (e.g. a
  // non-primitive param rejected by `buildQueryUrl`) becomes a rejected promise
  // on the error path, preserving the Story 9.5 "sync throw surfaces as error"
  // behavior.
  const promise = Promise.resolve().then(() => reference(params));
  perRef.set(key, promise);
  const forget = () => {
    if (perRef.get(key) === promise) perRef.delete(key);
  };
  // `.then(forget, forget)` (not `.finally`) so the cleanup branch swallows a
  // rejection rather than spawning a derived promise that could surface as an
  // unhandled rejection. The original `promise` is what callers handle.
  promise.then(forget, forget);
  return promise;
}

// Issue #112 — the state of a paused `useQuery` (a `null` reference).
const PAUSED_QUERY_STATE = Object.freeze({
  reference: null,
  paramsKey: "",
  attempt: 0,
  settled: false,
  data: undefined,
  error: null,
});

/**
 * Story 9.5 — React hook for reading a server query. Pass a query reference
 * (the codegen-emitted `_makeQuery` accessor) and optional params; the hook
 * issues `GET /q/<jsId>` on mount (and whenever the serialized params change)
 * and returns `{ data, loading, error, refetch }`:
 *
 *   - `loading` is true while the request of the current reference, params
 *     and refetch attempt has not settled (on mount, after a params change,
 *     after `refetch()`), false once it has;
 *   - `data` carries the JSON-decoded response on success (and the last
 *     successful value while a later request is in flight or after it failed);
 *   - `error` carries the structured `RuactActionError` (or a transport
 *     `Error`) when the current request failed, and is `null` otherwise.
 *
 * Issue #111 — `loading` and `error` always describe the current request,
 * from the very render whose params, reference or attempt changed: an outcome
 * settled for an earlier one is never reported (`loading: true`,
 * `error: null`, `data` kept).
 *
 * A superseded in-flight response (params changed, or the component
 * unmounted) is dropped — the hook never sets state for a stale request.
 *
 * Story 9.6 — identical CONCURRENT calls (same reference + same params,
 * order-independent) share ONE in-flight request. Dedup is in-flight only:
 * once the request settles the shared entry is dropped, so a fresh mount
 * refetches — there is no TTL cache and no stale-while-revalidate.
 *
 * Issue #111 — `refetch()` runs the request again with the params and
 * reference of the latest render (a retry after a failure, say). It is the
 * same function on every render. It behaves like a params change: from the
 * next render `loading` is true, `error` null, `data` keeps its last value
 * until the response arrives, and the response it replaces is dropped. A request for the same
 * params still in flight is joined, not sent twice.
 *
 * Issue #112 — a `null` reference pauses the hook: it sends no request, does
 * not read the params and, from the first render with `null`, returns
 * `data: undefined`, `loading: false` and `error: null`. Pausing drops the
 * data and the outcome it had, and a response still in flight is dropped,
 * unless the hook resumes to the same params while that request is still in
 * flight: it joins it then, as on any mount. A reference after `null`
 * requests as usual, from that render on as a params change does
 * (`loading: true`, `error: null`, `data` undefined), and never reports an
 * outcome settled before the pause. A pause inside a hidden `<Activity>`
 * keeps the data and the outcome until it is shown still paused (its effects
 * do not run while hidden). `refetch()` while paused sends nothing and
 * changes nothing; one that a transition applies only after a resume sends a
 * request then, as any refetch does. Pass `cond ? query : null` to ask only
 * when there is something to ask.
 *
 * @param {((params?: Record<string, unknown>) => Promise<unknown>) | null} reference
 * @param {Record<string, unknown>} [params]
 * @returns {{ data: unknown, loading: boolean, error: unknown, refetch: () => void }}
 */
export function useQuery(reference, params) {
  // Issue #112 — `null` pauses the hook (see the JSDoc above): its params are
  // not read at all.
  const paused = reference === null;
  // Re-run the effect by VALUE, not identity: an inline `{ q: input }` literal
  // is a fresh object every render, which would refetch on every render if used
  // directly as a dependency. The canonical (sorted-key) serialization collapses
  // equal params — including reordered keys — to one string, and is the SAME key
  // the dedup registry uses, so the effect dependency and the shared-request
  // identity stay in lockstep.
  const paramsKey = paused ? "" : canonicalParamsKey(params);

  // Issue #111 — each `refetch()` bumps this counter, which re-runs the effect
  // below with the current reference and params. The setter is stable, so
  // `refetch` is the same function for the life of the component.
  // Issue #112 — while paused the bump re-runs nothing that asks: the effect
  // returns early for a `null` reference.
  const [attempt, setAttempt] = useState(0);
  const refetch = useCallback(() => setAttempt((n) => n + 1), []);

  // Issue #111 — the state names the request it describes (reference, params
  // key, attempt) and whether that request settled. A render reports
  // `loading: false` and the `error` only for a settled state of its OWN
  // request: a render whose params, reference or attempt moved on reports
  // `loading: true` and `error: null` at once, before the effect below runs,
  // so no committed render hands out the previous request's outcome. `data` is
  // the last successful value, until a pause (Issue #112) drops it.
  const [state, setState] = useState(() => ({
    reference,
    paramsKey,
    attempt,
    settled: false,
    data: undefined,
    error: null,
  }));
  const isCurrent =
    !paused && state.reference === reference && state.paramsKey === paramsKey && state.attempt === attempt;
  const settled = isCurrent && state.settled;

  useEffect(() => {
    if (reference === null) {
      // Paused: forget the data and the outcome once the paused render is
      // committed, so a reference after the pause starts from nothing. A state
      // that names `null` never holds either (no response settles it), so this
      // is set once per pause, and a params change or a `refetch()` while
      // paused leaves it as it is.
      setState((prev) => (prev.reference === null ? prev : PAUSED_QUERY_STATE));
      return undefined;
    }
    let active = true;
    const isThisRequest = (prev) =>
      prev.reference === reference && prev.paramsKey === paramsKey && prev.attempt === attempt;
    // Name this request in the state, unsettled, so that coming back later to
    // params settled earlier does not report that earlier outcome while their
    // new request runs.
    setState((prev) =>
      isThisRequest(prev) && !prev.settled
        ? prev
        : { reference, paramsKey, attempt, settled: false, data: prev.data, error: null },
    );
    // A response settles only the state of this request; one for another
    // request is dropped even if it lands before this effect's cleanup.
    const settle = (next) =>
      setState((prev) => (isThisRequest(prev) ? { ...prev, ...next(prev), settled: true } : prev));
    dedupedQuery(reference, params)
      .then((data) => {
        if (active) settle(() => ({ data, error: null }));
      })
      .catch((error) => {
        if (active) settle((prev) => ({ data: prev.data, error }));
      });
    return () => {
      active = false;
    };
    // `params` is intentionally tracked via the serialized `paramsKey`;
    // `attempt` only triggers the re-run.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [reference, paramsKey, attempt]);

  const data = paused ? undefined : state.data;
  const loading = !paused && !settled;
  const error = settled ? state.error : null;
  return useMemo(() => ({ data, loading, error, refetch }), [data, loading, error, refetch]);
}

// Story 8.2 — picks the argument the wire request should serialize from
// `_makeServerFunction`'s call-args, following the useActionState rules
// documented above. Exported through `__internals` for the vitest suite (AC10) — it
// is intentionally NOT part of the public runtime surface.
function pickWirePayload(callArgs) {
  const isFD = (v) => typeof FormData !== "undefined" && v instanceof FormData;
  if (callArgs.length === 0) return undefined;
  if (callArgs.length === 1) return callArgs[0];
  // 2 args. Prefer a FormData candidate regardless of position.
  if (isFD(callArgs[1])) return callArgs[1];
  if (isFD(callArgs[0])) return callArgs[0];
  // Defensive: useActionState's normal payload is in slot 1 (slot 0 is
  // prev-state); echo that ordering for the non-FormData case too. The
  // prevState shape is opaque (any React-state value) — never sent to
  // the server.
  return callArgs[1];
}

export const __RUNTIME_VERSION__ = RUNTIME_VERSION;

/**
 * Story 8.2 — issues a Flight refetch of the supplied path (or the
 * current URL when omitted) and swaps the React tree in place. The
 * runtime side is intentionally thin: it reads a globally-published
 * handle (`globalThis.__ruact_revalidate`) that `ruact-router.js`'s
 * `setupRouter()` registers at app boot, and delegates the actual
 * refetch to the router's existing `navigate()` machinery (push: false,
 * scroll: false — semantically: refetch in place, no history entry).
 *
 * Why globalThis instead of a direct import: the runtime ships inside
 * the gem (`gem/vendor/javascript/...`) and the router lives inside the
 * host app (`app/javascript/ruact-router.js`). Direct imports would
 * couple the two packages and force the router into the gem; the
 * globalThis handoff keeps the runtime portable.
 *
 * Throws when called without an installed router so a misconfigured
 * app fails LOUDLY at the first call rather than silently no-op'ing.
 *
 * @param {string} [path] Optional path to refetch. Defaults to the
 *   current `location.pathname + location.search`.
 * @returns {Promise<void>}
 */
export async function revalidate(path) {
  const handle = typeof globalThis !== "undefined" ? globalThis.__ruact_revalidate : undefined;
  if (typeof handle !== "function") {
    throw new Error(
      "ruact: revalidate() called but no router is installed — wire setupRouter() in your application.jsx",
    );
  }
  const target =
    path != null
      ? path
      : typeof location !== "undefined"
        ? location.pathname + location.search
        : "/";
  return handle(target);
}

// ---------------------------------------------------------------------------
// Issue #148 — <Form>: a form that saves through a server function
// ---------------------------------------------------------------------------

// How long a form whose save redirected stays busy when the page is still
// there: the browser normally replaces the page well before. Same delay as the
// router's for a form it hands to the browser.
const FORM_LEFT_MS = 10_000;

// Issue #148 — the record of a <Form>'s save, keyed by the FormData the form
// built for that submit. The server function that is given that FormData
// (`_makeServerFunction`'s invoker), however the action reaches it (an async
// wrapper, other server functions called first), is the save: it writes there
// what only it knows: whether the answer was JSON, whether it redirected with
// a full load, the answer itself before any refresh, and the refresh's error.
// So the form reads its own call, never another one in flight, and what the
// function resolves for any caller does not change. An action that converts
// the FormData into something else leaves the record unseen, and one that
// sends it twice leaves it ambiguous: the form then judges by the value, as
// it can (`ownSave`).
const formSaves = new WeakMap();

// The record of the save, when exactly one call sent the form's data and its
// answer came back; null otherwise.
function ownSave(record) {
  return record.calls === 1 && record.answered ? record : null;
}

// A 2xx whose body is not JSON (a proxy's page, a captive portal) resolves as
// its text: the server did not confirm the save.
function unconfirmed(save) {
  return !save.json && typeof save.value === "string";
}

// No messages. A map without a prototype, so `errors.constructor` reads
// nothing, as any attribute without messages does.
const NO_ERRORS = Object.freeze(Object.create(null));

// Issue #149 — the messages after a validation answer: the attributes it
// validated take its result (none when valid), the others keep theirs (the
// last submit's included).
function withLiveAnswer(current, answer) {
  const next = Object.create(null);
  let any = false;
  for (const [attribute, messages] of Object.entries(current)) {
    if (answer.validated.includes(attribute)) continue;
    next[attribute] = messages;
    any = true;
  }
  for (const [attribute, messages] of Object.entries(answer.errors)) {
    next[attribute] = messages;
    any = true;
  }
  return any ? Object.freeze(next) : NO_ERRORS;
}

/**
 * Issue #148 — a form that saves through a server function.
 *
 *   <Form action={createPost}>
 *     {({ errors, processing }) => (
 *       <>
 *         <input name="post[title]" />
 *         {errors.title}
 *         <button disabled={processing}>Save</button>
 *       </>
 *     )}
 *   </Form>
 *
 * On submit it calls `action` with the form's `FormData` (the clicked button's
 * name and value included; an unchecked checkbox sends nothing) inside
 * `onSubmit`, with the browser's submit prevented: no form action runs, so
 * React resets no field, and the ruact router leaves the form alone. The
 * answer:
 *
 *   - `{ errors: { title: [...] } }` (an action that ends without rendering
 *     after a failed save: `ruact_errors`, or an `@post` left with errors), or
 *     a 422 whose JSON carries an `errors` map: the messages, by attribute, go
 *     to the children as `errors`; the fields keep what was typed.
 *   - Any other answer is a success: `onSuccess(result)` runs (awaited when it
 *     returns a promise), then, with `resetOnSuccess`, the fields are rendered
 *     anew from their initial values. A `$redirect` is followed by the runtime;
 *     when it loads another page, the form stays busy until the page is gone.
 *   - A rejected call (an error status, no answer) or a 2xx answer that is not
 *     JSON is a failure: the input stays, `failure` says whether the record may
 *     already be saved (no status, a 408 or a 5xx) or the request was refused,
 *     and the form shows that message itself unless `showFailure={false}`.
 *   - When only the refresh after the answer (`withRefresh`, `autoRevalidate`)
 *     fails, the answer stands: its messages show, or the save succeeded and
 *     the success path runs; the refresh error is logged.
 *
 * The save is the call that sends this submit's FormData, even inside an
 * async wrapper or after other server functions: what it answered is read
 * from that call. An action that converts the FormData, or sends it twice, is
 * judged by what it resolves (a string is unconfirmed; any full-load redirect
 * during the save keeps the form busy).
 *
 * While a request is in flight `processing` is true, the form is `aria-busy`,
 * and another submit sends nothing. `data-turbo-confirm` on the form or on the
 * clicked button (the button's first) is asked before anything is sent.
 *
 * Only this form's own submit is handled: a form rendered in a portal from the
 * children (whose submit React bubbles up here) and a dialog submit
 * (`method="dialog"`, `formmethod="dialog"`) are left to themselves and to the
 * browser.
 *
 * @param {object} props
 * @returns {import("react").ReactElement}
 */
export function Form({
  action,
  children,
  onSuccess,
  resetOnSuccess = false,
  showFailure = true,
  liveValidation = false,
  ...formProps
}) {
  if (typeof action !== "function") {
    throw new TypeError(
      "ruact <Form> needs an action: a server function imported from @/.ruact/server-functions",
    );
  }

  const [errors, setErrors] = useState(NO_ERRORS);
  const [processing, setProcessing] = useState(false);
  const [failure, setFailure] = useState(null);
  // Bumped to render the fields anew (resetOnSuccess): their initial values
  // come back, a <select>'s and a checkbox's included.
  const [generation, setGeneration] = useState(0);

  // Set in the submit handler itself, before any render: a second submit in
  // the same tick (a double click) sees it.
  const inFlight = useRef(false);
  // Undoes a busy state kept while the page leaves (a timer, a listener).
  const leaving = useRef(null);
  const mounted = useRef(false);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      leaving.current?.();
    };
  }, []);

  // Issue #149 — live validation. The names of the fields the user changed
  // since the last save that succeeded, and the number of the latest request
  // (a validation or a submit): an answer to an older one is dropped.
  const element = useRef(null);
  const changed = useRef(new Set());
  const latest = useRef(0);
  // A field committed while a save is in flight is asked about once that save
  // comes back with messages or fails, after the render that gives the form
  // back (a save that succeeded starts over; the page leaving for a redirect
  // asks nothing).
  const changedInFlight = useRef(false);
  const validate = useRef(null);
  const validator = liveValidation && typeof action[LIVE_VALIDATOR] === "function" ? action[LIVE_VALIDATOR] : null;
  const userRef = formProps.ref;
  const setElement = useCallback(
    (node) => {
      element.current = node;
      if (typeof userRef === "function") userRef(node);
      else if (userRef && typeof userRef === "object") userRef.current = node;
    },
    [userRef],
  );

  useEffect(() => {
    if (!liveValidation) return undefined;
    if (!validator) {
      globalThis.console?.warn?.(
        "ruact <Form liveValidation>: the action is not a server function from @/.ruact/server-functions " +
          "(or withRefresh of one), so no field is validated while it is filled.",
      );
      return undefined;
    }
    const form = element.current;
    if (!form) return undefined;
    // The browser's `change`: a value committed (a text field left, an option
    // or a box picked), not each keystroke. A native listener on the form
    // element, so a portal's fields (React bubbles their events through the
    // tree, the DOM does not) are not heard, and a field must belong to this
    // form, not to a form nested in it.
    const ask = () => {
      const request = ++latest.current;
      validator(new FormData(form), [...changed.current]).then(
        (answer) => {
          if (!answer || request !== latest.current || !mounted.current) return;
          setErrors((current) => withLiveAnswer(current, answer));
        },
        (error) => {
          globalThis.console?.warn?.("ruact <Form liveValidation>: the validation request failed", error);
        },
      );
    };
    const onChange = (event) => {
      const field = event.target;
      if (!field || field.form !== form) return;
      const name = field.name;
      if (typeof name !== "string" || name === "" || field.type === "file") return;
      changed.current.add(name);
      // Not while a save is in flight: asked once it comes back with messages.
      if (inFlight.current) {
        changedInFlight.current = true;
        return;
      }
      ask();
    };
    validate.current = ask;
    form.addEventListener("change", onChange);
    return () => {
      form.removeEventListener("change", onChange);
      if (validate.current === ask) validate.current = null;
    };
  }, [liveValidation, validator]);

  // The save is over and the form is given back: the fields committed while
  // it was in flight are asked about now, against the values the form holds.
  // After the render, not in the handler that ends the save: until React
  // re-renders, a control disabled by `processing` (a fieldset, a hidden id
  // inside it) is missing from the form's FormData. A save that succeeded
  // cleared the flag, and a redirect keeps `processing` true.
  useEffect(() => {
    if (processing || !changedInFlight.current) return;
    changedInFlight.current = false;
    validate.current?.();
  }, [processing]);

  const finish = () => {
    inFlight.current = false;
    setProcessing(false);
  };

  // The page is leaving for the redirect's target. A second click before it
  // is gone would send the form again, so the form stays busy, and is given
  // back if the page comes back from the back-forward cache or is still there
  // after FORM_LEFT_MS.
  const stayBusyWhileLeaving = () => {
    const release = () => {
      clearTimeout(timer);
      window.removeEventListener("pageshow", onPageshow);
      if (leaving.current === release) leaving.current = null;
      // What was committed while the page was leaving is asked about on the
      // next commit.
      changedInFlight.current = false;
      finish();
    };
    const onPageshow = (event) => {
      if (event.persisted) release();
    };
    const timer = setTimeout(release, FORM_LEFT_MS);
    window.addEventListener("pageshow", onPageshow);
    leaving.current = release;
  };

  // A request that failed: the input stays and the failure is said.
  const fail = (error) => {
    globalThis.console?.error?.(error);
    setErrors(NO_ERRORS);
    setFailure(describeFailure(error));
    finish();
  };

  async function send(formData) {
    const loadsBefore = fullLoadRedirects;
    const record = { calls: 0, answered: false, value: undefined, json: false, fullLoad: false, refreshError: undefined };
    formSaves.set(formData, record);
    let result;
    let save;
    try {
      result = await action(formData);
      save = ownSave(record);
    } catch (error) {
      save = ownSave(record);
      // `save` is set when the save's answer came back: what failed came after
      // it, the refresh of `withRefresh` / `autoRevalidate` or the action.
      const answeredInvalid = save ? errorsOf(save.value) : null;
      if (answeredInvalid) {
        // An answer with messages: they stand.
        globalThis.console?.error?.(error);
        setErrors(answeredInvalid);
        finish();
        return;
      }
      if (save && error === save.refreshError) {
        // Only the refresh after the save failed (`withRefresh`,
        // `autoRevalidate`): the save succeeded. Its answer is the result,
        // judged as any other below (one that is not JSON is unconfirmed).
        globalThis.console?.error?.(error);
        result = save.value;
      } else {
        const refused = error instanceof RuactActionError && error.status === 422 ? errorsOf(error.body) : null;
        if (refused) {
          setErrors(refused);
          finish();
        } else {
          fail(error);
        }
        return;
      }
    } finally {
      formSaves.delete(formData);
    }

    // Unseen, a string is taken as the text it most likely is. A JSON string
    // (`render json: "ok".to_json`) of its own call is an answer.
    if (save ? unconfirmed(save) : typeof result === "string") {
      fail(new Error("ruact <Form>: the save answered with a body that is not JSON"));
      return;
    }

    const invalid = errorsOf(result) ?? (save ? errorsOf(save.value) : null);
    if (invalid) {
      setErrors(invalid);
      finish();
      return;
    }

    setErrors(NO_ERRORS);
    changed.current.clear();
    if (typeof onSuccess === "function") {
      try {
        await onSuccess(result);
      } catch (error) {
        // The save itself succeeded: report the handler's error, as an
        // uncaught one would be, and finish.
        if (typeof globalThis.reportError === "function") globalThis.reportError(error);
        else globalThis.console?.error?.(error);
      }
    }
    // The save succeeded: what was committed while it ran (onSuccess
    // included) is asked about on the next commit, not now.
    changedInFlight.current = false;
    // Its own call redirected with a full load. Unseen, any full-load redirect
    // during the save counts: staying busy is the side that never sends twice.
    if (save ? save.fullLoad : fullLoadRedirects !== loadsBefore) {
      stayBusyWhileLeaving();
      return;
    }
    if (resetOnSuccess && mounted.current) {
      // The fields start over: what was committed while onSuccess ran goes too.
      changed.current.clear();
      setGeneration((n) => n + 1);
    }
    finish();
  }

  function handleSubmit(event) {
    // React bubbles a submit through portals: a form rendered in a portal from
    // the children is not this one, and is left to itself.
    if (event.target !== event.currentTarget) return;
    const form = event.currentTarget;
    const submitter = event.nativeEvent?.submitter ?? null;
    // A dialog submit closes its dialog and sends nothing: the browser's.
    if (submitsToDialog(form, submitter)) return;
    event.preventDefault();
    if (inFlight.current) return;
    const question = confirmationOf(form, submitter);
    if (question !== null && !window.confirm(question)) return;

    const formData = formDataOf(form, submitter);
    // A validation answer older than this submit is dropped; this submit
    // answers for every field committed so far.
    latest.current += 1;
    changedInFlight.current = false;
    inFlight.current = true;
    setProcessing(true);
    setFailure(null);
    void send(formData);
  }

  const state = useMemo(() => ({ errors, processing, failure }), [errors, processing, failure]);
  const content = typeof children === "function" ? children(state) : children;

  return createElement(
    "form",
    {
      ...formProps,
      ref: setElement,
      "aria-busy": processing ? "true" : formProps["aria-busy"],
      onSubmit: handleSubmit,
    },
    createElement(Fragment, { key: generation }, content),
    showFailure && failure !== null ? createElement("p", { role: "alert" }, failure.message) : null,
  );
}

// `data-turbo-confirm`, the button's ahead of the form's, as the router and
// Turbo read it. An empty value still asks.
function confirmationOf(form, submitter) {
  for (const element of [submitter, form]) {
    if (element?.hasAttribute?.("data-turbo-confirm")) return element.getAttribute("data-turbo-confirm");
  }
  return null;
}

// Whether a submit is a dialog's: the clicked button's `formmethod` when it has
// one, else the form's `method`. The property when it is a string (a field
// named "method" shadows `form.method`), else the attribute.
function submitsToDialog(form, submitter) {
  let method;
  if (submitter?.hasAttribute?.("formmethod")) {
    method = typeof submitter.formMethod === "string" ? submitter.formMethod : submitter.getAttribute("formmethod");
  } else {
    method = typeof form.method === "string" ? form.method : form.getAttribute("method");
  }
  return String(method ?? "").trim().toLowerCase() === "dialog";
}

// The fields as the browser would submit them, the clicked button's name and
// value included (the router builds its body the same way). The form's
// FormData is built once, so a `formdata` listener of the app runs once.
function formDataOf(form, submitter) {
  if (!submitter) return new FormData(form);
  let data;
  try {
    data = new FormData(form, submitter);
  } catch {
    return new FormData(form);
  }
  // A browser without `new FormData(form, submitter)` ignores the second
  // argument: the button's pair is then added at the end. Not an image
  // button's coordinates (`name.x`, `name.y`); a submit input without a
  // `value` goes as "" where a browser would send its label.
  const name = submitter.name;
  if (!formDataTakesSubmitter() && typeof name === "string" && name !== "" && submitter.type !== "image") {
    data.append(name, typeof submitter.value === "string" ? submitter.value : "");
  }
  return data;
}

// Whether this browser's `new FormData(form, submitter)` adds the submitter,
// found once (again only if `FormData` itself changes) on a form of its own,
// out of the document: no listener of the app sees it.
let submitterProbe = null;
function formDataTakesSubmitter() {
  if (submitterProbe?.FormData === FormData) return submitterProbe.takes;
  let takes = false;
  try {
    const form = document.createElement("form");
    const button = document.createElement("button");
    button.name = "ruact-probe";
    button.value = "1";
    form.appendChild(button);
    takes = new FormData(form, button).get("ruact-probe") === "1";
  } catch {
    takes = false;
  }
  submitterProbe = { FormData, takes };
  return takes;
}

// The validation messages of an answer, by attribute, or null when it carries
// none: `{ errors: { title: ["..."] } }`. A single message is wrapped in an
// array; an attribute without messages is left out.
function errorsOf(answer) {
  if (answer == null || typeof answer !== "object" || Array.isArray(answer)) return null;
  if (!Object.prototype.hasOwnProperty.call(answer, "errors")) return null;
  const source = answer.errors;
  if (source == null || typeof source !== "object" || Array.isArray(source)) return null;
  const messages = Object.create(null);
  let any = false;
  for (const [attribute, value] of Object.entries(source)) {
    const list = (Array.isArray(value) ? value : [value]).filter((m) => m != null).map(String);
    if (list.length === 0) continue;
    messages[attribute] = list;
    any = true;
  }
  return any ? Object.freeze(messages) : null;
}

// What a failed request means for the record. Without a status (no answer, an
// answer that could not be read), with a 408 or a 5xx, the server may have
// saved it before the failure; any other status means it refused the request.
function describeFailure(error) {
  const status = error != null && typeof error === "object" && typeof error.status === "number" ? error.status : null;
  if (status !== null && status !== 408 && status < 500) {
    return { message: `The server rejected the request (status ${status}).`, status, mayBeSaved: false, error };
  }
  const cause = status === null ? "The server did not confirm the save" : `The server answered ${status}`;
  return {
    message: `${cause}: it may already be saved. Check before you send it again.`,
    status,
    mayBeSaved: true,
    error,
  };
}

// Exported for tests; intentionally NOT part of the public API surface
// the codegen consumes. The vitest suite stubs `globalThis.fetch` and
// asserts the request shape — exporting these helpers keeps the tests
// honest without leaking surface to host apps.
export const __internals = {
  buildFetchInit,
  resolveCsrfToken,
  parseResponse,
  pickWirePayload,
  interpolatePath,
  followRedirectIfPresent,
  buildQueryUrl,
  buildQueryFetchInit,
  // Story 9.6 — exposed for the dedup vitest suite. `canonicalParamsKey` is the
  // order-independent dedup/effect key; `__resetQueryDedup` swaps a fresh
  // in-flight registry so a test asserting mid-flight state starts from a clean
  // slate (the registry self-empties on settle, so this only matters for tests
  // that deliberately leave a request pending).
  canonicalParamsKey,
  __resetQueryDedup: () => {
    inflightQueries = new WeakMap();
  },
};

// Story 9.3 — the shared fetch core for the route-driven (`_makeServerFunction`)
// mutation path: FormData branching, CSRF injection, `redirect: "error"`,
// text-first parsing, and structured `RuactActionError`. The only parameters
// are the verb + URL + the wire payload + a human label for errors.
// Resolves `{ value, json }`: the parsed answer and whether its body was JSON.
async function ruactInvoke({ method, url, args, label }) {
  const init = buildFetchInit(args, method);
  let response;
  try {
    response = await fetch(url, init);
  } catch (err) {
    throw new Error(
      `ruact action :${label} request failed: ${err?.message ?? err}`,
    );
  }
  if (!response.ok) {
    // Re-run-4 (2026-05-15) — throw a structured `RuactActionError` so
    // callers can branch on `status` / `body` instead of scraping the
    // message string. We parse the body the same way as a successful
    // response (JSON when CT says so, otherwise text) so the shape is
    // consistent across the success and failure paths.
    const body = await safeParseBody(response);
    throw new RuactActionError({ name: label, status: response.status, body, response });
  }
  return readResponse(response);
}

// Story 9.5 — the GET fetch core for queries. Mirrors `ruactInvoke`'s
// structure (loud transport error, structured `RuactActionError` on !ok,
// shared `parseResponse`) but for a read: GET, no body, no CSRF.
async function ruactQueryGet(url, label) {
  let response;
  try {
    response = await fetch(url, buildQueryFetchInit());
  } catch (err) {
    throw new Error(
      `ruact query ${label} request failed: ${err?.message ?? err}`,
    );
  }
  if (!response.ok) {
    const body = await safeParseBody(response);
    throw new RuactActionError({ name: label, status: response.status, body, response });
  }
  return parseResponse(response);
}

// Story 9.5 — serialize the params object into the GET query string. FR88
// wire format: only primitives (string / number / boolean / null) are
// encoded. Arrays and objects throw a `TypeError` client-side for immediate
// local feedback; the server-side sanitization in `query_dispatch.rb` is the
// authoritative gate. `null` is encoded as an empty value (`key=`).
function buildQueryUrl(path, params) {
  if (params == null) return path;
  if (typeof params !== "object" || Array.isArray(params)) {
    throw new TypeError(
      `ruact useQuery for ${path}: params must be a plain object of ` +
        "string / number / boolean / null values",
    );
  }
  const search = new URLSearchParams();
  // `null` is sent as a BARE key (`?q`, no `=`) — Rack parses that as `nil`,
  // whereas `?q=` parses as `""`. This keeps `null` distinguishable from the
  // empty string at the Ruby query-method boundary (the server allowlist
  // accepts both `nil` and `String`). Bare keys are collected separately
  // because `URLSearchParams` always emits `key=`; their order relative to
  // the `=`-valued params is irrelevant server-side.
  const bareKeys = [];
  for (const [key, value] of Object.entries(params)) {
    if (value === undefined) continue;
    if (value === null) {
      bareKeys.push(encodeURIComponent(key));
    } else if (wireParam(value) !== undefined) {
      search.append(key, wireParam(value));
    } else {
      throw new TypeError(
        `ruact useQuery for ${path}: param "${key}" must be a string, number, ` +
          "bigint, Date, boolean, or null — arrays and objects are rejected",
      );
    }
  }
  const qs = [search.toString(), ...bareKeys].filter((s) => s.length > 0).join("&");
  return qs.length === 0 ? path : `${path}?${qs}`;
}

// Story 9.5 — fetch init for a query GET. No body, no `X-CSRF-Token` (reads
// are CSRF-free). `defaultHeaders` still apply (e.g. an API-mode
// `Authorization: Bearer …`), with the gem's own `Accept` winning. Keeps
// `redirect: "error"` so an auth `redirect_to "/login"` surfaces as a loud
// failure rather than resolving with the login page HTML.
function buildQueryFetchInit() {
  const RESERVED = new Set(["accept"]);
  const extra =
    typeof runtimeOptions.defaultHeaders === "function"
      ? runtimeOptions.defaultHeaders()
      : runtimeOptions.defaultHeaders;
  const headers = {};
  if (extra && typeof extra === "object") {
    for (const [key, value] of Object.entries(extra)) {
      if (!RESERVED.has(key.toLowerCase())) headers[key] = value;
    }
  }
  headers.Accept = "application/json";
  return { method: "GET", credentials: "same-origin", redirect: "error", headers };
}

// Story 9.3 (D7) — substitute dynamic path segments (`:id`, …) from the single
// call argument. Values are read BY NAME (FormData.get / object property); the
// argument is still sent as the body. A missing required segment fails loudly
// rather than silently POSTing to a malformed URL.
function interpolatePath(path, segments, args) {
  let url = path;
  for (const seg of segments) {
    const value = readSegment(args, seg);
    if (value == null || value === "") {
      throw new TypeError(
        `ruact server function for ${path} requires path segment ":${seg}", ` +
          "but it was missing from the call argument",
      );
    }
    // Whole-token replace so `:id` does not clobber the prefix of a longer
    // segment name (e.g. `:id` within `:id_extra`).
    const token = new RegExp(`:${seg.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}(?![A-Za-z0-9_])`);
    url = url.replace(token, encodeURIComponent(String(value)));
  }
  return url;
}

function readSegment(args, seg) {
  if (typeof FormData !== "undefined" && args instanceof FormData) return args.get(seg);
  if (args && typeof args === "object") return args[seg];
  return undefined;
}

// Story 9.3 (AC8 / D2) — the client half of the `$redirect` contract 9.2
// deferred. A Bucket-2 mutation that `redirect_to`s returns
// `{ "$redirect": "<path>" }`; follow it via the router handoff and resolve
// `null` (consistent with the 204→null contract).
function followRedirectIfPresent(parsed) {
  return followRedirect(parsed).value;
}

// Story 15.6 — the same follow logic, but reporting WHETHER a redirect was
// followed as an explicit boolean. Auto-revalidate needs to distinguish "a
// redirect was followed → skip the refresh" from "the action genuinely resolved
// `null`/204 → still refresh" — inferring redirect from `value === null` would
// wrongly skip the refresh after an ordinary empty-body mutation.
function followRedirect(parsed) {
  if (
    parsed &&
    typeof parsed === "object" &&
    !Array.isArray(parsed) &&
    typeof parsed.$redirect === "string"
  ) {
    const fullLoad = navigateTo(parsed.$redirect);
    return { value: null, redirected: true, fullLoad };
  }
  return { value: parsed, redirected: false, fullLoad: false };
}

// Issue #148 — how many redirects this page has handed to the browser as a full
// load. A `<Form>` knows of its own call's redirect from the call itself; it
// reads this count only when it could not tell its own call (the action
// converted the FormData, or sent it twice): then any full-load redirect
// during the save counts.
let fullLoadRedirects = 0;

// Follows a redirect. Returns true when it handed it to the browser as a full
// load (the page is leaving), false when a router followed it in place.
function navigateTo(target) {
  const nav = typeof globalThis !== "undefined" ? globalThis.__ruact_navigate : undefined;
  if (typeof nav === "function") {
    nav(target);
    return false;
  }
  // No router installed — hard-navigate so the redirect is never silently
  // dropped (mirrors `revalidate()`'s loud-by-default stance, but a redirect
  // CAN fall back to a full page load where a refetch cannot).
  if (typeof window !== "undefined" && window.location && typeof window.location.assign === "function") {
    fullLoadRedirects += 1;
    window.location.assign(target);
    return true;
  }
  return false;
}

function buildFetchInit(args, method = "POST") {
  // Re-run-2 (2026-05-14) — `Accept: application/json` so the host's
  // `respond_to` / `before_action` / `rescue_from` logic sees a JSON
  // request format. Without it, Rails' default for a POST to an HTML
  // controller would select the HTML branch — surprising in actions
  // expected to return structured JSON.
  // Re-run-5 — start the headers map with defaultHeaders (so the gem's
  // own keys, set below, OVERRIDE them) and then layer the gem's own
  // keys on top. `Accept`, `Content-Type`, and `X-CSRF-Token` are the
  // gem's responsibility — `configureRuactRuntime({ defaultHeaders })`
  // can't silently downgrade CSRF or swap the response negotiation.
  // Re-run-6 (2026-05-15) — match header names case-insensitively when
  // filtering reserved keys from the caller-provided `defaultHeaders`.
  // HTTP header names are case-insensitive (RFC 9110 §5.1), so a host
  // passing `{ accept: "text/html" }` or `{ "content-type": "..." }`
  // would otherwise survive the gem's own assignment (object keys are
  // case-sensitive in JS) and either downgrade the Accept negotiation
  // or — for the FormData branch — kill the multipart boundary the
  // browser sets automatically.
  // Issue #149 — nor mark every save as a validation request.
  const RESERVED = new Set(["accept", "content-type", "x-csrf-token", "ruact-live-validation"]);
  const extra = typeof runtimeOptions.defaultHeaders === "function"
    ? runtimeOptions.defaultHeaders()
    : runtimeOptions.defaultHeaders;
  const headers = {};
  if (extra && typeof extra === "object") {
    for (const [key, value] of Object.entries(extra)) {
      if (!RESERVED.has(key.toLowerCase())) headers[key] = value;
    }
  }
  headers.Accept = "application/json";
  const csrf = resolveCsrfToken();
  if (csrf) headers["X-CSRF-Token"] = csrf;

  let body;
  if (typeof FormData !== "undefined" && args instanceof FormData) {
    // Let the browser set the `Content-Type: multipart/form-data; boundary=...`
    // header — don't set it manually. The case-insensitive filter above
    // already stripped any `Content-Type` from defaultHeaders, so the
    // browser is in control here.
    body = args;
  } else {
    headers["Content-Type"] = "application/json";
    // A BigInt (an id beyond JS's safe range, Story 17-0c) has no JSON form:
    // it goes as its decimal string, which Rails reads as it reads any id.
    // A Date already serializes to its ISO string.
    body = JSON.stringify(args ?? {}, (_key, value) => (typeof value === "bigint" ? value.toString() : value));
  }

  return {
    method,
    credentials: "same-origin",
    // Re-run-5 (2026-05-15) — `redirect: "error"` so the runtime
    // FAILS LOUDLY when a host `before_action` `redirect_to "/login"`
    // (auth filter) issues a 302. Default fetch follows redirects
    // silently and would resolve with the eventual HTML login page
    // body — masking auth failures from the caller. The structured
    // `RuactActionError` path is the right surface for "not allowed".
    redirect: "error",
    headers,
    body,
  };
}

function resolveCsrfToken() {
  if (typeof document === "undefined") return null;
  const meta = document.querySelector('meta[name="csrf-token"]');
  return meta?.getAttribute("content") || null;
}

async function parseResponse(response) {
  return (await readResponse(response)).value;
}

// `parseResponse`, also telling whether the body was JSON (`json`): a 2xx whose
// body is not resolves as its text, and only `<Form>` needs to tell the two
// apart (Issue #148).
async function readResponse(response) {
  // Re-run-2 (2026-05-14) — read the response as TEXT first, then attempt
  // JSON parse if the body is non-empty AND the Content-Type indicates
  // JSON. This handles ALL empty-body cases (`head :no_content` (204),
  // `head :ok` (200 + empty body), `head :reset_content` (205), etc.)
  // uniformly: empty body → null, regardless of Content-Type. Earlier
  // versions parsed JSON eagerly and failed `SyntaxError` on these.
  const text = await response.text();
  if (text.length === 0) return { value: null, json: false };
  // Re-run-3 (2026-05-15) — Content-Type matching is case-insensitive
  // per RFC 9110 §8.3.1 (`Application/JSON` and `application/json` are
  // the same media type).
  // Re-run-4 (2026-05-15) — also accept structured-syntax-suffix JSON
  // types per RFC 6838 §4.2.8: `application/problem+json`,
  // `application/vnd.api+json`, etc. The regex matches the literal
  // `application/json` and any `+json` suffix.
  const contentType = (response.headers.get("Content-Type") || "").toLowerCase();
  if (/^application\/(json|.*\+json)\b/.test(contentType)) {
    return { value: JSON.parse(text), json: true };
  }
  return { value: text, json: false };
}

async function safeParseBody(response) {
  // Mirror `parseResponse`'s logic but never let a parse failure crash
  // the error path — if the JSON parse fails we fall back to the raw
  // text. The error path is already a sad path; surfacing a second
  // exception inside it would hide the real failure from the caller.
  let text;
  try {
    text = await response.text();
  } catch {
    return "<unreadable body>";
  }
  if (text.length === 0) return null;
  const contentType = (response.headers.get("Content-Type") || "").toLowerCase();
  if (/^application\/(json|.*\+json)\b/.test(contentType)) {
    try {
      return JSON.parse(text);
    } catch {
      return text;
    }
  }
  return text;
}
