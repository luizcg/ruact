// @vitest-environment jsdom
//
// Story 9.5 — vitest coverage for the read-side runtime: the `useQuery` React
// hook (loading/data/error transitions, param passing, value-stable refetch)
// and the `_makeQuery` GET wire format (query-string encoding, FR88 primitive
// allowlist, CSRF-free init). Runs under jsdom so `@testing-library/react`'s
// `renderHook` can drive the hook through React's effect lifecycle.

import { describe, it, expect, beforeEach, afterEach, vi } from "vitest";
import { act, render, renderHook, waitFor } from "@testing-library/react";
import { Activity, Suspense, createElement as h, startTransition, use, useLayoutEffect, useState } from "react";

import { useQuery, _makeQuery, RuactActionError, __internals } from "./index.js";

let originalFetch;

beforeEach(() => {
  originalFetch = globalThis.fetch;
  // Story 9.6 — start every case from a clean in-flight registry so a test that
  // deliberately leaves a request pending cannot leak a shared promise into the
  // next one.
  __internals.__resetQueryDedup();
});

afterEach(() => {
  globalThis.fetch = originalFetch;
  vi.restoreAllMocks();
});

function mockFetchOk(jsonBody, { status = 200, contentType = "application/json" } = {}) {
  const response = {
    ok: true,
    status,
    headers: { get: (n) => (n.toLowerCase() === "content-type" ? contentType : null) },
    text: vi.fn().mockResolvedValue(typeof jsonBody === "string" ? jsonBody : JSON.stringify(jsonBody)),
  };
  globalThis.fetch = vi.fn().mockResolvedValue(response);
  return response;
}

function mockFetchError(status, bodyText) {
  const response = {
    ok: false,
    status,
    headers: { get: () => "text/plain" },
    text: vi.fn().mockResolvedValue(bodyText),
  };
  globalThis.fetch = vi.fn().mockResolvedValue(response);
  return response;
}

// Story 9.6 — a fetch stub that returns a PENDING promise so two hooks can both
// be in-flight at once (the precondition for exercising dedup). The test
// resolves it manually AFTER both hooks have mounted.
function deferredFetch() {
  let settle;
  const fetchMock = vi.fn(
    () =>
      new Promise((resolve) => {
        settle = resolve;
      }),
  );
  globalThis.fetch = fetchMock;
  return {
    fetchMock,
    resolveOk(jsonBody, { status = 200, contentType = "application/json" } = {}) {
      settle({
        ok: true,
        status,
        headers: { get: (n) => (n.toLowerCase() === "content-type" ? contentType : null) },
        text: () => Promise.resolve(typeof jsonBody === "string" ? jsonBody : JSON.stringify(jsonBody)),
      });
    },
    resolveError(status, bodyText) {
      settle({
        ok: false,
        status,
        headers: { get: () => "text/plain" },
        text: () => Promise.resolve(bodyText),
      });
    },
  };
}

describe("Story 9.5 — useQuery hook contract", () => {
  it("starts loading, then resolves to { data, loading: false, error: null }", async () => {
    const ref = vi.fn().mockResolvedValue({ items: [1, 2] });
    const { result } = renderHook(() => useQuery(ref));

    expect(result.current.loading).toBe(true);
    expect(result.current.data).toBeUndefined();

    await waitFor(() => expect(result.current.loading).toBe(false));
    expect(result.current.data).toEqual({ items: [1, 2] });
    expect(result.current.error).toBe(null);
  });

  it("transitions loading → error on a rejected reference", async () => {
    const err = new RuactActionError({ name: "/q/categories", status: 500, body: "boom", response: {} });
    const ref = vi.fn().mockRejectedValue(err);
    const { result } = renderHook(() => useQuery(ref));

    await waitFor(() => expect(result.current.loading).toBe(false));
    expect(result.current.error).toBe(err);
    expect(result.current.data).toBeUndefined();
  });

  it("passes params to the query reference", async () => {
    const ref = vi.fn().mockResolvedValue("ok");
    const params = { q: "ruby", limit: 5 };
    renderHook(() => useQuery(ref, params));

    await waitFor(() => expect(ref).toHaveBeenCalledTimes(1));
    expect(ref).toHaveBeenCalledWith(params);
  });

  it("does not refetch when params are value-equal across renders", async () => {
    const ref = vi.fn().mockResolvedValue("ok");
    const { rerender } = renderHook(({ p }) => useQuery(ref, p), {
      initialProps: { p: { q: "a" } },
    });
    await waitFor(() => expect(ref).toHaveBeenCalledTimes(1));

    rerender({ p: { q: "a" } }); // fresh object literal, identical value
    await Promise.resolve();
    expect(ref).toHaveBeenCalledTimes(1);
  });

  it("refetches when params change by value", async () => {
    const ref = vi.fn().mockResolvedValue("ok");
    const { rerender } = renderHook(({ p }) => useQuery(ref, p), {
      initialProps: { p: { q: "a" } },
    });
    await waitFor(() => expect(ref).toHaveBeenCalledTimes(1));

    rerender({ p: { q: "b" } });
    await waitFor(() => expect(ref).toHaveBeenCalledTimes(2));
    expect(ref).toHaveBeenLastCalledWith({ q: "b" });
  });

  it("surfaces a synchronous throw from the reference as an error (not an unhandled rejection)", async () => {
    const ref = () => {
      throw new TypeError("params must be a plain object");
    };
    const { result } = renderHook(() => useQuery(ref, [1, 2]));
    await waitFor(() => expect(result.current.loading).toBe(false));
    expect(result.current.error).toBeInstanceOf(TypeError);
  });
});

