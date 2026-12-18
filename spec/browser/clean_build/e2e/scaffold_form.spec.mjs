// Issue #105 (BUG-04) — the scaffold's form, compiled by the production build
// and served by the production server with Vite stopped, creates a post.
// ./run checks afterwards, in the production database, that it persisted.
import { expect, test } from "@playwright/test";

const title = process.env.POST_TITLE ?? "Built from a clean checkout";

test("the scaffold form persists a post from the production build", async ({ page }) => {
  const fromVite = [];
  const errors = [];
  page.on("request", (request) => {
    if (new URL(request.url()).port === "5173") fromVite.push(request.url());
  });
  page.on("pageerror", (error) => errors.push(error.message));

  await page.goto("/posts/new");
  await page.getByLabel("Title").fill(title);
  await page.getByLabel("Body").fill("No development boot, no manifest beforehand.");
  await page.getByRole("button", { name: "Create post" }).click();

  // The controller redirects to the post: the runtime follows the $redirect.
  await expect(page).toHaveURL(/\/posts\/\d+$/);
  await expect(page.getByText(title)).toBeVisible();

  await page.goto("/posts");
  await expect(page.getByRole("cell", { name: title })).toBeVisible();

  expect(fromVite, "requests to a Vite dev server").toEqual([]);
  expect(errors, "uncaught errors in the page").toEqual([]);
});
