# frozen_string_literal: true

require "spec_helper"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require "fileutils"

# Issue #105 — a clean checkout builds for production with no client manifest,
# while a production SERVER boot without one still aborts.
#
# Why a subprocess: the manifest check runs in the Railtie's `to_prepare`, the
# build tasks reach it through Rails' own `:environment` task, and the order of
# the `assets:precompile` prerequisites depends on the order the railties load
# their rake tasks. Only a real app, booted by real Rake, exercises all three.
# One process per command, because a process holds one Rails.application.
#
# The app: two server functions, one of them drawn in development only
# (BUG-10), an asset pipeline stand-in that owns `assets:precompile` (Propshaft
# in a Rails 8 app), and a `build` script standing in for `vite build`: it
# records the server-functions module it was given, then writes the manifest.
RSpec.describe "a production build without a client manifest (issue #105)", :story_21_105 do
  let(:app_root) { Dir.mktmpdir("ruact_production_build") }
  let(:gem_lib) { File.expand_path("../../lib", __dir__) }
  let(:gemfile) { File.expand_path("../../Gemfile", __dir__) }
  let(:manifest) { File.join(app_root, "public/react-client-manifest.json") }
  let(:module_path) { File.join(app_root, "app/javascript/.ruact/server-functions.ts") }
  let(:seen_by_build) { File.join(app_root, "build-saw-server-functions.ts") }
  let(:extra_env) { {} }

  after { FileUtils.rm_rf(app_root) }

  def write(relative, body)
    path = File.join(app_root, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, body)
  end

  before do
    write("config/application.rb", <<~RUBY)
      require "rails"
      require "action_controller/railtie"
      require "action_view/railtie"

      # The asset pipeline loads its rake tasks before ruact's in a Rails 8 app
      # (Propshaft comes first in the Gemfile); PIPELINE_AFTER_RUACT=1 reverses it.
      define_pipeline = lambda do
        Class.new(Rails::Railtie) do
          rake_tasks do
            namespace :assets do
              task precompile: :environment do
                File.write("precompile-ran", "1")
              end
            end
          end
        end
      end
      PIPELINE = define_pipeline.call unless ENV["PIPELINE_AFTER_RUACT"]
      require "ruact"
      PIPELINE = define_pipeline.call if ENV["PIPELINE_AFTER_RUACT"]

      class BuildApp < Rails::Application
        config.root = File.expand_path("..", __dir__)
        config.eager_load = Rails.env.production?
        config.logger = Logger.new(IO::NULL)
        config.active_support.deprecation = :silence
        config.secret_key_base = "x" * 64
      end
    RUBY
    write("config/environment.rb", <<~RUBY)
      require_relative "application"
      Rails.application.initialize!
    RUBY
    write("config/routes.rb", <<~RUBY)
      Rails.application.routes.draw do
        resources :posts, only: :create
        resources :debug_resets, only: :create if Rails.env.development?
      end
    RUBY
    write("app/controllers/posts_controller.rb", <<~RUBY)
      class PostsController < ActionController::Base
        include Ruact::Server
        def create; head :ok; end
      end
    RUBY
    write("app/controllers/debug_resets_controller.rb", <<~RUBY)
      class DebugResetsController < ActionController::Base
        include Ruact::Server
        def create; head :ok; end
      end
    RUBY
    write("Rakefile", <<~RUBY)
      require_relative "config/application"
      Rails.application.load_tasks
    RUBY
    write("package.json", JSON.generate("name" => "build-app", "private" => true,
                                        "scripts" => { "build" => "ruby build.rb" }))
    write("build.rb", <<~RUBY)
      require "fileutils"
      require "json"
      ts = "app/javascript/.ruact/server-functions.ts"
      File.write("build-saw-server-functions.ts", File.exist?(ts) ? File.read(ts) : "MISSING")
      # BUILD_WRITES: where the stand-in for Vite writes the manifest, "none"
      # for a build that exits 0 and writes nothing.
      out = ENV.fetch("BUILD_WRITES", "public/react-client-manifest.json")
      unless out == "none"
        FileUtils.mkdir_p(File.dirname(out))
        File.write(out, ENV.fetch("BUILD_MANIFEST_BODY", "{}"))
      end
      # Issue #106 — BUILD_BOOTSTRAP: the files Vite's own manifest names for
      # the bootstrap entry ("file,css,..."; by default its script only, the
      # shape Vite 6 writes), "none" for a build that writes no Vite manifest;
      # BUILD_SKIPS: one of them the stand-in does not write.
      files = ENV.fetch("BUILD_BOOTSTRAP", "assets/bootstrap-abc.js")
      unless files == "none"
        file, *css = files.split(",")
        entry = { "file" => file, "isEntry" => true }
        entry["css"] = css unless css.empty?
        FileUtils.mkdir_p("public/assets/.vite")
        File.write("public/assets/.vite/manifest.json", JSON.generate("virtual:ruact/bootstrap" => entry))
        (files.split(",") - [ENV["BUILD_SKIPS"]]).each do |asset|
          FileUtils.mkdir_p(File.dirname("public/assets/\#{asset}"))
          File.write("public/assets/\#{asset}", "")
        end
      end
    RUBY
    # MANIFEST_PATH: the app configures `Ruact.config.manifest_path`.
    write("config/initializers/ruact.rb", <<~RUBY)
      if ENV["MANIFEST_PATH"]
        Ruact.configure { |config| config.manifest_path = Rails.root.join(ENV["MANIFEST_PATH"]).to_s }
      end
    RUBY
  end

  # Finding A — a build tool the `build` script needs, as a devDependency (Vite
  # and @vitejs/plugin-react are devDependencies in the package.json
  # `ruact:install` writes). A local package, so npm installs it offline.
  def use_dev_dependency_build_tool!
    write("vendor/build-tool/package.json",
          JSON.generate("name" => "build-tool", "version" => "1.0.0", "bin" => { "build-tool" => "cli.js" }))
    write("vendor/build-tool/cli.js", "#!/usr/bin/env node\nrequire('fs').writeFileSync('build-tool-ran', '1');\n")
    FileUtils.chmod(0o755, File.join(app_root, "vendor/build-tool/cli.js"))
    # And a runtime dependency (React, in a ruact app): what a production-only
    # install does install.
    write("vendor/runtime-lib/package.json", JSON.generate("name" => "runtime-lib", "version" => "1.0.0"))
    write("package.json", JSON.generate("name" => "build-app", "private" => true,
                                        "scripts" => { "build" => "build-tool && ruby build.rb" },
                                        "dependencies" => { "runtime-lib" => "file:./vendor/runtime-lib" },
                                        "devDependencies" => { "build-tool" => "file:./vendor/build-tool" }))
  end

  # Every build runs a real npm install (`npm install --include=dev` here):
  # the npm_config_* variables keep it offline and quiet.
  def run_in_app(env, *ruby_args)
    Open3.capture3(
      { "RAILS_ENV" => env, "SECRET_KEY_BASE" => "x" * 64, "BUNDLE_GEMFILE" => gemfile,
        "npm_config_audit" => "false", "npm_config_fund" => "false",
        "npm_config_update_notifier" => "false" }.merge(extra_env),
      RbConfig.ruby, "-I", gem_lib, "-rbundler/setup", *ruby_args,
      chdir: app_root
    )
  end

  def rake(env, task)
    run_in_app(env, "-e", 'require "rake"; Rake.application.run(ARGV)', task)
  end

  def server_boot(env)
    run_in_app(env, "-e", 'require "./config/environment"; puts "booted"')
  end

  def expect_success(result)
    out, err, status = result
    expect(status).to be_success, "exit #{status.exitstatus}\n#{err}\n#{out}"
    result
  end

  describe "BUG-07: a production server boot" do
    it "still aborts with Ruact::ManifestError when the manifest is missing", :aggregate_failures do
      _out, err, status = server_boot("production")

      expect(status).not_to be_success
      expect(err).to include("Ruact::ManifestError")
    end

    it "boots once the build has written the manifest" do
      expect_success(rake("production", "assets:precompile"))

      expect_success(server_boot("production"))
    end

    # Finding G1 — SECRET_KEY_BASE_DUMMY is what the Rails Dockerfile sets for
    # the build; left in an image's environment it reaches the server, and it
    # must not switch the check off.
    context "with SECRET_KEY_BASE_DUMMY=1 in the server's environment" do
      let(:extra_env) { { "SECRET_KEY_BASE_DUMMY" => "1" } }

      it "still aborts with Ruact::ManifestError", :aggregate_failures do
        _out, err, status = server_boot("production")

        expect(status).not_to be_success
        expect(err).to include("Ruact::ManifestError")
      end
    end

    # Finding D — a truncated manifest still stops the server, as before.
    it "still aborts on an unreadable manifest", :aggregate_failures do
      write("public/react-client-manifest.json", '{"truncated')

      _out, err, status = server_boot("production")

      expect(status).not_to be_success
      expect(err).to include("JSON::ParserError")
    end
  end

  # Finding G1 — the build mode is switched on by ruact's build tasks only.
  describe "the build mode outside the build tasks" do
    it "is off once the rake tasks are loaded, before any task runs" do
      out, = expect_success(run_in_app("production", "-e",
                                       'require "rake"; Rake.application.init; Rake.application.load_rakefile; ' \
                                       "puts Ruact.build_mode?.inspect"))

      expect(out.lines.last.strip).to eq("false")
    end

    %w[environment ruact:routes].each do |task|
      it "does not reach `#{task}`: it aborts with Ruact::ManifestError in production", :aggregate_failures do
        _out, err, status = rake("production", task)

        expect(status).not_to be_success
        expect(err).to include("Ruact::ManifestError")
      end
    end
  end

  describe "BUG-08: ruact:server_functions:generate in production" do
    it "completes without the manifest and writes the module from the production routes", :aggregate_failures do
      expect_success(rake("production", "ruact:server_functions:generate"))

      expect(File.read(module_path)).to include("createPost")
      expect(File.read(module_path)).not_to include("createDebugReset")
      expect(File).not_to exist(manifest)
    end
  end

  # Finding G3 — the documented standalone task.
  describe "ruact:build in production" do
    it "completes without the manifest and leaves the asset pipeline alone", :aggregate_failures do
      expect_success(rake("production", "ruact:build"))

      expect(File.read(seen_by_build)).to include("createPost")
      expect(File).to exist(manifest)
      expect(File).not_to exist(File.join(app_root, "precompile-ran"))
    end
  end

  describe "BUG-08/09: assets:precompile in production" do
    it "generates the server functions, then runs the build, then the pipeline's own precompile", :aggregate_failures do
      expect_success(rake("production", "assets:precompile"))

      expect(File.read(seen_by_build)).to include("createPost")
      expect(File).to exist(manifest)
      expect(File).to exist(File.join(app_root, "precompile-ran"))
    end

    context "when ruact's rake tasks load before the asset pipeline's" do
      let(:extra_env) { { "PIPELINE_AFTER_RUACT" => "1" } }

      it "works the same", :aggregate_failures do
        expect_success(rake("production", "assets:precompile"))

        expect(File.read(seen_by_build)).to include("createPost")
        expect(File).to exist(File.join(app_root, "precompile-ran"))
      end
    end

    # Finding D — the build is about to replace it.
    it "replaces an unreadable manifest instead of aborting on it", :aggregate_failures do
      write("public/react-client-manifest.json", '{"truncated')

      expect_success(rake("production", "assets:precompile"))

      expect(File.read(manifest)).to eq("{}")
      expect(File).to exist(File.join(app_root, "precompile-ran"))
    end

    # Finding G4 — the build's failure, unstubbed, stops the precompile.
    it "fails with the [ruact] error line when the build script fails, before the pipeline runs",
       :aggregate_failures do
      write("package.json", JSON.generate("name" => "build-app", "private" => true,
                                          "scripts" => { "build" => "ruby -e 'exit 3'" }))

      _out, err, status = rake("production", "assets:precompile")

      expect(status).not_to be_success
      expect(err).to include("[ruact] error: `npm run build` failed")
      expect(File).not_to exist(File.join(app_root, "precompile-ran"))
    end

    # Round 2, finding 2 — a build that exits 0 must also have written the
    # manifest the server will load, during this build, and readable.
    context "when the build script exits 0 without writing the manifest" do
      let(:extra_env) { { "BUILD_WRITES" => "none" } }

      it "fails with the [ruact] error line, before the pipeline runs", :aggregate_failures do
        _out, err, status = rake("production", "assets:precompile")

        expect(status).not_to be_success
        expect(err).to include("[ruact] error:").and include("react-client-manifest.json")
        expect(File).not_to exist(File.join(app_root, "precompile-ran"))
      end

      it "fails when the manifest there is an older build's, untouched by this one", :aggregate_failures do
        write("public/react-client-manifest.json", "{}")
        an_hour_ago = Time.now - 3600
        File.utime(an_hour_ago, an_hour_ago, manifest)

        _out, err, status = rake("production", "assets:precompile")

        expect(status).not_to be_success
        expect(err).to include("[ruact] error:").and include("not written by this build")
        expect(File).not_to exist(File.join(app_root, "precompile-ran"))
      end

      it "fails the standalone ruact:build too" do
        _out, err, status = rake("production", "ruact:build")

        expect([status.success?, err]).to match([false, a_string_including("[ruact] error:")])
      end
    end

    context "when the build script writes a manifest that does not load" do
      let(:extra_env) { { "BUILD_MANIFEST_BODY" => "[]" } }

      it "fails with the [ruact] error line, before the pipeline runs", :aggregate_failures do
        _out, err, status = rake("production", "assets:precompile")

        expect(status).not_to be_success
        expect(err).to include("[ruact] error:").and include("could not be loaded")
        expect(File).not_to exist(File.join(app_root, "precompile-ran"))
      end
    end

    # Issue #106 (BUG-05) — a build that exits 0 must also have written every
    # file of the bootstrap entry Vite's manifest names.
    context "when the build writes the bootstrap entry's files" do
      let(:extra_env) { { "BUILD_BOOTSTRAP" => "assets/bootstrap-abc.js,assets/bootstrap-def.css" } }

      it "succeeds" do
        expect_success(rake("production", "assets:precompile"))

        expect(File).to exist(File.join(app_root, "precompile-ran"))
      end
    end

    context "when the build exits 0 without one file of the bootstrap entry" do
      let(:extra_env) do
        { "BUILD_BOOTSTRAP" => "assets/bootstrap-abc.js,assets/bootstrap-def.css",
          "BUILD_SKIPS" => "assets/bootstrap-def.css" }
      end

      it "fails naming the missing file, before the pipeline runs", :aggregate_failures do
        _out, err, status = rake("production", "assets:precompile")

        expect(status).not_to be_success
        expect(err).to include("[ruact] error:").and include("public/assets/assets/bootstrap-def.css")
        expect(err).not_to include("bootstrap-abc.js")
        expect(File).not_to exist(File.join(app_root, "precompile-ran"))
      end

      it "fails the standalone ruact:build too" do
        _out, err, status = rake("production", "ruact:build")

        expect([status.success?, err]).to match([false, a_string_including("public/assets/assets/bootstrap-def.css")])
      end
    end

    # Review round 1 (decision) — after `npm run build` exits 0, ruact:build
    # requires Vite's manifest with the bootstrap entry.
    context "when the build exits 0 without Vite's manifest" do
      let(:extra_env) { { "BUILD_BOOTSTRAP" => "none" } }

      it "fails naming it, before the pipeline runs", :aggregate_failures do
        _out, err, status = rake("production", "assets:precompile")

        expect(status).not_to be_success
        expect(err).to include("[ruact] error:").and include("public/assets/.vite/manifest.json")
        expect(File).not_to exist(File.join(app_root, "precompile-ran"))
      end

      it "fails the standalone ruact:build too" do
        _out, err, status = rake("production", "ruact:build")

        expect([status.success?, err]).to match([false, a_string_including("public/assets/.vite/manifest.json")])
      end
    end

    context "when the app configures Ruact.config.manifest_path and the build writes it there" do
      let(:extra_env) do
        { "MANIFEST_PATH" => "public/custom/manifest.json", "BUILD_WRITES" => "public/custom/manifest.json" }
      end

      it "succeeds, and the server boots on it", :aggregate_failures do
        expect_success(rake("production", "assets:precompile"))

        expect(File).to exist(File.join(app_root, "precompile-ran"))
        expect_success(server_boot("production"))
      end
    end

    context "when the app configures Ruact.config.manifest_path and the build writes only the default path" do
      let(:extra_env) { { "MANIFEST_PATH" => "public/custom/manifest.json" } }

      it "fails, naming the configured path", :aggregate_failures do
        _out, err, status = rake("production", "assets:precompile")

        expect(status).not_to be_success
        expect(err).to include("[ruact] error:").and include("public/custom/manifest.json")
      end
    end

    # Finding A — NODE_ENV=production (a PaaS or a Docker image) makes npm
    # leave devDependencies out unless told otherwise.
    context "with NODE_ENV=production and a build tool in devDependencies" do
      let(:extra_env) { { "NODE_ENV" => "production" } }

      before do
        use_dev_dependency_build_tool!
        FileUtils.rm_rf(File.join(app_root, "node_modules"))
      end

      it "installs it with npm install when node_modules is missing", :aggregate_failures do
        expect_success(rake("production", "assets:precompile"))

        expect(File).to exist(File.join(app_root, "build-tool-ran"))
        expect(File).to exist(File.join(app_root, "package-lock.json"))
        expect(File.read(seen_by_build)).to include("createPost")
      end

      it "installs it with npm ci when there is a lockfile", :aggregate_failures do
        _out, err, status = Open3.capture3("npm", "install", "--package-lock-only", "--no-audit", "--no-fund",
                                           chdir: app_root)
        expect(status).to be_success, err

        expect_success(rake("production", "assets:precompile"))

        expect(File).to exist(File.join(app_root, "build-tool-ran"))
        expect(File).to exist(File.join(app_root, "node_modules/.package-lock.json"))
      end

      # Finding C, and the always-install decision — an interrupted install
      # leaves node_modules behind; the build installs over it.
      it "installs again over an empty node_modules (an interrupted install)", :aggregate_failures do
        FileUtils.mkdir_p(File.join(app_root, "node_modules"))

        expect_success(rake("production", "assets:precompile"))

        expect(File).to exist(File.join(app_root, "build-tool-ran"))
        expect(File).to exist(File.join(app_root, "node_modules/.package-lock.json"))
      end

      # Round 2, finding 1 — `npm ci --omit=dev` (or NODE_ENV=production npm
      # ci) finishes but leaves Vite out; the build installs again with dev.
      it "installs the devDependencies a production-only npm install left out", :aggregate_failures do
        _out, err, status = Open3.capture3({ "NODE_ENV" => "production" }, "npm", "install", "--omit=dev",
                                           "--no-audit", "--no-fund", chdir: app_root)
        expect(status).to be_success, err
        expect(File).to exist(File.join(app_root, "node_modules/.package-lock.json"))
        expect(File).not_to exist(File.join(app_root, "node_modules/build-tool"))

        expect_success(rake("production", "assets:precompile"))

        expect(File).to exist(File.join(app_root, "build-tool-ran"))
        expect(File).to exist(File.join(app_root, "precompile-ran"))
      end

      it "installs with npm ci when package-lock.json sits beside a leftover yarn.lock", :aggregate_failures do
        _out, err, status = Open3.capture3("npm", "install", "--package-lock-only", "--no-audit", "--no-fund",
                                           chdir: app_root)
        expect(status).to be_success, err
        write("yarn.lock", "# yarn lockfile v1\n")

        expect_success(rake("production", "assets:precompile"))

        expect(File).to exist(File.join(app_root, "build-tool-ran"))
        expect(File).to exist(File.join(app_root, "node_modules/.package-lock.json"))
      end

      # npm only — another package manager's tree is never installed over.
      it "fails, naming that package manager, when its lockfile has no package-lock.json beside it",
         :aggregate_failures do
        write("pnpm-lock.yaml", "lockfileVersion: '9.0'\n")
        FileUtils.mkdir_p(File.join(app_root, "node_modules"))

        _out, err, status = rake("production", "assets:precompile")

        expect(status).not_to be_success
        expect(err).to include("[ruact] error:").and include("pnpm-lock.yaml").and include("RUACT_SKIP_BUILD=1")
        expect(File).not_to exist(File.join(app_root, "package-lock.json"))
        expect(File).not_to exist(File.join(app_root, "build-tool-ran"))
        expect(File).not_to exist(File.join(app_root, "precompile-ran"))
      end
    end

    # Finding B — only 1 or true skip the client build.
    { "1" => true, "true" => true, "TRUE" => true, "0" => false, "false" => false, "" => false }
      .each do |value, skipped|
        context "with RUACT_SKIP_BUILD=#{value.inspect}" do
          let(:extra_env) { { "RUACT_SKIP_BUILD" => value } }

          it "#{skipped ? 'leaves the client build to the app' : 'runs the client build'} " \
             "and does not need the manifest", :aggregate_failures do
            expect_success(rake("production", "assets:precompile"))

            expect(File.exist?(seen_by_build)).to be(!skipped)
            expect(File).to exist(File.join(app_root, "precompile-ran"))
          end
        end
      end
  end

  describe "BUG-10: development-only routes" do
    def snapshot = File.join(app_root, "tmp/cache/ruact/server-functions.json")

    it "leaves their server functions out of the production build", :aggregate_failures do
      expect_success(rake("development", "ruact:server_functions:generate"))
      expect(File.read(module_path)).to include("createDebugReset")
      expect(File.read(snapshot)).to include("debug_resets")

      expect_success(rake("production", "assets:precompile"))

      expect(File.read(seen_by_build)).to include("createPost")
      expect(File.read(seen_by_build)).not_to include("createDebugReset")
      expect(File.read(module_path)).not_to include("createDebugReset")
      expect(File.read(snapshot)).to include("posts")
      expect(File.read(snapshot)).not_to include("debug_resets")
    end
  end
end
