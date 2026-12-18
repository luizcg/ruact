# frozen_string_literal: true

require "json"
require "pathname"
require "ruact/errors"
require "ruact/client_manifest"

module Ruact
  # Issue #105 — the shell commands of `bin/rails ruact:build`, the client build
  # `assets:precompile` runs first, and the checks around them. Kept out of the
  # rake file so they are testable without running npm.
  module ClientBuild
    # A client build that cannot go on: the message is the `[ruact] error`
    # line `ruact:build` prints before exiting 1.
    class Error < Ruact::Error; end

    # The file npm writes inside `node_modules` as the last step of an install
    # that finished (its "hidden lockfile", npm 7 and later). Its absence means
    # no npm install, or one that was interrupted.
    INSTALL_COMPLETE = "node_modules/.package-lock.json"

    # npm's lockfile: with it the install is `npm ci`.
    NPM_LOCKFILE = "package-lock.json"

    # The lockfiles of the package managers ruact does not run. With one of
    # them and no {NPM_LOCKFILE}, `node_modules` belongs to that manager.
    FOREIGN_LOCKFILES = {
      "yarn.lock" => "yarn", "pnpm-lock.yaml" => "pnpm", "bun.lockb" => "bun", "bun.lock" => "bun"
    }.freeze

    # The `package.json` sections that must be installed for the build: the
    # build tools (Vite, `@vitejs/plugin-react`) are devDependencies.
    # `optionalDependencies` may be absent by design, `peerDependencies` are
    # someone else's to install.
    DECLARED = %w[dependencies devDependencies].freeze

    # The values of `RUACT_SKIP_BUILD` that skip the client build. Any other
    # value, `0`, `false` and an empty one included, runs it.
    SKIP_VALUES = %w[1 true].freeze

    # The commands, in order: install the JavaScript dependencies when the
    # install is not usable ({.installed?}) — `npm ci` with a lockfile,
    # `npm install` without — then `npm run build`, which writes the bundle and
    # the client manifest.
    #
    # `--include=dev` because the build tools are devDependencies, and npm
    # leaves those out when `NODE_ENV=production`, as it often is on a PaaS or
    # in a Docker image.
    #
    # npm is the only installer ruact runs (what `ruact:install` sets up): a
    # tree another package manager installed is used as it is when complete,
    # and an incomplete one is an {Error}, never an npm install over it.
    #
    # @param root [Pathname] the app root.
    # @return [Array<String>]
    # @raise [Error] when the tree belongs to another package manager and
    #   misses a declared package, or `package.json` does not parse.
    def self.commands(root)
      commands = []
      commands << install_command(root) unless installed?(root)
      commands << "npm run build"
    end

    # Whether `node_modules` holds a usable install: every package
    # `package.json` declares ({DECLARED}) resolves to
    # `node_modules/<name>/package.json`, and, when the tree is npm's, npm
    # finished installing it ({INSTALL_COMPLETE}). The first catches a
    # production-only install (`npm ci --omit=dev`, or `NODE_ENV=production`),
    # which finishes without Vite; the second an interrupted one, whose
    # packages may be there half-written.
    #
    # @param root [Pathname] the app root.
    # @return [Boolean]
    # @raise [Error] when `package.json` does not parse.
    def self.installed?(root)
      return false unless missing_packages(root).empty?

      foreign_package_manager(root) ? true : root.join(INSTALL_COMPLETE).file?
    end

    # The packages `package.json` declares that `node_modules` does not have.
    #
    # @param root [Pathname] the app root.
    # @return [Array<String>]
    # @raise [Error] when `package.json` does not parse.
    def self.missing_packages(root)
      declared_packages(root).reject { |name| root.join("node_modules", name, "package.json").file? }
    end

    # The package manager whose lockfile is in the app root instead of npm's.
    #
    # @param root [Pathname] the app root.
    # @return [Array(String, String), nil] the lockfile and the manager, or nil
    #   when the tree is npm's.
    def self.foreign_package_manager(root)
      return nil if root.join(NPM_LOCKFILE).exist?

      FOREIGN_LOCKFILES.find { |lockfile, _manager| root.join(lockfile).exist? }
    end

    # Where the build must write the client manifest, the file a production
    # server loads at boot: `Ruact.config.manifest_path` (relative to the app
    # root) or `public/react-client-manifest.json`.
    #
    # @param root [Pathname] the app root.
    # @return [Pathname]
    def self.manifest_path(root)
      configured = Ruact.config.manifest_path
      configured ? root.join(configured.to_s) : root.join("public", "react-client-manifest.json")
    end

    # Checks, after `npm run build` exited 0, that it wrote the client
    # manifest: there, written during this build, and loadable as a server
    # loads it. A build script that does not write it (or writes it
    # elsewhere) would otherwise pass, and the server would stop at boot.
    #
    # @param path [Pathname] {.manifest_path}.
    # @param since [Time] when the build started.
    # @return [void]
    # @raise [Error] naming what is wrong with it.
    def self.verify_manifest!(path, since:)
      unless path.file?
        raise Error, "`npm run build` exited 0 but wrote no client manifest at #{path} — " \
                     "the build must write it there (the vite.config.js `ruact:install` writes does)"
      end

      # Whole seconds: some filesystems keep no finer mtime.
      if path.mtime.to_i < since.to_i
        raise Error, "#{path} was not written by this build (last modified #{path.mtime}, " \
                     "the build started #{since}) — `npm run build` must write the client manifest there"
      end

      begin
        Ruact::ClientManifest.load(path)
      rescue StandardError => e
        raise Error, "#{path} written by the build could not be loaded (#{e.class}: #{e.message})"
      end
      nil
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

    # @param root [Pathname]
    # @return [String]
    # @raise [Error] when the tree belongs to another package manager.
    def self.install_command(root)
      lockfile, manager = foreign_package_manager(root)
      if manager
        raise Error, "node_modules is missing #{missing_packages(root).join(', ')}, declared in package.json, " \
                     "and the app's lockfile is #{lockfile}: install them with #{manager} before the build. " \
                     "ruact runs only npm and does not install over another package manager's tree; " \
                     "or set RUACT_SKIP_BUILD=1 and build the client yourself"
      end

      root.join(NPM_LOCKFILE).exist? ? "npm ci --include=dev" : "npm install --include=dev"
    end
    private_class_method :install_command

    # @param root [Pathname]
    # @return [Array<String>]
    # @raise [Error] when `package.json` does not parse.
    def self.declared_packages(root)
      path = root.join("package.json")
      return [] unless path.file?

      data = JSON.parse(path.read)
      return [] unless data.is_a?(Hash)

      DECLARED.flat_map { |section| data[section].is_a?(Hash) ? data[section].keys : [] }.uniq
    rescue JSON::ParserError => e
      raise Error, "#{path} could not be read (#{e.message})"
    end
    private_class_method :declared_packages
  end
end
