// Story 13.4 (AC3 / Task 6) — proves a codegen-emitted TYPED query accessor is
// accepted by `useQuery` without a cast (the dev⇄Codex round-1 regression: the
// pre-13.4 `useQuery` `reference` param was `(params?: Record<string, unknown>)`,
// which a typed `(params: { term: Wire }) => Promise<unknown>` accessor is NOT
// assignable to under `strict`). Also confirms the no-kwargs accessor and the
// return-type generic still work.

import { useQuery } from "ruact/server-functions-runtime";

type Wire = string | number | boolean | null;

// Mirror of the emitted accessors:
declare const searchUsers: (params: { term: Wire; limit?: Wire }) => Promise<unknown>;
declare const categories: () => Promise<unknown>;

// Typed query ref + params — MUST type-check.
void useQuery(searchUsers, { term: "ada" });
void useQuery(searchUsers, { term: "ada", limit: 25 });

// No-kwargs query ref — MUST type-check (with and without the return generic).
void useQuery(categories);
void useQuery<{ id: number }[]>(categories);

// Return-type generic still flows.
const r = useQuery<{ id: number }[]>(searchUsers, { term: "ada" });
void r.data;

// Issue #111 — `refetch` is part of the returned shape: a no-argument function,
// usable directly as an event handler.
const retry: () => void = r.refetch;
void retry;
// @ts-expect-error — refetch takes no params; it reuses the latest ones.
r.refetch({ term: "grace" });

// Issue #112 — a `null` reference pauses the hook: accepted directly and as
// one branch of a conditional, with the same result shape.
declare const term: string;
void useQuery(null);
void useQuery<{ id: number }[]>(null, { term });
const paused = useQuery<{ id: number }[]>(term.trim() ? searchUsers : null, { term });
const pausedData: { id: number }[] | undefined = paused.data;
const pausedRetry: () => void = paused.refetch;
void pausedData;
void pausedRetry;
// @ts-expect-error — `undefined` is not a pause; only `null` is.
void useQuery(undefined);
