# frozen_string_literal: true

require "spec_helper"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require "fileutils"

# Issue #108 — a Rails page test from a clean checkout: no client manifest, no
# built assets, no node_modules.
#
# Why a subprocess, and Rails' own `test` command: `bin/rails test` runs
# `test:prepare` through Rake in the SAME process that then loads the tests,
# so the app boots (and reads the manifest, or finds none) before the build
# writes it. A named test file skips `test:prepare`. Only the real command, on
# a real app, shows both.
#
# The app: the Getting Started Home page (a controller with
# `include Ruact::Controller`, an ERB view with `<LikeButton likes={@likes} />`)
# and the controller test Rails generates for it, a plain controller that
# renders no ruact page, and a `build` script standing in for `vite build`: it
# counts its runs and writes the client manifest with the components named in
# BUILD_COMPONENTS, Vite's manifest and the bootstrap entry's file.
RSpec.describe "a Rails test without a client manifest (issue #108)", :story_21_108 do
  let(:app_root) { Dir.mktmpdir("ruact_test_build") }
  let(:gem_lib) { File.expand_path("../../lib", __dir__) }
  let(:gemfile) { File.expand_path("../../Gemfile", __dir__) }
  let(:manifest) { File.join(app_root, "public/react-client-manifest.json") }
  let(:build_count) { File.join(app_root, "build-count") }
  let(:extra_env) { {} }

  after { FileUtils.rm_rf(app_root) }

  def write(relative, body)
    path = File.join(app_root, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, body)
  end

  before do
    FileUtils.mkdir_p(File.join(app_root, "log"))
    write("config/application.rb", <<~RUBY)
      require "rails"
      require "action_controller/railtie"
      require "action_view/railtie"
      require "rails/test_unit/railtie"
      require "ruact"

      class TestBuildApp < Rails::Application
        config.root = File.expand_path("..", __dir__)
        config.eager_load = false
        config.logger = Logger.new(File.expand_path("../log/boot.log", __dir__))
        config.active_support.deprecation = :silence
        config.secret_key_base = "x" * 64
        # As a generated app's config/environments/test.rb: an error that is not
        # an HTTP one reaches the test, instead of becoming a 500 response.
        config.action_dispatch.show_exceptions = :rescuable
      end
    RUBY
    write("config/environment.rb", <<~RUBY)
      require_relative "application"
      Rails.application.initialize!
    RUBY
    write("config/initializers/ruact.rb", <<~RUBY)
      Ruact.configure { |config| config.layout = "ruact" }
    RUBY
    write("config/routes.rb", <<~RUBY)
      Rails.application.routes.draw do
        get "home/index"
        get "plain/index"
      end
    RUBY
    write("app/controllers/home_controller.rb", <<~RUBY)
      class HomeController < ActionController::Base
        include Ruact::Controller

        def index
          @greeting = "Hello from Rails"
          @likes = 12
        end
      end
    RUBY
    write("app/views/home/index.html.erb", <<~ERB)
      <h1><%= @greeting %></h1>

      <LikeButton likes={@likes} />
    ERB
    write("app/controllers/plain_controller.rb", <<~RUBY)
      class PlainController < ActionController::Base
        def index
          render plain: "plain"
        end
      end
    RUBY
    write("Rakefile", <<~RUBY)
      require_relative "config/application"
      Rails.application.load_tasks
    RUBY
    write("bin/rails", <<~RUBY)
      APP_PATH = File.expand_path("../config/application", __dir__)
      require "rails/commands"
    RUBY
    write("test/test_helper.rb", <<~RUBY)
      ENV["RAILS_ENV"] ||= "test"
      require_relative "../config/environment"
      require "rails/test_help"
    RUBY
    write("test/controllers/home_controller_test.rb", <<~RUBY)
      require "test_helper"

      class HomeControllerTest < ActionDispatch::IntegrationTest
        test "should get index" do
          get home_index_url
          assert_response :success
        end

        test "the build mode is off while the tests run" do
          assert_equal false, Ruact.build_mode?
        end
      end
    RUBY
    write("test/controllers/plain_controller_test.rb", <<~RUBY)
      require "test_helper"

      class PlainControllerTest < ActionDispatch::IntegrationTest
        test "should get index" do
          get plain_index_url
          assert_response :success
        end
      end
    RUBY
    write("package.json", JSON.generate("name" => "test-build-app", "private" => true,
                                        "scripts" => { "build" => "ruby build.rb" }))
    write("build.rb", <<~RUBY)
      require "fileutils"
      require "json"
      File.write("build-count", (File.exist?("build-count") ? File.read("build-count").to_i : 0) + 1)
      File.write("build-env", JSON.generate("test_build" => ENV["RUACT_TEST_BUILD"], "argv" => ARGV))
      exit Integer(ENV["BUILD_EXIT"]) if ENV["BUILD_EXIT"]

      components = ENV.fetch("BUILD_COMPONENTS", "LikeButton").split(",")
      manifest = components.to_h do |name|
        [name, { "id" => "/assets/\#{name}.js", "chunks" => [], "name" => name }]
      end
      FileUtils.mkdir_p("public/assets/.vite")
      File.write("public/react-client-manifest.json", JSON.generate(manifest))
      unless ENV["BUILD_NO_VITE"]
        File.write("public/assets/.vite/manifest.json",
                   JSON.generate("virtual:ruact/bootstrap" => { "file" => "bootstrap-abc.js", "isEntry" => true }))
        File.write("public/assets/bootstrap-abc.js", "")
      end
      File.write("public/react-client-manifest.json", "{") if ENV["BUILD_BAD"] == "client"
      File.write("public/assets/.vite/manifest.json", "{") if ENV["BUILD_BAD"] == "vite"
    RUBY
  end

  # `bin/rails` as a developer runs it: no RAILS_ENV, the test command sets
  # it. The npm_config_* variables keep an install offline and quiet.
  def bin_rails(*args, env: {})
    out, err, status = Open3.capture3(
      { "BUNDLE_GEMFILE" => gemfile, "RAILS_ENV" => nil, "RACK_ENV" => nil,
        "npm_config_audit" => "false", "npm_config_fund" => "false",
        "npm_config_update_notifier" => "false" }.merge(extra_env, env),
      RbConfig.ruby, "-I", gem_lib, "-rbundler/setup", "bin/rails", *args,
      chdir: app_root
    )
    [out + err, status]
  end

  def builds
    File.exist?(build_count) ? File.read(build_count).to_i : 0
  end

  def expect_passed(result)
    output, status = result
    expect(status).to be_success, "exit #{status.exitstatus}\n#{output}"
    expect(output).to match(/\d+ runs, \d+ assertions, 0 failures, 0 errors/)
    output
  end

  describe "BUG-01/06: bin/rails test on a clean checkout" do
    it "builds the client through test:prepare, then the Home test passes", :aggregate_failures do
      expect_passed(bin_rails("test"))

      expect(builds).to eq(1)
      expect(File).to exist(manifest)
    end

    # BUG-08 — no install over a node_modules that is there, whoever installed
    # it: a yarn.lock without package-lock.json does not stop the test build.
    it "does not install when node_modules/ exists", :aggregate_failures do
      FileUtils.mkdir_p(File.join(app_root, "node_modules"))
      write("yarn.lock", "")

      expect_passed(bin_rails("test"))

      expect(builds).to eq(1)
      expect(File).not_to exist(File.join(app_root, "package-lock.json"))
    end

    it "installs the dependencies when node_modules/ is absent" do
      expect_passed(bin_rails("test"))

      expect(File).to exist(File.join(app_root, "package-lock.json"))
    end
  end

  # BUG-07 — the boot loaded an older build's manifest, without the component
  # the page now uses; the test build replaces it before the tests run.
  describe "BUG-07: a component added since the last build" do
    it "is in the manifest the tests use", :aggregate_failures do
      write("public/react-client-manifest.json",
            JSON.generate("Other" => { "id" => "/assets/Other.js", "chunks" => [], "name" => "Other" }))

      expect_passed(bin_rails("test"))

      expect(JSON.parse(File.read(manifest))).to have_key("LikeButton")
    end
  end

  describe "BUG-03/04: a single test file without a client manifest" do
    it "fails naming the manifest path and bin/rails ruact:build", :aggregate_failures do
      output, status = bin_rails("test", "test/controllers/home_controller_test.rb")

      expect(status).not_to be_success
      expect(output).to include("Ruact::ManifestError")
      expect(output).to include(manifest).and include("bin/rails ruact:build")
      expect(output).not_to include("NoMethodError")
      expect(builds).to eq(0)
    end
  end

  describe "BUG-02: a single test file after bin/rails ruact:build" do
    it "passes" do
      output, status = bin_rails("ruact:build")
      expect(status).to be_success, output

      expect_passed(bin_rails("test", "test/controllers/home_controller_test.rb"))
    end
  end

  describe "BUG-09: RUACT_SKIP_BUILD" do
    { "1" => true, "true" => true, "0" => false }.each do |value, skipped|
      context "with RUACT_SKIP_BUILD=#{value}" do
        let(:extra_env) { { "RUACT_SKIP_BUILD" => value } }

        it skipped ? "does not build the client" : "builds the client" do
          bin_rails("test")

          expect(builds).to eq(skipped ? 0 : 1)
        end
      end
    end

    # BUG-05 — a suite without Node that renders no ruact page.
    context "with RUACT_SKIP_BUILD=1 and a run that renders no ruact page" do
      let(:extra_env) { { "RUACT_SKIP_BUILD" => "1" } }

      it "passes without a manifest", :aggregate_failures do
        FileUtils.rm_f(File.join(app_root, "test/controllers/home_controller_test.rb"))

        expect_passed(bin_rails("test"))

        expect(File).not_to exist(manifest)
      end
    end
  end

  describe "BUG-10: an app without package.json" do
    it "does not build the client", :aggregate_failures do
      FileUtils.rm_f(File.join(app_root, "package.json"))
      FileUtils.rm_f(File.join(app_root, "test/controllers/home_controller_test.rb"))

      expect_passed(bin_rails("test"))

      expect(builds).to eq(0)
      expect(File).not_to exist(manifest)
    end
  end

  describe "BUG-11: a failed test build" do
    let(:extra_env) { { "BUILD_EXIT" => "3" } }

    it "exits non-zero naming the failing command, before any test runs", :aggregate_failures do
      output, status = bin_rails("test")

      expect(status).not_to be_success
      expect(output).to include("[ruact] error: `npm run build` failed")
      expect(output).not_to match(/\d+ runs, /)
    end
  end

  # Every failure of the test build names its command, the ones found when
  # the build is checked after `npm run build` exited 0 included.
  describe "BUG-11: a test build that does not verify" do
    { "client" => "public/react-client-manifest.json written by the build could not be loaded",
      "vite" => "public/assets/.vite/manifest.json is not valid JSON" }.each do |bad, reason|
      context "with a #{bad} manifest that is not JSON" do
        let(:extra_env) { { "BUILD_BAD" => bad } }

        it "exits non-zero naming `npm run build` and why", :aggregate_failures do
          output, status = bin_rails("test")

          expect(status).not_to be_success
          root = File.realpath(app_root)
          expect(output).to include("[ruact] error: the test build failed at `npm run build` in #{root}")
          expect(output).to include(reason)
          expect(output).not_to match(/\d+ runs, /)
        end
      end
    end

    it "names the install it does not run over another package manager's lockfile", :aggregate_failures do
      write("yarn.lock", "")

      output, status = bin_rails("test")

      expect(status).not_to be_success
      expect(output).to include("[ruact] error: the test build failed at the install of the JavaScript " \
                                "dependencies (`npm install`)")
      expect(output).to include("yarn.lock (yarn)")
      expect(builds).to eq(0)
    end
  end

  # An error of the app's own boot is the app's: shown as Rails shows it, with
  # its backtrace, not blamed on the generation of the server functions.
  describe "an error of the app's boot during the test build" do
    { "an initializer" => ["config/initializers/typo.rb", 1, "Ruact.confgure { |config| config.layout = \"ruact\" }\n"],
      "the routes" => ["config/routes.rb", 3,
                       "Rails.application.routes.draw do\n  get \"home/index\"\n  gett \"plain/index\"\nend\n"] }
      .each do |where, (file, line, body)|
      it "in #{where} surfaces as Rails shows it, backtrace included", :aggregate_failures do
        write(file, body)

        output, status = bin_rails("test")

        expect(status).not_to be_success
        expect(output).to include("NoMethodError")
        expect(output).to match(/#{Regexp.escape(file)}:#{line}:in /)
        expect(output).not_to include("the test build failed")
        expect(builds).to eq(0)
      end
    end
  end

  # The test build does not empty public/assets (issue #108), so Vite's
  # manifest of an earlier build is still there: a build that does not write
  # one must not pass on it, and its old bootstrap entry.
  describe "a Vite manifest from an earlier build" do
    it "is not accepted when this build wrote none", :aggregate_failures do
      expect_passed(bin_rails("test"))

      output, status = bin_rails("test", env: { "BUILD_NO_VITE" => "1", "BUILD_COMPONENTS" => "LikeButton,Counter" })

      expect(status).not_to be_success
      root = File.realpath(app_root)
      expect(output).to include("[ruact] error: the test build failed at `npm run build` in #{root}")
      expect(output).to include("public/assets/.vite/manifest.json was not written by this build")
      expect(output).not_to match(/\d+ runs, /)
    end
  end

  # Issue #108 — the test build tells the Vite plugin it shares public/assets
  # (RUACT_TEST_BUILD=1, so it does not empty it), in the environment: the
  # app's `build` script gets no argument. `ruact:build` does not.
  describe "what the test build passes to npm run build" do
    def build_env
      JSON.parse(File.read(File.join(app_root, "build-env")))
    end

    it "sets RUACT_TEST_BUILD=1 and passes no argument" do
      expect_passed(bin_rails("test"))

      expect(build_env).to eq("test_build" => "1", "argv" => [])
    end

    it "leaves ruact:build without it" do
      output, status = bin_rails("ruact:build")
      expect(status).to be_success, output

      expect(build_env).to eq("test_build" => nil, "argv" => [])
    end
  end

  describe "the boot without a manifest, in the test environment" do
    it "logs what a test of a ruact page needs: bin/rails ruact:build" do
      bin_rails("test", "test/controllers/plain_controller_test.rb")

      expect(File.read(File.join(app_root, "log/boot.log"))).to include("bin/rails ruact:build")
    end
  end
end
