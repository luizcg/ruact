# frozen_string_literal: true

require "rails"

module Ruact
  class Railtie < Rails::Railtie
    initializer "ruact.load_controller" do
      require_relative "controller"
      # Story 9.1 — the v2 route-driven marker concern (`include Ruact::Server`).
      require_relative "server"
      # Story 9.4 (D8) — requiring ruact/routing installs the `ruact_queries`
      # macro into ActionDispatch::Routing::Mapper (a Mapper extension, NOT a
      # mounted route — the host's routes.rb explicitly mounts each query
      # class). Initializers all run before the routes file is loaded, so the
      # macro is in place for the first draw.
      require_relative "routing"
    end

    # Story 17.0b — make the gem's own layout (`layouts/ruact`) findable by name.
    #
    # APPEND, not prepend: the gem's views go BEHIND the app's and every
    # engine's, so an app that ejects the layout (`rails generate ruact:layout`)
    # wins by view-path order and `layouts/application` always stays the app's.
    # Shadowing the app's layout was measured and rejected (spike 2026-09-10:
    # every page loaded React and lost the app's <title>), and the prepend
    # version failed SILENTLY from this very hook — which is why the order this
    # produces is asserted by a spec that boots a real app through this Railtie
    # (spec/ruact/gem_layout_boot_spec.rb), in development and production.
    #
    # `respond_to?` mirrors Rails' own `add_view_paths`: the hook also fires for
    # controller classes that carry no view paths.
    initializer "ruact.view_paths" do
      ActiveSupport.on_load(:action_controller) do
        append_view_path(Ruact.views_path) if respond_to?(:append_view_path)
      end
    end

    # Story 17.0f (FR117) — answer the ruact router before any action runs when
    # the route it asked for is not a ruact page. See Ruact::NavigationBoundary.
    #
    # `use` appends: the middleware sits after Rack::MethodOverride when the app
    # has it, so a form's `_method=delete` is already DELETE when the verb is
    # read, and an app without it (API-shaped) does not fail to boot the way
    # `insert_after Rack::MethodOverride` would.
    #
    # Issue #149 — the live validation URL is read just before it, so the
    # boundary and the router see the function's own path. A validation that
    # reaches a controller without Ruact::Server answers 404. See
    # Ruact::ServerFunctions::LiveValidationPath.
    initializer "ruact.navigation_boundary" do |app|
      require_relative "server_functions/live_validation_path"
      app.config.middleware.use Ruact::ServerFunctions::LiveValidationPath::Middleware
      app.config.middleware.use Ruact::NavigationBoundary::Middleware
      ActiveSupport.on_load(:action_controller) { prepend Ruact::ServerFunctions::LiveValidationPath::Guard }
    end

    # Story 19-1 (ADR D1) — in development, a `load_async` that cannot run in
    # the background says so (Ruact::LoadAsyncNote). Nothing in production, and
    # nothing at all without Active Record.
    initializer "ruact.load_async_note" do
      next unless Rails.env.development?

      ActiveSupport.on_load(:active_record) do
        require_relative "load_async_note"
        ActiveRecord::Relation.prepend(Ruact::LoadAsyncNote::Relation)
      end
    end

    # Issue #143 — see Ruact::PropshaftSources.
    initializer "ruact.propshaft_sources" do
      require_relative "propshaft_sources"
      Ruact::PropshaftSources.install!
    end

    # Issue #142 — Rails 7.x draws the routes after `after_initialize`, so the
    # two writes below find none there and are skipped. This one runs when Rails
    # says the routes are loaded: at boot, and on each reload in development.
    # Rails 8 loads them on demand, which those writes already ask for.
    if config.respond_to?(:after_routes_loaded)
      config.after_routes_loaded do
        Ruact::Railtie.routes_loaded! unless Rails.application.routes_reloader.respond_to?(:execute_unless_loaded)
      end
    end

    rake_tasks { load File.expand_path("../tasks/ruact.rake", __dir__) }

    # Load the client manifest at boot (and on each code reload in development).
    # config.to_prepare runs once in production and before every code reload in
    # development, ensuring the manifest is always current without file I/O per
    # request.
    #
    # Missing manifest behaviour (AC#5, #6):
    # - development: logs a [ruact] warning; app starts normally
    # - production:  raises ManifestError; app does not start — except under
    #   one of ruact's build tasks, which write the manifest (issue #105)
    #
    # Also registers ActionView integration:
    # - ViewHelper provides __ruact_component__ in every view context
    # - ErbPreprocessorHook applies the RSC preprocessor to all ERB templates
    #   (layouts, views, partials) transparently via prepend.
    config.to_prepare do
      manifest_path = Ruact.config.manifest_path ||
                      Rails.root.join("public", "react-client-manifest.json")
      manifest_path = Pathname.new(manifest_path) unless manifest_path.respond_to?(:exist?)

      if manifest_path.exist?
        Ruact::Railtie.load_manifest!(manifest_path)
      else
        Ruact::Railtie.check_manifest!(manifest_path)
      end

      require_relative "view_helper"
      require_relative "erb_preprocessor_hook"
      ActionView::Base.include(Ruact::ViewHelper)
      ActionView::Template::Handlers::ERB.prepend(Ruact::ErbPreprocessorHook)

      # Story 9.9 — the route-driven (v2) codegen is the SOLE writer of the
      # real Rails↔Vite bridge (`tmp/cache/ruact/server-functions.json`, which
      # the Vite plugin renders into `app/javascript/.ruact/server-functions.ts`).
      # The v1 registry path was demolished in this story (epic decision #6:
      # the parallel `.next` target ceases to exist; route-driven codegen owns
      # the real file unconditionally — there are no v1 declarations possible
      # anymore).
      Ruact::Railtie.write_server_functions_snapshot!
    end

    # Detect streaming capability at boot and log the active mode (AC#1–3).
    # Also warns in development if the Vite dev server is not running (AC#4, #7).
    config.after_initialize do
      # Story 9.9 — first-boot codegen on Rails 8. Rails 7.x has not drawn the
      # routes yet at this point (issue #142), and writes from
      # `after_routes_loaded` instead. Write-if-changed makes this and the
      # `to_prepare` write idempotent — at most one real write.
      Ruact::Railtie.write_server_functions_snapshot!

      Ruact::Railtie.detect_streaming_mode!
      next unless Rails.env.development?

      Ruact::Railtie.check_vite!
    end

    # Detects the web server at boot, stores the streaming mode, and logs the result (AC#1–3).
    # Detection is constant-based (zero I/O): Puma → enabled, Unicorn/Passenger → buffered,
    # unknown → buffered (safe mode).
    def self.detect_streaming_mode!
      mode, label = if defined?(::Puma::Server)
                      [:enabled,  "Puma detected"]
                    elsif defined?(::Falcon::Server)
                      [:enabled,  "Falcon detected"]
                    elsif defined?(::Unicorn)
                      [:buffered, "Unicorn detected"]
                    elsif defined?(::PhusionPassenger)
                      [:buffered, "Passenger detected"]
                    else
                      [:buffered, "server unknown — defaulting to safe mode"]
                    end

      Ruact.streaming_mode = mode
      verb = mode == :enabled ? "enabled" : "buffered"
      Rails.logger.info "[ruact] streaming: #{verb} (#{label})"
      mode
    end

    # Checks whether the Vite dev server is accessible and warns if not (AC#4).
    # Extracted as a class method for direct testability without a full Rails app.
    def self.check_vite!
      require "socket"
      require "uri"
      uri  = URI.parse(Ruact.config.vite_dev_server)
      host = uri.host || "localhost"
      port = uri.port || 5173
      # `connect_timeout` so a blackholed/remote configured host can't stall dev
      # boot from `after_initialize` until the OS TCP timeout (matches
      # ViewHelper#vite_dev_running?).
      TCPSocket.new(host, port, connect_timeout: 1).close
    rescue Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ETIMEDOUT, SocketError
      # Broad rescue (incl. SocketError) because the host is now configurable: a
      # misconfigured/unresolvable `vite_dev_server` must downgrade to this dev
      # warning, never crash boot from `after_initialize`. `host`/`port` are
      # assigned before the connect attempt, so they are always in scope here.
      Rails.logger.warn "[ruact] Vite dev server not detected at #{host}:#{port} " \
                        "— run npm run dev for HMR"
    end

    # Story 9.9 — writes the route-driven (v2) server-functions JSON snapshot
    # to the REAL bridge (`tmp/cache/ruact/server-functions.json`) on every
    # `config.to_prepare`. The Vite plugin renders this JSON into
    # `app/javascript/.ruact/server-functions.ts`. The write is short-circuited
    # when the entries are unchanged (Story 8.0a pitfall #1 — dev mode fires
    # `to_prepare` per request; a naive rewrite would burn IOPS and churn the
    # Vite plugin's chokidar watcher).
    #
    # Cold-boot ordering (folded in from the Story 9.8 host workaround): on the
    # very first boot `to_prepare` can run BEFORE `routes.rb` is drawn, leaving
    # the route set empty so the codegen would emit zero functions. Force the
    # route table to load first via `routes_reloader.execute_unless_loaded` so
    # RouteSource/QuerySource see every route.
    #
    # The force-load is guarded: when `to_prepare` fires from INSIDE the
    # boot finisher (Rails draws routes during `initialize!`, and on Rails < 8
    # re-entering `execute_unless_loaded` there raises `FrozenError` against the
    # in-progress route set), we SKIP THE WRITE ENTIRELY rather than publish a
    # snapshot from a mid-draw/incomplete route set (which Vite could observe as
    # a transient empty/stale bridge — Codex R1). The authoritative boot write
    # is the `after_initialize` call, which always sees the fully-drawn table;
    # the dev-reload `to_prepare` then refreshes from a settled table.
    #
    # @return [Array<Hash>, nil] the exposed v2 entries, or nil if the write was
    #   skipped because routes were mid-draw.
    def self.write_server_functions_snapshot!
      return nil unless force_routes_loaded!

      Ruact::ServerFunctions.write_v2_snapshot!(
        route_set: Rails.application.routes, root: Rails.root
      )
    end

    # Rails has loaded the routes (`after_routes_loaded`, Rails 7.x): from here
    # on they can be read, and the module is written from them.
    #
    # @return [Array<Hash>, nil] as {.write_server_functions_snapshot!}
    def self.routes_loaded!
      @routes_loaded = true
      write_server_functions_snapshot!
    end

    # Idempotently force the route table to load. Returns true when the table is
    # safely loaded (so the caller may read it), false when the force re-entered
    # the boot finisher's in-progress draw (Rails < 8 raises `FrozenError`
    # there) — in which case the caller must NOT write, leaving the table to the
    # routes initializer + the later `after_initialize` write.
    #
    # @return [Boolean] true if routes are safe to read, false if mid-draw.
    def self.force_routes_loaded!
      reloader = Rails.application.routes_reloader
      unless reloader.respond_to?(:execute_unless_loaded)
        # Rails 7.x cannot be asked to load them: they are readable once it has
        # said so. A Rails without that hook (before 7.1) is read as it is.
        return @routes_loaded == true || !config.respond_to?(:after_routes_loaded)
      end

      reloader.execute_unless_loaded
      true
    rescue FrozenError
      false
    end

    # Story 19-3 — the built JavaScript is another ruact's: one error line in
    # the log, in every environment, once per process for each version the
    # build recorded (`to_prepare` runs again on every reload in development).
    # It does not stop the boot: pages without a `<Suspense>` that streams may
    # well work, and stopping was not decided.
    #
    # @param manifest [Ruact::ClientManifest]
    # @return [void]
    def self.note_build_skew!(manifest)
      Ruact::BuildSkew.note(manifest.build_version, logger: Rails.logger, level: :error)
      nil
    end

    # Loads the client manifest into {Ruact.manifest} and notes a build skew.
    #
    # Issue #105 — under a build task ({Ruact.build_mode?}) a manifest that
    # does not load (truncated by an interrupted build, say) is logged and
    # left alone: the build is about to replace it. Issue #107 — under
    # `ruact:doctor` ({Ruact.doctor_mode?}) too: the doctor reports it. Every
    # other boot, a production server above all, still raises as it always
    # has.
    #
    # @param manifest_path [Pathname]
    # @return [void]
    def self.load_manifest!(manifest_path)
      Ruact.manifest = Ruact::ClientManifest.load(manifest_path)
      note_build_skew!(Ruact.manifest)
    rescue StandardError => e
      raise unless Ruact.build_mode? || Ruact.doctor_mode?

      Ruact.manifest = nil
      reason = Ruact.build_mode? ? "a build task is running and will replace it" : DOCTOR_RUNNING
      Rails.logger.warn "[ruact] #{manifest_path} could not be loaded (#{e.class}: #{e.message}) — #{reason}"
      nil
    end

    # Issue #108 — the test boot without a manifest. Under `ruact:test_build`
    # (`test:prepare`, {Ruact.build_mode?}) the build is about to write it and
    # load it for the tests. Otherwise the log says what a test that renders a
    # component needs: the client build, not the Vite dev server.
    def self.check_test_manifest!(manifest_path)
      if Ruact.build_mode?
        Rails.logger.info "[ruact] react-client-manifest.json not found at #{manifest_path} — " \
                          "a build task is running and will write it"
      else
        Rails.logger.warn "[ruact] react-client-manifest.json not found at #{manifest_path} — " \
                          "a test that renders a component fails until the client is built: " \
                          "run `bin/rails ruact:build` (`bin/rails test` builds it before the whole suite)"
      end
    end
    private_class_method :check_test_manifest!

    # Issue #107 — what the log says when `ruact:doctor` boots without a
    # loadable manifest.
    DOCTOR_RUNNING = "ruact:doctor is running and reports it"
    private_constant :DOCTOR_RUNNING

    # Checks whether the manifest exists and either warns (dev, test) or
    # raises (prod). Extracted as a class method for direct testability
    # without a full Rails app.
    #
    # Issue #105 — in production, a build task ({Ruact.build_mode?}) is a
    # boot allowed without the manifest: it is the step that writes it.
    # Issue #107 — so is `ruact:doctor` ({Ruact.doctor_mode?}), which reports
    # it. Every other production boot, a server above all, still raises.
    def self.check_manifest!(manifest_path)
      if Rails.env.production? && Ruact.build_mode?
        Rails.logger.info "[ruact] react-client-manifest.json not found at #{manifest_path} — " \
                          "a build task is running; the server will require it at boot"
      elsif Rails.env.production? && Ruact.doctor_mode?
        Rails.logger.info "[ruact] react-client-manifest.json not found at #{manifest_path} — " \
                          "#{DOCTOR_RUNNING}; the server will require it at boot"
      elsif Rails.env.production?
        raise ManifestError,
              "react-client-manifest.json not found — run vite build before deploying"
      elsif Rails.env.test?
        check_test_manifest!(manifest_path)
      else
        Rails.logger.warn "[ruact] react-client-manifest.json not found at " \
                          "#{manifest_path} — RSC rendering will be unavailable. " \
                          "Run 'npm run build' or start the Vite dev server."
      end
    end
  end
end