describe("Story 9.5 — useQuery against _makeQuery end-to-end (GET wire)", () => {
  it("issues GET /q/<id>?<params> and resolves the JSON body through the hook", async () => {
    mockFetchOk([{ value: 1, label: "Books" }]);
    const categories = _makeQuery({ path: "/q/categories", kind: "query" });

    const { result } = renderHook(() => useQuery(categories, { q: "bo" }));
    await waitFor(() => expect(result.current.loading).toBe(false));

    expect(globalThis.fetch).toHaveBeenCalledTimes(1);
    const [url, init] = globalThis.fetch.mock.calls[0];
    expect(url).toBe("/q/categories?q=bo");
    expect(init.method).toBe("GET");
    expect(result.current.data).toEqual([{ value: 1, label: "Books" }]);
  });

  it("carries the structured RuactActionError into the hook's error on a 4xx", async () => {
    mockFetchError(400, "bad");
    const search = _makeQuery({ path: "/q/search", kind: "query" });

    const { result } = renderHook(() => useQuery(search));
    await waitFor(() => expect(result.current.loading).toBe(false));

    expect(result.current.error).toBeInstanceOf(RuactActionError);
    expect(result.current.error.status).toBe(400);
  });
});

describe("Story 9.5 — _makeQuery / buildQueryUrl wire format (FR88)", () => {
  const { buildQueryUrl, buildQueryFetchInit } = __internals;

  it("omits the query string entirely when no params are given", () => {
    expect(buildQueryUrl("/q/categories", undefined)).toBe("/q/categories");
    expect(buildQueryUrl("/q/categories", null)).toBe("/q/categories");
    expect(buildQueryUrl("/q/categories", {})).toBe("/q/categories");
  });

  it("encodes string / number / boolean primitives", () => {
    expect(buildQueryUrl("/q/search", { q: "a b", limit: 5, active: true })).toBe(
      "/q/search?q=a+b&limit=5&active=true",
    );
  });

  it("encodes null as a BARE key (Rack parses `?q` as nil, distinct from `?q=` empty string)", () => {
    expect(buildQueryUrl("/q/search", { q: null })).toBe("/q/search?q");
    // value-bearing params keep `key=value`; a null alongside is a bare key
    expect(buildQueryUrl("/q/search", { limit: 5, q: null })).toBe("/q/search?limit=5&q");
  });

  it("rejects an array value (FR88 — arrays are not primitives)", () => {
    expect(() => buildQueryUrl("/q/search", { q: [1, 2] })).toThrow(/arrays and objects are rejected/);
  });

  it("rejects an object value", () => {
    expect(() => buildQueryUrl("/q/search", { q: { deep: 1 } })).toThrow(/arrays and objects are rejected/);
  });

  // Story 17-0c — pages now hand components BigInt ids and Date values; they
  // must be able to go back as query params.
  it("sends a BigInt as its decimal string and a Date as its ISO string", () => {
    expect(buildQueryUrl("/q/search", { id: 9007199254740993n })).toBe("/q/search?id=9007199254740993");
    expect(buildQueryUrl("/q/search", { at: new Date("2026-09-08T12:30:45.123Z") }))
      .toBe("/q/search?at=2026-09-08T12%3A30%3A45.123Z");
  });

  it("rejects an Invalid Date rather than sending 'Invalid Date'", () => {
    expect(() => buildQueryUrl("/q/search", { at: new Date("nope") })).toThrow(/arrays and objects are rejected/);
  });

  it("rejects a top-level array of params", () => {
    expect(() => buildQueryUrl("/q/search", [1, 2])).toThrow(/plain object/);
  });

  it("builds a GET init with Accept JSON, no body, no CSRF, redirect: error", () => {
    const init = buildQueryFetchInit();
    expect(init.method).toBe("GET");
    expect(init.body).toBeUndefined();
    expect(init.headers.Accept).toBe("application/json");
    expect(init.headers["X-CSRF-Token"]).toBeUndefined();
    expect(init.redirect).toBe("error");
  });
});

