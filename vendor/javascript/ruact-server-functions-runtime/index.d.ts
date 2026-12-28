// TypeScript declarations for the route-driven server-functions runtime.
// Mirrors the JS exports in `index.js` so the generated module's
// `import { _makeServerFunction } from "ruact/server-functions-runtime"`
// resolves under `tsc --noEmit`. Story 9.9 demolished the v1 `_makeRef` accessor.
//
// The runtime accepts a wider `FormData` argument as well as the conservative
// `Record<string, unknown>` shape; the FormData branch fires through the
// `<form action={fn}>` wiring.
//
// Issue #148 — `Form` is a React component, so its props are typed with
// React's own types: an app that type-checks its components has them
// (`@types/react`).

import type { FormHTMLAttributes, ReactElement, ReactNode } from "react";

/**
 * Re-run-3 (2026-05-15), refined Re-run-4 (2026-05-15) — local alias
 * for the FormData INSTANCE type that does NOT require `lib: ["dom"]`
 * in the consumer's tsconfig.
 *
 * Re-run-4 fix: pre-batch this inferred `F = typeof FormData` (the
 * constructor), so DOM consumers passing `new FormData()` were typed
 * against the constructor signature and `tsc` would reject the call.
 * The conditional below now extracts the INSTANCE type from the
 * constructor (`new (...args) => I`) when DOM lib is loaded, and
 * falls back to a minimal structural shape in non-DOM targets.
 */
type RuactFormData = typeof globalThis extends { FormData: new (...args: never[]) => infer Instance }
  ? Instance
  : { append(name: string, value: unknown): void };

/**
 * Re-run-4 (2026-05-15) — same conditional-typeof pattern for the
 * fetch `Response` type so the declaration compiles without DOM lib.
 */
type RuactResponse = typeof globalThis extends { Response: new (...args: never[]) => infer Instance }
  ? Instance
  : unknown;

/**
 * Story 9.3 — the route-driven accessor. The codegen emits
 * `_makeServerFunction({ method, path, segments })` for every non-GET routed
 * action on a `Ruact::Server` controller. The returned callable targets the
 * REAL Rails route + verb (e.g. `POST /posts`, `PUT /posts/:id`), interpolating
 * dynamic path segments by name from the single call argument, and follows a
 * Bucket-2 `{ "$redirect": "<path>" }` response client-side.
 *
 * Story 8.2 (refined 2026-05-17 per review patch R1) — the return type is an
 * intersection of call signatures so the same exported reference is usable from
 * every call site:
 *
 *   1. `()` / `(args)` / `(prevState, formData)` — direct callers and
 *      `useActionState`'s two-arg invocation; returns `Promise<unknown>`.
 *   2. `(formData: FormData)` — assignable to React 19's `<form action>`
 *      prop, which is typed as `(formData: FormData) => void | Promise<void>`.
 *      Promise generics are invariant in TS, so `Promise<unknown>` is NOT
 *      assignable to `Promise<void>` even via the void-discard rule; the
 *      intersection lets `<form action={createPost}>` typecheck DIRECTLY
 *      against the emitted module without a call-site cast.
 */
export function _makeServerFunction(descriptor: {
  method: string;
  path: string;
  segments?: string[];
}): ((
  arg1?: Record<string, unknown> | RuactFormData,
  arg2?: RuactFormData | Record<string, unknown>,
) => Promise<unknown>) &
  ((formData: RuactFormData) => Promise<void>);

/**
 * Story 9.5 — the read-side (query) accessor. The codegen emits
 * `_makeQuery({ path, kind: "query" })` for every method on a mounted
 * `Ruact::Query` subclass. The returned callable issues a GET to the named
 * query route (`GET /q/<jsId>`), serializing `params` into the query string
 * (FR88: string / number / boolean / null only). Reads are CSRF-free: no
 * body, no `X-CSRF-Token`.
 *
 * Usually consumed through {@link useQuery}, but callable directly in
 * imperative code. The emitted module narrows the param surface per query
 * (`() => Promise<unknown>` when the Ruby method declares no kwargs;
 * `(params: Record<string, unknown>) => Promise<unknown>` when it does).
 */
export function _makeQuery(descriptor: {
  path: string;
  kind?: string;
}): (params?: Record<string, unknown>) => Promise<unknown>;

