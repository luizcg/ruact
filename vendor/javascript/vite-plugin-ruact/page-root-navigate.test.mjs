// @vitest-environment jsdom
//
// Issue #161 — PageRoot's side of the router's `onNavigate(tree, { path })`:
// another path remounts the page, the same path or no path keeps it. The router
// is replaced by a stub that hands the callback back, so each case calls it
// directly.
import { describe, it, expect, beforeEach, afterEach, vi } from "vitest";
import { act, createElement as h, useState } from "react";
import { createRoot } from "react-dom/client";

let router;
vi.mock("./runtime/ruact-router.js", () => ({
  setupRouter: (options) => { router = options; },
  teardownRouter: () => { router = null; },
}));

const { PageRoot } = await import("./runtime/page-root.js");

globalThis.IS_REACT_ACT_ENVIRONMENT = true;

function Counter() {
  const [count, setCount] = useState(0);
  return h("button", { "data-counter": "", onClick: () => setCount((n) => n + 1) }, String(count));
}

const page = (title) => h("main", null, h("input", { name: "title", defaultValue: title }), h(Counter));

let container;
let root;

beforeEach(async () => {
  history.replaceState(null, "", "/posts/1/edit");
  container = document.createElement("div");
  document.body.appendChild(container);
  root = createRoot(container);
  await act(async () => {
    root.render(h(PageRoot, { tree: page("Post 1") }));
  });
  act(() => container.querySelector("[data-counter]").click());
});

afterEach(() => {
  act(() => root.unmount());
  container.remove();
});

const input = () => container.querySelector('input[name="title"]');
const counter = () => container.querySelector("[data-counter]").textContent;

describe("PageRoot's onNavigate (Issue #161)", () => {
  it("keeps the page's state when called without a path", async () => {
    const field = input();
    await act(async () => router.onNavigate(page("Post 1, again")));
    expect(input()).toBe(field);
    expect(counter()).toBe("1");

    await act(async () => router.onNavigate(page("Post 1, once more"), {}));
    expect(input()).toBe(field);
    expect(counter()).toBe("1");
  });

  it("keeps the page's state for the path it is on", async () => {
    const field = input();
    await act(async () => router.onNavigate(page("Post 1, again"), { path: "/posts/1/edit" }));
    expect(input()).toBe(field);
    expect(counter()).toBe("1");
  });

  it("starts the page afresh for another path, and keeps it for that path next", async () => {
    const field = input();
    await act(async () => router.onNavigate(page("Post 2"), { path: "/posts/2/edit" }));
    expect(input()).not.toBe(field);
    expect(input().value).toBe("Post 2");
    expect(counter()).toBe("0");

    act(() => container.querySelector("[data-counter]").click());
    await act(async () => router.onNavigate(page("Post 2, again")));
    expect(counter()).toBe("1");
  });
});
