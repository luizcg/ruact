// Issue #106 — the client manifest of a production build is published only
// once Vite has written every output of a build that succeeded. A build that
// fails (a module that does not resolve, the id-match guard, a later plugin)
// leaves the manifest of the last successful build where it was, or none.
//
// Real `vite build` runs through the plugin, on one fixture: an entry that
// imports the auto-registry and a generated module that may be missing, the
// way a scaffold imports `app/javascript/.ruact/server-functions`.

import { describe, it, expect, beforeEach, afterEach } from "vitest";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { build } from "vite";
import ruact, { BUILD_KEY, REGISTRY_VIRTUAL_ID } from "./index.js";

let dir;
beforeEach(() => {
  // realpath so the dir matches Rollup's symlink-resolved ids (macOS /tmp).
  dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "ruact-106-")));
  write("app/javascript/components/LikeButton.js", component("LikeButton"));
  write(
    "app/javascript/entry.js",
    [
      `import registry from ${JSON.stringify(REGISTRY_VIRTUAL_ID)};`,
      `import { createPost } from "./.ruact/server-functions";`,
      "export default { registry, createPost };",
      "",
    ].join("\n"),
  );
});
afterEach(() => fs.rmSync(dir, { recursive: true, force: true }));

function write(rel, body) {
  const full = path.join(dir, rel);
  fs.mkdirSync(path.dirname(full), { recursive: true });
  fs.writeFileSync(full, body);
  return full;
}

const component = (name) => `"use client";\nexport function ${name}() { return ${JSON.stringify(name)}; }\n`;
const MODULE = "app/javascript/.ruact/server-functions.js";
const MANIFEST = "public/react-client-manifest.json";
const VITE_MANIFEST = "public/assets/.vite/manifest.json";

const exists = (rel) => fs.existsSync(path.join(dir, rel));
const read = (rel) => fs.readFileSync(path.join(dir, rel), "utf8");

// The build the generated vite.config runs, reduced to what the lifecycle
// needs: output under public/assets, Vite's own manifest on.
function viteBuild(extraPlugins = [], options = {}) {
  return build({
    root: dir,
    configFile: false,
    logLevel: "silent",
    publicDir: false,
    plugins: [ruact(options), ...extraPlugins],
    build: {
      outDir: "public/assets",
      emptyOutDir: true,
      manifest: true,
      minify: false,
      rollupOptions: {
        input: path.join(dir, "app/javascript/entry.js"),
        preserveEntrySignatures: "strict",
      },
    },
  });
}

// No absolute path of the build machine: no `_sourceFile`, and the app's
// directory appears nowhere (a component `id` is source-relative, `/X.js`).
function expectNoBuildMachinePath(text) {
  for (const entry of Object.values(JSON.parse(text))) expect(entry).not.toHaveProperty("_sourceFile");
  expect(text).not.toContain(dir);
}

