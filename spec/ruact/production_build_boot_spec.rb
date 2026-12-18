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
      ts = "app/javascript/.ruact/server-functions.ts"
      File.write("build-saw-server-functions.ts", File.exist?(ts) ? File.read(ts) : "MISSING")
      FileUtils.mkdir_p("public")
      File.write("public/react-client-manifest.json", "{}")
    RUBY
    FileUtils.mkdir_p(File.join(app_root, "node_modules"))
  end

  def run_in_app(env, *ruby_args)
    Open3.capture3(
      { "RAILS_ENV" => env, "SECRET_KEY_BASE" => "x" * 64, "BUNDLE_GEMFILE" => gemfile }.merge(extra_env),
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
  end

  describe "BUG-08: ruact:server_functions:generate in production" do
    it "completes without the manifest and writes the module from the production routes", :aggregate_failures do
      expect_success(rake("production", "ruact:server_functions:generate"))

      expect(File.read(module_path)).to include("createPost")
      expect(File.read(module_path)).not_to include("createDebugReset")
      expect(File).not_to exist(manifest)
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

    it "installs the JavaScript dependencies first when node_modules is missing", :aggregate_failures do
      FileUtils.rm_rf(File.join(app_root, "node_modules"))

      expect_success(rake("production", "assets:precompile"))

      expect(File).to exist(File.join(app_root, "package-lock.json"))
      expect(File.read(seen_by_build)).to include("createPost")
    end

    context "with RUACT_SKIP_BUILD" do
      let(:extra_env) { { "RUACT_SKIP_BUILD" => "1" } }

      it "leaves the client build to the app and still does not need the manifest", :aggregate_failures do
        expect_success(rake("production", "assets:precompile"))

        expect(File).not_to exist(seen_by_build)
        expect(File).to exist(File.join(app_root, "precompile-ran"))
      end
    end
  end

  describe "BUG-10: development-only routes" do
    it "leaves their server functions out of the production build", :aggregate_failures do
      expect_success(rake("development", "ruact:server_functions:generate"))
      expect(File.read(module_path)).to include("createDebugReset")

      expect_success(rake("production", "assets:precompile"))

      expect(File.read(seen_by_build)).to include("createPost")
      expect(File.read(seen_by_build)).not_to include("createDebugReset")
      expect(File.read(module_path)).not_to include("createDebugReset")
    end
  end
end
