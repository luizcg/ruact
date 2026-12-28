// Issue #148 — what the codegen writes type-checks in an app, as the app
// imports it.
//
// `tsconfig.form.json` checks `<Form>` against the runtime's `index.d.ts`
// through a `paths` entry, which no app has. This suite writes the rendered
// `.ruact/server-functions.ts` and `.ruact/server-functions-runtime.d.ts` into
// a temporary app layout, adds a TSX component that imports
// `{ Form, createPost, revalidate }` from "@/.ruact/server-functions", and runs
// `tsc` with `strict` and `skipLibCheck: false`, with no `paths` entry for
// "ruact/server-functions-runtime":
//
//   - under the tsconfig `ruact:install` writes (the template itself);
//   - under a minimal strict tsconfig, for a default install, which writes none.
//
// Controls prove the check can fail: without the reference line, without the
// `Form` re-export, or with `Form`'s declaration gone, `tsc` reports errors.

import { describe, it, expect, beforeAll, afterAll } from "vitest";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { render, renderRuntimeTypes, RUNTIME_TYPES_FILENAME } from "./server-functions-codegen.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const TSC = path.join(HERE, "node_modules", "typescript", "bin", "tsc");
const INSTALL_TSCONFIG = path.resolve(HERE, "../../../lib/generators/ruact/install/templates/tsconfig.json.tt");

const SNAPSHOT = {
  version: 2,
  generated_at: "2026-12-27T00:00:00Z",
  functions: [
    { js_identifier: "createPost", kind: "action", http_method: "POST", path: "/posts", segments: [] },
    { js_identifier: "updatePost", kind: "action", http_method: "PATCH", path: "/posts/:id", segments: ["id"] },
  ],
};

// The documented shape: a children function whose state is typed. The
// `@ts-expect-error` lines fail the run if the state degrades to `any`.
const CONSUMER = `import { Form, createPost, revalidate } from "@/.ruact/server-functions";

export function PostForm() {
  return (
    <Form action={createPost} onSuccess={() => revalidate()} resetOnSuccess data-turbo-confirm="Save?">
      {({ errors, processing, failure }) => {
        const messages: string[] | undefined = errors.title;
        const status: number | null = failure?.status ?? null;
        // @ts-expect-error — \`processing\` is a boolean.
        processing.toFixed();
        return (
          <>
            <input name="post[title]" />
            {messages?.map((message) => <p key={message}>{message}</p>)}
            {failure && <p role="alert">{failure.mayBeSaved ? failure.message : \`Refused (\${status})\`}</p>}
            <button name="commit" value="Save" disabled={processing}>Save</button>
          </>
        );
      }}
    </Form>
  );
}

// @ts-expect-error — \`action\` is required.
export const missingAction = <Form>{null}</Form>;

// Issue #149 — live validation, a boolean.
export const live = <Form action={createPost} liveValidation>{null}</Form>;
// @ts-expect-error — \`liveValidation\` is a boolean.
export const liveString = <Form action={createPost} liveValidation="yes">{null}</Form>;
`;

const MINIMAL_TSCONFIG = {
  compilerOptions: {
    target: "ES2020",
    lib: ["ES2020", "DOM", "DOM.Iterable"],
    module: "ESNext",
    moduleResolution: "bundler",
    jsx: "react-jsx",
    strict: true,
    noEmit: true,
    skipLibCheck: false,
    baseUrl: ".",
    paths: { "@/*": ["app/javascript/*"] },
  },
  include: ["app/javascript/**/*.ts", "app/javascript/**/*.tsx"],
};

let root;

beforeAll(() => {
  root = fs.mkdtempSync(path.join(os.tmpdir(), "ruact-form-typecheck-"));
});

afterAll(() => {
  if (root) fs.rmSync(root, { recursive: true, force: true });
});