describe("a production build's client manifest (issue #106)", () => {
  it("a first build that fails to resolve a module writes no manifest", async () => {
    await expect(viteBuild()).rejects.toThrow(/server-functions/);

    expect(exists(MANIFEST)).toBe(false);
    expect(exists("public/assets")).toBe(false);
  }, 30000);

  it("the retry, once the module exists, publishes a manifest without build-machine paths", async () => {
    await expect(viteBuild()).rejects.toThrow();
    write(MODULE, "export const createPost = () => 'createPost';\n");

    await viteBuild();

    const text = read(MANIFEST);
    const manifest = JSON.parse(text);
    expect(Object.keys(manifest)).toEqual([BUILD_KEY, "LikeButton"]);
    expect(manifest.LikeButton).toEqual({ id: "/LikeButton.js", name: "LikeButton", chunks: ["/LikeButton.js"] });
    expectNoBuildMachinePath(text);
    expect(exists(VITE_MANIFEST)).toBe(true);
    // Atomic: the temporary file the plugin renames into place is gone.
    expect(fs.readdirSync(path.join(dir, "public")).sort()).toEqual(["assets", "react-client-manifest.json"]);
  }, 30000);

  it("an interrupted rebuild leaves the last successful build's manifest and assets as they were", async () => {
    write(MODULE, "export const createPost = () => 'createPost';\n");
    await viteBuild();
    const published = read(MANIFEST);
    const assets = fs.readdirSync(path.join(dir, "public/assets/assets")).sort();

    write("app/javascript/components/CommentBox.js", component("CommentBox"));
    fs.rmSync(path.join(dir, MODULE));
    await expect(viteBuild()).rejects.toThrow(/server-functions/);

    expect(read(MANIFEST)).toBe(published);
    expect(Object.keys(JSON.parse(read(MANIFEST)))).not.toContain("CommentBox");
    expectNoBuildMachinePath(read(MANIFEST));
    expect(fs.readdirSync(path.join(dir, "public/assets/assets")).sort()).toEqual(assets);
  }, 60000);

  it("is published only after Vite has written every output", async () => {
    write(MODULE, "export const createPost = () => 'createPost';\n");
    const seen = {};
    const spy = {
      name: "spy",
      buildEnd() {
        seen.buildEnd = exists(MANIFEST);
      },
      generateBundle: {
        order: "post",
        handler() {
          seen.generateBundle = exists(MANIFEST);
        },
      },
      writeBundle() {
        seen.writeBundle = exists(MANIFEST);
        seen.viteManifestAtWriteBundle = exists(VITE_MANIFEST);
      },
    };

    await viteBuild([spy]);

    expect(seen).toEqual({
      buildEnd: false,
      generateBundle: false,
      writeBundle: false,
      viteManifestAtWriteBundle: true,
    });
    expect(exists(MANIFEST)).toBe(true);
    // Every file Vite's own manifest names is on disk by then.
    for (const entry of Object.values(JSON.parse(read(VITE_MANIFEST)))) {
      expect(exists(path.join("public/assets", entry.file))).toBe(true);
    }
  }, 30000);

  it("a build whose output fails to be written publishes nothing", async () => {
    write(MODULE, "export const createPost = () => 'createPost';\n");
    const failing = {
      name: "fails-after-writing",
      writeBundle() {
        throw new Error("a later plugin failed");
      },
    };

    await expect(viteBuild([failing])).rejects.toThrow(/a later plugin failed/);

    expect(exists(MANIFEST)).toBe(false);
  }, 30000);

  it("a build the id-match guard stops leaves the previous manifest untouched", async () => {
    write(MODULE, "export const createPost = () => 'createPost';\n");
    await viteBuild();
    const published = read(MANIFEST);

    // The component becomes its own entry: a hashed facade chunk, which the
    // guard in generateBundle turns into a build error.
    const guarded = build({
      root: dir,
      configFile: false,
      logLevel: "silent",
      publicDir: false,
      plugins: [ruact()],
      build: {
        outDir: "public/assets",
        manifest: true,
        minify: false,
        rollupOptions: {
          input: {
            entry: path.join(dir, "app/javascript/entry.js"),
            LikeButton: path.join(dir, "app/javascript/components/LikeButton.js"),
          },
          preserveEntrySignatures: "strict",
          output: { entryFileNames: "[name]-[hash].js" },
        },
      },
    });
    await expect(guarded).rejects.toThrow(/silent hydration miss/);

    expect(read(MANIFEST)).toBe(published);
  }, 60000);

  it("the dev server still writes its manifest when it starts (serve mode is unchanged)", async () => {
    const plugin = ruact();
    await plugin.configResolved({ root: dir, command: "serve" });
    await plugin.buildStart({});

    const manifest = JSON.parse(read(MANIFEST));
    expect(manifest.LikeButton._sourceFile).toBe(path.join(dir, "app/javascript/components/LikeButton.js"));
  });
});
