# frozen_string_literal: true

require_relative "ruact/version"
require_relative "ruact/errors"
require_relative "ruact/configuration"
require_relative "ruact/serializable"
require_relative "ruact/signed_references"
require_relative "ruact/flight"
require_relative "ruact/string_distance"
require_relative "ruact/layout_source"
require_relative "ruact/component_contract"
require_relative "ruact/component_attributes"
require_relative "ruact/markers"
require_relative "ruact/request_kind"
require_relative "ruact/inline_script"
require_relative "ruact/erb_preprocessor"
require_relative "ruact/render_context"
require_relative "ruact/html_converter"
require_relative "ruact/client_manifest"
require_relative "ruact/manifest_resolver"
require_relative "ruact/build_skew"
require_relative "ruact/render_pipeline"
require_relative "ruact/deferred_render"
require_relative "ruact/cached_blocks"
require_relative "ruact/query_watch"
require_relative "ruact/declared_content"
require_relative "ruact/view_helper"
require_relative "ruact/erb_preprocessor_hook"
require_relative "ruact/server_functions"
require_relative "ruact/query"
# Story 17.0f — loaded here, not only by the Railtie initializer that installs
# it, so `config.middleware.delete Ruact::NavigationBoundary::Middleware` in
# config/application.rb can name the constant before initializers run.
require_relative "ruact/navigation_boundary"
# Railtie loads ruact/controller when inside a Rails app
require_relative "ruact/railtie" if defined?(Rails)

