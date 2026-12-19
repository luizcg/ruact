// Issue #106 — the client manifest of a production build is published only
// once Vite has written every output of a build that succeeded. A build that
// fails (a module that does not resolve, the id-match guard, a later plugin)
// leaves the manifest of the last successful build where it was, or none.
//
// Real `vite build` runs through the plugin, on one fixture: an entry that
// imports the auto-registry and a generated module that may be missing, the
// way a scaffold imports `app/javascript/.ruact/server-functions`.

import { describe, it, expect, beforeEach, afterEach, vi } from "vitest";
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
afterEach(() => {
  vi.restoreAllMocks();
  fs.rmSync(dir, { recursive: true, force: true });
});

const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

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
function viteBuild(extraPlugins = [], options = {}, output = undefined) {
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
        output,
      },
    },
  });
}

// Two outputs of one build, told apart by their entry file names.
const TWO_OUTPUTS = [{ entryFileNames: "a-[name].js" }, { entryFileNames: "b-[name].js" }];
const isSecondOutput = (outputOptions) => String(outputOptions.entryFileNames).startsWith("b-");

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

  // Review round 1 — publication waits for the whole build, not for the
  // first output's writeBundle, and not for ruact's own place among plugins.
  describe("publication waits for the whole build", () => {
    beforeEach(() => write(MODULE, "export const createPost = () => 'createPost';\n"));

    it("publishes once both outputs of a two-output build are written", async () => {
      await viteBuild([], {}, TWO_OUTPUTS);

      expect(exists("public/assets/a-entry.js")).toBe(true);
      expect(exists("public/assets/b-entry.js")).toBe(true);
      expectNoBuildMachinePath(read(MANIFEST));
    }, 30000);

    it("publishes nothing when the second output fails after the first was written", async () => {
      const failing = {
        name: "fails-on-the-second-output",
        generateBundle(outputOptions) {
          if (isSecondOutput(outputOptions)) throw new Error("the second output failed");
        },
      };

      await expect(viteBuild([failing], {}, TWO_OUTPUTS)).rejects.toThrow(/the second output failed/);

      expect(exists("public/assets/a-entry.js")).toBe(true);
      expect(exists(MANIFEST)).toBe(false);
    }, 30000);

    it("publishes nothing when the second output fails before ruact's generateBundle runs", async () => {
      const failing = {
        name: "fails-early-on-the-second-output",
        generateBundle: {
          order: "pre",
          handler(outputOptions) {
            if (isSecondOutput(outputOptions)) throw new Error("the second output failed early");
          },
        },
      };

      await expect(viteBuild([failing], {}, TWO_OUTPUTS)).rejects.toThrow(/the second output failed early/);

      expect(exists(MANIFEST)).toBe(false);
    }, 30000);

    // A plugin after ruact whose writeBundle runs after ruact's, in every
    // shape a hook can take: ordered last and sequential, ordered last and
    // parallel, plain; synchronous or awaiting a timer first.
    const lateFailures = {
      "post + sequential, synchronous": {
        order: "post",
        sequential: true,
        handler() {
          throw new Error("a later plugin failed");
        },
      },
      "post + sequential, after a timer": {
        order: "post",
        sequential: true,
        async handler() {
          await delay(50);
          throw new Error("a later plugin failed");
        },
      },
      "post, parallel, after a timer": {
        order: "post",
        async handler() {
          await delay(50);
          throw new Error("a later plugin failed");
        },
      },
      "a plain hook, after a timer": async () => {
        await delay(50);
        throw new Error("a later plugin failed");
      },
    };
    for (const [shape, writeBundle] of Object.entries(lateFailures)) {
      it(`publishes nothing when a later plugin's writeBundle fails (${shape})`, async () => {
        await expect(viteBuild([{ name: "late", writeBundle }])).rejects.toThrow(/a later plugin failed/);

        expect(exists(MANIFEST)).toBe(false);
      }, 30000);
    }

    it("publishes nothing when an output plugin's writeBundle fails after ruact's", async () => {
      const outputPlugin = {
        name: "output-plugin",
        writeBundle: {
          order: "post",
          sequential: true,
          handler() {
            throw new Error("an output plugin failed");
          },
        },
      };

      await expect(viteBuild([], {}, { plugins: [outputPlugin] })).rejects.toThrow(/an output plugin failed/);

      expect(exists(MANIFEST)).toBe(false);
    }, 30000);

    it("watches a plugin reused by a second build once, for that build too", async () => {
      const late = {
        name: "late",
        writeBundle: {
          order: "post",
          sequential: true,
          handler() {
            throw new Error("a later plugin failed");
          },
        },
      };

      await expect(viteBuild([late])).rejects.toThrow(/a later plugin failed/);
      const wrapped = late.writeBundle.handler;
      await expect(viteBuild([late])).rejects.toThrow(/a later plugin failed/);

      expect(late.writeBundle.handler).toBe(wrapped);
      expect(late.writeBundle).toMatchObject({ order: "post", sequential: true });
      expect(exists(MANIFEST)).toBe(false);
    }, 30000);

    it("keeps the previous manifest when a later plugin's writeBundle fails on a rebuild", async () => {
      await viteBuild();
      const published = read(MANIFEST);
      write("app/javascript/components/CommentBox.js", component("CommentBox"));
      const late = {
        name: "late",
        writeBundle: {
          order: "post",
          sequential: true,
          async handler() {
            await delay(20);
            throw new Error("a later plugin failed");
          },
        },
      };

      await expect(viteBuild([late])).rejects.toThrow(/a later plugin failed/);

      expect(read(MANIFEST)).toBe(published);
    }, 60000);

    it("is not there while slower writeBundle and closeBundle hooks are still running", async () => {
      const seen = {};
      const slow = {
        name: "slow-spy",
        writeBundle: {
          order: "post",
          sequential: true,
          async handler() {
            await delay(50);
            seen.writeBundle = exists(MANIFEST);
          },
        },
        async closeBundle() {
          await delay(50);
          seen.closeBundle = exists(MANIFEST);
        },
      };

      await viteBuild([slow]);

      expect(seen).toEqual({ writeBundle: false, closeBundle: false });
      expect(exists(MANIFEST)).toBe(true);
    }, 30000);

    it("publishes nothing when another plugin's closeBundle fails first", async () => {
      const failing = {
        name: "fails-on-close",
        async closeBundle() {
          await delay(50);
          throw new Error("closing failed");
        },
      };

      await expect(viteBuild([failing])).rejects.toThrow(/closing failed/);

      expect(exists(MANIFEST)).toBe(false);
    }, 30000);
  });

  // Review round 1, finding B — Vite empties its output directory before it
  // generates the bundle. A rebuild that then fails keeps the client manifest
  // (outside that directory) and loses the assets it names: the production
  // checks have to require Vite's manifest and the bootstrap entry.
  it("a rebuild that fails after Vite emptied public/assets keeps the manifest and loses the assets", async () => {
    write(MODULE, "export const createPost = () => 'createPost';\n");
    await viteBuild();
    const published = read(MANIFEST);
    expect(exists(VITE_MANIFEST)).toBe(true);

    const failing = {
      name: "fails-in-generate-bundle",
      generateBundle() {
        throw new Error("generateBundle failed");
      },
    };
    await expect(viteBuild([failing])).rejects.toThrow(/generateBundle failed/);

    expect(read(MANIFEST)).toBe(published);
    expect(exists(VITE_MANIFEST)).toBe(false);
    expect(exists("public/assets/entry.js")).toBe(false);
  }, 60000);

  // Review round 1, finding C2 — two builds in one process (worker threads
  // share the pid) must not write the same temporary file.
  describe("the atomic write", () => {
    beforeEach(() => write(MODULE, "export const createPost = () => 'createPost';\n"));

    const temporaryFiles = () =>
      fs.writeFileSync.mock.calls.map(([file]) => String(file)).filter((file) => file.endsWith(".tmp"));

    it("uses a temporary file of its own for each writer", async () => {
      vi.spyOn(fs, "writeFileSync");

      await viteBuild();
      await viteBuild();

      const [first, second] = temporaryFiles();
      expect(temporaryFiles()).toHaveLength(2);
      expect(path.dirname(first)).toBe(path.join(dir, "public"));
      expect(first).not.toBe(second);
      expect(first).toContain(`.${process.pid}.`);
    }, 60000);

    it("removes its temporary file when the rename fails, and publishes nothing", async () => {
      const rename = fs.renameSync;
      vi.spyOn(fs, "writeFileSync");
      vi.spyOn(fs, "renameSync").mockImplementation((from, to) => {
        if (String(to) === path.join(dir, MANIFEST)) throw new Error("rename refused");
        return rename(from, to);
      });

      await expect(viteBuild()).rejects.toThrow(/rename refused/);

      expect(temporaryFiles()).toHaveLength(1);
      expect(fs.existsSync(temporaryFiles()[0])).toBe(false);
      expect(exists(MANIFEST)).toBe(false);
    }, 30000);
  });

  it("the dev server still writes its manifest when it starts (serve mode is unchanged)", async () => {
    const plugin = ruact();
    await plugin.configResolved({ root: dir, command: "serve" });
    await plugin.buildStart({});

    const manifest = JSON.parse(read(MANIFEST));
    expect(manifest.LikeButton._sourceFile).toBe(path.join(dir, "app/javascript/components/LikeButton.js"));
  });
});
