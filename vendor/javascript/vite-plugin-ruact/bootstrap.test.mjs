// Story 14.2 (FR104) — the bootstrap virtual module.
//
// ruact's React entry is no longer a `app/javascript/application.jsx` file in
// the user's tree; it is served as the virtual module `virtual:ruact/bootstrap`
// from gem-shipped source (`runtime/bootstrap.jsx`), mirroring the existing
// `virtual:ruact/registry` pattern. This file covers the plugin contract:
//
//   1. resolveId maps the public id → the `\0`-prefixed resolved id.
//   2. load serves the bootstrap source, importing `virtual:ruact/registry` +
//      React (from the app root → single React instance) + the runtime modules
//      via ABSOLUTE fs specifiers (relative imports do not resolve from a
//      `\0virtual:` id).
//   3. generateBootstrapSource rewrites ONLY the import specifiers (not prose
//      mentions in comments) and emits no JSX (loads via Vite's default loader).

import { describe, it, expect } from "vitest";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import ruact, {
  BOOTSTRAP_VIRTUAL_ID,
  REGISTRY_VIRTUAL_ID,
  generateBootstrapSource,
  resolveFlightClient,
  flightClientSource,
} from "./index.js";

const RESOLVED = "\0" + BOOTSTRAP_VIRTUAL_ID;

describe("virtual:ruact/bootstrap — resolveId (Story 14.2)", () => {
  it("resolves the public id to the \\0-prefixed resolved id", () => {
    const plugin = ruact();
    expect(plugin.resolveId(BOOTSTRAP_VIRTUAL_ID)).toBe(RESOLVED);
  });

  it("returns null for unrelated ids (and leaves the registry id intact)", () => {
    const plugin = ruact();
    expect(plugin.resolveId("react")).toBeNull();
    // The bootstrap branch must not regress the registry branch.
    expect(plugin.resolveId(REGISTRY_VIRTUAL_ID)).toBe("\0" + REGISTRY_VIRTUAL_ID);
  });
});

describe("virtual:ruact/bootstrap — load (Story 14.2)", () => {
  const plugin = ruact();
  const src = plugin.load(RESOLVED);

  it("imports virtual:ruact/registry (10.1b auto-registry preserved)", () => {
    expect(src).toContain("from 'virtual:ruact/registry'");
  });

  it("imports React and react-dom/client as BARE specifiers (single React from app root)", () => {
    expect(src).toMatch(/from 'react'/);
    expect(src).toContain("from 'react-dom/client'");
  });

  it("imports the runtime modules via ABSOLUTE fs specifiers, not relative", () => {
    expect(src).toMatch(/from '\/.*\/runtime\/flight-modules\.js'/);
    expect(src).toMatch(/from '\/.*\/runtime\/suspense-boundary\.js'/);
    // The router is set up by the page root (Issue #161).
    expect(src).toMatch(/from '\/.*\/runtime\/page-root\.js'/);
    // The page is opened through page-stream.js, which reads React's Flight
    // client through the plugin's virtual id (Story 18-1).
    expect(src).toMatch(/from '\/.*\/runtime\/page-stream\.js'/);
    // No `\0virtual:`-unresolvable relative import survives.
    expect(src).not.toMatch(/(from|import)\s+['"]\.\/[\w.-]+\.js['"]/);
    expect(src).not.toMatch(/from\s+['"]\.\/page-root\.js['"]/);
  });

  // Story 19-1 — the boundary handler is in place before the first render: a
  // row that is already an error when the page mounts is caught during that
  // first commit, before the router's effect runs.
  it("installs the boundary error handler before it mounts, and mounts into the root once it exists", () => {
    expect(src).toMatch(/from '\/.*\/runtime\/dev-overlay\.js'/);
    expect(src.indexOf("setBoundaryErrorHandler((error)")).toBeGreaterThan(-1);
    expect(src.indexOf("setBoundaryErrorHandler((error)")).toBeLessThan(src.indexOf("createRoot(container"));
    expect(src).toContain("Promise.all([initialTree, whenRoot()])");
    expect(src).toContain("openPage(documentRows(flightData))");
    expect(src).toContain("createElement(PageRoot, { tree, onBoundaryError })");
  });

  it("contains no JSX syntax (loads via the default loader like the registry)", () => {
    expect(src).not.toContain("<PageRoot");
    expect(src).toContain("createElement(PageRoot");
  });

  it("returns null for the registry id via the same load hook (no cross-wiring)", () => {
    // The registry load still works; the bootstrap branch is additive.
    expect(plugin.load("\0" + REGISTRY_VIRTUAL_ID)).toContain("MODULE_REGISTRY");
  });
});

describe("generateBootstrapSource — rewrites imports only (Story 14.2)", () => {
  it("rewrites the runtime import specifiers but leaves a prose mention untouched", () => {
    const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "ruact-boot-")));
    // A bootstrap whose COMMENT mentions ./flight-client.js and whose IMPORT
    // uses it — only the import specifier must be rewritten.
    fs.writeFileSync(
      path.join(dir, "bootstrap.jsx"),
      [
        "// reads ./flight-client.js at boot",
        "import { createFromFlightPayload } from './flight-client.js';",
        "import { setupRouter } from './ruact-router.js';",
        "export const ok = true;",
      ].join("\n"),
    );
    const out = generateBootstrapSource(dir);
    const fc = path.join(dir, "flight-client.js").replace(/\\/g, "/");
    expect(out).toContain(`from '${fc}'`);
    // The comment's bare mention is preserved (not a `from '...'` import).
    expect(out).toContain("// reads ./flight-client.js at boot");
    expect(out).not.toMatch(/from\s+['"]\.\/flight-client\.js['"]/);
    fs.rmSync(dir, { recursive: true, force: true });
  });
});

// Story 18-1 — option C: which copy of React's Flight client answers.
describe("resolveFlightClient", () => {
  const make = (pkg, installed) => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ruact-rfc-"));
    if (pkg) fs.writeFileSync(path.join(dir, "package.json"), JSON.stringify(pkg));
    if (installed) {
      const mod = path.join(dir, "node_modules", "react-server-dom-webpack");
      fs.mkdirSync(mod, { recursive: true });
      fs.writeFileSync(path.join(mod, "package.json"), JSON.stringify({ name: "react-server-dom-webpack", version: installed }));
    }
    return dir;
  };

  it("uses the copy vendored in the gem when the app declares none", () => {
    expect(resolveFlightClient(make({ dependencies: {} }), "development")).toMatchObject({ source: "vendored" });
  });

  it("uses the app's copy when the app declares and installs it", () => {
    const dir = make({ dependencies: { "react-server-dom-webpack": "19.2.8" } }, "19.2.8");
    expect(resolveFlightClient(dir, "production")).toEqual({ source: "app", version: "19.2.8", mode: "production" });
  });

  it("ignores a copy that is installed but not declared (another package's, hoisted)", () => {
    expect(resolveFlightClient(make({ dependencies: {} }, "19.0.0"), "development")).toMatchObject({ source: "vendored" });
  });

  it("falls back to the vendored copy when declared but not installed yet", () => {
    const dir = make({ devDependencies: { "react-server-dom-webpack": "19.2.8" } });
    expect(resolveFlightClient(dir, "development")).toMatchObject({ source: "vendored" });
  });

  it("serves the app's copy behind the webpack globals, imported first", () => {
    const src = flightClientSource({ source: "app", mode: "development" });
    expect(src.indexOf("flight-webpack-globals.js")).toBeLessThan(src.indexOf("react-server-dom-webpack/client.browser"));
  });
});