module Ruact
  # Story 17.0b — the name of the layout the gem ships (lib/ruact/views/layouts/
  # ruact.html.erb), and what `rails generate ruact:install` writes into
  # `config.layout`.
  GEM_LAYOUT = "ruact"

  # Story 17.0g — a real `include` of Ruact::Controller in a Ruby source line,
  # as `ruact:install` and `ruact:doctor` read it: `include Ruact::Controller`,
  # `include(Ruact::Controller)`, `include ::Ruact::Controller`, or among
  # others in one `include`. A mention in a comment does not count.
  CONTROLLER_INCLUDE = /^[ \t]*include\b[^\n#]*?(?<![\w:])(?:::)?Ruact::Controller\b/

  class << self
    attr_accessor :manifest, :streaming_mode

    # Issue #105 — set to true by the `ruact:build_mode` rake task, a
    # prerequisite of the build tasks (`ruact:server_functions:generate`,
    # `ruact:build` and `assets:precompile`), before Rails' `:environment`
    # task boots the app. See {.build_mode?}.
    #
    # @return [Boolean]
    attr_writer :build_mode

    # Issue #105 — true while this process runs one of ruact's build tasks.
    # Those tasks produce the client manifest, so a production boot in build
    # mode does not require it (`Ruact::Railtie.check_manifest!`). A server
    # boot never sets it: the flag lives in the process and is set by a Rake
    # prerequisite only, not read from the environment, so a variable left in a
    # container image cannot switch the check off.
    #
    # @return [Boolean]
    def build_mode?
      @build_mode == true
    end

    # Issue #107 — set to true by the `ruact:doctor_mode` rake task, the
    # prerequisite of `ruact:doctor`, before Rails' `:environment` task boots
    # the app, when the command runs `ruact:doctor`. See {.doctor_mode?}.
    #
    # @return [Boolean]
    attr_writer :doctor_mode

    # Issue #107 — true while this process runs `ruact:doctor`. The doctor
    # boots the app to report on it, a missing or unloadable client manifest
    # included, so its boot logs that instead of raising
    # (`Ruact::Railtie.check_manifest!` and `.load_manifest!`) and the
    # doctor's manifest check reports it. Set like {.build_mode?}: by a Rake
    # prerequisite only, never from the environment, so a server boot cannot
    # inherit it.
    #
    # @return [Boolean]
    def doctor_mode?
      @doctor_mode == true
    end

    # Story 8.4 — Absolute path to the gem's `lib/` root. Used by
    # {Ruact::ServerFunctions::BacktraceCleaner} to classify backtrace frames as
    # APP or GEM. Memoised at first call so the per-frame `start_with?` check
    # stays constant-time. Anchors on this file's directory: `lib/ruact.rb`
    # resolves to `lib/` after `expand_path("..", __dir__)`.
    #
    # @return [String] absolute path to the gem's `lib/` directory
    def gem_path
      @gem_path ||= File.expand_path("..", __dir__)
    end

    # Returns the absolute path to the Vite plugin bundled inside this gem.
    # The vite.config.js `rails generate ruact:install` writes asks for it
    # through Bundler each time Vite starts (Story 19.4) —
    # `bundle exec ruby -e "require 'ruact'; print Ruact.vite_plugin_path"` —
    # so after `bundle update ruact` the next build uses the new gem's plugin.
    #
    # @return [String] absolute path to vendor/javascript/vite-plugin-ruact/index.js
    def vite_plugin_path
      File.expand_path("../vendor/javascript/vite-plugin-ruact/index.js", __dir__)
    end

    # Story 17.0b — the directory of views the gem ships: today, the
    # `layouts/ruact` document a ruact page renders into when
    # `config.layout = "ruact"`. The Railtie APPENDS it to the controller view
    # paths, so it sits behind the app and every engine — an app's own
    # `app/views/layouts/ruact.html.erb` wins — and `rails generate ruact:layout`
    # copies from here when an app wants to own that file.
    #
    # Under `lib/` on purpose: `app/` is not packaged (see {Ruact::Packaging}).
    #
    # @return [String] absolute path to lib/ruact/views
    def views_path
      File.expand_path("ruact/views", __dir__)
    end

    # Story 14.2 (FR104) — the SINGLE source of truth for the bootstrap entry id.
    # ruact's React entry is served as the virtual module `virtual:ruact/bootstrap`
    # (by the bundled Vite plugin) instead of a `app/javascript/application.jsx`
    # file in the user's tree. Every reference point must agree on this id:
    #   - the generated `vite.config` `rollupOptions.input`
    #   - the dev `<script src>` (`/@id/__x00__virtual:ruact/bootstrap`)
    #   - the production Vite-manifest lookup key
    #   - the plugin's `resolveId`/`load` (`BOOTSTRAP_VIRTUAL_ID` in index.js)
    # `Ruact::ViewHelper#ruact_js_assets` and `templates/vite.config.js.tt` both
    # read this constant so they can never drift (the regression AC3 guards).
    #
    # @return [String] the bootstrap virtual-module id ("virtual:ruact/bootstrap")
    def bootstrap_virtual_id
      "virtual:ruact/bootstrap"
    end

    # Yields a mutable Configuration draft for block-style setup. The draft is
    # frozen and atomically swapped into `Ruact.config` when the block returns.
    # Mutating `Ruact.config` outside this block raises
    # `Ruact::ConfigurationError` (Story 7.3).
    #
    # When called a second time after boot, this method emits a `[ruact]`
    # warning advising that runtime re-configuration is unusual.
    #
    # @example
    #   Ruact.configure do |config|
    #     config.strict_serialization = true
    #   end
    # @yieldparam [Ruact::Configuration] mutable draft cloned from the current
    #   configuration (or built from defaults on first call)
    def configure
      draft = if defined?(@config) && @config
                Configuration.new(template: @config)
              else
                Configuration.new
              end

      yield draft

      warn_if_re_configuration!
      @config = draft.__send__(:seal!)
    end

    # Returns the singleton configuration instance, frozen on first access so
    # that mutation outside `Ruact.configure` always raises (Story 7.3).
    # First-access publication counts as the boot configuration, so a later
    # `Ruact.configure` call after default reads triggers the AC3 warning
    # (otherwise the warning would be silently bypassed in apps that never
    # call `Ruact.configure` at boot but reconfigure later).
    #
    # @return [Ruact::Configuration] frozen
    def config
      return @config if defined?(@config) && @config

      @config = Configuration.new.__send__(:seal!)
      @configured_at_least_once = true
      @config
    end

    private

    def warn_if_re_configuration!
      return unless @configured_at_least_once

      caller_loc = caller_locations(2, 1).first
      message = "[ruact] Ruact.configure called after boot at #{caller_loc.path}:#{caller_loc.lineno}. " \
                "Re-configuration at runtime is unusual and may indicate that configuration is being " \
                "driven by request state, environment, or feature flags rather than initializer-time invariants. " \
                "If this is intentional (e.g. test setup), ignore this warning; otherwise, consolidate " \
                "configuration into config/initializers/ruact.rb."

      if defined?(Rails) && Rails.respond_to?(:logger) && Rails.logger
        Rails.logger.warn(message)
      else
        warn(message)
      end
    ensure
      @configured_at_least_once = true
    end
  end
end
