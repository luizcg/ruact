# ruact

**Real React, right in your Rails views.** Write `<LikeButton likes={@likes} />` in an ERB template and a React component renders, with a Ruby value passed straight in — no hand-written JSON layer, no Node process in production.

[![CI](https://github.com/luizcg/ruact/actions/workflows/ci.yml/badge.svg)](https://github.com/luizcg/ruact/actions/workflows/ci.yml) [![Gem Version](https://badge.fury.io/rb/ruact.svg)](https://badge.fury.io/rb/ruact) [![codecov](https://codecov.io/gh/luizcg/ruact/branch/main/graph/badge.svg?flag=gem)](https://codecov.io/gh/luizcg/ruact)

<!-- Packaging (Story 5.2): the demo is a documentation asset, published with the site
     rather than committed here — so neither `gem install ruact` nor a clone of this
     repository carries a multi-megabyte file, permanently, for a picture. The URL belongs
     to the site's URL contract and cannot quietly start 404ing, the capture sources are
     scripted and live with the project's other capture harnesses, and the message the demo
     shows is pinned here by `spec/readme_demo_message_spec.rb`. -->
<img src="https://ruact.dev/readme-write-verify.gif" width="800"
     alt="An ERB template holding a &lt;LikeButton likes=&#123;@likes&#125; /&gt; tag, and the &quot;use client&quot; React component that tag resolves to. The component renders in a browser and its count changes when it is clicked. The tag&#39;s name is then misspelled, and the next request stops server-side with Ruact::UnknownComponentError, which names the tag, the template file and line, and the component it was probably meant to be. The name is corrected and the page renders." />

## Quick start

```bash
# 1. A throwaway app to try it in
rails new myapp && cd myapp

# 2. Add the gem
bundle add ruact

# 3. Write the config and an AGENTS.md (no layout of yours is edited) — then run npm install
rails generate ruact:install

# 4. Rails + Vite, one command
bin/dev
```

That is the whole install, and nothing renders through ruact yet: no controller has opted in and no component exists, so `bin/dev` serves your app as Rails always did. Stop it with `Ctrl-C` and continue at [step 4 of Getting Started](https://ruact.dev/docs/getting-started#4-add-a-page), which adds a page and a component and tells you the URL to open; step 6 starts `bin/dev` again. Its [scaffold section](https://ruact.dev/docs/getting-started#next-a-real-resource) then takes the same app to a saved record that is still there after a reload. Already have an app? Start at step 2, then read [Progressive migration](https://ruact.dev/docs/guides/progressive-migration) — ruact renders only the controllers you include it in and leaves the rest of your views alone.

## How it works

```erb
<%# app/views/posts/show.html.erb %>
<PostCard post={@post} author={@author} />
```

```tsx
// app/javascript/components/PostCard.tsx
"use client"

import { useState } from "react"

export function PostCard({ post, author }) {
  const [liked, setLiked] = useState(false)
  return (
    <article>
      <h1>{post.title}</h1>
      <p>by {author.name}</p>
      <button onClick={() => setLiked(!liked)}>
        {liked ? "Liked" : "Like"}
      </button>
    </article>
  )
}
```

Capitalized tag means React. Lowercase stays HTML. `"use client"` is the only directive you need to learn.

Your ERB view renders on the server the way it always did, and ruact sends the result to the browser as a React tree — in the same [wire format](https://ruact.dev/docs/concepts/flight-wire-format) React uses for Server Components, implemented in Ruby. The data the view needs is inlined in the page, so React renders immediately, without a fetch. Node builds the bundle with Vite and is needed nowhere else.

## Call Rails from React

Add one line to a controller and its routed non-GET actions become callable from React at their real routes:

```ruby
class PostsController < ApplicationController
  include Ruact::Server   # ← the only new line

  def create
    @post = Post.create!(post_params)
    redirect_to @post
  end
  # ...
end
```

```tsx
import { createPost } from "@/.ruact/server-functions";

await createPost({ post: { title: "Hi", body: "…" } });
```

The verb decides — there is no per-action DSL and no second endpoint. The export name is derived from the route (`posts#create` → `createPost`), and ruact's Vite plugin regenerates the module whenever your routes change. What the call *resolves* is decided by the action you already wrote: this one redirects, so ruact follows the redirect and the call resolves `null`; an action that assigns `@post` instead resolves `{ post: … }`, through the same `ruact_props` allowlist as everything else. Reading works the same way: a `Ruact::Query` class mounted with `ruact_queries` draws one named `GET` route per public method, and React reads it with `useQuery`. Both are documented in [Server functions & queries](https://ruact.dev/docs/api/server-actions).

## What you get

Every item below is shipped in this gem:

- **ERB as server components** — `include Ruact::Controller`, then use your components by name in the views you already have: capitalized is React, lowercase stays HTML. [Docs](https://ruact.dev/docs/concepts/erb-as-server-components)
- **`"use client"`** — the one directive that marks a file as client-side. The bundled Vite plugin scans for it and writes the manifest. [Docs](https://ruact.dev/docs/concepts/use-client)
- **Server functions and queries** — `include Ruact::Server` and `Ruact::Query` + `useQuery`, both reachable through a module generated from your route table. A query's declared keywords become an exact TypeScript signature; an action's accessor is typed to accept an object or a `FormData` and resolve whatever the action answers. [Docs](https://ruact.dev/docs/api/server-actions)
- **An opt-in allowlist for props** — by default a model prop is serialized with `as_json`, so every attribute crosses and the log says so. `include Ruact::Serializable` + `ruact_props :id, :title` makes it an allowlist, and `strict_serialization` (on in production) turns the permissive path into an error rather than a warning. [Docs](https://ruact.dev/docs/api/serializable)
- **Validation errors round-trip** — a failed `@post.save` hands React `{ title: ["can't be blank"] }` without a serializer (or `ruact_errors(record)` for a local), and `<Form action={createPost}>` gives them to the fields it wraps, keeping what was typed; with `liveValidation` and `ruact_live_validation`, while the form is filled, without running the action. [Docs](https://ruact.dev/docs/api/server-actions)
- **Signed record references** — `Ruact.signed_global_id(record, for:, expires_in:)` out, `Ruact.locate_signed(token, for:)` back in; a tampered token is a `400`, not a lookup. [Docs](https://ruact.dev/docs/api/server-actions)
- **Client-side navigation** — link interception, scroll restoration and redirect-after-POST, derived from your Rails routes. [Docs](https://ruact.dev/docs/concepts/navigation)
- **A CRUD generator** — `rails generate ruact:scaffold Post title:string body:text` delegates the model, migration and route to Rails' own `resource` generator, then adds the ruact layer. Plain semantic HTML by default; `--shadcn` opts into the Tailwind/shadcn path, and `--per-page=N` pages the list and the search. It does not run migrations — `rails db:migrate` is still yours. [Docs](https://ruact.dev/docs/api/scaffold)
- **`bin/rails ruact:doctor`** — checks the manifest, Vite, the layout, the client-component CSS and streaming; exits `1` when one fails. [Docs](https://ruact.dev/docs/api/ruact-doctor)
- **One runtime dependency** — `nokogiri`. Rails itself is not a declared dependency of this gem.

## AI tools and coding agents

**The only line you have to add to an AI-generated React component is `"use client"` at the top of the file.** One thing to check rather than add: the component needs a PascalCase *named* export, because that name is the tag you write in ERB.

1. Generate the component with whatever AI tool you already use.
2. Save it as `app/javascript/components/MyComponent.tsx`.
3. Add `"use client"` at the top if it is not already there.
4. Call `<MyComponent />` from ERB.

That is the whole adaptation, and it holds for any tool that outputs standard React components — nothing here is pinned to one vendor. The worked example, the traps and the real error messages are on [AI Tools & Agents](https://ruact.dev/docs/guides/ai-tools).

For agents driving the app rather than writing one component: `rails generate ruact:install` writes an `AGENTS.md` into your app, [ruact.dev/llms.txt](https://ruact.dev/llms.txt) serves the same context to tools that fetch from the web, and `bin/rails ruact:doctor -- --json` / `bin/rails ruact:routes -- --json` emit machine-readable output (experimental — `schema_version: 0`, and the `--` separator is required).

## Where ruact fits

**A good fit:** a Rails monolith that needs real React on real screens — dashboards, editors, admin tools, anything with interaction that ERB alone makes painful — with one team shipping both sides and no appetite for a second application to keep in sync.

**Not a fit yet:** pages that must render without JavaScript, or content search engines need to read out of the HTML. ruact renders client-side from a payload inlined in the page; there is no server-rendered HTML for the React tree. That is a real gap, not a roadmap wink — if the page is your SEO surface, keep it in ERB (the two coexist in the same app, per-view) or use something that server-renders.

## Compatibility

| | Version | Where that comes from |
|---|---|---|
| Ruby | installs on >= 3.2; tested on 3.2 and 3.3 | what installs is the gemspec's `required_ruby_version`; what is tested is the Ruby list of the `rspec` job in `.github/workflows/ci.yml`, which runs on every push to `main` and every pull request to `main` |
| Rails | tested on 7.2, 8.0 and 8.1 | the same `rspec` job runs each of these on each tested Ruby, and each run checks it loaded the Rails it names. The gemspec sets no Rails bound, so ruact also installs next to an older or a newer Rails, which CI does not test |
| React | 19.x | the `package.json` the install generator writes |
| Node.js | >= 20 | the build only — ruact runs no Node process in production |

## Deploying

`bin/rails assets:precompile` — the build step of the Dockerfile `rails new` writes — builds three things, in this order:

1. **Server functions:** `app/javascript/.ruact/server-functions.ts`, from the routes of the environment the build runs in (`RAILS_ENV=production` in a deploy). A route drawn only in development exposes nothing in production. On its own: `bin/rails ruact:server_functions:generate`.
2. **The client bundle and its manifest:** `npm run build` (Vite) writes `public/assets/` and `public/react-client-manifest.json` (or `Ruact.config.manifest_path`); the build fails if it exits without having written a manifest that loads, or without Vite's own manifest (`public/assets/.vite/manifest.json`, written with `build.manifest: true`), the bootstrap entry in it, or a file that entry names. The plugin writes the client manifest only once Vite has written every output of the build: a build that fails before that leaves the previous one in place. First it always installs the JavaScript dependencies with npm, like jsbundling-rails: `npm ci --include=dev` with a `package-lock.json`, `npm install --include=dev` without one, so Vite, a devDependency, is installed even with `NODE_ENV=production` or over a production-only or interrupted install. ruact runs only npm: with a `yarn.lock`, `pnpm-lock.yaml` or `bun.lock(b)` and no `package-lock.json`, the build stops with an error instead of installing over that tree; set `RUACT_SKIP_BUILD=1` and run step 1, then your package manager's install and build, before `assets:precompile`. `npm run build` on its own needs step 1 done; `bin/rails ruact:build` runs steps 1 and 2 without step 3.
3. **The asset pipeline's own files:** Propshaft's `assets:precompile`, as in any Rails app.

The build needs no manifest and no development boot beforehand, and replaces a manifest it cannot read. The server does: a production boot without `public/react-client-manifest.json` stops with `Ruact::ManifestError`.

The manifest is a build artifact, so Git does not keep it: `rails generate ruact:install` adds `/public/react-client-manifest.json` and `/node_modules/` to `.gitignore`. An app that committed the manifest before stops tracking it with `git rm --cached public/react-client-manifest.json`; with a custom `Ruact.config.manifest_path`, add a rule for that path.

In Docker, the build stage needs Node; the final image does not. In the build stage of the Dockerfile `rails new` writes, install it the way Rails' own Dockerfile does for a JavaScript bundler, before `COPY . .`:

```dockerfile
ARG NODE_VERSION=22.12.0
ENV PATH=/usr/local/node/bin:$PATH
RUN curl -sL https://github.com/nodenv/node-build/archive/master.tar.gz | tar xz -C /tmp/ && \
    /tmp/node-build-master/bin/node-build "${NODE_VERSION}" /usr/local/node && \
    rm -rf /tmp/node-build-master
```

and keep `node_modules` out of the final image, after the existing `RUN SECRET_KEY_BASE_DUMMY=1 ./bin/rails assets:precompile`:

```dockerfile
RUN rm -rf node_modules
```

`.dockerignore` already keeps your local `node_modules` out of the build; `assets:precompile` installs it from `package-lock.json`. If another stage already built the client, set `RUACT_SKIP_BUILD=1` (or `true`; any other value, `0` and `false` included, runs the build) and `assets:precompile` leaves steps 1 and 2 to it; a stage without Ruby can run Vite with `RUACT_VITE_PLUGIN_PATH`, as `vite.config.js` explains.

## Testing

`bin/rails test` builds the client before the tests: ruact hooks `test:prepare`, as jsbundling-rails does, and runs steps 1 and 2 above for the test environment, with two differences — it installs the JavaScript dependencies only when `node_modules/` is absent, and it leaves the other files in `public/assets/` alone (Propshaft's, after an `assets:precompile`) instead of emptying the directory first. The hashed files of earlier test builds stay there too, until `bin/rails ruact:build` or `assets:precompile` empties the directory. So a page test renders against a real client manifest, written by this run: a component added since the last build is in it. `bin/rails test:controllers` and the other folder commands, and `bin/rails db:test:prepare test` (the CI step `rails new` writes), run `test:prepare` too. Nothing is built without a `package.json`, or with `RUACT_SKIP_BUILD=1` (or `true`), which leaves the build to you.

Rails skips `test:prepare` when the command names test files, folders or lines (`bin/rails test test/controllers/home_controller_test.rb`) or a test name (`-n`), and `bundle exec rspec` does not run it (rspec-rails' `bin/rails spec` does, through `spec:prepare`, in an app with Active Record): build the client first, with `bin/rails ruact:build`, or `bin/rails test:prepare`, which does not reinstall an existing `node_modules/`. Without a manifest, a test that renders a component fails with `Ruact::ManifestError`, naming the manifest's path and `bin/rails ruact:build`; a page without components needs none.

In a Minitest app (Rails' default), `rails generate ruact:scaffold` writes `test/controllers/<plural>_controller_test.rb` with tests that pass as generated once `bin/rails db:migrate` has run: the index page renders `<Model>List` with a fixture's `string` or `text` value, a create adds a record and answers its `$redirect`, a destroy removes a copy of the fixture record (another scaffold's fixtures may reference the original). A hand-written test already at that path is not replaced without asking. With RSpec it writes `spec/requests/<plural>_spec.rb` instead. [Testing guide](https://ruact.dev/docs/guides/testing)

## Documentation

Everything lives at [ruact.dev](https://ruact.dev):

- [Getting Started](https://ruact.dev/docs/getting-started) — from `rails new` to a rendered component
- [Why ruact?](https://ruact.dev/docs/why-ruact) — where it sits next to Hotwire and Inertia
- [Server functions & queries](https://ruact.dev/docs/api/server-actions) — the full request/response contract
- [Progressive migration](https://ruact.dev/docs/guides/progressive-migration) — adopting it one controller at a time
- [Testing](https://ruact.dev/docs/guides/testing) — render assertions on the server side
- [Changelog](CHANGELOG.md) — also published at [ruact.dev/docs/changelog](https://ruact.dev/docs/changelog)

## Contributing

Bug reports and pull requests are welcome at [github.com/luizcg/ruact/issues](https://github.com/luizcg/ruact/issues).

Setup, the checks a PR runs, and how to try your working tree in a real Rails app: [CONTRIBUTING.md](CONTRIBUTING.md).

Release process: [RELEASING.md](RELEASING.md). Security policy and private reporting: [SECURITY.md](SECURITY.md).

## License

MIT — see [LICENSE.txt](LICENSE.txt).
