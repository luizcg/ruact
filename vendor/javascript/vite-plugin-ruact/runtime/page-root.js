// The page's React root: the tree on screen, which the router replaces on each
// navigation. The bootstrap mounts it once the first page's tree is in.
//
// Issue #161 — React matches the new tree to the old one by position and type,
// so the edit page of another record kept the fields and client component
// state of the one before, under the new record's form. The page is keyed by
// the path of the URL its tree came from (the router's `{ path }`), not by the
// address bar when it arrives, which may not have moved (revalidate(), a
// redirect) or may have moved meanwhile (Back, then Forward): a page on another
// path starts from its own values, as after a full load (Turbo resets it too);
// a page on the same path (a redirect back, revalidate(), a query string)
// keeps what is on screen, and so does a tree without a path (a 422 answered
// in place: the page the form was on).
//
// The key is on what the root error boundary holds, not on the boundary: it
// stays mounted, so an error a client component of the page being left throws
// on its way out (an effect's cleanup, componentWillUnmount) is caught there,
// as a render error is, instead of taking the React root and the router down.
import { createElement, Fragment, useEffect, useState } from "react";
import { RootBoundary } from "./root-boundary.js";
import { setupRouter, teardownRouter } from "./ruact-router.js";

export function PageRoot({ tree, onBoundaryError = null }) {
  const [page, setPage] = useState(() => ({ tree, path: globalThis.location?.pathname ?? null }));

  useEffect(() => {
    const onNavigate = (next, { path } = {}) =>
      setPage((shown) => ({ tree: next, path: path === undefined ? shown.path : path }));
    setupRouter({ onNavigate, onBoundaryError });
    return () => teardownRouter();
  }, []);

  // A render error shows in place of the page instead of removing it; a new
  // tree clears it.
  return createElement(RootBoundary, { tree: page.tree }, createElement(Fragment, { key: page.path }, page.tree));
}
