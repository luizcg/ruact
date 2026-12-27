# frozen_string_literal: true

module Ruact
  module ServerFunctions
    # Issue #149 — the URL a live validation request goes to: the server
    # function's own path plus {SUFFIX} (`POST /posts/__ruact_validate`,
    # `PATCH /posts/1/__ruact_validate`).
    #
    # A route nobody draws, on purpose. A page built with this version of ruact
    # can reach a process still running an older one during a rolling deploy;
    # sent to the function's own path, the older process would take the
    # validation for a save and run the action. Sent here, it answers 404 and
    # runs nothing.
    #
    # {Middleware}, which the Railtie installs, takes the suffix off before the
    # router sees the path and marks the request in the Rack env ({ENV_KEY}).
    # That mark, which no header or parameter can set, is what makes a request
    # a validation: {LiveValidation} answers it in place of the action, and
    # {Guard} answers 404 when the route leads to a controller that does not
    # include Ruact::Server.
    module LiveValidationPath
      # What the client appends to the function's path.
      SUFFIX = "/__ruact_validate"
      # The Rack env key {Middleware} sets on a validation request.
      ENV_KEY = "ruact.live_validation"

      # @param env [Hash] the Rack env
      # @return [Boolean] whether {Middleware} marked the request
      def self.marked?(env)
        env[ENV_KEY] == true
      end

      # @param controller [Class]
      # @return [Boolean] whether the controller answers a validation request
      def self.answers?(controller)
        return false unless defined?(Ruact::ServerFunctions::LiveValidation)

        controller.include?(Ruact::ServerFunctions::LiveValidation)
      end

      # Takes {SUFFIX} off the end of `PATH_INFO` and marks the request.
      # `SCRIPT_NAME` (a relative URL root, a mount prefix) and the query
      # string are left as they are; `/posts.json/__ruact_validate` becomes
      # `/posts.json`.
      #
      # Installed at the end of the app's middleware stack, before
      # {Ruact::NavigationBoundary::Middleware}: the router and the navigation
      # boundary see the function's own path, and everything earlier (the
      # request log, a Rack-level rate limiter) sees the URL the browser sent,
      # suffix included. Remove it with
      # `config.middleware.delete Ruact::ServerFunctions::LiveValidationPath::Middleware`:
      # validation requests then answer 404, as on an older ruact.
      class Middleware
        def initialize(app)
          @app = app
        end

        def call(env)
          path = env["PATH_INFO"]
          if path.is_a?(String) && path.end_with?(SUFFIX)
            stripped = path.delete_suffix(SUFFIX)
            env["PATH_INFO"] = stripped.empty? ? "/" : stripped
            env[ENV_KEY] = true
          end
          @app.call(env)
        end
      end

      # Prepended to ActionController::Base and ActionController::API: a
      # validation request routed to a controller without Ruact::Server (a
      # route behind a constraint, a request typed by hand) answers 404, as no
      # route would, before any callback or action runs.
      module Guard
        private

        def process_action(*)
          if LiveValidationPath.marked?(request.env) && !LiveValidationPath.answers?(self.class)
            head :not_found
            return
          end
          super
        end
      end
    end
  end
end