describe("Story 9.6 — useQuery in-flight request de-duplication", () => {
  it("shares ONE network request across concurrent callers (same ref + same params) — AC1", async () => {
    const deferred = deferredFetch();
    const categories = _makeQuery({ path: "/q/categories", kind: "query" });

    const a = renderHook(() => useQuery(categories, { q: "bo" }));
    const b = renderHook(() => useQuery(categories, { q: "bo" }));

    // Both hooks are in-flight: the second joined the first's request.
    await waitFor(() => expect(deferred.fetchMock).toHaveBeenCalledTimes(1));

    deferred.resolveOk([{ value: 1, label: "Books" }]);
    await waitFor(() => expect(a.result.current.loading).toBe(false));
    await waitFor(() => expect(b.result.current.loading).toBe(false));

    // Still exactly one network call, and both callers got the same data.
    expect(deferred.fetchMock).toHaveBeenCalledTimes(1);
    expect(a.result.current.data).toEqual([{ value: 1, label: "Books" }]);
    expect(b.result.current.data).toEqual([{ value: 1, label: "Books" }]);
  });

  it("propagates the SAME error instance to ALL sharers of an in-flight request — AC1", async () => {
    const deferred = deferredFetch();
    const search = _makeQuery({ path: "/q/search", kind: "query" });

    const a = renderHook(() => useQuery(search, { q: "x" }));
    const b = renderHook(() => useQuery(search, { q: "x" }));
    await waitFor(() => expect(deferred.fetchMock).toHaveBeenCalledTimes(1));

    deferred.resolveError(500, "boom");
    await waitFor(() => expect(a.result.current.loading).toBe(false));
    await waitFor(() => expect(b.result.current.loading).toBe(false));

    expect(a.result.current.error).toBeInstanceOf(RuactActionError);
    expect(a.result.current.error).toBe(b.result.current.error); // identical instance
    expect(deferred.fetchMock).toHaveBeenCalledTimes(1);
  });

  it("collapses params that differ only in key ORDER onto one request — AC2", async () => {
    const deferred = deferredFetch();
    const search = _makeQuery({ path: "/q/search", kind: "query" });

    renderHook(() => useQuery(search, { a: 1, b: 2 }));
    renderHook(() => useQuery(search, { b: 2, a: 1 }));

    await waitFor(() => expect(deferred.fetchMock).toHaveBeenCalledTimes(1));
    // Give any stray second request a chance to fire before asserting once.
    await Promise.resolve();
    expect(deferred.fetchMock).toHaveBeenCalledTimes(1);
  });

  it("issues SEPARATE requests for different params — AC2", async () => {
    const deferred = deferredFetch();
    const search = _makeQuery({ path: "/q/search", kind: "query" });

    renderHook(() => useQuery(search, { q: "a" }));
    renderHook(() => useQuery(search, { q: "b" }));

    await waitFor(() => expect(deferred.fetchMock).toHaveBeenCalledTimes(2));
  });

  it("does NOT dedup across distinct references with the same params — AC2 (keys off the reference)", async () => {
    const deferred = deferredFetch();
    const categories = _makeQuery({ path: "/q/categories", kind: "query" });
    const search = _makeQuery({ path: "/q/search", kind: "query" });

    renderHook(() => useQuery(categories, { q: "x" }));
    renderHook(() => useQuery(search, { q: "x" }));

    await waitFor(() => expect(deferred.fetchMock).toHaveBeenCalledTimes(2));
  });

  it("does NOT share an invalid-shape params call onto an in-flight no-param request (surfaces the error) — AC2", async () => {
    const deferred = deferredFetch();
    const categories = _makeQuery({ path: "/q/categories", kind: "query" });

    // A no-param request is in flight (key "").
    const noParams = renderHook(() => useQuery(categories));
    await waitFor(() => expect(deferred.fetchMock).toHaveBeenCalledTimes(1));

    // An invalid array-shaped params call must NOT join the "" request — it must
    // invoke the reference, whose buildQueryUrl throws a TypeError.
    const invalid = renderHook(() => useQuery(categories, [1, 2]));
    await waitFor(() => expect(invalid.result.current.loading).toBe(false));

    expect(invalid.result.current.error).toBeInstanceOf(TypeError);
    expect(invalid.result.current.data).toBeUndefined();
    // No new network call: buildQueryUrl threw before fetch, and it never shared.
    expect(deferred.fetchMock).toHaveBeenCalledTimes(1);
    expect(noParams.result.current.loading).toBe(true); // still in flight
  });

  it("issues a FRESH request on a mount AFTER the previous settled (in-flight only, no cache) — AC3", async () => {
    mockFetchOk([{ value: 1 }]);
    const categories = _makeQuery({ path: "/q/categories", kind: "query" });

    const first = renderHook(() => useQuery(categories, { q: "bo" }));
    await waitFor(() => expect(first.result.current.loading).toBe(false));
    expect(globalThis.fetch).toHaveBeenCalledTimes(1);
    first.unmount();

    // The previous request settled, so its registry entry is gone — a new mount
    // with identical reference + params must refetch (no TTL / no SWR).
    const second = renderHook(() => useQuery(categories, { q: "bo" }));
    await waitFor(() => expect(second.result.current.loading).toBe(false));
    expect(globalThis.fetch).toHaveBeenCalledTimes(2);
  });
});

describe("Story 9.6 — canonicalParamsKey (dedup key derivation)", () => {
  const { canonicalParamsKey } = __internals;

  it("is order-independent ({a,b} === {b,a})", () => {
    expect(canonicalParamsKey({ a: 1, b: 2 })).toBe(canonicalParamsKey({ b: 2, a: 1 }));
  });

  it("distinguishes different values", () => {
    expect(canonicalParamsKey({ q: "a" })).not.toBe(canonicalParamsKey({ q: "b" }));
  });

  it("treats null / undefined / empty object as the same empty key", () => {
    expect(canonicalParamsKey(null)).toBe("");
    expect(canonicalParamsKey(undefined)).toBe("");
    expect(canonicalParamsKey({})).toBe("");
  });

  it("skips undefined-valued keys (mirrors buildQueryUrl's wire omission)", () => {
    expect(canonicalParamsKey({ q: "a", extra: undefined })).toBe(canonicalParamsKey({ q: "a" }));
  });

  it("distinguishes null from non-finite numbers (NaN / Infinity), which the wire sends differently", () => {
    const asNull = canonicalParamsKey({ q: null });
    const asNaN = canonicalParamsKey({ q: NaN });
    const asInfinity = canonicalParamsKey({ q: Infinity });
    expect(asNull).not.toBe(asNaN);
    expect(asNaN).not.toBe(asInfinity);
    expect(asNull).not.toBe(asInfinity);
  });

  it("distinguishes a null value (bare key) from the empty string (key=)", () => {
    expect(canonicalParamsKey({ q: null })).not.toBe(canonicalParamsKey({ q: "" }));
  });

  it("returns null (non-shareable) for shapes buildQueryUrl rejects — array top level or array/object value", () => {
    expect(canonicalParamsKey([1, 2])).toBe(null);
    expect(canonicalParamsKey({ q: [1, 2] })).toBe(null);
    expect(canonicalParamsKey({ q: { deep: 1 } })).toBe(null);
  });
});