// A fresh app directory: the generated module and runtime types (each
// optionally changed), the consumer, the tsconfig, and the plugin's
// node_modules (React's and Vite's types, as an app has its own).
function writeApp(name, { tsconfig, moduleSource = render(SNAPSHOT), runtimeTypes = renderRuntimeTypes() }) {
  const app = path.join(root, name);
  const generated = path.join(app, "app", "javascript", ".ruact");
  fs.mkdirSync(generated, { recursive: true });
  fs.mkdirSync(path.join(app, "app", "javascript", "components"), { recursive: true });
  fs.writeFileSync(path.join(generated, "server-functions.ts"), moduleSource);
  fs.writeFileSync(path.join(generated, RUNTIME_TYPES_FILENAME), runtimeTypes);
  fs.writeFileSync(path.join(app, "app", "javascript", "components", "PostForm.tsx"), CONSUMER);
  fs.writeFileSync(path.join(app, "tsconfig.json"), tsconfig);
  fs.symlinkSync(path.join(HERE, "node_modules"), path.join(app, "node_modules"), "dir");
  return app;
}

function tsc(app, extraArgs = []) {
  const result = spawnSync(process.execPath, [TSC, "--noEmit", "-p", "tsconfig.json", ...extraArgs], {
    cwd: app,
    encoding: "utf8",
  });
  return { status: result.status, output: `${result.stdout}${result.stderr}` };
}

const installTsconfig = () => fs.readFileSync(INSTALL_TSCONFIG, "utf8");
const minimalTsconfig = () => JSON.stringify(MINIMAL_TSCONFIG, null, 2);

describe("Issue #148 — the generated module type-checks in an app", () => {
  it("renders a module with the reference line and the Form re-export", () => {
    const source = render(SNAPSHOT);
    expect(source).toContain(`/// <reference path="./${RUNTIME_TYPES_FILENAME}" />`);
    expect(source).toContain(`export { Form } from "ruact/server-functions-runtime";`);
    expect(source).toContain(`export { revalidate } from "ruact/server-functions-runtime";`);
  });

  it("reads the install's tsconfig as written: strict, no paths entry for the runtime", () => {
    const template = installTsconfig();
    expect(template).not.toMatch(/<%/);
    expect(template).toMatch(/"strict":\s*true/);
    expect(template).toMatch(/"@\/\*":\s*\["app\/javascript\/\*"\]/);
    expect(template).not.toContain("ruact/server-functions-runtime");
  });

  it("type-checks under the tsconfig ruact:install writes, with skipLibCheck false", () => {
    const app = writeApp("install", { tsconfig: installTsconfig() });
    const { status, output } = tsc(app, ["--skipLibCheck", "false"]);
    expect(output).toBe("");
    expect(status).toBe(0);
  }, 120_000);

  it("type-checks under a minimal strict tsconfig (a default install writes none)", () => {
    const app = writeApp("minimal", { tsconfig: minimalTsconfig() });
    const { status, output } = tsc(app);
    expect(output).toBe("");
    expect(status).toBe(0);
  }, 120_000);

  describe("controls: the check fails when what it guards breaks", () => {
    it("fails without the reference line", () => {
      const moduleSource = render(SNAPSHOT).replace(/^\/\/\/ <reference path=.*\n/m, "");
      expect(moduleSource).not.toContain("<reference");
      const { status, output } = tsc(writeApp("no-reference", { tsconfig: minimalTsconfig(), moduleSource }));
      expect(status).not.toBe(0);
      expect(output).toMatch(/TS2307/);
    }, 120_000);

    it("fails without the Form re-export", () => {
      const moduleSource = render(SNAPSHOT).replace(/^export \{ Form \} from .*\n/m, "");
      expect(moduleSource).not.toContain("export { Form }");
      const { status, output } = tsc(writeApp("no-reexport", { tsconfig: minimalTsconfig(), moduleSource }));
      expect(status).not.toBe(0);
      expect(output).toMatch(/TS2305|TS2724/);
    }, 120_000);

    it("fails when Form's declaration is gone from the runtime types", () => {
      const runtimeTypes = renderRuntimeTypes().replace(/^export function Form\(.*\n/m, "");
      expect(runtimeTypes).not.toMatch(/export function Form\(/);
      const { status, output } = tsc(writeApp("no-declaration", { tsconfig: minimalTsconfig(), runtimeTypes }));
      expect(status).not.toBe(0);
      expect(output).toMatch(/Form/);
    }, 120_000);
  });
});
