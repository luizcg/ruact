# frozen_string_literal: true

module Ruact
  # Issue #105 — the shell commands of `bin/rails ruact:build`, the client build
  # `assets:precompile` runs first. Kept out of the rake file so the choice of
  # commands is testable without running npm.
  module ClientBuild
    # The commands, in order: install the JavaScript dependencies when
    # `node_modules` is missing (a Docker build stage that ignores it) — `npm ci`
    # with a lockfile, `npm install` without — then `npm run build`, which
    # writes the bundle and `public/react-client-manifest.json`.
    #
    # @param root [Pathname] the app root.
    # @return [Array<String>]
    def self.commands(root)
      commands = []
      unless root.join("node_modules").directory?
        commands << (root.join("package-lock.json").exist? ? "npm ci" : "npm install")
      end
      commands << "npm run build"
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
