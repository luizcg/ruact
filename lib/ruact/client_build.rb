# frozen_string_literal: true

module Ruact
  # Issue #105 — the shell commands of `bin/rails ruact:build`, the client build
  # `assets:precompile` runs first. Kept out of the rake file so the choice of
  # commands is testable without running npm.
  module ClientBuild
    # The file npm writes inside `node_modules` as the last step of an install
    # that finished (its "hidden lockfile", npm 7 and later). Its absence means
    # no install, or one that was interrupted: a `node_modules` directory alone
    # proves neither. Independent of what the `build` script needs.
    INSTALL_COMPLETE = "node_modules/.package-lock.json"

    # The values of `RUACT_SKIP_BUILD` that skip the client build. Any other
    # value, `0`, `false` and an empty one included, runs it.
    SKIP_VALUES = %w[1 true].freeze

    # The commands, in order: install the JavaScript dependencies when no
    # finished install is there (a Docker build stage that ignores
    # `node_modules`, or an install that was interrupted) — `npm ci` with a
    # lockfile, `npm install` without — then `npm run build`, which writes the
    # bundle and `public/react-client-manifest.json`.
    #
    # `--include=dev` because the build tools are devDependencies (Vite and
    # `@vitejs/plugin-react` in the `package.json` `ruact:install` writes), and
    # npm leaves those out when `NODE_ENV=production`, as it often is on a PaaS
    # or in a Docker image.
    #
    # @param root [Pathname] the app root.
    # @return [Array<String>]
    def self.commands(root)
      commands = []
      unless installed?(root)
        commands << (root.join("package-lock.json").exist? ? "npm ci --include=dev" : "npm install --include=dev")
      end
      commands << "npm run build"
    end

    # Whether a finished npm install is in `node_modules` ({INSTALL_COMPLETE}).
    #
    # @param root [Pathname] the app root.
    # @return [Boolean]
    def self.installed?(root)
      root.join(INSTALL_COMPLETE).file?
    end

    # Whether `RUACT_SKIP_BUILD` asks `assets:precompile` to leave the client
    # build to the app: only `1` or `true` (any case) do.
    #
    # @param value [String, nil] the variable's value.
    # @return [Boolean]
    def self.skip?(value = ENV.fetch("RUACT_SKIP_BUILD", nil))
      SKIP_VALUES.include?(value.to_s.strip.downcase)
    end

    # Runs one command from the app root and says whether it exited 0.
    #
    # @param command [String]
    # @param root [Pathname] the app root.
    # @return [Boolean] true when the command exited 0.
    def self.succeeded?(command, root)
      system(command, chdir: root.to_s) == true
    end
  end
end