/**
 * Story 9.5 — React hook for reading a server query. Pass a query reference
 * (the codegen-emitted `_makeQuery` accessor) and optional params; issues
 * `GET /q/<jsId>` on mount (and whenever the serialized params change) and
 * returns `{ data, loading, error, refetch }`. `loading` is true while a
 * request runs; `error` carries the structured {@link RuactActionError} on
 * failure, while `data` keeps the last successful value. A superseded
 * in-flight response is dropped.
 *
 * Issue #111 — `loading` and `error` describe the request of the current
 * reference, params and refetch attempt on every render: from the render
 * where any of them changes, `loading` is true and `error` null until that
 * request settles, and `data` keeps the last value. An outcome settled for an
 * earlier request is never reported.
 *
 * `refetch()` runs the request again with the latest params (a retry after a
 * failure). It is the same function on every render; while it runs `loading`
 * is true, `error` null and `data` the last value. A request for the same
 * params still in flight is joined, not sent twice.
 *
 * Issue #112 — a `null` reference pauses the hook: no request, the params
 * not read, and from the first render with `null` `data` is `undefined`,
 * `loading` `false` and `error` `null`. Pausing drops the data and the
 * outcome, and a response still in flight is dropped; resuming to the same
 * params while that request is still in flight joins it. A reference after
 * `null` requests as usual (`loading` true from that render) and never reports an
 * outcome settled before the pause. A pause inside a hidden `<Activity>` keeps
 * the data and the outcome until it is shown still paused. `refetch()` while
 * paused does nothing; one that a transition applies only after a resume sends
 * a request then.
 * Write `useQuery(term ? searchUsers : null, { term })` to ask only when there
 * is something to ask.
 *
 * Story 9.6 — identical concurrent calls (same reference + same params,
 * order-independent) share ONE in-flight request. Dedup is in-flight only:
 * once a request settles the shared entry is dropped, so a fresh mount
 * refetches (no TTL cache, no stale-while-revalidate).
 *
 * Story 13.4 — the `reference` parameter accepts ANY codegen-emitted accessor
 * shape: the pre-13.4 declaration typed it `(params?: Record<string, unknown>)
 * => Promise<unknown>`, which a now-TYPED query accessor (e.g. `(params: { term:
 * string | number | boolean | null }) => Promise<unknown>`) is NOT assignable to
 * under `strict` (contravariant param mismatch). Widening to `(...args: never[])
 * => Promise<unknown>` accepts every typed/untyped/no-kwargs accessor without a
 * cast and without a regression. `T` (the return type) stays the explicitly-
 * specifiable return-typing generic — `useQuery<User[]>(searchUsers, { term })`.
 *
 * SCOPE BOUNDARY (intentional): the second `params` argument stays
 * `Record<string, unknown>` — `useQuery` does NOT re-check the params SHAPE
 * against the accessor. Per-param compile-time checking (missing-required,
 * unknown-key, wrong-typed) is delivered at the ACCESSOR's own call site
 * (`searchUsers({ term })`), which is where FR99 narrows the type. Inferring the
 * params type here would require a second generic `P` that is impossible to make
 * both inferred-from-the-accessor AND compatible with the explicit
 * `useQuery<User[]>(…)` return-typing form (TS short-circuits inference of a
 * defaulted trailing type parameter, and rejects a partial type-argument list
 * for a non-defaulted one). This matches the pre-13.4 `params` contract exactly.
 */
export function useQuery<T = unknown>(
  reference: ((...args: never[]) => Promise<unknown>) | null,
  params?: Record<string, unknown>,
): { data: T | undefined; loading: boolean; error: unknown; refetch: () => void };

/**
 * Story 8.2 — issues a Flight refetch of the supplied path (or the
 * current URL when omitted) and swaps the React tree in place. Mirrors
 * Next.js' `revalidatePath` ergonomic: call it after a server action
 * settles when local React state is not enough to reflect the server
 * mutation.
 *
 * Requires the ruact router to be installed (`setupRouter()` publishes
 * `globalThis.__ruact_revalidate`). Throws a descriptive error when
 * called without an installed router so the failure mode is loud rather
 * than a silent no-op.
 */
export function revalidate(path?: string): Promise<void>;

/** Numeric sentinel downstream tooling can read to confirm the real
 * runtime is in place (the Story 8.0a placeholder exported
 * `__PLACEHOLDER__: true`; that export is removed in Story 8.1). */
export const __RUNTIME_VERSION__: number;

/**
 * Re-run-5 (2026-05-15) — app-wide runtime configuration. Hosts in
 * API mode (no CSRF meta tag) call this once at boot to register a
 * default-headers function that supplies the `Authorization: Bearer …`
 * (or similar) header on every server-function call.
 *
 * `defaultHeaders` accepts:
 *   - a plain object → merged on every call
 *   - a `() => object` function → called on every call (for tokens
 *     that may refresh at runtime)
 *   - `null` → clears any previously-registered default
 *
 * The gem's own headers (`Accept`, `Content-Type`, `X-CSRF-Token`)
 * win over `defaultHeaders` — CSRF cannot be silently overridden.
 *
 * Story 15.6 (FR110) — `autoRevalidate` (default `false`) is the app-wide
 * auto-revalidate default: when `true`, every successful, non-redirecting
 * mutation `await`s an in-place Flight refresh of the current path (via
 * `revalidate()`) before resolving with the action's JSON result. A per-call
 * `withRefresh(accessor)` wins over this global default.
 */
export function configureRuactRuntime(options: {
  defaultHeaders?: Record<string, string> | (() => Record<string, string>) | null;
  autoRevalidate?: boolean;
}): void;

