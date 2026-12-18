// Issue #105 — the production server of the app ./run generated (APP_DIR),
// started on its own: no Vite dev server, assets from the production build.
import { defineConfig, devices } from "@playwright/test";

const appDir = process.env.APP_DIR;
if (!appDir) throw new Error("APP_DIR is not set: run ./run, which generates the app");
const port = Number(process.env.PORT ?? 4193);

export default defineConfig({
  testDir: "./e2e",
  workers: 1,
  fullyParallel: false,
  retries: 0,
  timeout: 30_000,
  expect: { timeout: 10_000 },
  reporter: "list",
  use: { baseURL: `http://127.0.0.1:${port}`, trace: "retain-on-failure" },
  projects: [{ name: "production", use: { ...devices["Desktop Chrome"] } }],
  webServer: {
    command: `bin/rails server -e production -b 127.0.0.1 -p ${port}`,
    cwd: appDir,
    url: `http://127.0.0.1:${port}/up`,
    env: {
      RAILS_ENV: "production",
      SECRET_KEY_BASE: "0".repeat(128),
      // A server boot is never a build: the manifest check must run (BUG-07).
      SECRET_KEY_BASE_DUMMY: "",
    },
    stdout: "ignore",
    stderr: "pipe",
    reuseExistingServer: false,
    timeout: 120_000,
  },
});
