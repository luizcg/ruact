# frozen_string_literal: true

require "json"
require "socket"
require "pathname"
require "ruact/client_build"

module Ruact
  # Runs a suite of installation health checks and prints ✓/✗ per check.
  # Extracted from the ruact:doctor Rake task for direct testability (FR27).
  class Doctor # rubocop:disable Metrics/ClassLength
    CHECKS = %i[manifest vite flight_client controller layout head_assets streaming load_async legacy_constant
                serialize_only flight_middleware].freeze
    # Built via Array#join so the gem-CI `name-propagation` guard does not
    # match these literals against itself (Story 5.1 review F4 — the doctor
    # file participates in the guard with no exclusion).
    LEGACY_CONST = %w[Rails Rsc].join
    LEGACY_GEM   = %w[rails rsc].join("_")
    LEGACY_CONSTANT_RE = /(?<![A-Za-z_])(?:#{LEGACY_CONST}|#{LEGACY_GEM})(?![A-Za-z_])/
    LEGACY_SCAN_GLOBS = ["config/initializers/**/*.rb", "app/**/*.rb"].freeze
    RENAME_DOC_URL = "https://github.com/luizcg/ruact/blob/main/CHANGELOG.md#renamed"

    # --- Story 13.1: serialize-only invariant tripwire (FR97) ---------------
    #
    # ruact EMITS React Flight (`text/x-component`) but must never DESERIALIZE
    # externally-supplied Flight into live Ruby objects — that keeps it outside
    # the React2Shell / CVE-2025-55182 class (a Flight-deserialization RCE). See
    # the ADR addendum in docs/internal/decisions/server-functions-api.md.
    #
    # The signal literals are assembled from fragments via Array#join so this
    # file does NOT itself contain the matched strings (mirrors the LEGACY_CONST
    # F4 lesson). `doctor.rb` is also excluded from the scan as defense in depth.
    # Only structural inbound-deserialization signals are used; the raw
    # `text/x-component` token is deliberately NOT a signal because the gem
    # legitimately EMITS that media type (controller.rb / server.rb) — matching
    # it would false-fail the current, invariant-holding tree.
    DESERIALIZE_SIGNALS = [
      # a `Deserializer` constant reference (FlightDeserializer, Flight::Deserializer, …);
      # matched as a substring so both the joined and namespaced forms trip it
      /#{%w[Deser ializer].join}/,
      # methods that turn inbound Flight into Ruby objects
      /\b#{%w[deserialize flight].join('_')}\b/,
      /\b#{%w[from flight].join('_')}\b/,
      /\b#{%w[parse flight].join('_')}\b/,
      /\b#{%w[decode flight].join('_')}\b/,
      # React Flight reader entry points invoked from Ruby (NOT the browser
      # runtime's own calls, which read the server's own trusted payload)
      /\b#{%w[create From].join}(?:NodeStream|ReadableStream|Fetch)\b/
    ].freeze
    DESERIALIZE_SIGNAL_RE = Regexp.union(DESERIALIZE_SIGNALS)
    # A line carrying this annotation is a deliberate, reviewed deserializer and
    # is treated as guarded (the check is a guard, not a blanket ban).
    ALLOW_FLIGHT_DESERIALIZATION = ["# ruact:allow", "flight", "deserialization"].join("-")
    # Exclude THIS file by its exact path (not basename) — its comments contain
    # the literal `Deserializer` example, so it must not match its own scan; but
    # a differently-located future file also named `doctor.rb` must still be
    # scanned (review finding R1 — basename exclusion was too broad).
    DOCTOR_FILE = File.expand_path(__FILE__)
    SERIALIZE_ONLY_DOC = "docs/internal/decisions/server-functions-api.md (serialize-only invariant, FR97)"

    # Response-transforming middleware that can mutate/recompress a streamed
    # `text/x-component` Flight body and break the wire contract (React-on-Rails
    # ops lesson). Matched by class name so the check needs no hard dependency.
    RESPONSE_TRANSFORMING_MIDDLEWARE = %w[Rack::Deflater].freeze

    # Statuses that do NOT fail the run. Anything else (including a malformed /
    # future status) is treated as a failure (review finding R1).
    SUCCESS_STATUSES = %i[pass warn].freeze

    # Story 15.3 (FR107) — version of the machine-readable `ruact:doctor --json`
    # document (see {#as_json}). This is an **EXPERIMENTAL / UNSTABLE** contract:
    # `0` signals the shape may change without a major version bump while the
    # agent-facing introspection surface is iterated. Gate any parser on it.
    # Distinct from {Ruact::ServerFunctions::Snapshot::VERSION_V2} (the internal
    # codegen bridge version) — do not conflate the two.
    SCHEMA_VERSION = 0

    # @param serialize_only_root [String] directory whose `**/*.rb` is scanned
    #   for the serialize-only tripwire. Defaults to the gem's own `lib/`;
    #   injectable so specs can point it at a fixture tree.
    def initialize(serialize_only_root: File.join(Ruact.gem_path, "lib"))
      @serialize_only_root = serialize_only_root
    end

    # Runs all checks, prints results, returns true if none FAIL.
    def self.run
      new.run
    end

    # Issue #107 — `ruact:doctor -- --json` promises the JSON document alone
    # on standard output, but the app it boots may write there first: Rails 8
    # logs to STDOUT in production, and other gems print notices. Called by
    # the doctor's first task, before `:environment` boots the app, this keeps
    # a stream on the real standard output for the document and points file
    # descriptor 1 at standard error, so whatever writes to it afterwards — a
    # logger created before or after, a child process — lands on standard
    # error. What was written before the call stays on standard output: with
    # Rake, that is what the Rakefile printed while it loaded the app's
    # configuration (`config/application.rb`, gems printing when
    # `Bundler.require` loads them). Changes the whole process.
    #
    # @param stdout [IO] the standard output to divert
    # @param stderr [IO] where everything else goes
    # @return [IO] a stream on the original standard output, for the document
    def self.divert_stdout!(stdout: STDOUT, stderr: STDERR) # rubocop:disable Style/GlobalStdStream
      stdout.flush
      document = stdout.dup
      document.sync = true
      stdout.reopen(stderr)
      document
    end

    def run
      puts "[ruact] Health check"
      computed = results
      computed.each { |status, message| puts format_result(status, message) }
      # A :warn must NOT fail the run (Story 13.1 AC3); only :pass / :warn are
      # success. An unexpected status (rendered `✗`) fails loudly rather than
      # being silently treated as a pass (review finding R1).
      passed = passed?(computed)
      puts "Run rails ruact:doctor -- --json for how to fix each failure" unless passed
      passed
    end

    # Runs every check ONCE and returns the raw result tuples, index-aligned with
    # {CHECKS}. Each tuple is `[status, message]` or `[status, message,
    # remediation]` (the optional 3rd element is a machine-readable fix string,
    # nil when the check has no cleanly separable remediation). Shared by {#run}
    # (human path) and {#as_json} (JSON path) so a check like `check_vite` — which
    # opens a socket — never runs twice. (Story 15.3)
    #
    # Issue #107 — a check that raises a StandardError is reported as failed,
    # naming the error, and the other checks still run: one check cannot stop
    # the report. Interrupts, signals and exits are not rescued.
    #
    # @return [Array<Array>] one tuple per check, in {CHECKS} order.
    def results
      CHECKS.map { |check| run_check(check) }
    end

    # @param computed [Array<Array>] result tuples (defaults to a fresh {#results} run).
    # @return [Boolean] true when NO check failed — only `:pass`/`:warn` are
    #   success (mirrors {#run}'s rule; an unexpected status fails).
    def passed?(computed = results)
      computed.all? { |status, _| SUCCESS_STATUSES.include?(status) }
    end

    # Story 15.3 (FR107) — the machine-readable `ruact:doctor --json` document.
    # Reuses the SAME {#results} tuples the human path prints (no double-run), so
    # the JSON never disagrees with the `✓/⚠/✗` output. EXPERIMENTAL shape — gate
    # parsers on `schema_version` (see {SCHEMA_VERSION}). Emits NO prose — the
    # rake task prints ONLY this document in JSON mode.
    #
    # @return [Hash] `{ "schema_version" => Integer, "status" =>
    #   "pass"|"fail", "checks" => [{ "name" =>, "status" =>, "message" =>,
    #   "remediation" => (String|nil) }] }`.
    def as_json
      computed = results
      {
        "schema_version" => SCHEMA_VERSION,
        "status" => passed?(computed) ? "pass" : "fail",
        "checks" => CHECKS.each_index.map do |i|
          status, message, remediation = computed[i]
          {
            "name" => CHECKS[i].to_s,
            "status" => status.to_s,
            "message" => message,
            "remediation" => remediation
          }
        end
      }
    end

    private

    # Issue #107 — the checks that read the client build. In production a
    # failure of theirs names the command that rebuilds it, as every failed
    # manifest result does.
    BUILD_CHECKS = %i[manifest head_assets].freeze
    private_constant :BUILD_CHECKS

    # Issue #107 — the start of the fix for a check that raised.
    CHECK_RAISED = "The check stopped on an error instead of giving a result: most likely a file it reads is " \
                   "corrupt or cannot be read (the message names the error)."
    private_constant :CHECK_RAISED

    # Each text of the result reaches the report as valid UTF-8: a check may
    # quote bytes from a file it read, which the report and JSON cannot print.
    def run_check(check)
      send(:"check_#{check}").map { |part| part.is_a?(String) ? utf8(part) : part }
    rescue StandardError => e
      check_raised_result(check, e)
    end

    # A failed result for a check that raised: the error's class and the
    # first line of its message. For a check that reads the build, the fix
    # is the rebuild (in production, in the message too); for another, what
    # the error names, then an issue if it persists.
    def check_raised_result(check, error)
      name = utf8(error.class)
      detail = utf8(error_message(error)).lines.first.to_s.strip
      message = "The #{check} check could not run (#{detail.empty? ? name : "#{name}: #{detail}"})"
      return [:fail, in_production(message), "#{CHECK_RAISED} #{REBUILD}"] if BUILD_CHECKS.include?(check)

      [:fail, message,
       "#{CHECK_RAISED} Fix or remove what it names, then run bin/rails ruact:doctor again; if it still fails, " \
       "report it at https://github.com/luizcg/ruact/issues with this output."]
    end

    # The error's message, or none when reading it raises too.
    def error_message(error)
      error.message
    rescue StandardError
      ""
    end

    # A text as valid UTF-8, for the report and the JSON document: binary
    # text, and text in an encoding Ruby cannot convert, is read as UTF-8;
    # another encoding is converted; what is left invalid becomes U+FFFD.
    def utf8(text)
      # Interpolated, not to_s: Ruby prints the object when its to_s is not a String.
      text = "#{text}" # rubocop:disable Style/RedundantInterpolation
      return text.dup.force_encoding(Encoding::UTF_8).scrub if text.encoding == Encoding::BINARY

      text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "\uFFFD").scrub
    rescue EncodingError
      text.dup.force_encoding(Encoding::UTF_8).scrub
    end

    # Story 19-3 — the manifest also says which ruact built the JavaScript; a
    # build by another one (or by one that recorded none, 0.0.21 and before)
    # fails: the page then runs another release's runtime against this server.
    #
    # Issue #106 — in production, a manifest in the dev server's shape (with
    # `_sourceFile` keys) fails: no finished production build writes one. And
    # the built bootstrap entry must be complete, the check `ruact:build` runs
    # after the build ({ClientBuild.missing_bootstrap_files}): in production
    # Vite's manifest and the entry are required; in development the dev
    # server serves the bootstrap, so only a build that is there is checked.
    #
    # Issue #107 — in production a missing manifest, or one that cannot be
    # loaded, names the production build as the fix, in the message too (the
    # text report prints only the message). The manifest is loaded the way
    # the server loads it ({ClientManifest.load}): what the server's boot
    # cannot load fails here, rather than stopping the doctor. The file is read
    # once, and that one copy is checked ({ClientManifest.parse}), so a build
    # writing it meanwhile cannot mix two documents into a pass. The dev
    # server's shape is named first, before a failure of the loader. Every
    # failure in production names `bin/rails ruact:build` in its message, the
    # line the text report prints; for a build of another ruact, after a
    # vite.config import of another installation's plugin, since a rebuild
    # alone would build with that plugin again.
    def check_manifest
      path = manifest_path
      return missing_manifest_result(path) unless Pathname(path).exist?

      raw = read_manifest(path)
      json = JSON.parse(raw)
      return development_manifest_result(path) if Rails.env.production? && development_manifest?(json)

      manifest = parse_client_manifest(raw)

      missing = ClientBuild.missing_bootstrap_files(Pathname(Rails.root), required: Rails.env.production?)
      return missing_bootstrap_files_result(missing) unless missing.empty?

      built = manifest.build_version
      return [:pass, "Manifest found at #{path} (built by ruact #{built})"] unless BuildSkew.skewed?(built)

      by = built ? "ruact #{built}" : "a ruact that did not record its version (0.0.21 or before)"
      message = "Manifest at #{path} was built by #{by}; this app runs ruact #{Ruact::VERSION}"
      [:fail, in_production(message) { skew_fix }, BuildSkew.remedy(Rails.root)]
    rescue JSON::ParserError => e
      unloadable_manifest_result(path, "is not valid JSON (#{e.message.lines.first.strip})")
    rescue Unloadable => e
      unloadable_manifest_result(path, "could not be loaded (#{e.message})")
    rescue ClientBuild::Error => e
      # Vite's manifest is not JSON: in production the command replaces the
      # generic "rebuild the assets" that `ruact:build` itself prints.
      message = Rails.env.production? ? e.message.delete_suffix(" — rebuild the assets") : e.message
      [:fail, in_production(message), REBUILD]
    end

    # Issue #107 — the command that rebuilds a production app's client.
    BUILD_COMMAND = "bin/rails ruact:build"
    private_constant :BUILD_COMMAND

    # Issue #107 — a failed manifest result's message, with the fix in it in
    # production, where the text report prints only the message: the block's
    # sentence, or the command. Elsewhere the message stays as it was.
    def in_production(message)
      return message unless Rails.env.production?

      "#{message} — #{block_given? ? yield : "run #{BUILD_COMMAND}"}"
    end

    # The build skew's fix in a sentence: the rebuild, after the vite.config
    # import of another installation's plugin when there is one
    # ({BuildSkew.remedy} says how to change it).
    def skew_fix
      imported = BuildSkew.foreign_plugin_import(Rails.root)
      return "run #{BUILD_COMMAND}" unless imported

      "#{imported[:config]} imports another ruact's Vite plugin: fix that import, then run #{BUILD_COMMAND}"
    end

    # Issue #106 — the fix for a manifest no finished production build wrote.
    REBUILD = "Rebuild the client for production: bin/rails ruact:build (assets:precompile runs it), " \
              "and fix what made the last build fail."
    private_constant :REBUILD

    # Issue #107 — the fix for a production app with no manifest at all.
    BUILD = "Build the client for production: bin/rails ruact:build (assets:precompile runs it)."
    private_constant :BUILD

    # Issue #107 — a manifest the server's loader rejects.
    class Unloadable < StandardError; end
    private_constant :Unloadable

    def read_manifest(path)
      File.read(path)
    rescue SystemCallError => e
      raise Unloadable, "#{e.class}: #{e.message}"
    end

    def parse_client_manifest(raw)
      ClientManifest.parse(raw)
    rescue StandardError => e
      raise Unloadable, "#{e.class}: #{e.message.lines.first&.strip}"
    end

    def missing_manifest_result(path)
      return [:fail, in_production("Manifest not found at #{path}"), BUILD] if Rails.env.production?

      [:fail, "Manifest not found — run vite build", "Run vite build (or bin/dev) to generate the client manifest."]
    end

    def unloadable_manifest_result(path, problem)
      if Rails.env.production?
        [:fail, in_production("Manifest at #{path} #{problem}"), REBUILD]
      else
        [:fail, "Manifest at #{path} #{problem}", "Rebuild it: run vite build (or bin/dev)."]
      end
    end

    # The dev server's manifest: some component entry still carries its
    # absolute source path under `_sourceFile`.
    def development_manifest?(json)
      json.is_a?(Hash) && json.any? { |_name, entry| entry.is_a?(Hash) && entry.key?("_sourceFile") }
    end

    def development_manifest_result(path)
      [:fail, in_production("Manifest at #{path} has the Vite dev server's shape (_sourceFile keys): " \
                            "no finished production build wrote it"),
       REBUILD]
    end

    def missing_bootstrap_files_result(missing)
      [:fail, in_production(ClientBuild.incomplete_bootstrap(missing).sub(/\A./, &:upcase)), REBUILD]
    end

    # Issue #107 — a production app serves its compiled build and never uses
    # the dev server, so in production the check passes without connecting.
    # The entry stays, so the report lists the same checks everywhere.
    def check_vite
      return [:pass, "Vite dev server not needed: a production app serves its compiled build"] if
        Rails.env.production?

      TCPSocket.new("localhost", 5173).close
      [:pass, "Vite accessible at localhost:5173"]
    rescue Errno::ECONNREFUSED, Errno::EHOSTUNREACH
      [:fail, "Vite not accessible at localhost:5173 — run npm run dev",
       "Run npm run dev (or bin/dev) to start the Vite dev server."]
    end

    # Story 18-1 — which copy of React's Flight client the browser runtime
    # uses, decided as the Vite plugin decides it (`resolveFlightClient`): the
    # app's `react-server-dom-webpack` when the app's package.json declares it
    # and Node finds it from the app (a workspace may hoist it to a parent
    # directory), otherwise the one vendored in the gem. The plugin prints the
    # same line when Vite starts. The client is built for one React minor; the
    # app's copy is checked against the app's `react`.
    def check_flight_client
      vendored = [:pass, "Flight client: react-server-dom-webpack #{vendored_flight_client_version} vendored in ruact"]
      return vendored unless app_declares?("react-server-dom-webpack")

      app_package = node_package_json("react-server-dom-webpack")
      return vendored unless app_package

      version = JSON.parse(app_package.read)["version"]
      react_package = node_package_json("react")
      react = react_package && JSON.parse(react_package.read)["version"]
      message = "Flight client: react-server-dom-webpack #{version} from the app (replaces the copy in ruact)"
      return [:pass, message] if react.nil? || minor(react) == minor(version)

      [:warn, "#{message}, but the app's react is #{react}",
       "Install the react-server-dom-webpack matching your react (npm install react-server-dom-webpack@#{react}), " \
       "or uninstall it to use the copy vendored in ruact."]
    rescue JSON::ParserError => e
      [:warn, "Flight client: a package.json under node_modules is not valid JSON (#{e.message})",
       "Reinstall it (npm install), or remove react-server-dom-webpack to use the copy vendored in ruact."]
    end

    # As the Vite plugin reads it: a non-empty entry in dependencies or
    # devDependencies; an unreadable package.json declares nothing.
    def app_declares?(name)
      manifest = Rails.root.join("package.json")
      return false unless manifest.exist?

      json = JSON.parse(manifest.read)
      [json["dependencies"], json["devDependencies"]].any? { |deps| deps.is_a?(Hash) && !deps[name].to_s.empty? }
    rescue JSON::ParserError
      false
    end

    # The first `node_modules/<name>/package.json` from Rails.root upward, the
    # way Node resolves a package.
    def node_package_json(name)
      Pathname(Rails.root).expand_path.ascend do |dir|
        candidate = dir.join("node_modules", name, "package.json")
        return candidate if candidate.exist?
      end
      nil
    end

    def minor(version)
      version.to_s.split(".").first(2).join(".")
    end

    def vendored_flight_client_version
      path = File.join(File.dirname(Ruact.vite_plugin_path), "runtime", "vendor", "react-server-dom-webpack",
                       "VERSION.json")
      JSON.parse(File.read(path))["version"]
    end

    # Story 17.0g (FR116) — reports the ADOPTION MODE instead of demanding one.
    #
    # Whole-app (`ruact:install --app`): ApplicationController includes the
    # concern, and every action with a template renders through ruact — the
    # message says how many templates that is, which is the cost `--app` hides.
    # Island (the install default): the concern is on the controllers that
    # render ruact pages. It used to FAIL every island app, because it only
    # looked at ApplicationController. With none yet, a warning: the install
    # worked; there is simply no page.
    #
    # Mechanical, like the layout checks: it reads files, it never renders.
    def check_controller
      application = Rails.root.join("app", "controllers", "application_controller.rb")
      if File.exist?(application) && File.read(application).match?(Ruact::CONTROLLER_INCLUDE)
        return [:pass, "whole-app mode: ApplicationController includes Ruact::Controller — " \
                       "#{pluralize_count(ruact_page_templates, 'template')} in app/views render through ruact"]
      end

      count = island_controllers.length
      return island_without_pages_result if count.zero?

      verb = count == 1 ? "renders" : "render"
      [:pass, "island mode: #{pluralize_count(count, 'controller')} #{verb} ruact pages (include Ruact::Controller)"]
    end

    # Controller files that include the concern themselves. Approximate by
    # design — it reads source, it does not load classes: a controller that
    # gets the concern through a base controller counts through the base.
    # `concerns/` holds modules, not controllers; only the app's ROOT
    # ApplicationController is whole-app mode (an `Admin::ApplicationController`
    # is an island base like any other).
    def island_controllers
      root = Rails.root.join("app", "controllers")
      Dir.glob(root.join("**", "*.rb").to_s).select do |file|
        next false if file == root.join("application_controller.rb").to_s
        next false if file.start_with?("#{root.join('concerns')}/")

        File.read(file).match?(Ruact::CONTROLLER_INCLUDE)
      end
    end

    # Page templates: `.html.erb` under app/views — not layouts, partials or
    # mailer views. Approximate: `ruact_pages` narrowing is not read.
    def ruact_page_templates
      Dir.glob(Rails.root.join("app", "views", "**", "*.html.erb").to_s).count do |file|
        !file.include?("/app/views/layouts/") && !File.basename(file).start_with?("_") &&
          !File.dirname(file).end_with?("_mailer")
      end
    end

    def pluralize_count(count, noun)
      "#{count} #{noun}#{'s' unless count == 1}"
    end

    def island_without_pages_result
      [:warn,
       "island mode: no controller renders ruact pages yet — add include Ruact::Controller to one, " \
       "or run rails generate ruact:scaffold",
       "The install changes no controller (island mode). A page renders through ruact when its " \
       "controller has `include Ruact::Controller`; narrow it with `ruact_pages only: %i[show]`. " \
       "`rails generate ruact:install --app` puts it on ApplicationController instead (every page)."]
    end

    # Which document a ruact page actually renders into, decided from
    # `Ruact.config.layout` and the files on disk — never by rendering.
    #
    # - `false`  → `[:shell, application.html.erb]`: ruact's built-in shell. The
    #   application layout is still read, to report a layout that is wired but
    #   switched off.
    # - a String → the app's `app/views/layouts/<name>.html.erb` when it exists
    #   (an ejected `ruact` layout included), otherwise the gem's own
    #   (`layouts/ruact`, Story 17.0b), otherwise `:missing`. The same order the
    #   view paths give Rails: the app's views first, the gem's appended last.
    #   The `layouts/` prefix Rails accepts is stripped rather than doubled.
    # - `true`   → `application.html.erb`. It cannot resolve a controller's own
    #   `layout "admin"`, and every message names the file it read so that
    #   limit stays visible.
    #
    # @return [Array(Symbol, Pathname)] `[:shell | :app | :gem | :missing, path]`
    def rendering_layout
      layout = Ruact.config.layout
      application = Rails.root.join("app", "views", "layouts", "application.html.erb")
      return [:shell, application] if layout == false
      return [File.exist?(application) ? :app : :missing, application] unless layout.is_a?(String)

      name = layout.delete_prefix("layouts/")
      app_file = Rails.root.join("app", "views", "layouts", "#{name}.html.erb")
      return [:app, app_file] if File.exist?(app_file)

      gem_file = Pathname(Ruact.views_path).join("layouts", "#{name}.html.erb")
      return [:gem, gem_file] if gem_file.exist?

      [:missing, app_file]
    end

    # Two independent halves have to line up, and BOTH are silent when wrong:
    # the layout has to call `ruact_js_assets`, and `Ruact.config.layout` has to
    # be on. Miss either and ruact renders its built-in shell — which carries no
    # stylesheet, so the app's own CSS never reaches a ruact page and nothing
    # errors. Reporting each half separately is the point: "add one line" and
    # "flip one setting" are different fixes.
    #
    # Story 17.0b — it reads the layout that RENDERS (see #rendering_layout). It
    # used to read application.html.erb always, which failed a correct fresh
    # install: that one renders through the gem's layout and leaves the app's
    # own untouched, with no React root in it.
    #
    # `Ruact::LayoutSource` is the SHARED definition of "calls the helper" —
    # the runtime and `ruact:install` read it too, so this check cannot drift
    # into disagreeing with what actually happens at render time (it did:
    # a `<%# TODO: add ruact_js_assets %>` comment used to pass here).
    def check_layout
      kind, path = rendering_layout
      return [:pass, "ruact pages render through ruact's layout (config.layout = \"#{Ruact::GEM_LAYOUT}\")"] if
        kind == :gem
      return layout_missing_result(path) unless File.exist?(path)

      missing = missing_layout_pieces(File.read(path))
      return layout_unwired_result(path, missing) unless missing.empty?
      return layout_not_opted_in_result if kind == :shell

      [:pass, "#{path.basename} owns the document (React root + ruact_js_assets, config.layout on)"]
    end

    def layout_missing_result(path)
      if Ruact.config.layout.is_a?(String)
        [:fail, "config.layout names #{path.basename}, which exists neither in your app nor in ruact",
         "Create #{path} (with <div id=\"root\"></div>, <%= ruact_js_assets %> and <%= ruact_head_assets %>), " \
         "or set config.layout = \"#{Ruact::GEM_LAYOUT}\" to use the layout ruact ships."]
      else
        [:fail, "React shell missing from #{path.basename}",
         "Create #{path}, or set config.layout = \"#{Ruact::GEM_LAYOUT}\" in config/initializers/ruact.rb " \
         "to render ruact pages through the layout ruact ships."]
      end
    end

    # Story 17.0b — the CSS half of the asset contract.
    #
    # Vite records client-component stylesheets on the bootstrap manifest entry.
    # If the build produced CSS and the layout never calls `ruact_head_assets`,
    # that CSS is served and never referenced: styling that works in development
    # and silently disappears in production.
    #
    # The decision is MECHANICAL — read the config, the manifest and the layout
    # that renders — and never an inference at render time. Layout auto-detection
    # was removed deliberately (see Ruact::Configuration#layout) and this must not
    # reintroduce it: `LayoutSource.head_wired?` runs through `without_comments`,
    # so a mention inside a comment does not read as wired.
    def check_head_assets
      entry = doctor_manifest_entry
      return head_assets_unreadable_result if entry == :unreadable

      kind, path = rendering_layout
      return head_assets_unbuilt_result(path) if entry.nil? && kind == :app && !head_wired_file?(path)

      css = Array(entry && entry["css"])
      return [:pass, "no client-component CSS in the build (nothing to link)"] if css.empty?

      return [:pass, "client-component CSS present; the built-in shell links it"] if kind == :shell
      return [:pass, "client-component CSS is linked by ruact's layout"] if kind == :gem
      return head_assets_no_layout_result(path) if kind == :missing
      return head_assets_missing_result(css.length, path) unless head_wired_file?(path)

      [:pass, "client-component CSS is linked (ruact_head_assets in #{path.basename})"]
    end

    def head_wired_file?(path)
      Ruact::LayoutSource.head_wired?(File.read(path))
    end

    # No build yet — the normal state in development with the Vite dev server,
    # which injects component CSS itself. A layout of the app's own that never
    # calls the helper passes there and loses that CSS in production, which is
    # exactly what this check exists to catch: a warning, not a pass.
    def head_assets_unbuilt_result(path)
      [:warn,
       "#{path.basename} does not call ruact_head_assets — client-component CSS will not reach production",
       "Add <%= ruact_head_assets %> as the first thing inside <head> in #{path}, above your " \
       "stylesheet_link_tag. There is no production build to check yet, so this is a warning; with " \
       "a build that emits component CSS it is a failure."]
    end

    def head_assets_no_layout_result(path)
      [:fail,
       "the build emits client-component CSS but #{path.basename} does not exist " \
       "(Ruact.config.layout points at it)",
       "Ruact.config.layout points at #{path}, which is not there. Create it (or set " \
       "config.layout = \"#{Ruact::GEM_LAYOUT}\") and add <%= ruact_head_assets %> inside its <head> — " \
       "otherwise the stylesheets Vite built for your client components are served and never referenced."]
    end

    # An unreadable manifest is NOT "nothing to link": the same file is parsed at
    # render time, where a parse error raises. Reporting :pass here would mean the
    # doctor is green on an app that 500s.
    def head_assets_unreadable_result
      [:fail,
       "public/assets/.vite/manifest.json exists but is not valid JSON — rebuild your assets",
       "Rebuild your assets (npm run build). ruact reads this file at render time, so a " \
       "truncated or corrupt manifest raises there rather than degrading."]
    end

    # The file goes in the MESSAGE, not only in the remediation: `Doctor#run`
    # prints `message` alone, so anything a reader needs in the terminal has to
    # be there. (Story 5.4 found the same asymmetry; the remediation reaches
    # `-- --json` only.)
    def head_assets_missing_result(count, path)
      [:fail,
       "the build emits #{count} client-component stylesheet(s) that nothing links " \
       "— add <%= ruact_head_assets %> to #{path.basename}",
       "Add <%= ruact_head_assets %> as the first thing inside <head> in #{path}, " \
       "ABOVE your stylesheet_link_tag so your own CSS is loaded last and wins ties " \
       "(ruact never edits your layout). " \
       "Without it that CSS is built and served but never referenced - styling that works in " \
       "development and vanishes in production."]
    end

    # The bootstrap manifest entry, or nil when there is no build to read. Kept
    # here rather than reaching into the view helper's private lookup.
    #
    # Issue #107 — only an object is an entry: one that is not (an array, a
    # number, `true`, a string), or a Vite manifest that is not an object,
    # gives nil, as no entry does, so the check reads no CSS from it instead
    # of raising and stopping the whole report. The manifest check reports
    # such an entry as incomplete ({ClientBuild.missing_bootstrap_files}).
    def doctor_manifest_entry
      manifest_path = ClientBuild.vite_manifest_path(Pathname(Rails.root))
      return nil unless File.exist?(manifest_path)

      manifest = JSON.parse(File.read(manifest_path))
      entry = manifest[Ruact.bootstrap_virtual_id] if manifest.is_a?(Hash)
      entry if entry.is_a?(Hash)
    rescue JSON::ParserError
      :unreadable
    end

    # The exact lines the layout lacks, named in the MESSAGE (`Doctor#run` prints
    # only the message; the remediation reaches `-- --json` alone).
    def missing_layout_pieces(content)
      missing = []
      missing << %(<div id="root"></div>) unless Ruact::LayoutSource.root?(content)
      missing << "<%= ruact_js_assets %>" unless Ruact::LayoutSource.wired?(content)
      missing
    end

    def layout_unwired_result(path, missing)
      [:fail, "#{path.basename} is missing #{missing.join(' and ')}",
       "Add #{missing.join(' and ')} to #{path} (the root div in <body>, the helper right after it). " \
       "#{layout_alternative(path)}Without both, ruact renders its built-in shell and your app's CSS never " \
       "reaches the page."]
    end

    # Suggesting `config.layout = "ruact"` to an app whose file IS the ejected
    # `ruact` layout would be advice to change nothing.
    def layout_alternative(path)
      return "" if path.basename.to_s == "#{Ruact::GEM_LAYOUT}.html.erb"

      "Or set config.layout = \"#{Ruact::GEM_LAYOUT}\" to use the layout ruact ships. "
    end

    def layout_not_opted_in_result
      [:warn, "layout is ready but Ruact.config.layout is false",
       "Your layout calls ruact_js_assets, but ruact is still rendering its built-in shell " \
       "(which has none of your stylesheets). Set `config.layout = true` in config/initializers/ruact.rb " \
       "to render through it, or `config.layout = \"#{Ruact::GEM_LAYOUT}\"` for the layout ruact ships."]
    end

    def check_streaming
      mode  = Ruact.streaming_mode || :buffered
      label = mode == :enabled ? "enabled" : "buffered"
      message = "streaming: #{label} (#{streaming_server_hint})"
      declaring = streaming_controllers.length
      return [:pass, message] if declaring.zero?

      # Story 19-2 (AC20) — the doctor sees no request: what it can say is
      # where a page that streams silently does not.
      [:pass, "#{message}; #{pluralize_count(declaring, 'controller')} #{declaring == 1 ? 'streams' : 'stream'} " \
              "(ruact_streaming or ActionController::Live) — behind a proxy, the app must be reached over " \
              "HTTP/1.1 (nginx: `proxy_http_version 1.1;`), or those pages are sent whole",
       PROXY_HTTP11]
    end

    # Story 19-2 (AC20) — what makes a proxy talk HTTP/1.1 to the app.
    PROXY_HTTP11 = "Behind nginx, set `proxy_http_version 1.1;` where it proxies to the app: by default it " \
                   "talks HTTP/1.0 upstream, and a page declared with ruact_streaming is then sent whole " \
                   "(the app logs it once)."
    private_constant :PROXY_HTTP11

    # Controller files that declare `ruact_streaming` or include
    # `ActionController::Live`. Reads source, as {#island_controllers} does.
    def streaming_controllers
      Dir.glob(Rails.root.join("app", "controllers", "**", "*.rb").to_s).select do |file|
        File.read(file).match?(/^\s*(ruact_streaming\b|include\s+ActionController::Live\b)/)
      end
    end

    # Story 19-1 (ADR D1) — whether `load_async` runs its query in the
    # background. It is how a page starts its queries early, so they finish
    # while the shell is sent; without an executor (a new Rails app's default)
    # it loads where it is called. A warning, not a failure: an app that never
    # calls `load_async` has nothing to fix.
    def check_load_async
      return [:pass, "load_async: Active Record is not loaded"] unless defined?(::ActiveRecord::Base)

      executor = ::ActiveRecord.async_query_executor
      return [:pass, "load_async: runs in the background (async_query_executor = #{executor.inspect})"] if executor

      [:warn,
       "load_async: runs its query where it is called — config.active_record.async_query_executor is not " \
       "set. Set it to :global_thread_pool (config/application.rb) so a page's queries start early and " \
       "finish while its shell is sent."]
    end

    # Detects host-app references to the legacy gem constant or require path
    # left over from the rename to `ruact`. Literal names are interpolated
    # from LEGACY_CONST / LEGACY_GEM so this file passes the gem-CI
    # `name-propagation` guard without an exclusion (Story 5.1 review F4).
    def check_legacy_constant
      offenses = LEGACY_SCAN_GLOBS.flat_map do |glob|
        Dir[Rails.root.join(glob)].flat_map do |file|
          File.foreach(file).with_index(1).filter_map do |line, lineno|
            next unless LEGACY_CONSTANT_RE.match?(line)

            "#{file}:#{lineno}"
          end
        end
      end
      return [:pass, "No legacy `#{LEGACY_CONST}` / `#{LEGACY_GEM}` references found"] if offenses.empty?

      [:fail,
       "Legacy `#{LEGACY_CONST}` / `#{LEGACY_GEM}` references found in #{offenses.length} location(s) " \
       "(first: #{offenses.first}). Replace `#{LEGACY_CONST}` with `Ruact` and " \
       "`require \"#{LEGACY_GEM}\"` with `require \"ruact\"` (gem renamed in v0.0.x). " \
       "See #{RENAME_DOC_URL}."]
    end

    # Story 13.1 (AC2) — fails when ruact's OWN Ruby source introduces an
    # inbound Flight-deserialization entry point that is not explicitly
    # annotated `# ruact:allow-flight-deserialization <reason>`. Passes silently
    # when none exists (the current tree). Scans `@serialize_only_root/**/*.rb`,
    # excluding this file and the generators' client-side templates.
    def check_serialize_only
      offenses = Dir[File.join(@serialize_only_root, "**", "*.rb")].flat_map do |file|
        next [] if File.expand_path(file) == DOCTOR_FILE
        next [] if file.match?(%r{/generators/.+/templates/})

        File.foreach(file).with_index(1).filter_map do |line, lineno|
          next unless DESERIALIZE_SIGNAL_RE.match?(line)
          next if line.include?(ALLOW_FLIGHT_DESERIALIZATION)

          "#{file}:#{lineno}"
        end
      end

      if offenses.empty?
        return [:pass, "Serialize-only invariant holds — no inbound Flight deserializer in ruact's Ruby source"]
      end

      [:fail,
       "Inbound Flight deserializer entry point found in #{offenses.length} location(s) " \
       "(first: #{offenses.first}). ruact is serialize-only: it may emit `text/x-component` " \
       "but must never deserialize externally-supplied Flight into live Ruby objects " \
       "(React2Shell / CVE-2025-55182 class). Remove it, or — if deliberate and reviewed — " \
       "annotate the line with `#{ALLOW_FLIGHT_DESERIALIZATION} <reason>`. See #{SERIALIZE_ONLY_DOC}."]
    end

    # Story 13.1 (AC3) — WARNS (never fails) when a response-transforming
    # middleware is mounted in the app's stack, since it may recompress/mutate a
    # streamed `text/x-component` Flight body and break the wire contract.
    def check_flight_middleware
      stack = flight_middleware_stack
      return [:pass, "No response-transforming middleware on the Flight wire path"] if stack.nil?

      present = stack.filter_map { |mw| middleware_name(mw) }
                     .select { |name| RESPONSE_TRANSFORMING_MIDDLEWARE.include?(name) }
                     .uniq
      return [:pass, "No response-transforming middleware on the Flight wire path"] if present.empty?

      [:warn,
       "#{present.join(', ')} is mounted and may transform `text/x-component` (Flight) responses, " \
       "breaking the wire contract / streaming. Exclude Flight responses from compression " \
       "(don't compress `text/x-component`) or mount it so it does not wrap the Flight routes.",
       "Exclude text/x-component from compression, or mount the middleware so it does not wrap Flight routes."]
    end

    # Returns the app middleware stack to scan, or nil when unavailable (no
    # Rails application present — e.g. the non-Rails / full-stub edge context).
    # At real `rails ruact:doctor` time the `:environment` task has booted the
    # app, so `app.middleware` is the enumerable `ActionDispatch::MiddlewareStack`.
    # Before `initialize!` it is a `Rails::Configuration::MiddlewareStackProxy`
    # (not enumerable) — skip it rather than crash on `filter_map`.
    def flight_middleware_stack
      return nil unless defined?(Rails) && Rails.respond_to?(:application)

      app = Rails.application
      return nil unless app.respond_to?(:middleware)

      stack = app.middleware
      stack.respond_to?(:each) ? stack : nil
    end

    def middleware_name(middleware)
      middleware.respond_to?(:name) ? middleware.name : middleware.to_s
    end

    def streaming_server_hint
      return "Puma"      if defined?(::Puma)
      return "Unicorn"   if defined?(::Unicorn)
      return "Passenger" if defined?(::PhusionPassenger)

      "unknown"
    end

    def manifest_path
      Ruact.config.manifest_path ||
        Rails.root.join("public", "react-client-manifest.json")
    end

    def format_result(status, message)
      case status
      when :pass then "✓ #{message}"
      when :warn then "⚠ #{message}"
      else            "✗ #{message}"
      end
    end
  end
end