// Issue #111 — `refetch` asks again with the hook's current params: a retry of
// the same request after a failure, without a change of params or reference.
describe("useQuery refetch (Issue #111)", () => {
  // A reference whose every call returns a promise the test settles by hand.
  function deferredReference() {
    const calls = [];
    const ref = vi.fn(
      (params) =>
        new Promise((resolve, reject) => {
          calls.push({ params, resolve, reject });
        }),
    );
    return { ref, calls };
  }

  it("sends the request again with the current params and shows the new outcome", async () => {
    const err = new TypeError("Failed to fetch");
    const ref = vi.fn().mockRejectedValueOnce(err).mockResolvedValueOnce(["match"]);
    const { result } = renderHook(() => useQuery(ref, { q: "livro" }));
    await waitFor(() => expect(result.current.error).toBe(err));
    expect(ref).toHaveBeenCalledTimes(1);

    act(() => result.current.refetch());

    await waitFor(() => expect(result.current.data).toEqual(["match"]));
    expect(ref).toHaveBeenCalledTimes(2);
    expect(ref).toHaveBeenLastCalledWith({ q: "livro" });
    expect(result.current.error).toBe(null);
    expect(result.current.loading).toBe(false);
  });

  it("uses the params of the latest render, not those of the render that returned it", async () => {
    const ref = vi.fn().mockResolvedValue("ok");
    const { result, rerender } = renderHook(({ p }) => useQuery(ref, p), {
      initialProps: { p: { q: "a" } },
    });
    await waitFor(() => expect(result.current.loading).toBe(false));
    const first = result.current.refetch;
    rerender({ p: { q: "b" } });
    await waitFor(() => expect(ref).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(result.current.loading).toBe(false));

    act(() => first());

    await waitFor(() => expect(ref).toHaveBeenCalledTimes(3));
    expect(ref).toHaveBeenLastCalledWith({ q: "b" });
  });

  it("is the same function on every render", async () => {
    const ref = vi.fn().mockResolvedValue("ok");
    const { result, rerender } = renderHook(({ p }) => useQuery(ref, p), {
      initialProps: { p: { q: "a" } },
    });
    const initial = result.current.refetch;
    expect(typeof initial).toBe("function");
    await waitFor(() => expect(result.current.loading).toBe(false));
    expect(result.current.refetch).toBe(initial);

    rerender({ p: { q: "b" } });
    await waitFor(() => expect(result.current.loading).toBe(false));
    act(() => result.current.refetch());
    await waitFor(() => expect(result.current.loading).toBe(false));
    expect(result.current.refetch).toBe(initial);
  });

  it("keeps the last data while the request runs, with loading true and error null", async () => {
    const { ref, calls } = deferredReference();
    const { result } = renderHook(() => useQuery(ref, { q: "a" }));
    await waitFor(() => expect(calls).toHaveLength(1));
    await act(async () => calls[0].resolve(["first"]));
    expect(result.current.data).toEqual(["first"]);

    act(() => result.current.refetch());

    await waitFor(() => expect(calls).toHaveLength(2));
    expect(result.current.loading).toBe(true);
    expect(result.current.error).toBe(null);
    expect(result.current.data).toEqual(["first"]);
    await act(async () => calls[1].resolve(["second"]));
    expect(result.current.data).toEqual(["second"]);
    expect(result.current.loading).toBe(false);
  });

  it("keeps the last data after a failed refetch, as after any failure", async () => {
    const err = new TypeError("Failed to fetch");
    const ref = vi.fn().mockResolvedValueOnce(["first"]).mockRejectedValueOnce(err);
    const { result } = renderHook(() => useQuery(ref, { q: "a" }));
    await waitFor(() => expect(result.current.data).toEqual(["first"]));

    act(() => result.current.refetch());

    await waitFor(() => expect(result.current.error).toBe(err));
    expect(result.current.data).toEqual(["first"]);
    expect(result.current.loading).toBe(false);
  });

  it("joins a request for the same params already in flight instead of sending another", async () => {
    const pending = deferredFetch();
    const searchUsers = _makeQuery({ path: "/q/searchUsers", kind: "query" });
    const { result } = renderHook(() => useQuery(searchUsers, { term: "ada" }));
    await waitFor(() => expect(pending.fetchMock).toHaveBeenCalledTimes(1));

    act(() => result.current.refetch());
    await Promise.resolve();
    expect(pending.fetchMock).toHaveBeenCalledTimes(1);

    await act(async () => pending.resolveOk([{ id: 1 }]));
    await waitFor(() => expect(result.current.data).toEqual([{ id: 1 }]));
    expect(result.current.loading).toBe(false);
  });

  it("drops the refetched response once the params moved on", async () => {
    const { ref, calls } = deferredReference();
    const { result, rerender } = renderHook(({ p }) => useQuery(ref, p), {
      initialProps: { p: { q: "a" } },
    });
    await waitFor(() => expect(calls).toHaveLength(1));
    await act(async () => calls[0].reject(new TypeError("Failed to fetch")));

    act(() => result.current.refetch());
    await waitFor(() => expect(calls).toHaveLength(2));
    rerender({ p: { q: "b" } });
    await waitFor(() => expect(calls).toHaveLength(3));

    await act(async () => calls[2].resolve(["for b"]));
    await act(async () => calls[1].resolve(["for a"]));
    expect(result.current.data).toEqual(["for b"]);
    expect(result.current.error).toBe(null);
  });

  it("drops the earlier response when refetch supersedes it", async () => {
    const { ref, calls } = deferredReference();
    const { result } = renderHook(() => useQuery(ref, [1]));
    // An invalid shape is never shared, so each run invokes the reference.
    await waitFor(() => expect(calls).toHaveLength(1));
    act(() => result.current.refetch());
    await waitFor(() => expect(calls).toHaveLength(2));

    await act(async () => calls[1].resolve("second"));
    await act(async () => calls[0].resolve("first"));
    expect(result.current.data).toBe("second");
  });

  it("does nothing once the component unmounted", async () => {
    const ref = vi.fn().mockResolvedValue("ok");
    const { result, unmount } = renderHook(() => useQuery(ref));
    await waitFor(() => expect(result.current.loading).toBe(false));
    const { refetch } = result.current;
    unmount();

    expect(() => act(() => refetch())).not.toThrow();
    await Promise.resolve();
    expect(ref).toHaveBeenCalledTimes(1);
  });
});

