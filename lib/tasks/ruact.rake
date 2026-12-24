# frozen_string_literal: true

require "ruact/client_build"

namespace :ruact do
  # Story 15.3 (FR107) — `--json` is passed after a `--` separator so neither
  # Rails nor Rake tries to parse it as an option: `bin/rails ruact:doctor -- --json`.
  # Everything after `--` lands in ARGV, which the task scans. A captured local
  # (not a constant) so re-loading this rakefile — e.g. specs that load it into
  # an isolated Rake::Application — does not warn about constant redefinition.
  json_mode = -> { ARGV.include?("--json") }

  # Issue #107 — the stream `ruact:doctor_mode` keeps for the JSON document.
  json_document = nil

  # Issue #107 — whether the command runs `ruact:doctor` itself: one of the
  # tasks Rake was given (`bin/rails ruact:doctor -- --json` gives
  # `ruact:doctor` alone; `--` and `--json` are not tasks). Compared without
  # its `[args]`, and without a leading `rake:` (the root scope), which Rake's
  # task lookup strips: `rake rake:ruact:doctor` runs the doctor too.
  doctor_command = lambda do
    Rake.application.top_level_tasks.any? { |name| name[/[^\[]+/].to_s.delete_prefix("rake:") == "ruact:doctor" }
  end

  # Issue #107 — runs before `:environment` boots the app. The doctor reports
  # a missing or unloadable client manifest, so its boot must not stop on one
  # (`Ruact.doctor_mode?`); a server boot never runs this task. With `--json`,
  # standard output is diverted to standard error here, so what the boot
  # writes there from now on — log lines, other gems' notices — does not
  # precede the document. What the Rakefile printed while it loaded the app's
  # configuration (`config/application.rb`, `Bundler.require`) came before any
  # task ran, and is not diverted. Effective only when the command runs
  # `ruact:doctor`: named by hand in front of another task
  # (`rake ruact:doctor_mode environment`), it changes nothing. Rake's
  # `--multitask` is not supported. No `desc` — it is not a command.
  task :doctor_mode do
    next unless doctor_command.call

    Ruact.doctor_mode = true
    if json_mode.call
      require "ruact/doctor"
      json_document = Ruact::Doctor.divert_stdout!
    end
  end

  desc "Check ruact installation and configuration (FR27). Append `-- --json` " \
       "for a machine-readable report (EXPERIMENTAL shape — gate on schema_version)."
  task doctor: ["ruact:doctor_mode", :environment] do
    require "ruact/doctor"

    if json_mode.call
      require "json"
      report = Ruact::Doctor.new.as_json
      out = json_document || $stdout
      out.puts JSON.pretty_generate(report)
      out.flush
      exit 1 unless report["status"] == "pass"
    else
      exit 1 unless Ruact::Doctor.run
    end
  end

  # Story 15.3 (FR107) — read-only introspection of the accessor/route table
  # (the SAME single source of truth codegen consumes) for headless agents & CI.
  # Side-effect-free: it does NOT write the codegen bridge or the TS module.
  # `-- --json` emits the machine-readable document; the bare task prints a
  # compact human table. Exits 1 (message on stderr) on a naming collision,
  # mirroring `ruact:server_functions:generate`.
  desc "Print the ruact accessor/route table. Append `-- --json` for a " \
       "machine-readable document (EXPERIMENTAL shape — gate on schema_version)."
  task routes: :environment do
    require "ruact/server_functions"

    begin
      Ruact::Railtie.force_routes_loaded!

      if json_mode.call
        require "json"
        puts JSON.pretty_generate(
          Ruact::ServerFunctions::Introspection.as_json(route_set: Rails.application.routes)
        )
      else
        entries = Ruact::ServerFunctions.introspect(route_set: Rails.application.routes)
        if entries.empty?
          puts "[ruact] no server-function accessors (no Ruact::Server actions or mounted queries)"
        else
          puts "[ruact] server-function accessors:"
          entries.each do |entry|
            puts format("  %-6<verb>s %-28<accessor>s %<path>s",
                        verb: entry["http_method"], accessor: entry["js_identifier"], path: entry["path"])
          end
        end
      end
    rescue Ruact::ConfigurationError, Errno::ENOENT, JSON::ParserError => e
      warn "[ruact] error: #{e.message}"
      exit 1
    end
  end

  namespace :server_functions do
    # Story 8.0a / 9.9 — manual / CI / production codegen entry point. Mirrors
    # the Railtie hook (config.to_prepare) for environments where the dev server
    # is not running (CI, deploy pipelines, container build steps).
    #
    # Story 9.9 — the route-driven (v2) codegen is the sole writer. The task
    # forces the route table to load, then writes the v2 snapshot to the REAL
    # bridge (`tmp/cache/ruact/server-functions.json`) and renders the TS module
    # (`app/javascript/.ruact/server-functions.ts`), both write-if-changed.
    #
    # Exit codes: 0 on success or no-op rewrites; 1 on
    # `Ruact::ConfigurationError` (a server-function naming collision, an
    # invalid name, or a corrupted snapshot rejected by the codegen guards).
    #
    # Issue #105 — `ruact:build_mode` runs first, before `:environment` boots
    # the app, so the task runs in production before the client manifest
    # exists: the module it writes is what the Vite build needs to produce it.
    desc "Regenerate app/javascript/.ruact/server-functions.ts from the Rails route table (Story 9.9)"
    task generate: ["ruact:build_mode", :environment] do
      require "ruact/server_functions"

      begin
        Ruact::Railtie.force_routes_loaded!
        Ruact::ServerFunctions.write_v2_snapshot!(
          route_set: Rails.application.routes, root: Rails.root, logger: Rails.logger
        )
      rescue Ruact::ConfigurationError, Errno::ENOENT, JSON::ParserError => e
        warn "[ruact] error: #{e.message}"
        exit 1
      end
    end
  end

  # Issue #105 — the switch the build tasks flip before Rails boots, so a
  # production boot under them does not require the client manifest they are
  # about to produce (`Ruact::Railtie.check_manifest!`). A Rake prerequisite,
  # not an environment variable: it exists only in the process running a build
  # task, and only once that task has been invoked. No `desc` — it is not a
  # command, and listing it under `bin/rails -T` would suggest it were.
  task :build_mode do
    Ruact.build_mode = true
  end

  # Issue #105 — the whole client build, in the order it depends on: server
  # functions from THIS environment's routes (production in a deploy), the
  # JavaScript dependencies, always installed with npm, devDependencies
  # included, then `npm run build`, which writes the bundle and the client
  # manifest — checked afterwards, so a build that exits 0 without writing it
  # (or without the bootstrap entry's files, issue #106) fails here, not at
  # the server's boot. `assets:precompile` runs it first.
  #
  # Issue #108 — shared with `ruact:test_build`, which gives it its own
  # commands, the environment they run in, its own words after a command
  # that failed, and its own account of a build that did not verify
  # (+explain+, given the last command run, or nil before any, and the
  # error). With +vite_manifest+, Vite's manifest must be written by this
  # build too ({Ruact::ClientBuild.verify_manifest!}'s +vite_before+): the
  # test build does not empty public/assets. Prints the `[ruact] error` line
  # and exits 1 on a failure.
  build_client = lambda do |commands_for, after_failure, env: {}, explain: ->(_ran, error) { error.message },
                            vite_manifest: false|
    manifest = Ruact::ClientBuild.manifest_path(Rails.root)
    before = Ruact::ClientBuild.manifest_state(manifest)
    vite_before = Ruact::ClientBuild.manifest_state(Ruact::ClientBuild.vite_manifest_path(Rails.root)) if vite_manifest
    started = Time.now
    ran = nil
    begin
      commands_for.call(Rails.root).each do |command|
        ran = command
        next if Ruact::ClientBuild.succeeded?(command, Rails.root, env)

        warn "[ruact] error: `#{command}` failed in #{Rails.root} — #{after_failure}"
        exit 1
      end
      Ruact::ClientBuild.verify_manifest!(manifest, before:, since: started, root: Rails.root, vite_before:)
    rescue Ruact::ClientBuild::Error => e
      warn "[ruact] error: #{explain.call(ran, e)}"
      exit 1
    end
    manifest
  end

  desc "Build the client for this environment: server functions from its routes, npm install, then npm run build"
  task build: ["ruact:build_mode", "ruact:server_functions:generate"] do
    build_client.call(Ruact::ClientBuild.method(:commands),
                      "the build needs Node.js and npm (in a Docker image: in the build stage)")
  end

  # Issue #108 — a test build that did not verify names the command that
  # failed, ahead of what went wrong: the build whose output is not usable,
  # or the install it would not run (another package manager's lockfile).
  # A command that exits non-zero, and the generation of the server
  # functions, name theirs in `ruact:test_build`.
  explain_test_build = lambda do |ran, error|
    step = ran ? "`#{ran}`" : "the install of the JavaScript dependencies (`npm install`)"
    "the test build failed at #{step} in #{Rails.root}: #{error.message}"
  end

  # Issue #108 — the client build of a test run, which `test:prepare` runs
  # (as `bin/rails test` does before the whole suite): the server functions
  # from the test routes, the JavaScript dependencies only when
  # `node_modules/` is absent (Ruact::ClientBuild.test_commands), then
  # `npm run build`, checked as `ruact:build` checks it. Nothing without a
  # `package.json`, or under RUACT_SKIP_BUILD=1 (or `true`), and in neither
  # case does the app boot here.
  #
  # `bin/rails test` runs `test:prepare` in the process that then runs the
  # tests, so the app has booted, and read the client manifest, before this
  # build wrote it. The task loads the manifest it built for them, and turns
  # the build mode its prerequisites set off again: what follows is a test
  # run, not a build. No `desc` — `test:prepare` runs it.
  task :test_build do
    next if Ruact::ClientBuild.skip?
    next unless Rails.root && Ruact::ClientBuild.package_json?(Rails.root)

    begin
      # The app boots first, outside the rescue below: an error of its boot
      # (an initializer, the routes) is the app's, raised as Rails shows it,
      # backtrace included.
      Rake::Task["ruact:build_mode"].invoke
      Rake::Task["environment"].invoke
      begin
        Rake::Task["ruact:server_functions:generate"].invoke
      rescue StandardError, SystemExit => e
        # The task's own failures print their `[ruact] error` line and exit 1;
        # anything else it raises is raised on, backtrace and all.
        why = e.is_a?(SystemExit) ? "the output above says why" : "the error below says why"
        warn "[ruact] error: the test build failed at `bin/rails ruact:server_functions:generate` in " \
             "#{Rails.root}: #{why}"
        raise
      end
      # The build does not empty public/assets, so Vite's manifest of an
      # earlier build may be there: it must be this build's (+vite_manifest+).
      manifest = build_client.call(Ruact::ClientBuild.method(:test_commands),
                                   "the tests need the client build; the output above says why " \
                                   "(RUACT_SKIP_BUILD=1 skips the build)",
                                   env: Ruact::ClientBuild::TEST_BUILD_ENV, explain: explain_test_build,
                                   vite_manifest: true)
    ensure
      Ruact.build_mode = false
    end
    Ruact::Railtie.load_manifest!(manifest)
  end
end

# Issue #108 — `test:prepare`, which `bin/rails test` runs before the suite
# (not before named test files), builds the client, as jsbundling-rails does.
# `define_task`, as for `assets:precompile` below: Rails' own `test:prepare`
# may be defined before or after this file.
Rake::Task.define_task("test:prepare").enhance(["ruact:test_build"])

# Issue #105 — `assets:precompile`, the build step of the Rails Dockerfile,
# builds the client first, like jsbundling-rails. `define_task` rather than
# `Rake::Task[...]`: the asset pipeline's railtie may load its tasks before or
# after this file, and either way its `precompile: :environment` lands on the
# same task. `ruact:build_mode` goes FIRST, ahead of the `:environment` the
# pipeline adds, so the boot does not ask for the manifest the build is about
# to write. RUACT_SKIP_BUILD=1 (or `true`) leaves the client build to the app
# (a separate Node stage that already ran it) and keeps only the switch; any
# other value, `0` and `false` included, runs it.
Rake::Task.define_task("assets:precompile").tap do |precompile|
  precompile.prerequisites.unshift("ruact:build_mode") unless precompile.prerequisites.include?("ruact:build_mode")
  precompile.enhance(["ruact:build"]) unless Ruact::ClientBuild.skip?
end