/**
 * Story 15.6 (FR110) — per-call auto-revalidate wrapper. Wraps a generated
 * server-function accessor and returns a new accessor that forces an in-place
 * Flight refresh of the current path after a successful, non-redirecting call —
 * regardless of the app-wide `autoRevalidate` default (per-call explicit wins).
 * Runtime-only: it does not change the codegen or the wire.
 *
 * A `$redirect` response still wins (the refresh is skipped); a failed mutation
 * still throws before any refresh; and if no router is installed the descriptive
 * `revalidate()` error surfaces (a successful mutation whose refresh rejects
 * rejects the returned promise).
 *
 * The wrapped accessor keeps its own call signature (the same
 * `(arg1?, arg2?) => Promise<unknown>` / `(formData) => Promise<void>`
 * intersection the codegen emits).
 */
export function withRefresh<F extends (...args: never[]) => Promise<unknown>>(accessor: F): F;

/**
 * Re-run-4 (2026-05-15) — structured error thrown for 4xx/5xx responses.
 * Callers can branch on `status` and inspect `body` (already
 * JSON-decoded if the server's Content-Type indicated JSON) instead
 * of scraping the `message` string.
 */
export class RuactActionError extends Error {
  readonly actionName: string;
  readonly status: number;
  readonly body: unknown;
  readonly response: RuactResponse;
}

/**
 * Issue #148 — the validation messages a save sent back, by attribute, as Rails
 * names them (`title`, `base`): `{ title: ["Title is too short (minimum is 5
 * characters)"] }`. An attribute without messages reads `undefined`.
 */
export type FormErrors = { readonly [attribute: string]: string[] | undefined };

/**
 * Issue #148 — a request that failed. `mayBeSaved` is true when the server may
 * have saved the record before the failure (no answer, an answer that could
 * not be read, a 408 or a 5xx); false when it refused the request (any other
 * error status). `message` says so in a sentence; `<Form>` shows it unless
 * `showFailure={false}`.
 */
export interface FormFailure {
  readonly message: string;
  readonly status: number | null;
  readonly mayBeSaved: boolean;
  readonly error: unknown;
}

/** Issue #148 — what `<Form>` gives a children function on every render. */
export interface FormState {
  /**
   * The messages of the last save, by attribute; `{}` when there are none.
   * With `liveValidation`, a changed field's messages are its latest live
   * result.
   */
  readonly errors: FormErrors;
  /** True while a request is in flight. Another submit then sends nothing. */
  readonly processing: boolean;
  /** The last request's failure, or null. */
  readonly failure: FormFailure | null;
}

/**
 * Issue #148 — the props of `<Form>`: those of a `<form>` element, but for
 * `action`, which is the server function, and `onSubmit`, which the component
 * owns.
 */
export type FormProps = Omit<FormHTMLAttributes<HTMLFormElement>, "action" | "onSubmit" | "children"> & {
  /** The server function the form's fields are sent to, as `FormData`. */
  action: (formData: RuactFormData) => Promise<unknown>;
  /** The fields, or a function of the form's state that renders them. */
  children?: ReactNode | ((state: FormState) => ReactNode);
  /**
   * Called after a save that succeeded, with the action's answer: its JSON, or
   * `null` (a `204`, a redirect). A save whose answer came back but whose
   * refresh after it failed (`withRefresh`, `autoRevalidate`) succeeded too:
   * the refresh error is logged. A promise it returns is awaited before the
   * form is free again.
   */
  onSuccess?: (result: unknown) => unknown;
  /** After a save that succeeded (and `onSuccess`), render the fields anew from their initial values. Off by default. */
  resetOnSuccess?: boolean;
  /** Set to `false` to show no failure message of the form's own. Default `true`. */
  showFailure?: boolean;
  /**
   * Issue #149 — ask the model about each field the user changes, when its
   * value is committed (the field is left, an option or a box is picked), and
   * merge the messages into `errors`. Needs `ruact_live_validation` in the
   * controller, and an `action` that is the generated server function (or
   * `withRefresh` of one). The request goes to the function's path plus
   * `/__ruact/validate`; it runs the controller's `before_action` and
   * `after_action` callbacks (what they write stays; they can skip it with
   * `ruact_validation_request?`), not the action. What ruact validates is
   * rolled back. It sends no file, follows no redirect, sets no `processing`
   * and shows no failure; an answer older than a later request or submit is
   * dropped. Fields of a nested collection (`[comments_attributes][0][body]`,
   * `[comments_attributes][][body]`) get no live messages. Give a form reused
   * for another record `key={record.id}`. Off by default.
   */
  liveValidation?: boolean;
};

/**
 * Issue #148 — a form that saves through a server function. It sends the
 * fields as `FormData` from `onSubmit`, so no field is reset, gives its
 * children the validation messages, the pending state and the failure, sends
 * once at a time, asks `data-turbo-confirm`, and follows a redirect. The
 * clicked button's name and value go with the fields. A dialog submit
 * (`method="dialog"`, `formmethod="dialog"`) and a form rendered in a portal
 * from the children are left alone.
 *
 *     <Form action={createPost}>
 *       {({ errors, processing }) => (
 *         <>
 *           <input name="post[title]" />
 *           {errors.title}
 *           <button disabled={processing}>Save</button>
 *         </>
 *       )}
 *     </Form>
 */
export function Form(props: FormProps): ReactElement;