describe("useQuery reports only the current request (Issue #111)", () => {
  // Records what the hook returned on every render, with the params of that
  // render, so a test can check each render rather than only the last one.
  function recordRenders(ref, initialParams) {
    const renders = [];
    const hook = renderHook(
      ({ p }) => {
        const value = useQuery(ref, p);
        renders.push({ q: p.q, data: value.data, loading: value.loading, error: value.error });
        return value;
      },
      { initialProps: { p: initialParams } },
    );
    return { renders, ...hook };
  }

  it("never returns the previous params' error once the params change", async () => {
    const err = new TypeError("Failed to fetch");
    let resolveNext;
    const ref = vi
      .fn()
      .mockRejectedValueOnce(err)
      .mockImplementationOnce(() => new Promise((resolve) => (resolveNext = resolve)));
    const { renders, rerender, result } = recordRenders(ref, { q: "" });
    await waitFor(() => expect(result.current.error).toBe(err));

    rerender({ p: { q: "xyz" } });
    await waitFor(() => expect(ref).toHaveBeenCalledTimes(2));
    await act(async () => resolveNext(["match"]));

    const forNewTerm = renders.filter((r) => r.q === "xyz");
    const beforeAnswer = forNewTerm.filter((r) => r.data === undefined);
    expect(beforeAnswer.length).toBeGreaterThan(0);
    for (const r of beforeAnswer) {
      expect(r).toEqual({ q: "xyz", data: undefined, loading: true, error: null });
    }
    expect(forNewTerm.at(-1)).toEqual({ q: "xyz", data: ["match"], loading: false, error: null });
  });

  it("never returns the failed attempt's error on the render that asks again", async () => {
    const err = new TypeError("Failed to fetch");
    const ref = vi.fn().mockRejectedValueOnce(err).mockResolvedValueOnce(["match"]);
    const { renders, result } = recordRenders(ref, { q: "xyz" });
    await waitFor(() => expect(result.current.error).toBe(err));
    const failedAt = renders.length;

    act(() => result.current.refetch());
    await waitFor(() => expect(result.current.data).toEqual(["match"]));

    const afterRefetch = renders.slice(failedAt);
    expect(afterRefetch[0]).toEqual({ q: "xyz", data: undefined, loading: true, error: null });
    for (const r of afterRefetch.slice(0, -1)) expect(r.error).toBe(null);
  });

  it("keeps the last data, but not the result, while the next params run", async () => {
    let resolveNext;
    const ref = vi
      .fn()
      .mockResolvedValueOnce(["all"])
      .mockImplementationOnce(() => new Promise((resolve) => (resolveNext = resolve)));
    const { renders, rerender, result } = recordRenders(ref, { q: "" });
    await waitFor(() => expect(result.current.data).toEqual(["all"]));

    rerender({ p: { q: "a" } });
    await waitFor(() => expect(ref).toHaveBeenCalledTimes(2));
    for (const r of renders.filter((x) => x.q === "a")) {
      expect(r).toEqual({ q: "a", data: ["all"], loading: true, error: null });
    }
    await act(async () => resolveNext(["for a"]));
    expect(result.current).toMatchObject({ data: ["for a"], loading: false, error: null });
  });

  it("does not report an earlier result for params it returns to while their new request runs", async () => {
    const err = new TypeError("Failed to fetch");
    const pending = [];
    const ref = vi
      .fn()
      .mockRejectedValueOnce(err)
      .mockImplementation(() => new Promise((resolve) => pending.push(resolve)));
    const { renders, rerender, result } = recordRenders(ref, { q: "a" });
    await waitFor(() => expect(result.current.error).toBe(err));

    rerender({ p: { q: "b" } });
    await waitFor(() => expect(ref).toHaveBeenCalledTimes(2));
    const returnedAt = renders.length;
    rerender({ p: { q: "a" } });
    await waitFor(() => expect(ref).toHaveBeenCalledTimes(3));

    for (const r of renders.slice(returnedAt)) {
      expect(r).toEqual({ q: "a", data: undefined, loading: true, error: null });
    }
    await act(async () => pending[1](["for a"]));
    expect(result.current).toMatchObject({ data: ["for a"], loading: false, error: null });
  });
});

