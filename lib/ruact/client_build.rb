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

    # npm's lockfile: with it the install is `npm ci`.
    NPM_LOCKFILE = "package-lock.json"

    # The lockfiles of the package managers ruact does not run. With one of
    # them and no {NPM_LOCKFILE}, the app's dependencies are that manager's.
    FOREIGN_LOCKFILES = {
      "yarn.lock" => "yarn", "pnpm-lock.yaml" => "pnpm", "bun.lockb" => "bun", "bun.lock" => "bun"
    }.freeze

    # The values of `RUACT_SKIP_BUILD` that skip the client build. Any other
    # value, `0`, `false` and an empty one included, runs it.
    SKIP_VALUES = %w[1 true].freeze

    # The commands, in order: install the JavaScript dependencies — always,
    # like jsbundling-rails: `npm ci` with a lockfile, `npm install` without —
    # then `npm run build`, which writes the bundle and the client manifest.
    #
    # `--include=dev` because the build tools (Vite, `@vitejs/plugin-react`)
    # are devDependencies, and npm leaves those out when `NODE_ENV=production`,
    # as it often is on a PaaS or in a Docker image.
    #
    # npm is the only installer ruact runs (what `ruact:install` sets up): an
    # app whose lockfile is another package manager's is an {Error}, never an
    # npm install over its tree. `package-lock.json` wins over a leftover
    # foreign lockfile.
    #
    # @param root [Pathname] the app root.
    # @return [Array<String>]
    # @raise [Error] when the app's lockfile is another package manager's.
    def self.commands(root)
      [install_command(root), "npm run build"]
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

    # What the manifest looks like on disk before the build, for
    # {.verify_manifest!} to tell whether the build wrote it: its mtime (to
    # the nanosecond where the filesystem keeps it), size and inode.
    #
    # @param path [Pathname] {.manifest_path}.
    # @return [Array(Time, Integer, Integer), nil] nil when there is none.
    def self.manifest_state(path)
      stat = path.stat
      [stat.mtime, stat.size, stat.ino]
    rescue Errno::ENOENT
      nil
    end

    # Checks, after `npm run build` exited 0, that it wrote the client
    # manifest: there, written during this build, and loadable as a server
    # loads it. A build script that does not write it (or writes it
    # elsewhere) would otherwise pass, and the server would stop at boot.
    #
    # Written during this build: there was none before, or its state
    # ({.manifest_state}) changed. An unchanged one is rejected when its mtime
    # has a sub-second part (the filesystem keeps one) or is older than the
    # second the build started; an unchanged whole-second mtime from that
    # second on is accepted, since a coarse filesystem cannot tell it from a
    # rewrite of the same size in place.
    #
    # Issue #106 — and the files of the built bootstrap entry are on disk
    # ({.missing_bootstrap_files}, the check the doctor shares).
    #
    # @param path [Pathname] {.manifest_path}.
    # @param before [Array, nil] {.manifest_state} before the build.
    # @param since [Time] when the build started.
    # @param root [Pathname] the app root, where Vite's own manifest is.
    # @return [void]
    # @raise [Error] naming what is wrong with it.
    def self.verify_manifest!(path, before:, since:, root:)
      unless path.file?
        raise Error, "`npm run build` exited 0 but wrote no client manifest at #{path} — " \
                     "the build must write it there (the vite.config.js `ruact:install` writes does)"
      end

      if before && manifest_state(path) == before && (before[0].nsec.nonzero? || before[0].to_i < since.to_i)
        raise Error, "#{path} was not written by this build (last modified #{before[0]}, " \
                     "the build started #{since}) — `npm run build` must write the client manifest there"
      end

      begin
        Ruact::ClientManifest.load(path)
      rescue StandardError => e
        raise Error, "#{path} written by the build could not be loaded (#{e.class}: #{e.message})"
      end

      missing = missing_bootstrap_files(root)
      return if missing.empty?

      raise Error, "`npm run build` exited 0 but the built bootstrap entry is incomplete: " \
                   "#{missing.join(', ')} #{missing.one? ? 'is' : 'are'} missing"
    end

    # Where Vite writes its own manifest, the file the view helper reads at
    # render time to find the bootstrap entry's script and stylesheets.
    #
    # @param root [Pathname] the app root.
    # @return [Pathname]
    def self.vite_manifest_path(root)
      root.join("public", "assets", ".vite", "manifest.json")
    end

    # Issue #106 — the files of the built bootstrap entry that are not on
    # disk: its `file` and `css`, as Vite's manifest names them under
    # `Ruact.bootstrap_virtual_id` — the ones the view helper links. One check,
    # shared by `ruact:build`'s verification ({.verify_manifest!}) and the
    # doctor's manifest check.
    #
    # Without a Vite manifest, or without the bootstrap entry in it, there is
    # no built entry to check (the development server serves the bootstrap
    # itself): none are missing.
    #
    # @param root [Pathname] the app root.
    # @return [Array<String>] each missing file, relative to the app root.
    # @raise [Error] when Vite's manifest is not valid JSON.
    def self.missing_bootstrap_files(root)
      vite_manifest = vite_manifest_path(root)
      return [] unless vite_manifest.file?

      manifest = JSON.parse(vite_manifest.read)
      entry = manifest[Ruact.bootstrap_virtual_id] if manifest.is_a?(Hash)
      return [] unless entry.is_a?(Hash)

      files = [entry["file"], *Array(entry["css"])].compact.map { |file| File.join("public", "assets", file.to_s) }
      files.reject { |file| root.join(file).file? }
    rescue JSON::ParserError => e
      raise Error, "#{vite_manifest.relative_path_from(root)} is not valid JSON " \
                   "(#{e.message.lines.first.to_s.strip}) — rebuild the assets"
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
    # @raise [Error] when the app's lockfile is another package manager's.
    def self.install_command(root)
      return "npm ci --include=dev" if root.join(NPM_LOCKFILE).exist?

      lockfile, manager = FOREIGN_LOCKFILES.find { |file, _manager| root.join(file).exist? }
      if manager
        raise Error, "the app's lockfile is #{lockfile} (#{manager}) and there is no #{NPM_LOCKFILE}: " \
                     "ruact installs the JavaScript dependencies with npm only and does not install over " \
                     "another package manager's tree; set RUACT_SKIP_BUILD=1 and build the client yourself: " \
                     "`bin/rails ruact:server_functions:generate`, then the build with #{manager}"
      end

      "npm install --include=dev"
    end
    private_class_method :install_command
  end
end
