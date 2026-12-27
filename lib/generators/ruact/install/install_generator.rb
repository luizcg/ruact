# frozen_string_literal: true

require "erb"
require "pathname"
require "rails/generators"
require "ruact"

module Ruact
  module Generators
    # Installs ruact into the current Rails application.
    #
    # Performs the following actions:
    # 1. Creates config/initializers/ruact.rb
    # 2. Changes no controller (island mode, Story 17.0g) — unless `--app`, which
    #    injects `include Ruact::Controller` into ApplicationController
    # 3. Edits NO layout of the app. ruact pages render through the layout the
    #    gem ships (`config.layout = "ruact"`, Story 17.0b), which links the
    #    client-component CSS and the app stylesheets named in
    #    `config.layout_stylesheets`. An app that already chose its own layout
    #    (`config.layout = true` or another name) gets the missing lines PRINTED,
    #    never written. See Ruact::Configuration#layout.
    # 4. Creates app/javascript/components/.keep
    # 5. Creates vite.config.js, which asks Bundler for the plugin (Story 19.4);
    #    replaces one it generated before 19.4 and the app never edited, and
    #    shows manual instructions for any other existing one
    # 6. Creates package.json (react/react-dom/vite/@vitejs/plugin-react) so a
    #    fresh app has JS deps to install (Story 14.6, FR101).
    # 7. Creates Procfile.dev + bin/dev (foreman) so the single `bin/dev`
    #    command boots BOTH Rails and the Vite dev server (Story 14.6, Epic 14
    #    DoD — a ruact app needs both processes).
    # 8. Emits AGENTS.md (marker-delimited, append-aware, idempotent) so coding
    #    agents working in the app have ruact's conventions, traps, and
    #    verification commands in context by default (Story 15.1, FR105).
    # 9. Runs `npm install` so JavaScript dependencies are ready (FR101);
    #    skippable via --skip-npm.
    # 10. With `--shadcn`: also emits the prerequisites shadcn's own CLI refuses
    #    to initialize without (a Tailwind entry + a `tsconfig.json` import
    #    alias), wires the `css` build process, and prints the two `npx shadcn`
    #    commands it deliberately does not run.
    #
    # Story 14.2 (FR104) — the generator no longer writes a bootstrap entry into
    # the user's tree. ruact's React entry is served as the virtual module
    # `virtual:ruact/bootstrap` by the bundled Vite plugin (the generated
    # `vite.config` input points at it), so a fresh install leaves
    # `app/javascript/` with only the user's `components/` (plus the gitignored,
    # typed `.ruact/server-functions.ts`).
    #
    # Run: rails generate ruact:install
    class InstallGenerator < Rails::Generators::Base # rubocop:disable Metrics/ClassLength
      source_root File.expand_path("templates", __dir__)

      desc "Installs ruact into the current Rails application"

      # Story 14.1 (FR101) — one-command install. By default the generator
      # runs `npm install` after writing every file so a fresh app is runnable
      # straight away. `--skip-npm` opts out (CI, or a non-npm package manager —
      # run the manager's install manually, then `bin/dev`).
      class_option :skip_npm,
                   type: :boolean,
                   default: false,
                   desc: "Skip running npm install (for CI or non-npm package managers)"

      # Prepares the app for the `ruact:scaffold --shadcn` path. shadcn's own
      # CLI refuses to initialize without BOTH Tailwind and a TypeScript import
      # alias, and a ruact app has neither — it ships no Tailwind and no
      # `tsconfig.json` at all. That left `--shadcn` scaffolding into an app
      # where the generated components' classes resolved to nothing: markup with
      # no styling. This flag emits exactly the prerequisites (verified against
      # the real shadcn CLI) and then PRINTS the two `npx shadcn` commands
      # rather than running them — they hit the network and `shadcn init` is
      # interactive, so automating them is neither safe nor possible.
      # Story 17.0g (FR116) — the install changes no controller by default
      # (island mode): a page becomes ruact when its controller includes
      # `Ruact::Controller`. `--app` is the explicit way to the other mode.
      class_option :app,
                   type: :boolean,
                   default: false,
                   desc: "Whole-app mode: include Ruact::Controller in ApplicationController, so EVERY action " \
                         "with an .html.erb template renders through ruact (and your own layout owns the document)"

      class_option :shadcn,
                   type: :boolean,
                   default: false,
                   desc: "Also wire Tailwind + a TS import alias, the prerequisites for `ruact:scaffold --shadcn`"

      # A fresh app gets the whole initializer. An app that ALREADY has one gets
      # a surgical injection instead of `template`'s overwrite prompt, which
      # offered a bad choice on the one path that matters most — migrating an
      # existing app: overwrite and lose every setting the app had
      # (`strict_serialization`, `manifest_path`, the SGID defaults…), or skip
      # and end up half-migrated, with `config.layout`
      # still off and nothing saying so except `ruact:doctor`.
      def create_initializer
        path = Pathname(destination_root).join("config/initializers/ruact.rb")
        return template "initializer.rb.tt", "config/initializers/ruact.rb" unless path.exist?

        inject_layout_setting(path)
      end

      # Story 17.0g (FR116) — ONLY under `--app`. Including the concern in
      # ApplicationController makes every action with a template a ruact page:
      # installed into an existing app to try one screen, that converted all of
      # them (a Turbo Frame came back as a React element). An app that already
      # has it — installed before this — keeps it: removing a line of the app's
      # is not the install's call, so it says what mode the app is in instead.
      def inject_controller_concern
        controller_file = "app/controllers/application_controller.rb"
        path = Pathname(destination_root).join(controller_file)
        unless path.exist?
          if app?
            say_status "notice", "no #{controller_file} — add `include Ruact::Controller` to the controller your " \
                                 "pages inherit from", :yellow
          end
          return
        end

        if path.read.match?(Ruact::CONTROLLER_INCLUDE)
          advise_whole_app_install unless app?
          return
        end
        return unless app?

        inject_into_file controller_file,
                         "\n  include Ruact::Controller\n",
                         after: /class ApplicationController.*\n/
      end

      # Story 17.0b — the install no longer writes into any layout of the app.
      # An app on the gem's layout needs nothing. An app that already chose its
      # OWN layout (`config.layout = true`, or a name that is not "ruact") has
      # to call three helpers there; this reads that layout — never writes it —
      # and prints each missing line with where it goes. Writing it was the
      # previous design, and matching HTML+ERB with a regex took three review
      # rounds without a correct version.
      def advise_app_layout
        layout = configured_app_layout
        return unless layout

        path = Pathname(destination_root).join("app/views/layouts/#{layout}.html.erb")
        unless path.exist?
          say_status "notice", "config.layout names #{path.basename}, which does not exist", :yellow
          return
        end

        missing = missing_layout_lines(path.read)
        return if missing.empty?

        say_status "notice", "your layout renders ruact pages — add these lines to #{path.basename}:", :yellow
        say ""
        missing.each { |where, line| say "  #{where}:  #{line}" }
        say ""
        say "  ruact does not edit your layout. `rails ruact:doctor` checks these lines,"
        say "  or set `config.layout = \"ruact\"` to use the layout ruact ships."
        say ""
      end

      # What `--shadcn` adds to package.json and Procfile.dev. One source for the
      # templates (fresh install) and the merge below (an app that already has
      # both files), so the two paths cannot drift.
      SHADCN_DEV_DEPENDENCIES = {
        "@tailwindcss/cli" => "^4.0.0",
        "tailwindcss" => "^4.0.0",
        "tw-animate-css" => "^1.0.0"
      }.freeze
      SHADCN_BUILD_CSS_SCRIPT =
        "@tailwindcss/cli -i app/javascript/styles/globals.css -o app/assets/builds/tailwind.css --minify"
      # `--watch=always`, not `--watch`: Tailwind stops watching when stdin
      # closes, and it does exit 0, so foreman then stops Rails and Vite with it.
      # stdin is closed whenever bin/dev runs without a terminal (a coding agent,
      # CI, Docker, an IDE task runner), which made the whole app go down in silence.
      SHADCN_CSS_PROCESS =
        "css: npx @tailwindcss/cli -i app/javascript/styles/globals.css " \
        "-o app/assets/builds/tailwind.css --watch=always"

      # `--shadcn` only. Two files, both of them things shadcn's CLI checks for
      # and refuses to proceed without ("No Tailwind CSS configuration found" /
      # "Could not find valid path aliases"), verified against shadcn 4.x:
      #
      #   app/javascript/styles/globals.css — the Tailwind entry. shadcn appends
      #     its design tokens here, which is why components.json points at it.
      #   tsconfig.json — the `@/*` → `app/javascript/*` alias. The Vite plugin
      #     already registers the same alias for the BUNDLER, so components
      #     resolve at runtime today; this is what makes it resolve for
      #     TypeScript (and therefore for shadcn's alias probe and your editor).
      #
      # Both are guarded: an app that already has them keeps its own.
      def create_shadcn_prerequisites
        return unless shadcn?

        create_guarded_file "app/javascript/styles/globals.css", "globals.css.tt"
        create_guarded_file "tsconfig.json", "tsconfig.json.tt"
        # Propshaft only serves directories that exist; the built stylesheet is
        # generated, so the directory ships with a .keep and the artifact is
        # gitignored (see append_gitignore_entries).
        empty_directory "app/assets/builds"
        create_file "app/assets/builds/.keep" unless
          File.exist?(Pathname(destination_root).join("app/assets/builds/.keep"))

        warn_unless_layout_links_builds
      end

      def create_components_directory
        empty_directory "app/javascript/components"
        create_file "app/javascript/components/.keep" unless
          File.exist?(Pathname(destination_root).join("app/javascript/components/.keep"))
      end

      # Story 8.0a — scaffold the directory the codegen writes into and add the
      # generated artifacts to .gitignore. The TS module is regenerated on every
      # boot from the action and query registries, so it should never be
      # version-controlled; same for the bridge JSON under tmp/cache/.
      def create_server_functions_directory
        empty_directory "app/javascript/.ruact"
        create_file "app/javascript/.ruact/.gitkeep" unless
          File.exist?(Pathname(destination_root).join("app/javascript/.ruact/.gitkeep"))
      end

      # Issue #109 — the root `node_modules/` (what `npm install` writes) and the
      # client manifest (written by the client build and rewritten by the Vite
      # dev server, so a build artifact, like Rails' own `/public/assets`). An
      # app created with `--skip-javascript` or importmap has no rule for
      # either. Root paths only; an app with a custom `manifest_path` adds its
      # own rule.
      ROOT_GITIGNORE_RULES = {
        "node_modules" => "/node_modules/",
        "public/react-client-manifest.json" => "/public/react-client-manifest.json"
      }.freeze

      # The comment above the block the step appends. The earlier header is
      # still recognised, so an app installed by an earlier version gets the
      # new rules under its existing block's header rather than a second one.
      GITIGNORE_HEADER = "# ruact: generated code, JavaScript dependencies and the client build"
      GITIGNORE_HEADERS = [
        GITIGNORE_HEADER,
        "# ruact (Story 8.0a — auto-generated server-functions module)"
      ].freeze
      private_constant :ROOT_GITIGNORE_RULES, :GITIGNORE_HEADER, :GITIGNORE_HEADERS

      # Appends the missing rules to an existing `.gitignore`, in one block at
      # its end. Every existing line stays as it is, a repeat run writes
      # nothing, and the Git index is never touched (an app that already tracks
      # the manifest stops with `git rm --cached`, which the guide gives).
      def append_gitignore_entries
        gitignore = Pathname(destination_root).join(".gitignore")
        return unless gitignore.exist?

        content = File.read(gitignore)
        lines = gitignore_lines(content)
        new_entries = missing_ruact_gitignore_entries(lines) + missing_root_gitignore_rules(lines)
        return if new_entries.empty?

        # force: Thor skips text the file already contains anywhere, which
        # would drop `/node_modules/\n` next to `/vendor/node_modules/\n`.
        append_to_file ".gitignore", gitignore_block(content, new_entries, lines.intersect?(GITIGNORE_HEADERS)),
                       force: true
      end

      # Invokes `ruact:server_functions:generate` so a fresh install completes
      # with the AC8-required empty-but-valid generated module on disk.
      # Failures (a NameBridge violation, a collision, an unwritable
      # `tmp/cache/ruact/` directory) propagate intentionally — silencing
      # them via a rescue would let an install finish in a broken state, which
      # is the bug the Re-run review caught.
      def prime_server_functions_codegen
        rake "ruact:server_functions:generate"
      end

      # Story 19.4 — what the install wrote from Story 14.2 to 0.0.21, with
      # the plugin's import as a placeholder: an existing vite.config.js equal
      # to it, but for that import, was generated and never edited.
      PINNED_VITE_CONFIG = File.expand_path("legacy/vite.config.pinned.js", __dir__)
      PINNED_VITE_CONFIG_IMPORT = "import ruact from '__RUACT_VITE_PLUGIN_PATH__';"
      PINNED_IMPORT_LINE = %r{^import ruact from '([^'\n]*vite-plugin-ruact/index\.js)';$}

      # Story 19.4 — the vite.config.js the install writes asks Bundler where
      # the ruact gem is each time Vite starts, so it names no path. An existing
      # file is replaced only when it is one this generator wrote before 19.4,
      # never edited (it imported the plugin by the path of the gem installed
      # then, so after `bundle update ruact` the build kept the old plugin);
      # any other file is left as it is and the change is printed. `--force`
      # overwrites, as before (and says so when it sets another `vite.config.*`
      # of the app's aside); `--skip` leaves a generated one; `rails destroy`
      # removes only the file exactly as the install writes it.
      def create_vite_config
        return revoke_vite_config if behavior == :revoke

        vite_config_file = Pathname(destination_root).join("vite.config.js")
        other = other_vite_config unless vite_config_file.exist?
        if other && !options[:force]
          # Vite reads vite.config.js first: writing one would set the app's aside.
          say_status "notice", "#{other} exists — vite.config.js is not written, Vite would read it " \
                               "instead of yours.", :yellow
          return show_vite_config_instructions(other)
        end
        return refresh_vite_config(vite_config_file) if vite_config_file.exist? && !options[:force]

        template "vite.config.js.tt", "vite.config.js"
        say_status "warn", "vite.config.js — Vite reads it first: #{other} is no longer used", :yellow if other
      end

      # Story 14.6 (FR101, Epic 14 DoD) — a fresh ruact app needs a package.json
      # declaring its JavaScript dependencies (React + Vite + the React Vite
      # plugin) so the `npm install` that Story 14.1 runs has something to
      # resolve and `bin/dev`'s `npm run dev` (Vite) has a `dev` script. The
      # bundled ruact Vite plugin is NOT a package.json dependency — vite.config
      # loads it from the gem Bundler has (`Ruact.vite_plugin_path`) and it uses only
      # `node:` builtins. Guarded like vite.config.js: an existing package.json
      # is left untouched (the app may already have one) unless --force.
      #
      # Under `--shadcn` an existing package.json is not skipped but COMPLETED:
      # adding shadcn to an app that already ran the install is the documented
      # path (Getting Started step 7 onward), and skipping here left Tailwind
      # undeclared, so `shadcn init` aborted with "No Tailwind CSS configuration
      # found" right after this generator said the prerequisites were in place.
      def create_package_json
        package_json_file = Pathname(destination_root).join("package.json")

        if package_json_file.exist? && !options[:force]
          return merge_shadcn_package_json(package_json_file) if shadcn?

          say_status "skip", "package.json already exists — ensure it has react, react-dom, " \
                             "vite and @vitejs/plugin-react (re-run with --force to overwrite)", :yellow
          return
        end

        template "package.json.tt", "package.json"
      end

      # Story 14.6 (Epic 14 DoD) — emit `Procfile.dev` + a foreman-based `bin/dev`
      # so the literal `bin/dev` boots BOTH processes a ruact app needs: Rails
      # (HTML shell + Flight + server functions) and the Vite dev server
      # (React/HMR + the bundled ruact plugin). Without these, `bin/dev` would
      # start only Rails and the React assets would never be served.
      #
      # `Procfile.dev` is guarded (skip if present unless --force) — the app may
      # already drive its own processes through one. `bin/dev`, however, is
      # OWNED by ruact: see `install_foreman_launcher`. `bin/dev` is made
      # executable.
      def create_launch_files
        procfile = Pathname(destination_root).join("Procfile.dev")
        if procfile.exist? && !options[:force] && shadcn?
          append_shadcn_css_process(procfile)
        else
          create_guarded_file "Procfile.dev", "Procfile.dev.tt"
        end
        install_foreman_launcher
        # Ensure bin/dev is executable whether we just wrote it or it pre-existed
        # (a skipped, already-foreman launcher should still be runnable).
        chmod "bin/dev", 0o755, verbose: false if Pathname(destination_root).join("bin/dev").exist?
      end

      # Story 14.2 (FR104, AC7) — an app upgrading from the earlier layout still
      # has app/javascript/{application.jsx,flight-client.js,ruact-router.js} on
      # disk. The generator never deletes user files, so it prints the exact
      # manual steps to reach the hidden-plumbing layout — otherwise the app is
      # left half-wired, with the stale entry shadowing the virtual bootstrap.
      # No-op on a fresh install (none of those files exist).
      def advise_plumbing_migration
        stale = legacy_plumbing_files
        return if stale.empty?

        say_status "notice", "earlier ruact layout detected — finish the Story 14.2 migration:", :yellow
        say ""
        say "  ruact's bootstrap entry + Flight runtime are now hidden behind the"
        say "  virtual module '#{Ruact.bootstrap_virtual_id}' (served from the gem)."
        say "  Remove these now-obsolete files so they don't shadow the virtual entry:"
        stale.each { |f| say "    - delete #{f}" }
        say ""
        say "  Then set your vite.config build input to '#{Ruact.bootstrap_virtual_id}'"
        say "  (or re-run with --force to regenerate vite.config.js), and let the"
        say "  controller's HTML shell — or the `ruact_js_assets` view helper in your"
        say "  layout — emit the entry <script> tags."
        say ""
      end

      # Story 15.1 (FR105) — emit AGENTS.md so coding agents working in the app
      # have ruact's conventions, traps, and verification commands in context
      # by default. The ruact content is delimited by explicit markers
      # (`<!-- ruact:begin -->` / `<!-- ruact:end -->`) so the action can be
      # append-aware and idempotent:
      #
      #   no file                  → create it (the template IS the section)
      #   file without markers     → APPEND the marked section, every
      #                              pre-existing user byte preserved
      #   markers present          → skip (re-running install is zero-diff)
      #   markers present + --force → refresh ONLY the between-marker content —
      #                              deliberately narrower than the vite.config
      #                              full-overwrite posture, because a user's
      #                              AGENTS.md may carry their own project
      #                              instructions above/below ruact's section.
      #
      # Later stories (15.2 loud children error, 15.3 --json introspection,
      # 15.4 test helpers) evolve the template; `--force` after a gem upgrade
      # is the designed refresh path.
      def create_agents_md
        destination = Pathname(destination_root).join("AGENTS.md")

        return template("AGENTS.md.tt", "AGENTS.md") unless destination.exist?

        content = destination.read
        if agents_md_markers_well_formed?(content)
          refresh_or_skip_agents_md_section
        elsif agents_md_markers_broken?(content)
          warn_agents_md_broken_markers
        else
          append_agents_md_section(content)
        end
      end

      # Story 14.1 (FR101) — install JavaScript dependencies so a fresh app is
      # runnable in one command. Runs LAST among the file-producing actions
      # (after every file is written) so a failure here leaves the generated
      # files in place and reported. Records the outcome in @npm_outcome so
      # show_post_install_message can tell the truth about what happened.
      def install_javascript_dependencies
        if options[:skip_npm]
          @npm_outcome = :skipped
          say_status "skip", "npm install (--skip-npm) — install JS deps manually before bin/dev", :yellow
          return
        end

        unless npm_on_path?
          @npm_outcome = :unavailable
          warn_npm_unavailable
          return
        end

        # Thor's `run` returns false on a non-zero exit (Rails generators set
        # exit_on_failure? = false, so a failed `npm install` does NOT raise),
        # and nil under `--pretend` (the command is previewed, not executed).
        # Branch so the post-install message never claims deps are installed
        # when npm failed (AC#3) — and a `--pretend` dry run is NOT misreported
        # as a failure (run_npm_install still prints the previewed command).
        if run_npm_install || options[:pretend]
          @npm_outcome = options[:pretend] ? :pretend : :installed
        else
          @npm_outcome = :failed
          warn_npm_install_failed
        end
      end

      def show_post_install_message
        say "\n#{'=' * 60}\n  ruact installed successfully!\n#{'=' * 60}\n"

        if @npm_outcome == :installed
          say "JavaScript dependencies are installed."
          say ""
          say "Next step:"
          say "  Start your app:  bin/dev"
        else
          say "JavaScript dependencies are not yet installed."
          say ""
          say "Next steps:"
          say "  1. Install JS dependencies:  npm install"
          say "  2. Start your app:           bin/dev"
        end

        show_shadcn_next_steps if shadcn?

        say "\nThen add <MyComponent /> to an ERB view of a ruact page:" unless whole_app?
        say "\nThen add <MyComponent /> to any ERB view." if whole_app?
        say layout_summary
        say ""
      end

      private

      # The lines of a `.gitignore` as Git reads them: a byte order mark at the
      # start of the file skipped, the line end (LF or CRLF) and trailing
      # spaces dropped unless backslash-escaped. Leading whitespace and
      # trailing tabs stay, since Git keeps them in the pattern: an indented
      # `/node_modules/` names another path and ignores nothing at the root.
      def gitignore_lines(content)
        content.delete_prefix("\uFEFF").each_line.map do |line|
          line.delete_suffix("\n").delete_suffix("\r").sub(/\A((?:[^\\]|\\.)*?) +\z/m, '\\1')
        end
      end

      # ruact's own generated files. Matched by exact line, as before: a
      # substring match would skip "tmp/cache/ruact/" when the file already
      # held "tmp/cache/ruact/some-cache.bin", leaving the directory itself
      # un-ignored.
      def missing_ruact_gitignore_entries(lines)
        entries = [
          "app/javascript/.ruact/server-functions.ts",
          # Issue #148 — the runtime's declarations, written beside it.
          "app/javascript/.ruact/server-functions-runtime.d.ts",
          "tmp/cache/ruact/"
        ]
        # The compiled stylesheet is a build artifact of globals.css, rebuilt by
        # the Procfile's `css` process on every boot — same reasoning as the
        # generated server-functions module above.
        entries << "app/assets/builds/tailwind.css" if shadcn?
        entries.reject { |entry| lines.include?(entry) }
      end

      # The root rules no line names yet. A line names a path whatever its
      # leading and trailing slashes (`node_modules`, `/node_modules/`, …);
      # a negation (`!node_modules`) is the developer's exception, so the
      # path gets no ignore rule either.
      def missing_root_gitignore_rules(lines)
        named = lines.reject { |line| line.empty? || line.start_with?("#") }
                     .to_set { |line| line.delete_prefix("!").gsub(%r{\A/+|/+\z}, "") }
        ROOT_GITIGNORE_RULES.except(*named).values
      end

      # The text appended after `content`: the entries, under the header unless
      # the file already has a ruact block (the rules then join it at the end),
      # after a blank line, and after a newline that ends the file's last line.
      def gitignore_block(content, entries, has_header)
        block = entries.map { |entry| "#{entry}\n" }.join
        unless has_header
          block = "#{GITIGNORE_HEADER}\n#{block}"
          block = "\n#{block}" unless content.empty? || content.end_with?("\n\n")
        end
        block = "\n#{block}" unless content.empty? || content.end_with?("\n")
        block
      end

      # The path a vite.config.js generated before Story 19.4 imports the
      # plugin from, when the file is otherwise as generated; nil for any
      # other file. Only whitespace at the end of the file may differ.
      def pinned_vite_config_path(content)
        return nil unless content.valid_encoding?

        match = content.match(PINNED_IMPORT_LINE)
        return nil unless match

        generated = File.read(PINNED_VITE_CONFIG, encoding: Encoding::UTF_8)
        normalized = content.sub(PINNED_IMPORT_LINE) { PINNED_VITE_CONFIG_IMPORT }
        normalized.rstrip == generated.rstrip ? match[1] : nil
      end

      # vite.config.js as this version of the template renders it.
      def rendered_vite_config
        source = File.read(File.join(self.class.source_root, "vite.config.js.tt"), encoding: Encoding::UTF_8)
        ERB.new(source, trim_mode: "-").result(binding)
      end

      # An existing vite.config.js the install does not touch: how to make it
      # ask Bundler for the plugin, with the template's own lines.
      def show_vite_config_instructions(name = "vite.config.js")
        rendered = rendered_vite_config
        head = rendered[0...rendered.index("export default")]
        say "  In #{name}, to load ruact's Vite plugin from the gem Bundler has (so a `bundle update ruact`"
        say "  needs no edit there):"
        say "  1. Replace the `import ruact from '…'` line, if there is one, with (beside your other imports):"
        say ""
        head.each_line do |line|
          next if line.match?(/^import (\{ defineConfig \}|react) from /)

          say "       #{line}".rstrip
        end
        say "  2. Wrap the config in an async function that imports the plugin first:"
        say ""
        say "       export default defineConfig(async () => {"
        say "         const { default: ruact } = await import(pathToFileURL(ruactPluginPath()).href);"
        say "         return { /* your config, with ruact() in plugins */ };"
        say "       });"
        say ""
        say "  3. In it: ruact() in plugins, build.rollupOptions.input '#{Ruact.bootstrap_virtual_id}',"
        say "     and (optional) publicDir: false, so a build does not copy public/ into public/assets/."
        say ""
        return unless name == "vite.config.js"

        say "  Re-run `rails generate ruact:install --force` to write vite.config.js instead."
      end

      # A `vite.config.*` of the app's other than vite.config.js, which Vite
      # would no longer read once a vite.config.js exists.
      def other_vite_config
        (Ruact::BuildSkew::VITE_CONFIGS - ["vite.config.js"])
          .find { |name| Pathname(destination_root).join(name).exist? }
      end

      # An existing vite.config.js: replaced when the install generated it
      # before Story 19.4 and the app never edited it (not under --skip),
      # left as it is otherwise.
      def refresh_vite_config(vite_config_file)
        existing = vite_config_file.binread.force_encoding(Encoding::UTF_8)
        pinned = pinned_vite_config_path(existing)
        if pinned && options[:skip]
          say_status "skip", "vite.config.js — it imports ruact's Vite plugin from #{pinned}, the gem " \
                             "installed then (--skip leaves it)", :yellow
        elsif pinned
          say_status "update", "vite.config.js — it imported ruact's Vite plugin from #{pinned}, " \
                               "the gem installed then; it now asks Bundler", :green
          template "vite.config.js.tt", "vite.config.js", force: true, verbose: false
        elsif existing == rendered_vite_config
          say_status "identical", "vite.config.js", :blue
        else
          say_status "notice", "vite.config.js already exists and has edits of yours — it is left as it is.", :yellow
          show_vite_config_instructions
        end
      end

      # `rails destroy ruact:install`: removes vite.config.js only when it is
      # exactly what the install writes; any other one is the app's.
      def revoke_vite_config
        vite_config_file = Pathname(destination_root).join("vite.config.js")
        return unless vite_config_file.exist?
        unless vite_config_file.binread.force_encoding(Encoding::UTF_8) == rendered_vite_config
          return say_status("skip", "vite.config.js — not the one the install writes, left as it is", :yellow)
        end

        template "vite.config.js.tt", "vite.config.js"
      end

      # What the post-install message says about the layout — true for the
      # setting actually in effect, not just for a fresh install.
      def layout_summary
        [adoption_summary, document_summary].join("\n")
      end

      def adoption_summary
        if whole_app?
          "Whole-app mode: every action with an .html.erb template renders through ruact."
        else
          "Island mode: nothing changed in your controllers. A page renders through ruact when its\n" \
            "controller has `include Ruact::Controller` (narrow it with `ruact_pages only: %i[show]`),\n" \
            "or run rails generate ruact:scaffold."
        end
      end

      def document_summary
        own = configured_app_layout
        return "ruact pages render through your #{own} layout (see any lines printed above)." if own

        value = configured_layout_value
        if value.nil? || value == "false"
          return "ruact pages render through its built-in shell (config.layout is #{value || 'not set'})."
        end

        "ruact pages render through ruact's own layout — your layouts are untouched.\n" \
          "To customize it: rails generate ruact:layout"
      end

      # Story 17.0b — what `layouts/ruact` should link, decided ONCE, here, and
      # written into the initializer where the app can see and change it. Never
      # inferred at render time. `:app` is what `rails new` 8.x links and means
      # "every stylesheet" under Propshaft; under Sprockets it would be a file
      # called app.css, which does not exist — an AssetNotFound on the first
      # render — so a Sprockets app gets its conventional "application".
      #
      # Propshaft learned `:app` in 0.9.0 (checked against the released gems:
      # 0.8.0's helper has no `when :app`, 0.9.0's does). Below that, or under
      # Sprockets, the conventional "application" is what exists. With neither
      # pipeline there is nothing to link: `:app` would become a 404 on
      # /stylesheets/app.css.
      PROPSHAFT_STYLESHEETS = "[:app]"
      SPROCKETS_STYLESHEETS = '["application"]'
      NO_PIPELINE_STYLESHEETS = "[]"
      private_constant :PROPSHAFT_STYLESHEETS, :SPROCKETS_STYLESHEETS, :NO_PIPELINE_STYLESHEETS

      def detected_layout_stylesheets
        @detected_layout_stylesheets ||= begin
          gems = locked_gems
          propshaft = gems[/^ {4}propshaft \((\d+)\.(\d+)/] && [Regexp.last_match(1).to_i, Regexp.last_match(2).to_i]
          if propshaft
            (propshaft <=> [0, 9]) >= 0 ? PROPSHAFT_STYLESHEETS : SPROCKETS_STYLESHEETS
          elsif gems.match?(/^ {4}sprockets-rails \(/)
            SPROCKETS_STYLESHEETS
          elsif gems.empty?
            PROPSHAFT_STYLESHEETS # no lockfile to read: the default, as `rails new` would have
          else
            NO_PIPELINE_STYLESHEETS
          end
        end
      end

      def locked_gems
        %w[Gemfile.lock gems.locked].each do |name|
          lock = Pathname(destination_root).join(name)
          return lock.read if lock.exist?
        end
        ""
      end

      # The layout the app chose for ruact pages, when it is the app's OWN one:
      # "application" for `config.layout = true`, the name for any other String
      # but "ruact" (the gem's). nil when ruact's layout, the built-in shell, or
      # no initializer is in play. Reads the initializer the app wrote, once, at
      # install time — the same thing a reader of that file would conclude.
      def configured_app_layout
        value = configured_layout_value
        return "application" if value == "true"

        quoted = value && value[/\A["'](.+)["']\z/, 1]
        name = quoted&.delete_prefix("layouts/")
        return nil if name.nil? || name == Ruact::GEM_LAYOUT

        name
      end

      # The raw right-hand side of the LAST `…layout =` in the initializer — the
      # one Ruby leaves in effect — or nil. Anything that is not a literal
      # (`ENV.fetch(...)`, a ternary) comes back as-is and is treated as "not
      # something to advise about", never guessed at.
      def configured_layout_value
        path = Pathname(destination_root).join("config/initializers/ruact.rb")
        return nil unless path.exist?

        layout_assignments(path.read).last
      end

      # The right-hand side of every `<receiver>.layout =` outside a comment
      # line, in order — the one-line `Ruact.configure { |c| c.layout = true }`
      # the configuration docs show included. `layout_stylesheets =` never
      # matches: `.layout` must be followed by `=`.
      def layout_assignments(source)
        source.each_line.reject { |line| line.lstrip.start_with?("#") }.flat_map do |line|
          line.scan(/\b\w+\.layout\s*=(?!=)\s*([^\s#;}]+)/).flatten
        end
      end

      # Each call the app's own layout is missing, with where it goes. Read
      # through Ruact::LayoutSource, so a mention inside a comment is not a call
      # — the same definition the doctor and the runtime use.
      def missing_layout_lines(content)
        missing = []
        missing << ["inside <head>, above your stylesheets", "<%= ruact_head_assets %>"] unless
          Ruact::LayoutSource.head_wired?(content)
        missing << ["inside <body>", %(<div id="root"></div>)] unless Ruact::LayoutSource.root?(content)
        missing << ["right after the root div", "<%= ruact_js_assets %>"] unless Ruact::LayoutSource.wired?(content)
        missing
      end

      # The block may name its variable anything (`|c|`, `|ruact|`): the setting
      # is found whatever the receiver, and the snippet is written with the
      # block's OWN variable — writing `config.` into a `|c|` block raised
      # NameError at boot. One pattern both finds the block and anchors the
      # injection, so the two cannot disagree (a trailing comment or CRLF used
      # to pass the first check and miss the second, while the generator still
      # reported success); and the file is compared before success is claimed.
      def inject_layout_setting(path)
        content = path.read

        if layout_assignments(content).any?
          say_status "skip", "config.layout already set in config/initializers/ruact.rb", :yellow
          warn_whole_app_on_gem_layout if app? && configured_layout_value == %("#{Ruact::GEM_LAYOUT}")
          return
        end

        blocks = content.scan(CONFIGURE_BLOCK)
        # Exactly one multi-line block, or nothing: Thor's injection edits EVERY
        # match, and a one-line block has no line of its own to write after.
        return warn_initializer_not_injectable(content) unless blocks.length == 1

        inject_into_file "config/initializers/ruact.rb", layout_setting_snippet(blocks.first.first),
                         after: CONFIGURE_BLOCK
        return warn_initializer_not_injectable(content) if path.read == content && !options[:pretend]

        if whole_app?
          say_status "update", "set config.layout = true (your own layout renders every page)", :green
        else
          say_status "update", "set config.layout = \"ruact\" (ruact pages render through ruact's layout)", :green
        end
      end

      # The compiled Tailwind stylesheet still has to be REQUESTED, by whichever
      # layout renders ruact pages.
      #
      # On ruact's own layout that is `config.layout_stylesheets`: `[:app]`
      # (Propshaft) expands over every stylesheet on the load path, so
      # `app/assets/builds/tailwind.css` is picked up with no further wiring. A
      # Sprockets app gets `["application"]` instead, which does not name it.
      #
      # On the app's own layout (`config.layout = true` or another name) it is
      # that layout's `stylesheet_link_tag`: `:app` picks the build up, a link
      # BY NAME does not. Either way the failure is silent — Tailwind builds,
      # the file is served, the page is unstyled — so warn rather than edit.
      def warn_unless_layout_links_builds
        layout = configured_app_layout
        return warn_unless_app_layout_links_builds(layout) if layout
        return unless detected_layout_stylesheets == SPROCKETS_STYLESHEETS

        say_status "notice", "add the Tailwind build to the stylesheets ruact's layout links:", :yellow
        say ""
        say "      config.layout_stylesheets = [\"application\", \"tailwind\"]"
        say ""
        say "  in config/initializers/ruact.rb — `[\"application\"]` alone would leave"
        say "  app/assets/builds/tailwind.css built, served and never linked."
        say ""
      end

      def warn_unless_app_layout_links_builds(layout)
        layout_path = Pathname(destination_root).join("app/views/layouts/#{layout}.html.erb")
        return unless layout_path.exist?

        content = layout_path.read
        return unless content.include?("stylesheet_link_tag")
        return if content.match?(/stylesheet_link_tag\s+:app\b/) || content.include?("tailwind")

        say_status "notice", "your layout links stylesheets by name — add the built one:", :yellow
        say ""
        say "      <%= stylesheet_link_tag \"tailwind\" %>"
        say ""
        say "  `stylesheet_link_tag :app` (the Rails 8 default) would pick up"
        say "  app/assets/builds/tailwind.css on its own; a named link does not,"
        say "  and the page would render unstyled with no error."
        say ""
      end

      # The generator does NOT run these: `shadcn init` is interactive (it
      # prompts for a component library and a preset) and both commands hit the
      # network. What it CAN do is spell them exactly, which is the part nobody
      # guesses: current shadcn defaults to **Base UI**, while ruact's generated
      # components import **Radix** primitives — accepting the default gives you
      # a component library the scaffold cannot use. Hence the explicit
      # `--base radix`.
      #
      # The component list is ruact's own authoritative set
      # (ScaffoldGenerator#required_shadcn_components), derived from the
      # templates' imports, so the two generators cannot drift.
      def show_shadcn_next_steps
        say ""
        if shadcn_gaps.empty?
          say "shadcn prerequisites are in place (Tailwind entry, tsconfig alias, css process)."
        else
          say_status "attention", "shadcn prerequisites are NOT all in place:", :red
          shadcn_gaps.each { |gap| say "  - #{gap}" }
          say "Fix these first, then run the two commands below."
        end
        say "Two commands remain — they are interactive and hit the network, so run them yourself:"
        say ""
        say "  npx shadcn@latest init --base radix"
        say "  npx shadcn@latest add #{shadcn_add_list}"
        say ""
        say "  (--base radix matters: shadcn now defaults to Base UI, but the components"
        say "   `ruact:scaffold --shadcn` generates import Radix primitives.)"
        say "  (init also asks you to pick a style preset — any of them works.)"
        say ""
        say "Then scaffold a resource:"
        say "  bin/rails generate ruact:scaffold Post title:string body:text --shadcn"
      end

      # Story 15.1 — the exact marker tokens delimiting the ruact-managed
      # section of AGENTS.md. For a prose file the only safe idempotency key is
      # an explicit marker pair (`append_gitignore_entries`-style exact-line
      # dedup would misfire on edited prose).
      AGENTS_MD_BEGIN_MARKER = "<!-- ruact:begin -->"
      AGENTS_MD_END_MARKER   = "<!-- ruact:end -->"

      # The full marked section, non-greedy so nothing outside the marker pair
      # is ever captured (--force replaces exactly this range).
      AGENTS_MD_SECTION_RE = /#{Regexp.escape(AGENTS_MD_BEGIN_MARKER)}.*?#{Regexp.escape(AGENTS_MD_END_MARKER)}/m
      private_constant :AGENTS_MD_BEGIN_MARKER, :AGENTS_MD_END_MARKER, :AGENTS_MD_SECTION_RE

      # The rendered ruact section — the full AGENTS.md.tt body, begin marker
      # first line through end marker last line (the template IS the section).
      # Rendered through ERB in the generator's context so the template may
      # interpolate like any other Thor template (today it is fully static).
      def agents_md_section
        @agents_md_section ||= ERB.new(
          File.read(File.expand_path("templates/AGENTS.md.tt", __dir__)),
          trim_mode: "-"
        ).result(binding)
      end

      # Story 15.1 — append the marked ruact section to a user-authored
      # AGENTS.md, separated by exactly one blank line, preserving every
      # pre-existing byte.
      def append_agents_md_section(existing_content)
        separator = existing_content.end_with?("\n") ? "\n" : "\n\n"
        append_to_file "AGENTS.md", "#{separator}#{agents_md_section}"
      end

      # Story 15.1 — a WELL-FORMED marker pair is present (the caller matched
      # {AGENTS_MD_SECTION_RE}): skip (idempotent re-run) unless --force, which
      # replaces ONLY the content between (and including) the marker pair.
      # Bytes outside the markers are never touched.
      def refresh_or_skip_agents_md_section
        unless options[:force]
          say_status "skip", "AGENTS.md already carries the ruact section " \
                             "(re-run with --force to refresh it)", :yellow
          return
        end

        # Block form so `\`/`\1` sequences in the section are never treated as
        # backreferences by String#gsub.
        gsub_file("AGENTS.md", AGENTS_MD_SECTION_RE) { agents_md_section.chomp }
      end

      # Story 15.1 (Codex R1/R2) — the ONLY marker state the action manages:
      # exactly one begin marker, exactly one end marker, begin before end.
      # Anything else — a lone marker, end-before-begin, a stray extra marker
      # alongside a valid pair, multiple pairs — makes the section boundary
      # ambiguous, so it is handled as broken (warn + no-op) rather than
      # guessed at.
      def agents_md_markers_well_formed?(content)
        content.scan(AGENTS_MD_BEGIN_MARKER).length == 1 &&
          content.scan(AGENTS_MD_END_MARKER).length == 1 &&
          AGENTS_MD_SECTION_RE.match?(content)
      end

      # Story 15.1 (Codex R1) — SOME marker text is present but not in the one
      # well-formed shape above. The boundary is ambiguous in BOTH directions —
      # appending would duplicate content next to stray markers, and replacing
      # would have to guess the range — so the only byte-safe move is to warn
      # and leave every byte alone.
      def agents_md_markers_broken?(content)
        content.include?(AGENTS_MD_BEGIN_MARKER) || content.include?(AGENTS_MD_END_MARKER)
      end

      def warn_agents_md_broken_markers
        say_status "warn", "AGENTS.md has an incomplete ruact marker pair " \
                           "(#{AGENTS_MD_BEGIN_MARKER} … #{AGENTS_MD_END_MARKER}) — " \
                           "leaving the file untouched; restore both markers (or delete " \
                           "the partial ruact section) and re-run", :yellow
      end

      # Story 14.6 (live clean-room fix) — ruact OWNS `bin/dev`. The foreman
      # launcher is load-bearing: it boots BOTH Rails AND the Vite dev server,
      # and Vite is what writes `public/react-client-manifest.json`. Rails'
      # own `rails new` writes a `bin/dev` that starts ONLY `rails server` (no
      # Vite) — leaving that default in place makes a freshly-installed ruact
      # app 500 on its first render: Vite never runs, the manifest is never
      # written, and the boot-time manifest load leaves `Ruact.manifest` nil.
      # So unlike `Procfile.dev` (guarded), `bin/dev` is OVERWRITTEN to take
      # ownership — the same posture Story 14.3's scaffold takes over the
      # controller.
      #
      # The overwrite is skipped only when the existing `bin/dev` already drives
      # `Procfile.dev` through a process manager (our foreman launcher from a
      # prior install, or the developer's own foreman/overmind/hivemind setup).
      # That keeps re-running the generator idempotent (invariant 14.1 — no
      # churn on the second run) and never clobbers a deliberate launcher, while
      # still replacing the inert Rails default. Detection is content-based but
      # deliberately STRICTER than a bare `include?("Procfile.dev")` (Codex R1/R2):
      # neither a comment nor an `echo`/`printf` that merely names a foreman
      # command may suppress the overwrite, or the Rails-default-only-
      # `rails server` failure mode could survive. See {#foreman_launcher?}.
      def install_foreman_launcher
        bin_dev = Pathname(destination_root).join("bin/dev")

        if bin_dev.exist? && foreman_launcher?(bin_dev.read) && !options[:force]
          say_status "skip", "bin/dev already drives Procfile.dev (foreman launcher present)", :yellow
          return
        end

        template "dev.tt", "bin/dev", force: true
      end

      # Procfile process managers a foreman-style `bin/dev` may exec. A launcher
      # that INVOKES one of these against `Procfile.dev` already boots Vite (via
      # the same Procfile.dev ruact writes), so it is ruact-compatible.
      PROCFILE_RUNNERS = %w[foreman overmind hivemind node-foreman invoker].freeze
      private_constant :PROCFILE_RUNNERS

      # A line that INVOKES a known runner as its COMMAND — the runner is the
      # command word, after an optional leading `exec` / `bundle exec`. Anchoring
      # to command position (Codex R3) is what distinguishes a real launcher from
      # a mere mention: an `echo`/`printf`, an assignment like
      # `MSG="… foreman …"`, or a `command -v foreman` test never has the runner
      # in command position, and the trailing shell-token boundary `(?=\s|$)`
      # requires the runner to be a COMPLETE command word — so neither
      # `beforeman` nor `foreman-old`/`foreman.bak` is mistaken for the real
      # `foreman` (Codex R5). (A launcher prefixed with bare env assignments —
      # e.g. `PORT=3000 foreman …` — does NOT match and is simply re-owned by
      # ruact's equivalent foreman launcher; harmless, and far safer than the
      # inverse false-positive that would let the Rails-only `bin/dev` survive.)
      RUNNER_INVOCATION = Regexp.new(
        '\A\s*(?:exec\s+|bundle\s+exec\s+)*' \
        "(?:#{Regexp.union(PROCFILE_RUNNERS).source})" \
        '(?=\s|$)'
      )
      private_constant :RUNNER_INVOCATION

      # True when `content` actually invokes a Procfile runner against
      # `Procfile.dev` — some non-comment line both invokes a known runner
      # ({RUNNER_INVOCATION}) AND references `Procfile.dev`. The Rails-default
      # `bin/dev` runs only `rails server`, invokes no runner, and is correctly
      # taken over.
      def foreman_launcher?(content)
        content.each_line.any? do |line|
          # Drop any inline shell comment (` #…`) before inspecting the line, so
          # `Procfile.dev` named only in a trailing comment is not mistaken for a
          # real argument (Codex R4) — e.g. `foreman --version # …Procfile.dev`.
          code = line.strip.split(/\s+#/, 2).first.to_s
          next false if code.empty? || code.start_with?("#")

          code.match?(RUNNER_INVOCATION) && code.include?("Procfile.dev")
        end
      end

      # Story 14.6 — write a template only when the destination does not already
      # exist (unless --force), printing a skip notice otherwise. Keeps
      # create_launch_files idempotent and non-clobbering.
      def create_guarded_file(destination, template_name)
        if Pathname(destination_root).join(destination).exist? && !options[:force]
          say_status "skip", "#{destination} already exists (re-run with --force to overwrite)", :yellow
          return
        end

        template template_name, destination
      end

      # Story 14.6 — a valid, lowercase npm "name" for the generated package.json,
      # derived from the app directory. npm names must be lowercase and contain
      # only URL-safe characters; anything else collapses to a hyphen.
      # Kept in step with the `initializer.rb.tt` template's own `config.layout`
      # block, so a migrated app and a fresh one end up reading the same thing.
      # A method, not a constant, because the stylesheet list depends on the
      # app's asset pipeline (see #detected_layout_stylesheets).
      def layout_setting_snippet(variable = "config")
        return app_layout_setting_snippet(variable) if whole_app?

        <<~RUBY
          # Render ruact pages through the layout ruact ships (layouts/ruact). It links
          # the CSS your client components import, then your stylesheets below, and it
          # edits none of your layouts. To change more of its <head> than the
          # stylesheets, copy it into your app: `rails generate ruact:layout`.
          #{variable}.layout = "ruact"
          #{variable}.layout_stylesheets = #{detected_layout_stylesheets}

        RUBY
      end

      # Whole-app mode (`--app`): the document is the app's own layout, which
      # then needs the helpers the install prints (see #advise_app_layout).
      def app_layout_setting_snippet(variable)
        <<~RUBY
          # Whole-app mode: every page renders through your own layout, which needs
          # <%= ruact_head_assets %> in <head> and <%= ruact_js_assets %> next to a
          # <div id="root"></div> (rails ruact:doctor checks).
          #{variable}.layout = true

        RUBY
      end

      # The initializer exists but is not the shape we know how to edit (someone
      # rewrote it, or wrapped the configure call). Never guess at it — say what
      # to add, so the app cannot end up half-migrated in silence.
      # The lines are written with the block's OWN variable when one can be read —
      # `config.` pasted into a `{ |c| … }` block is the NameError at boot this
      # generator used to cause.
      def warn_initializer_not_injectable(content = "")
        variable = content[/Ruact\.configure\s*(?:do|\{)\s*\|(\w+)\|/, 1] || "config"
        say_status "skip", "could not find the Ruact.configure block to update", :red
        say ""
        say "  Add these lines inside `Ruact.configure` in config/initializers/ruact.rb:"
        say ""
        say "      #{variable}.layout = \"ruact\""
        say "      #{variable}.layout_stylesheets = #{detected_layout_stylesheets}"
        say ""
        say "  Without them ruact keeps using its built-in shell, which carries none"
        say "  of your stylesheets — your app's CSS will not reach a ruact-rendered page."
        say ""
      end

      # The configure block's opening line, whatever its variable is called: at
      # the start of a line (so a commented-out example above it does not match),
      # followed by nothing but whitespace or a comment (so a one-line block —
      # body and `end` on the same line — does not match and get code written
      # after its `end`, outside it), CRLF included.
      CONFIGURE_BLOCK = /^[ \t]*Ruact\.configure\s+do\s*\|(\w+)\|[ \t]*(?:#[^\r\n]*)?\r?\n/
      private_constant :CONFIGURE_BLOCK

      def app?
        options[:app]
      end

      def application_controller_includes_ruact?
        path = Pathname(destination_root).join("app/controllers/application_controller.rb")
        path.exist? && path.read.match?(Ruact::CONTROLLER_INCLUDE)
      end

      # Whole-app mode: asked for with `--app`, or already the app's state (an
      # install from before 17.0g put the include on ApplicationController).
      def whole_app?
        app? || application_controller_includes_ruact?
      end

      # `--app` over an island install: every page now renders through the
      # layout ruact ships, not the app's own — its <head>, fonts and JavaScript
      # would be gone app-wide. Said, not changed: the setting is the app's.
      def warn_whole_app_on_gem_layout
        say_status "notice", "whole-app mode on ruact's own layout (config.layout = \"ruact\")", :yellow
        say ""
        say "  Every page of the app will now render through the layout ruact ships, without"
        say "  your own layout's <head> and JavaScript. For whole-app mode you probably want"
        say "  config.layout = true in config/initializers/ruact.rb, with ruact_head_assets and"
        say "  ruact_js_assets in your layout (rails ruact:doctor checks)."
        say ""
      end

      def advise_whole_app_install
        say_status "notice", "this app is in whole-app mode (ApplicationController includes Ruact::Controller)", :yellow
        say ""
        say "  Every action with an .html.erb template renders through ruact. The install"
        say "  no longer does this by default; your app keeps it. To render only the pages"
        say "  you choose instead, remove `include Ruact::Controller` from ApplicationController"
        say "  and add it to the controllers whose pages should be ruact."
        say ""
      end

      def shadcn?
        options[:shadcn]
      end

      # Prerequisites `--shadcn` could not put in place. Non-empty means
      # show_shadcn_next_steps must not say "in place".
      def shadcn_gaps
        @shadcn_gaps ||= []
      end

      # The superset the scaffold generator narrows per resource. Loaded lazily
      # (and only under `--shadcn`) so a plain install never pays for the
      # scaffold generator's load, and so a failure to reach it degrades to the
      # literal list rather than aborting an otherwise-successful install.
      def shadcn_add_list
        require_relative "../scaffold/scaffold_shadcn_preflight"
        ScaffoldGenerator::ShadcnPreflight::ALL_SHADCN_COMPONENTS.join(" ")
      rescue StandardError
        "button input textarea switch select label badge table alert-dialog dropdown-menu"
      end

      # Adds the shadcn devDependencies and the build:css script to an existing
      # package.json. Never overwrites a key the app already has (its own
      # Tailwind version wins). The file is re-serialized with 2-space JSON
      # when something is added. An unparseable file is left alone, loudly.
      def merge_shadcn_package_json(path)
        # `create_file … force: true` would DELETE the whole file under
        # `rails destroy`; this merge has nothing to undo.
        return if behavior == :revoke

        pkg = JSON.parse(path.read.delete_prefix("\uFEFF"))
        raise JSON::ParserError, "top level is #{pkg.class}, not an object" unless pkg.is_a?(Hash)

        dev = (pkg["devDependencies"] ||= {})
        scripts = (pkg["scripts"] ||= {})
        flag_tailwind_below_v4(dev["tailwindcss"] || pkg.dig("dependencies", "tailwindcss"))
        added = SHADCN_DEV_DEPENDENCIES.reject { |name, _| dev.key?(name) || pkg.dig("dependencies", name) }
        dev.merge!(added)
        add_script = !scripts.key?("build:css")
        scripts["build:css"] = SHADCN_BUILD_CSS_SCRIPT if add_script

        if added.empty? && !add_script
          say_status "identical", "package.json (Tailwind already declared)", :blue
          return
        end

        create_file "package.json", "#{JSON.pretty_generate(pkg)}\n", force: true, verbose: false
        say_status "update", "package.json (+ #{(added.keys + (add_script ? ['build:css'] : [])).join(', ')})", :green
      rescue JSON::ParserError => e
        shadcn_gaps << "package.json could not be parsed (#{e.message.lines.first.strip}) — add " \
                       "#{SHADCN_DEV_DEPENDENCIES.keys.join(', ')} to devDependencies and a " \
                       "\"build:css\" script (#{SHADCN_BUILD_CSS_SCRIPT}) yourself"
      end

      # globals.css is written for Tailwind 4 (`@import "tailwindcss"`). An app
      # pinned to an older major keeps its version, and the setup is not in place.
      def flag_tailwind_below_v4(version)
        major = version.to_s[/\d+/]
        return if major.nil? || major.to_i >= 4

        shadcn_gaps << "package.json pins tailwindcss #{version}; app/javascript/styles/globals.css " \
                       "and shadcn's current components need Tailwind 4"
      end

      # Appends the Tailwind watch process to an existing Procfile.dev, unless a
      # process already builds globals.css. A different `css:` process, or
      # another Tailwind watcher (tailwindcss-rails' compiles its own entry into
      # the same app/assets/builds/tailwind.css), cannot be appended next to: it
      # is reported as a gap, never silently accepted. Comment lines are ignored.
      def append_shadcn_css_process(path)
        content = path.read
        code = content.lines.reject { |line| line.lstrip.start_with?("#") }

        if code.any? { |line| line.include?("app/javascript/styles/globals.css") }
          say_status "identical", "Procfile.dev (already builds globals.css)", :blue
          return
        end

        if (clash = code.find { |line| line.match?(/\A\s*css\s*:/) || line.include?("tailwind") })
          shadcn_gaps << "Procfile.dev already runs `#{clash.strip}`, which does not build " \
                         "app/javascript/styles/globals.css — replace it with: #{SHADCN_CSS_PROCESS}"
          return
        end

        separator = content.empty? || content.end_with?("\n") ? "" : "\n"
        append_to_file "Procfile.dev", "#{separator}#{SHADCN_CSS_PROCESS}\n", verbose: false
        say_status "update", "Procfile.dev (+ css process)", :green
      end

      def app_package_name
        base = File.basename(File.expand_path(destination_root))
        sanitized = base.downcase.gsub(/[^a-z0-9._-]/, "-").squeeze("-").gsub(/\A-+|-+\z/, "")
        sanitized.empty? ? "ruact-app" : sanitized
      end

      # Story 14.2 (AC7) — the earlier-layout plumbing files that must be removed
      # from the user's tree (the bootstrap entry + the per-app runtime copies).
      # Returns the relative paths that currently exist under destination_root.
      def legacy_plumbing_files
        %w[
          app/javascript/application.jsx
          app/javascript/flight-client.js
          app/javascript/ruact-router.js
        ].select { |rel| File.exist?(Pathname(destination_root).join(rel)) }
      end

      # The stubbable seam (AC#6): the literal shell-out lives here, isolated
      # so the generator spec can assert/stub it without invoking real npm or
      # hitting the network. Runs in the app root (destination_root) so it
      # picks up the app's package.json. Returns Thor's `run` result (truthy on
      # success, false on a non-zero exit) — captured inside the block so the
      # value is propagated regardless of `inside`'s return semantics.
      def run_npm_install
        result = nil
        inside(destination_root) { result = run "npm install" }
        result
      end

      # Cross-platform `npm`-on-PATH detection (AC#5). Honors PATHEXT on
      # Windows (npm ships as npm.cmd there); on POSIX the bare `npm` is
      # checked. Stubbed in specs to exercise both branches deterministically
      # without depending on the CI host having Node installed.
      def npm_on_path?
        exts = ENV.fetch("PATHEXT", "").split(File::PATH_SEPARATOR)
        exts = [""] if exts.empty?

        ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).any? do |dir|
          next false if dir.empty?

          exts.any? do |ext|
            candidate = File.join(dir, "npm#{ext}")
            File.file?(candidate) && File.executable?(candidate)
          end
        end
      end

      # Clear, actionable message (AC#5) when npm is unavailable — the written
      # files are NOT rolled back; the developer is pointed at Node or the
      # --skip-npm escape hatch. No raw Errno/NoMethodError stack trace leaks.
      def warn_npm_unavailable
        say_status "warn", "npm not found on PATH — skipping JavaScript dependency install", :yellow
        say ""
        say "  ruact wrote all of its files, but could NOT install JavaScript"
        say "  dependencies: `npm` is not available on your PATH."
        say ""
        say "  Install Node >= 20 (https://nodejs.org), then run `npm install`,"
        say "  or re-run with `--skip-npm` and install JS deps with your own"
        say "  package manager. Then start your app with `bin/dev`."
        say ""
      end

      # Reported when `npm install` ran but exited non-zero (AC#1/#3) — the
      # written files are kept; the developer is told to resolve the npm error
      # and re-run, and the post-install summary will NOT claim deps installed.
      def warn_npm_install_failed
        say_status "warn", "npm install did not complete successfully", :yellow
        say ""
        say "  ruact wrote all of its files, but `npm install` reported a failure."
        say "  Re-run `npm install` in the app root and resolve the npm error,"
        say "  then start your app with `bin/dev`."
        say ""
      end
    end
  end
end