describe("useQuery with a null reference is paused (Issue #112)", () => {
  // Records what the hook returned on every render, with the reference and
  // params of that render.
  function recordRenders(initial) {
    const renders = [];
    const hook = renderHook(
      ({ r, p }) => {
        const value = useQuery(r, p);
        renders.push({ paused: r === null, q: p?.q, data: value.data, loading: value.loading, error: value.error });
        return value;
      },
      { initialProps: initial },
    );
    return { renders, ...hook };
  }

  // A reference whose every call returns a promise the test settles by hand.
  function deferredReference() {
    const calls = [];
    const ref = vi.fn(
      (params) =>
        new Promise((resolve, reject) => {
          calls.push({ params, resolve, reject });
        }),
    );
    return { ref, calls };
  }

  const PAUSED = { data: undefined, loading: false, error: null };

  it("sends no request and reports no data, no error and not loading, from the first render", async () => {
    globalThis.fetch = vi.fn();
    const { renders, result } = recordRenders({ r: null, p: { q: "" } });
    await act(async () => {});

    expect(renders.length).toBeGreaterThan(0);
    for (const r of renders) expect(r).toEqual({ paused: true, q: "", ...PAUSED });
    expect(result.current).toMatchObject(PAUSED);
    expect(typeof result.current.refetch).toBe("function");
    expect(globalThis.fetch).not.toHaveBeenCalled();
  });

  it("stays silent while the params change", async () => {
    globalThis.fetch = vi.fn();
    const { renders, rerender } = recordRenders({ r: null, p: { q: "" } });
    rerender({ r: null, p: { q: "   " } });
    rerender({ r: null, p: { q: "x" } });
    await act(async () => {});

    for (const r of renders) expect(r).toMatchObject(PAUSED);
    expect(globalThis.fetch).not.toHaveBeenCalled();
  });

  it("requests as usual once a reference replaces null, loading from that render", async () => {
    const { ref, calls } = deferredReference();
    const { renders, rerender, result } = recordRenders({ r: null, p: { q: "" } });
    const pausedRenders = renders.length;

    rerender({ r: ref, p: { q: "a" } });
    await waitFor(() => expect(calls).toHaveLength(1));
    expect(calls[0].params).toEqual({ q: "a" });
    for (const r of renders.slice(pausedRenders)) {
      expect(r).toEqual({ paused: false, q: "a", data: undefined, loading: true, error: null });
    }

    await act(async () => calls[0].resolve(["for a"]));
    expect(result.current).toMatchObject({ data: ["for a"], loading: false, error: null });
    expect(ref).toHaveBeenCalledTimes(1);
  });

  it("drops the data on the render that pauses, and does not report it for the same params once resumed", async () => {
    const { ref, calls } = deferredReference();
    const { renders, rerender, result } = recordRenders({ r: ref, p: { q: "a" } });
    await waitFor(() => expect(calls).toHaveLength(1));
    await act(async () => calls[0].resolve(["for a"]));
    expect(result.current.data).toEqual(["for a"]);

    const pausedAt = renders.length;
    rerender({ r: null, p: { q: "a" } });
    await act(async () => {});
    for (const r of renders.slice(pausedAt)) expect(r).toEqual({ paused: true, q: "a", ...PAUSED });

    const resumedAt = renders.length;
    rerender({ r: ref, p: { q: "a" } });
    await waitFor(() => expect(calls).toHaveLength(2));
    for (const r of renders.slice(resumedAt)) {
      expect(r).toEqual({ paused: false, q: "a", data: undefined, loading: true, error: null });
    }
    await act(async () => calls[1].resolve(["for a, again"]));
    expect(result.current).toMatchObject({ data: ["for a, again"], loading: false, error: null });
  });

  it("drops the error on the render that pauses, and does not report it once resumed", async () => {
    const err = new TypeError("Failed to fetch");
    const { ref, calls } = deferredReference();
    const { renders, rerender, result } = recordRenders({ r: ref, p: { q: "a" } });
    await waitFor(() => expect(calls).toHaveLength(1));
    await act(async () => calls[0].reject(err));
    expect(result.current.error).toBe(err);

    const pausedAt = renders.length;
    rerender({ r: null, p: { q: "" } });
    await act(async () => {});
    for (const r of renders.slice(pausedAt)) expect(r).toEqual({ paused: true, q: "", ...PAUSED });

    const resumedAt = renders.length;
    rerender({ r: ref, p: { q: "a" } });
    await waitFor(() => expect(calls).toHaveLength(2));
    for (const r of renders.slice(resumedAt)) {
      expect(r).toEqual({ paused: false, q: "a", data: undefined, loading: true, error: null });
    }
    await act(async () => calls[1].resolve(["for a"]));
    expect(result.current).toMatchObject({ data: ["for a"], loading: false, error: null });
  });

  it("drops the response of a request in flight when it pauses", async () => {
    const { ref, calls } = deferredReference();
    const { renders, rerender, result } = recordRenders({ r: ref, p: { q: "a" } });
    await waitFor(() => expect(calls).toHaveLength(1));

    const pausedAt = renders.length;
    rerender({ r: null, p: { q: "" } });
    await act(async () => calls[0].resolve(["for a"]));
    await act(async () => {});

    for (const r of renders.slice(pausedAt)) expect(r).toEqual({ paused: true, q: "", ...PAUSED });
    expect(result.current).toMatchObject(PAUSED);
  });

  it("drops the failure of a request in flight when it pauses", async () => {
    const { ref, calls } = deferredReference();
    const { rerender, result } = recordRenders({ r: ref, p: { q: "a" } });
    await waitFor(() => expect(calls).toHaveLength(1));

    rerender({ r: null, p: { q: "" } });
    await act(async () => calls[0].reject(new TypeError("Failed to fetch")));
    await act(async () => {});

    expect(result.current).toMatchObject(PAUSED);
  });

  it("joins the request still in flight for the same params when it resumes, as any mount does", async () => {
    const pending = deferredFetch();
    const searchUsers = _makeQuery({ path: "/q/searchUsers", kind: "query" });
    const { rerender, result } = recordRenders({ r: searchUsers, p: { q: "a" } });
    await waitFor(() => expect(pending.fetchMock).toHaveBeenCalledTimes(1));

    rerender({ r: null, p: { q: "" } });
    rerender({ r: searchUsers, p: { q: "a" } });
    await act(async () => {});
    expect(pending.fetchMock).toHaveBeenCalledTimes(1);
    expect(result.current).toMatchObject({ data: undefined, loading: true, error: null });

    await act(async () => pending.resolveOk([{ id: 1 }]));
    await waitFor(() => expect(result.current.data).toEqual([{ id: 1 }]));
    expect(result.current.loading).toBe(false);
  });

  it("does nothing on refetch while paused, and resuming sends one request", async () => {
    const { ref, calls } = deferredReference();
    const { renders, rerender, result } = recordRenders({ r: ref, p: { q: "a" } });
    await waitFor(() => expect(calls).toHaveLength(1));
    await act(async () => calls[0].resolve(["for a"]));
    const { refetch } = result.current;

    rerender({ r: null, p: { q: "" } });
    await act(async () => {});
    const paused = result.current;
    const pausedAt = renders.length;

    act(() => refetch());
    act(() => result.current.refetch());
    await act(async () => {});

    expect(calls).toHaveLength(1);
    for (const r of renders.slice(pausedAt)) expect(r).toEqual({ paused: true, q: "", ...PAUSED });
    expect(result.current).toBe(paused);
    expect(result.current.refetch).toBe(refetch);

    rerender({ r: ref, p: { q: "b" } });
    await waitFor(() => expect(calls).toHaveLength(2));
    await act(async () => {});
    expect(calls).toHaveLength(2);
    expect(calls[1].params).toEqual({ q: "b" });
    await act(async () => calls[1].resolve(["for b"]));
    expect(result.current).toMatchObject({ data: ["for b"], loading: false, error: null });
  });

  it("sends the request of a query without params on resume, and again after another pause", async () => {
    const { ref, calls } = deferredReference();
    const { rerender, result } = renderHook(({ r }) => useQuery(r), { initialProps: { r: ref } });
    await waitFor(() => expect(calls).toHaveLength(1));
    await act(async () => calls[0].resolve(["first"]));
    expect(result.current).toMatchObject({ data: ["first"], loading: false, error: null });

    for (const [index, answer] of [[1, "second"], [2, "third"]]) {
      rerender({ r: null });
      await act(async () => {});
      expect(result.current).toMatchObject(PAUSED);
      expect(calls).toHaveLength(index);

      rerender({ r: ref });
      await waitFor(() => expect(calls).toHaveLength(index + 1));
      expect(result.current).toMatchObject({ data: undefined, loading: true, error: null });
      await act(async () => calls[index].resolve([answer]));
      expect(result.current).toMatchObject({ data: [answer], loading: false, error: null });
    }
    expect(calls).toHaveLength(3);
  });

  it("refetches as usual once a reference replaced null", async () => {
    const { ref, calls } = deferredReference();
    const { rerender, result } = recordRenders({ r: null, p: { q: "" } });
    rerender({ r: ref, p: { q: "a" } });
    await waitFor(() => expect(calls).toHaveLength(1));
    await act(async () => calls[0].resolve(["for a"]));

    act(() => result.current.refetch());
    await waitFor(() => expect(calls).toHaveLength(2));
    expect(calls[1].params).toEqual({ q: "a" });
    expect(result.current).toMatchObject({ data: ["for a"], loading: true, error: null });
    await act(async () => calls[1].resolve(["for a, again"]));
    expect(result.current).toMatchObject({ data: ["for a, again"], loading: false, error: null });
  });

  it("reports no data and loading on the renders that resume to another term, until it answers", async () => {
    const { ref, calls } = deferredReference();
    const { renders, rerender, result } = recordRenders({ r: ref, p: { q: "a" } });
    await waitFor(() => expect(calls).toHaveLength(1));
    await act(async () => calls[0].resolve(["for a"]));

    rerender({ r: null, p: { q: "" } });
    await act(async () => {});

    const resumedAt = renders.length;
    rerender({ r: ref, p: { q: "b" } });
    await waitFor(() => expect(calls).toHaveLength(2));
    expect(calls[1].params).toEqual({ q: "b" });
    expect(renders.length).toBeGreaterThan(resumedAt);
    for (const r of renders.slice(resumedAt)) {
      expect(r).toEqual({ paused: false, q: "b", data: undefined, loading: true, error: null });
    }
    await act(async () => calls[1].resolve(["for b"]));
    expect(result.current).toMatchObject({ data: ["for b"], loading: false, error: null });
  });

  // A query that Suspense hides behind its fallback is still active: its
  // passive effects stay connected, only its layout effects and refs are
  // detached until the reveal. A refetch() it gets then is not a pause.
  function suspendableList(Inner) {
    const { ref, calls } = deferredReference();
    let release;
    const held = new Promise((resolve) => {
      release = resolve;
    });
    const controls = {};
    function Probe() {
      const query = useQuery(ref, { q: "a" });
      controls.query = query;
      return Inner ? h(Inner, { refetch: query.refetch }) : null;
    }
    function Gate({ waiting }) {
      if (waiting) use(held);
      return null;
    }
    function App() {
      const [waiting, setWaiting] = useState(false);
      controls.setWaiting = setWaiting;
      return h(Suspense, { fallback: h("p", null, "fallback") }, h(Probe), h(Gate, { waiting }));
    }
    const view = render(h(App));
    return { ref, calls, controls, view, release: () => release() };
  }

  it("sends the request of a refetch on an active query while Suspense shows the fallback, and reveals its data", async () => {
    const { calls, controls, view, release } = suspendableList();
    await waitFor(() => expect(calls).toHaveLength(1));
    await act(async () => calls[0].resolve(["before the save"]));
    expect(controls.query).toMatchObject({ data: ["before the save"], loading: false, error: null });

    // An urgent update suspends the boundary that already showed the list.
    await act(async () => controls.setWaiting(true));
    expect(view.queryByText("fallback")).not.toBeNull();

    // A save answered meanwhile asks for the list again.
    await act(async () => controls.query.refetch());
    await act(async () => release());
    await waitFor(() => expect(view.queryByText("fallback")).toBeNull());
    await waitFor(() => expect(calls).toHaveLength(2));
    expect(calls[1].params).toEqual({ q: "a" });
    await act(async () => calls[1].resolve(["after the save"]));
    expect(controls.query).toMatchObject({ data: ["after the save"], loading: false, error: null });
    expect(calls).toHaveLength(2);
  });

  it.each([
    [
      "layout effect",
      (armed) =>
        function Child({ refetch }) {
          useLayoutEffect(() => {
            if (armed.current) {
              armed.current = false;
              refetch();
            }
          });
          return null;
        },
    ],
    [
      "callback ref",
      (armed) =>
        function Child({ refetch }) {
          return h("span", {
            ref: (node) => {
              if (node && armed.current) {
                armed.current = false;
                refetch();
              }
            },
          });
        },
    ],
  ])("sends the request of a refetch from a child's %s while Suspense reveals the query", async (_name, makeChild) => {
    const armed = { current: false };
    const { calls, controls, view, release } = suspendableList(makeChild(armed));
    await waitFor(() => expect(calls).toHaveLength(1));
    await act(async () => calls[0].resolve(["before"]));

    await act(async () => controls.setWaiting(true));
    expect(view.queryByText("fallback")).not.toBeNull();
    armed.current = true;

    await act(async () => release());
    await waitFor(() => expect(view.queryByText("fallback")).toBeNull());
    expect(armed.current).toBe(false);
    await waitFor(() => expect(calls).toHaveLength(2));
    await act(async () => calls[1].resolve(["after"]));
    expect(controls.query).toMatchObject({ data: ["after"], loading: false, error: null });
    expect(calls).toHaveLength(2);
  });

  it.each([
    ["data", (call) => call.resolve(["for a"]), { data: ["for a"], loading: false, error: null }],
    ["error", (call) => call.reject(new TypeError("Failed to fetch")), { loading: false, error: expect.any(TypeError) }],
  ])("drops the %s when it pauses inside a hidden Activity, so revealing it with the same query does not report it", async (_name, settle, settledShape) => {
    const { ref, calls } = deferredReference();
    const renders = [];
    function Probe({ r, p }) {
      const value = useQuery(r, p);
      renders.push({ paused: r === null, q: p.q, data: value.data, loading: value.loading, error: value.error });
      return null;
    }
    const view = render(h(Activity, { mode: "visible" }, h(Probe, { r: ref, p: { q: "a" } })));
    await waitFor(() => expect(calls).toHaveLength(1));
    await act(async () => settle(calls[0]));
    expect(renders.at(-1)).toMatchObject(settledShape);

    // Hidden, the effects are disconnected: the pause happens in a render alone.
    const hiddenAt = renders.length;
    view.rerender(h(Activity, { mode: "hidden" }, h(Probe, { r: null, p: { q: "" } })));
    await act(async () => {});
    expect(renders.slice(hiddenAt).some((r) => r.paused)).toBe(true);
    for (const r of renders.slice(hiddenAt)) expect(r).toEqual({ paused: true, q: "", ...PAUSED });

    const revealedAt = renders.length;
    view.rerender(h(Activity, { mode: "visible" }, h(Probe, { r: ref, p: { q: "a" } })));
    await waitFor(() => expect(calls).toHaveLength(2));
    expect(renders.length).toBeGreaterThan(revealedAt);
    for (const r of renders.slice(revealedAt)) {
      expect(r).toEqual({ paused: false, q: "a", data: undefined, loading: true, error: null });
    }
    await act(async () => calls[1].resolve(["for a, again"]));
    expect(renders.at(-1)).toMatchObject({ data: ["for a, again"], loading: false, error: null });
  });

  it("does not read the params, so params the wire cannot encode do not throw", async () => {
    globalThis.fetch = vi.fn();
    // A lone surrogate makes encodeURIComponent throw.
    const { result, rerender } = renderHook(({ p }) => useQuery(null, p), { initialProps: { p: { q: "\uD800" } } });
    const untouchable = {
      get q() {
        throw new Error("read the params");
      },
    };
    rerender({ p: untouchable });
    await act(async () => {});
    expect(result.current).toMatchObject(PAUSED);
    expect(globalThis.fetch).not.toHaveBeenCalled();
  });

  it("neither throws nor fetches for params that cannot be shared (an array, an object value)", async () => {
    globalThis.fetch = vi.fn();
    const { result, rerender } = renderHook(({ p }) => useQuery(null, p), { initialProps: { p: [1, 2] } });
    rerender({ p: { q: ["a"] } });
    rerender({ p: { q: { nested: true } } });
    await act(async () => {});
    expect(result.current).toMatchObject(PAUSED);
    expect(globalThis.fetch).not.toHaveBeenCalled();
  });

  it("still fails for an undefined reference instead of pausing", () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    globalThis.fetch = vi.fn();
    expect(() => renderHook(() => useQuery(undefined, { q: "" }))).toThrow(TypeError);
    expect(globalThis.fetch).not.toHaveBeenCalled();
  });
});
