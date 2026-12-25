// Issue #106 — the client manifest of a production build is published only
// once Vite has written every output of the build. A build that fails (a
// module that does not resolve, the id-match guard, an output that fails to
// render or to be written) leaves the manifest of the last successful build
// where it was, or none.
//
// Real `vite build` runs through the plugin, on one fixture: an entry that
// imports the auto-registry and a generated module that may be missing, the
// way a scaffold imports `app/javascript/.ruact/server-functions`.

import { describe, it, expect, beforeEach, afterEach, vi } from "vitest";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { build } from "vite";
import ruact, { BUILD_KEY, REGISTRY_VIRTUAL_ID, TEST_BUILD_ENV } from "./index.js";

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
const ENTRY = "app/javascript/entry.js";

const exists = (rel) => fs.existsSync(path.join(dir, rel));
const read = (rel) => fs.readFileSync(path.join(dir, rel), "utf8");
const writeModule = () => write(MODULE, "export const createPost = () => 'createPost';\n");

// The build the generated vite.config runs, reduced to what the lifecycle
// needs: output under public/assets, Vite's own manifest on. `before` and
// `after` are plugins placed before and after ruact's; `plugin` lets a test
// reuse one ruact() instance across builds.
function viteBuild({ before = [], after = [], plugin = ruact(), output, lib, watch, logger } = {}) {
  return build({
    root: dir,
    configFile: false,
    logLevel: "silent",
    customLogger: logger,
    publicDir: false,
    plugins: [...before, plugin, ...after],
    build: {
      outDir: "public/assets",
      emptyOutDir: true,
      manifest: true,
      minify: false,
      lib,
      watch,
      rollupOptions: {
        input: lib ? undefined : path.join(dir, ENTRY),
        preserveEntrySignatures: "strict",
        output,
      },
    },
  });
}

// Two outputs of one build, told apart by their entry file names.
const TWO_OUTPUTS = [{ entryFileNames: "a-[name].js" }, { entryFileNames: "b-[name].js" }];
const isSecondOutput = (outputOptions) => String(outputOptions.entryFileNames).startsWith("b-");

// A plugin sorted before ruact's `writeBundle` (`post`, before it in the
// list) that records, for each output, whether the manifest was there.
function manifestSpy(shape = { sequential: true }, wait = 0) {
  const seen = [];
  return {
    seen,
    plugin: {
      name: "manifest-spy",
      writeBundle: {
        order: "post",
        ...shape,
        async handler(outputOptions) {
          if (wait) await delay(wait);
          seen.push({ format: outputOptions.format, manifest: exists(MANIFEST) });
        },
      },
    },
  };
}

// A logger Vite uses as is; keeps the warnings.
function captureLogger() {
  const warnings = [];
  const keep = (message) => warnings.push(String(message));
  return {
    warnings,
    logger: { info() {}, warn: keep, warnOnce: keep, error() {}, clearScreen() {}, hasErrorLogged: () => false, hasWarned: false },
  };
}
const notPublished = (warnings) => warnings.filter((message) => /client manifest was not published/.test(message));

