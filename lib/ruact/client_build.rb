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

    # Issue #108 — the commands of the test build `test:prepare` runs: those
    # of {.commands}, without the install when `node_modules/` exists. A test
    # run comes often, and often beside a running Vite dev server: `npm ci`
    # would delete the tree under it, and any install would make every run
    # wait on npm. Whoever installed that tree, npm or another package
    # manager, the build goes on with it.
    #
    # @param root [Pathname] the app root.
    # @return [Array<String>]
    # @raise [Error] when `node_modules/` is absent and the app's lockfile is
    #   another package manager's.
    def self.test_commands(root)
      root.join("node_modules").directory? ? ["npm run build"] : commands(root)
    end

    # Issue #108 — whether the app has a `package.json`, without which there
    # is no client to build for its tests.
    #
    # @param root [Pathname] the app root.
    # @return [Boolean]
    def self.package_json?(root)
      root.join("package.json").file?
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
    # Issue #108 — given +vite_before+ ({.manifest_state} of {VITE_MANIFEST}
    # before the build), Vite's manifest must be written by this build in the
    # same sense: the test build does not empty `public/assets`, so one from
    # an earlier build, and its bootstrap entry, may still be there.
    #
    # @param path [Pathname] {.manifest_path}.
    # @param before [Array, nil] {.manifest_state} before the build.
    # @param since [Time] when the build started.
    # @param root [Pathname] the app root, where Vite's own manifest is.
    # @param vite_before [Array, nil] {.manifest_state} of {VITE_MANIFEST}
    #   before the build; nil when there was none, or it is not checked.
    # @return [void]
    # @raise [Error] naming what is wrong with it.
    def self.verify_manifest!(path, before:, since:, root:, vite_before: nil)
      unless path.file?
        raise Error, "`npm run build` exited 0 but wrote no client manifest at #{path} — " \
                     "the build must write it there (the vite.config.js `ruact:install` writes does)"
      end

      unless written_since?(path, before, since)
        raise Error, "#{path} was not written by this build (last modified #{before[0]}, " \
                     "the build started #{since}) — `npm run build` must write the client manifest there"
      end

      begin
        Ruact::ClientManifest.load(path)
      rescue StandardError => e
        raise Error, "#{path} written by the build could not be loaded (#{e.class}: #{e.message})"
      end

      unless written_since?(vite_manifest_path(root), vite_before, since)
        raise Error, "#{VITE_MANIFEST} was not written by this build (last modified #{vite_before[0]}, " \
                     "the build started #{since}) — Vite writes it with `build.manifest: true`, " \
                     "as in the vite.config.js `ruact:install` writes"
      end

      missing = missing_bootstrap_files(root, required: true)
      return if missing.empty?

      raise Error, "`npm run build` exited 0 but #{incomplete_bootstrap(missing)}"
    end

    # Whether the file at +path+ was written since +since+, given its
    # {.manifest_state} before: there was none, or its state changed. An
    # unchanged one counts as written only with a whole-second mtime from the
    # second +since+ on (a coarse filesystem cannot tell it from a rewrite of
    # the same size in place).
    def self.written_since?(path, before, since)
      !(before && manifest_state(path) == before && (before[0].nsec.nonzero? || before[0].to_i < since.to_i))
    end
    private_class_method :written_since?

    # Where Vite writes its own manifest, relative to the app root: the file
    # the view helper reads at render time to find the bootstrap entry's
    # script and stylesheets.
    VITE_MANIFEST = "public/assets/.vite/manifest.json"

    # {VITE_MANIFEST} in an app.
    #
    # @param root [Pathname] the app root.
    # @return [Pathname]
    def self.vite_manifest_path(root)
      root.join(VITE_MANIFEST)
    end

    # Issue #106 — what the built bootstrap entry lacks: each file of it not
    # on disk (its `file` and `css`, as Vite's manifest names them under
    # `Ruact.bootstrap_virtual_id` — the ones the view helper links), or,
    # before those, an entry without a `file` (an entry that is not an object
    # included). One check, shared by `ruact:build`'s verification
    # ({.verify_manifest!}) and the doctor's manifest check.
    #
    # `required` says whether a build must be there: `ruact:build` (after
    # `npm run build` exited 0) and the doctor in production require Vite's
    # manifest and the bootstrap entry in it, and name the one that is
    # missing. Without `required` (the doctor in development, where the dev
    # server serves the bootstrap itself) their absence is no build to check.
    # An entry that is there is always checked.
    #
    # @param root [Pathname] the app root.
    # @param required [Boolean] whether Vite's manifest and the entry must exist.
    # @return [Array<String>] each missing item, a file relative to the app root
    #   or the entry that names it.
    # @raise [Error] when Vite's manifest is not valid JSON.
    def self.missing_bootstrap_files(root, required:)
      found = bootstrap_entry(root)
      if found.is_a?(String) # what is missing instead of the entry
        return required ? [found] : []
      end

      entry = found.first
      file = entry["file"] if entry.is_a?(Hash)
      unless file.is_a?(String) && !file.empty?
        return ["the file of the #{Ruact.bootstrap_virtual_id} entry in #{VITE_MANIFEST}"]
      end

      files = [file, *Array(entry["css"])].map { |each| File.join("public", "assets", each.to_s) }
      files.reject { |each| root.join(each).file? }
    end

    # The bootstrap entry of Vite's manifest, whatever its value, or what is
    # missing instead: Vite's manifest, or the entry in it. Wrapped in an
    # array, so an entry that is a string is not taken for what is missing.
    def self.bootstrap_entry(root)
      path = vite_manifest_path(root)
      return VITE_MANIFEST unless path.file?

      manifest = JSON.parse(path.read)
      return [manifest[Ruact.bootstrap_virtual_id]] if manifest.is_a?(Hash) && manifest.key?(Ruact.bootstrap_virtual_id)

      "the #{Ruact.bootstrap_virtual_id} entry in #{VITE_MANIFEST}"
    rescue JSON::ParserError => e
      raise Error, "#{VITE_MANIFEST} is not valid JSON (#{e.message.lines.first.to_s.strip}) — rebuild the assets"
    end
    private_class_method :bootstrap_entry

    # Issue #106 — the sentence that names what {.missing_bootstrap_files}
    # found, for `ruact:build` and the doctor alike.
    #
    # @param missing [Array<String>] {.missing_bootstrap_files}, not empty.
    # @return [String]
    def self.incomplete_bootstrap(missing)
      sentence = "the built bootstrap entry is incomplete: #{missing.join(', ')} " \
                 "#{missing.one? ? 'is' : 'are'} missing"
      return sentence unless missing.include?(VITE_MANIFEST)

      "#{sentence} (Vite writes it with `build.manifest: true`, as in the vite.config.js `ruact:install` writes)"
    end

    # Whether `RUACT_SKIP_BUILD` asks `assets:precompile` (and, issue #108,
    # `test:prepare`) to leave the client build to the app: only `1` or
    # `true` (any case) do.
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
    # @param env [Hash{String => String}] variables added to the command's
    #   environment ({TEST_BUILD_ENV} for the test build).
    # @return [Boolean] true when the command exited 0.
    def self.succeeded?(command, root, env = {})
      system(env, command, chdir: root.to_s) == true
    end

    # Issue #108 — the environment of the test build's commands: it tells the
    # Vite plugin the build shares `public/assets` with whatever else is there
    # (Propshaft's output after `assets:precompile`), so the build does not
    # empty it. A variable, not a flag after `npm run build`: the app's own
    # `build` script receives no argument it does not expect.
    TEST_BUILD_ENV = { "RUACT_TEST_BUILD" => "1" }.freeze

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