// Renames that put a manifest in place.
const publications = () =>
  fs.renameSync.mock.calls.filter(([, to]) => String(to) === path.join(dir, MANIFEST)).length;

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
    writeModule();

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
    writeModule();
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
    writeModule();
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

    await viteBuild({ after: [spy] });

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
    writeModule();
    const failing = {
      name: "fails-after-writing",
      writeBundle() {
        throw new Error("a plugin failed after writing");
      },
    };

    await expect(viteBuild({ after: [failing] })).rejects.toThrow(/a plugin failed after writing/);

    expect(exists(MANIFEST)).toBe(false);
  }, 30000);

  it("a build the id-match guard stops leaves the previous manifest untouched", async () => {
    writeModule();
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
            entry: path.join(dir, ENTRY),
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

  // Ruact publishes from its own writeBundle, ordered `post` and
  // `sequential`: after every writeBundle sorted before it has finished, and
  // not at all when one of them failed.
  describe("the order of publication among writeBundle hooks", () => {
    beforeEach(writeModule);

    it("waits for slower writeBundle hooks sorted before ruact's, sequential or parallel", async () => {
      const sequential = manifestSpy({ sequential: true }, 50);
      const parallel = manifestSpy({}, 50);

      await viteBuild({ before: [sequential.plugin, parallel.plugin] });

      expect(sequential.seen.map((each) => each.manifest)).toEqual([false]);
      expect(parallel.seen.map((each) => each.manifest)).toEqual([false]);
      expect(exists(MANIFEST)).toBe(true);
    }, 30000);

    const earlyFailures = {
      "post + sequential, before ruact": { order: "post", sequential: true },
      "post, parallel, before ruact": { order: "post" },
      "a plain hook, after ruact in the list": {},
    };
    for (const [shape, hook] of Object.entries(earlyFailures)) {
      it(`publishes nothing when a writeBundle sorted before ruact's fails after a timer (${shape})`, async () => {
        const failing = {
          name: "fails-before-ruact",
          writeBundle: {
            ...hook,
            async handler() {
              await delay(50);
              throw new Error("an earlier writeBundle failed");
            },
          },
        };
        const placement = shape.includes("after ruact") ? { after: [failing] } : { before: [failing] };

        await expect(viteBuild(placement)).rejects.toThrow(/an earlier writeBundle failed/);

        expect(exists(MANIFEST)).toBe(false);
      }, 30000);
    }

    // Accepted limit: a writeBundle sorted after ruact's (a `post` hook of a
    // plugin later in the list) runs once the manifest is published. When it
    // fails, the build fails and the manifest names files already on disk.
    it("a writeBundle sorted after ruact's that fails leaves the new manifest, and the build fails", async () => {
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

      await expect(viteBuild({ after: [late] })).rejects.toThrow(/a later plugin failed/);

      expect(exists(MANIFEST)).toBe(true);
      for (const entry of Object.values(JSON.parse(read(VITE_MANIFEST)))) {
        expect(exists(path.join("public/assets", entry.file))).toBe(true);
      }
    }, 30000);
  });

  describe("a build with several outputs", () => {
    beforeEach(writeModule);

    it("publishes exactly once, after both outputs of a two-output build are written", async () => {
      vi.spyOn(fs, "renameSync");
      const spy = manifestSpy();

      await viteBuild({ before: [spy.plugin], output: TWO_OUTPUTS });

      expect(spy.seen.map((each) => each.manifest)).toEqual([false, false]);
      expect(publications()).toBe(1);
      expect(exists("public/assets/a-entry.js")).toBe(true);
      expect(exists("public/assets/b-entry.js")).toBe(true);
      expectNoBuildMachinePath(read(MANIFEST));
    }, 30000);

    it("publishes nothing when the second output fails after ruact's generateBundle", async () => {
      const failing = {
        name: "fails-on-the-second-output",
        generateBundle(outputOptions) {
          if (isSecondOutput(outputOptions)) throw new Error("the second output failed");
        },
      };

      await expect(viteBuild({ after: [failing], output: TWO_OUTPUTS })).rejects.toThrow(/the second output failed/);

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

      await expect(viteBuild({ after: [failing], output: TWO_OUTPUTS })).rejects.toThrow(
        /the second output failed early/,
      );

      expect(exists(MANIFEST)).toBe(false);
    }, 30000);

    it("publishes nothing when the second output fails to be written", async () => {
      const failing = {
        name: "fails-writing-the-second-output",
        writeBundle(outputOptions) {
          if (isSecondOutput(outputOptions)) throw new Error("the second output failed to be written");
        },
      };

      await expect(viteBuild({ after: [failing], output: TWO_OUTPUTS })).rejects.toThrow(
        /the second output failed to be written/,
      );

      expect(exists("public/assets/b-entry.js")).toBe(true);
      expect(exists(MANIFEST)).toBe(false);
    }, 30000);

    // Vite builds one output per library format: two by default, else the
    // formats given.
    const libraries = {
      "default formats": { formats: undefined, written: ["es", "umd"] },
      "one format": { formats: ["es"], written: ["es"] },
      "three formats": { formats: ["es", "cjs", "umd"], written: ["es", "cjs", "umd"] },
    };
    for (const [label, { formats, written }] of Object.entries(libraries)) {
      it(`counts a library build's outputs (${label}) and publishes after the last`, async () => {
        vi.spyOn(fs, "renameSync");
        const spy = manifestSpy();
        const lib = { entry: path.join(dir, ENTRY), name: "App", fileName: "app", formats };

        await viteBuild({ before: [spy.plugin], lib });

        expect(spy.seen).toEqual(written.map((format) => ({ format, manifest: false })));
        expect(publications()).toBe(1);
        expectNoBuildMachinePath(read(MANIFEST));
      }, 30000);
    }
  });

  // One ruact() instance reused by several builds starts each build afresh.
  describe("a plugin instance reused across builds", () => {
    beforeEach(writeModule);

    it("a failed two-output build does not make the next build publish early", async () => {
      const plugin = ruact();
      const failing = {
        name: "fails-writing-the-second-output",
        writeBundle(outputOptions) {
          if (isSecondOutput(outputOptions)) throw new Error("the second output failed to be written");
        },
      };
      await expect(viteBuild({ plugin, after: [failing], output: TWO_OUTPUTS })).rejects.toThrow(/failed to be written/);
      expect(exists(MANIFEST)).toBe(false);

      const spy = manifestSpy();
      await viteBuild({ plugin, before: [spy.plugin], output: TWO_OUTPUTS });

      expect(spy.seen.map((each) => each.manifest)).toEqual([false, false]);
      expect(exists(MANIFEST)).toBe(true);
    }, 60000);

    it("a successful build, then failed rebuilds, keep the published manifest; the next success replaces it", async () => {
      const plugin = ruact();
      await viteBuild({ plugin });
      const published = read(MANIFEST);

      // The rebuild generates a manifest with CommentBox, then fails to write.
      write("app/javascript/components/CommentBox.js", component("CommentBox"));
      const failing = {
        name: "fails-after-writing",
        writeBundle() {
          throw new Error("a plugin failed after writing");
        },
      };
      await expect(viteBuild({ plugin, after: [failing] })).rejects.toThrow(/failed after writing/);
      expect(read(MANIFEST)).toBe(published);

      // A rebuild that stops before generating anything publishes nothing,
      // not the manifest the failed rebuild generated.
      fs.rmSync(path.join(dir, MODULE));
      await expect(viteBuild({ plugin })).rejects.toThrow(/server-functions/);
      expect(read(MANIFEST)).toBe(published);

      writeModule();
      await viteBuild({ plugin });
      expect(Object.keys(JSON.parse(read(MANIFEST)))).toEqual([BUILD_KEY, "CommentBox", "LikeButton"]);
    }, 90000);
  });

  describe("a build that generated a manifest it did not publish", () => {
    beforeEach(writeModule);

    it("logs one warning saying so, with the outputs written", async () => {
      const { warnings, logger } = captureLogger();
      const failing = {
        name: "fails-writing-the-second-output",
        writeBundle(outputOptions) {
          if (isSecondOutput(outputOptions)) throw new Error("the second output failed to be written");
        },
      };

      await expect(viteBuild({ after: [failing], output: TWO_OUTPUTS, logger })).rejects.toThrow();

      expect(notPublished(warnings)).toHaveLength(1);
      expect(notPublished(warnings)[0]).toMatch(/1 of the 2 expected outputs/);
    }, 30000);

    it("logs nothing about it after a successful build", async () => {
      const { warnings, logger } = captureLogger();

      await viteBuild({ logger });

      expect(exists(MANIFEST)).toBe(true);
      expect(notPublished(warnings)).toEqual([]);
    }, 30000);
  });

  // `vite build --watch`: Rollup reports a rebuild that throws as an ERROR
  // event, and Vite logs it as a build error.
  describe("watch mode", () => {
    beforeEach(writeModule);

    function events(watcher) {
      const all = [];
      const waiters = [];
      watcher.on("event", (event) => {
        if (event.code === "BUNDLE_END") event.manifestAtBundleEnd = exists(MANIFEST);
        all.push(event);
        for (const waiter of [...waiters]) waiter();
      });
      // The next event with one of these codes, after `from` events.
      const next = (codes, from) =>
        new Promise((resolve, reject) => {
          const timer = setTimeout(() => reject(new Error(`no ${codes.join("/")} event`)), 15000);
          const check = () => {
            const found = all.slice(from).find((event) => codes.includes(event.code));
            if (!found) return;
            clearTimeout(timer);
            waiters.splice(waiters.indexOf(check), 1);
            resolve(found);
          };
          waiters.push(check);
          check();
        });
      return { all, next };
    }

    const watching = () => viteBuild({ watch: { chokidar: { usePolling: true, interval: 20 } } });

    it("publishes the manifest before it reports the build done", async () => {
      const watcher = await watching();
      try {
        const { next } = events(watcher);

        const first = await next(["BUNDLE_END", "ERROR"], 0);

        expect(first.code).toBe("BUNDLE_END");
        expect(first.manifestAtBundleEnd).toBe(true);
      } finally {
        await watcher.close();
      }
    }, 60000);

    it("reports a rebuild whose publication fails as a build error, and keeps the previous manifest", async () => {
      const watcher = await watching();
      try {
        const { all, next } = events(watcher);
        await next(["END"], 0);
        await delay(100); // the first build's bundle closes after its BUNDLE_END
        const published = read(MANIFEST);

        const rename = fs.renameSync;
        vi.spyOn(fs, "renameSync").mockImplementation((from, to) => {
          if (String(to) === path.join(dir, MANIFEST)) throw new Error("rename refused");
          return rename(from, to);
        });
        const from = all.length;
        await delay(200);
        write("app/javascript/components/LikeButton.js", component("LikeButton") + "// changed\n");

        const rebuild = await next(["BUNDLE_END", "ERROR"], from);
        expect(rebuild.code).toBe("ERROR");
        expect(rebuild.error.message).toMatch(/rename refused/);
        expect(read(MANIFEST)).toBe(published);
      } finally {
        await watcher.close();
      }
    }, 60000);

    // Rollup's watcher writes a build's outputs in parallel and reports the
    // build failed at the first output that fails, without waiting for the
    // others. An output of the failed build that is still running then reaches
    // ruact while the next build runs. It must not count toward that build.
    function gate() {
      let resolve;
      let reject;
      const promise = new Promise((res, rej) => {
        resolve = res;
        reject = rej;
      });
      // A test may reject a gate before the hook that waits on it has run: the
      // hook still gets the rejection, and it is not reported as unhandled.
      promise.catch(() => {});
      return { promise, resolve, reject };
    }

    // Two outputs. Build 1: the second output fails in `generateBundle`; the
    // first is held in `holdIn` (a hook of a plugin sorted before ruact's)
    // until `held` opens. Build 2: the second output waits in `generateBundle`
    // until `second` settles. `counted` opens once build 2's first output has
    // passed ruact's `writeBundle`, `late` once build 1's first output has.
    function lateOutputOfAFailedBuild(holdIn) {
      let build = 0;
      const buildOf = new WeakMap();
      const held = gate();
      const second = gate();
      const counted = gate();
      const late = gate();
      const holder = {
        name: "holds-outputs",
        buildStart() {
          build += 1;
        },
        async generateBundle(outputOptions) {
          buildOf.set(outputOptions, build);
          if (build === 1 && isSecondOutput(outputOptions)) throw new Error("the second output failed in build 1");
          if (build === 1 && holdIn === "generateBundle") await held.promise;
          if (build === 2 && isSecondOutput(outputOptions)) await second.promise;
        },
        async writeBundle(outputOptions) {
          if (buildOf.get(outputOptions) === 1 && holdIn === "writeBundle") await held.promise;
        },
      };
      const observer = {
        name: "after-ruact",
        writeBundle: {
          order: "post",
          sequential: true,
          handler(outputOptions) {
            if (buildOf.get(outputOptions) === 2 && !isSecondOutput(outputOptions)) counted.resolve();
            if (buildOf.get(outputOptions) === 1) late.resolve();
          },
        },
      };
      return { holder, observer, held, second, counted, late };
    }

    for (const holdIn of ["writeBundle", "generateBundle"]) {
      it(`does not count an output of an earlier failed build that reaches ruact late (held in ${holdIn})`, async () => {
        const race = lateOutputOfAFailedBuild(holdIn);
        const watcher = await viteBuild({
          before: [race.holder],
          after: [race.observer],
          output: TWO_OUTPUTS,
          watch: { chokidar: { usePolling: true, interval: 20 } },
        });
        try {
          const { all, next } = events(watcher);
          const first = await next(["BUNDLE_END", "ERROR"], 0);
          expect(first.code).toBe("ERROR");
          await next(["END"], 0);
          expect(exists(MANIFEST)).toBe(false);

          // Build 2: its first output is written and counted; its second waits.
          const from = all.length;
          await delay(200);
          write("app/javascript/components/LikeButton.js", component("LikeButton") + "// changed\n");
          await race.counted.promise;

          // Build 1's first output now reaches ruact.
          race.held.resolve();
          await race.late.promise;
          expect(exists(MANIFEST)).toBe(false);

          // Build 2's second output fails: both builds failed, nothing published.
          race.second.reject(new Error("the second output failed in build 2"));
          const rebuild = await next(["BUNDLE_END", "ERROR"], from);
          expect(rebuild.code).toBe("ERROR");
          await next(["END"], from);
          expect(exists(MANIFEST)).toBe(false);

          // Build 3 succeeds and publishes.
          const again = all.length;
          await delay(200);
          write("app/javascript/components/LikeButton.js", component("LikeButton") + "// changed again\n");
          const third = await next(["BUNDLE_END", "ERROR"], again);
          expect(third.code).toBe("BUNDLE_END");
          expect(third.manifestAtBundleEnd).toBe(true);
        } finally {
          race.held.resolve();
          race.second.resolve();
          await watcher.close();
        }
      }, 60000);
    }
  });

  // Review round 1, finding B — Vite empties its output directory before it
  // generates the bundle. A rebuild that then fails keeps the client manifest
  // (outside that directory) and loses the assets it names: the production
  // checks have to require Vite's manifest and the bootstrap entry.
  it("a rebuild that fails after Vite emptied public/assets keeps the manifest and loses the assets", async () => {
    writeModule();
    await viteBuild();
    const published = read(MANIFEST);
    const built = Object.values(JSON.parse(read(VITE_MANIFEST))).map((entry) => path.join("public/assets", entry.file));
    expect(built.length).toBeGreaterThan(0);
    for (const file of [VITE_MANIFEST, ...built]) expect(exists(file)).toBe(true);

    const failing = {
      name: "fails-in-generate-bundle",
      generateBundle() {
        throw new Error("generateBundle failed");
      },
    };
    await expect(viteBuild({ after: [failing] })).rejects.toThrow(/generateBundle failed/);

    expect(read(MANIFEST)).toBe(published);
    for (const file of [VITE_MANIFEST, ...built]) expect(exists(file)).toBe(false);
  }, 60000);

  // Review round 1, finding C2 — two builds in one process (worker threads
  // share the pid) must not write the same temporary file.
  describe("the atomic write", () => {
    beforeEach(writeModule);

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

    it("removes its temporary file when the rename fails, publishes nothing, and fails the build", async () => {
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

// Issue #108 — the gem's test build (`bin/rails test`) writes into
// public/assets after `assets:precompile` may have put the asset pipeline's
// files there. It must not empty the directory; the other builds still do.
describe("a test build's output directory (issue #108)", () => {
  const PROPSHAFT = ["public/assets/.manifest.json", "public/assets/application-8b441ae0.css"];

  beforeEach(() => {
    writeModule();
    for (const file of PROPSHAFT) write(file, "kept");
  });
  afterEach(() => {
    delete process.env[TEST_BUILD_ENV];
  });

  // The gem sets this literal (Ruact::ClientBuild::TEST_BUILD_ENV): a rename
  // here alone would leave the test build emptying the directory again.
  it("reads the variable the gem sets, RUACT_TEST_BUILD", () => {
    expect(TEST_BUILD_ENV).toBe("RUACT_TEST_BUILD");
  });

  it(`leaves files it did not write under ${TEST_BUILD_ENV}=1, over the app's emptyOutDir: true`, async () => {
    process.env[TEST_BUILD_ENV] = "1";
    await viteBuild();

    for (const file of PROPSHAFT) expect(read(file)).toBe("kept");
    expect(exists(MANIFEST)).toBe(true);
    expect(exists(VITE_MANIFEST)).toBe(true);
  });

  it.each([undefined, "0", "true"])("empties the directory as before when %s", async (value) => {
    if (value !== undefined) process.env[TEST_BUILD_ENV] = value;
    await viteBuild();

    for (const file of PROPSHAFT) expect(exists(file)).toBe(false);
    expect(exists(VITE_MANIFEST)).toBe(true);
  });

  it("changes nothing for the dev server", () => {
    process.env[TEST_BUILD_ENV] = "1";
    expect(ruact().config({}, { command: "serve", mode: "development" }).build).toBeUndefined();
  });
});
