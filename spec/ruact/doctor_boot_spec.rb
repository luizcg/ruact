# frozen_string_literal: true

require "spec_helper"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require "fileutils"
require "ruact/doctor"

# Issue #107 — `bin/rails ruact:doctor` diagnoses a production build: it needs
# no Vite dev server there, it reports a missing or unloadable client manifest
# instead of stopping at boot, and with `-- --json` standard output carries the
# JSON document alone. A production server boot without a loadable manifest
# still raises.
#
# Why a subprocess: the doctor boots the app through Rails' `:environment`
# task, the manifest is loaded by the Railtie during that boot, and Rails 8
# logs to STDOUT in production — only a real app, booted by real Rake, has all
# three. One process per command, because a process holds one
# Rails.application.
#
# The app logs to STDOUT (the logger is created during the boot, after the
# doctor's prerequisite ran, as `config/environments/production.rb` creates
# it), has a server function (the boot logs `[ruact] codegen: …`), and prints
# a line from an initializer and from a child process while it boots. Every
# check but `vite` passes or warns, so the exit status is the manifest's (and,
# in development, the dev server's).
RSpec.describe "ruact:doctor on a booted app (issue #107)", :story_21_107 do
  let(:app_root) { Dir.mktmpdir("ruact_doctor_boot") }
  let(:gem_lib) { File.expand_path("../../lib", __dir__) }
  let(:gemfile) { File.expand_path("../../Gemfile", __dir__) }
  let(:manifest) { File.join(app_root, "public/react-client-manifest.json") }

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
      require "ruact"

      class DoctorApp < Rails::Application
        config.root = File.expand_path("..", __dir__)
        config.eager_load = Rails.env.production?
        config.active_support.deprecation = :silence
        config.secret_key_base = "x" * 64
        config.log_level = :info

        # What Rails 8's config/environments/production.rb does.
        initializer "doctor_app.logger", before: :initialize_logger do
          config.logger = ActiveSupport::Logger.new(STDOUT)
        end

        # Another gem's lines on standard output while the app boots, one of
        # them from a child process (it writes to file descriptor 1).
        initializer "doctor_app.notice" do
          puts "another gem's notice"
          system("echo", "a child process's line")
        end
      end
    RUBY
    write("config/environment.rb", <<~RUBY)
      require_relative "application"
      Rails.application.initialize!
    RUBY
    write("config/routes.rb", <<~RUBY)
      Rails.application.routes.draw do
        resources :posts, only: :create
      end
    RUBY
    write("app/controllers/posts_controller.rb", <<~RUBY)
      class PostsController < ActionController::Base
        include Ruact::Server
        include Ruact::Controller
        def create; head :ok; end
      end
    RUBY
    write("config/initializers/ruact.rb", 'Ruact.configure { |config| config.layout = "ruact" }')
    write("Rakefile", <<~RUBY)
      require_relative "config/application"
      Rails.application.load_tasks
    RUBY
    write_valid_build
  end

  # What a production build leaves: the client manifest of this ruact, Vite's
  # manifest with the bootstrap entry, and the entry's script.
  def write_valid_build
    write("public/react-client-manifest.json", JSON.generate("__ruact__" => { "version" => Ruact::VERSION }))
    write("public/assets/.vite/manifest.json",
          JSON.generate("virtual:ruact/bootstrap" => { "file" => "assets/bootstrap-abc.js", "isEntry" => true }))
    write("public/assets/assets/bootstrap-abc.js", "")
  end

  def run_in_app(env, *ruby_args)
    Open3.capture3(
      { "RAILS_ENV" => env, "SECRET_KEY_BASE" => "x" * 64, "BUNDLE_GEMFILE" => gemfile },
      RbConfig.ruby, "-I", gem_lib, "-rbundler/setup", *ruby_args,
      chdir: app_root
    )
  end

  def rake(env, *args)
    run_in_app(env, "-e", 'require "rake"; Rake.application.run(ARGV)', *args)
  end

  def doctor_text(env) = rake(env, "ruact:doctor")

  # Standard output must parse as JSON on its own.
  def doctor_json(env)
    out, err, status = rake(env, "ruact:doctor", "--", "--json")
    report = begin
      JSON.parse(out)
    rescue JSON::ParserError => e
      raise "standard output is not only the JSON document (#{e.message})\n--- stdout\n#{out}\n--- stderr\n#{err}"
    end
    [report, err, status]
  end

  def check(report, name) = report["checks"].find { |c| c["name"] == name }

  def server_boot(env)
    run_in_app(env, "-e", 'require "./config/environment"; puts "booted"')
  end

  describe "in production" do
    context "with a valid build and no Vite dev server" do
      it "passes and exits 0 (BUG-01, BUG-02), in text", :aggregate_failures do
        out, err, status = doctor_text("production")

        expect(status.exitstatus).to eq(0), "#{out}\n#{err}"
        expect(out).to include("✓ Vite dev server not needed: a production app serves its compiled build")
        expect(out).not_to include("✗")
      end

      it "passes and exits 0 with only the JSON document on standard output (BUG-08)", :aggregate_failures do
        report, err, status = doctor_json("production")

        expect(status.exitstatus).to eq(0)
        expect(report["status"]).to eq("pass")
        expect(check(report, "vite")["status"]).to eq("pass")
        expect(report["checks"].map { |c| c["name"] }).to eq(Ruact::Doctor::CHECKS.map(&:to_s))
        # What the boot wrote to standard output went to standard error.
        expect(err).to include("[ruact] codegen: exposing createPost", "[ruact] streaming:",
                               "another gem's notice", "a child process's line")
      end
    end

    context "without a client manifest" do
      before { FileUtils.rm_f(manifest) }

      it "reports the manifest check failed with bin/rails ruact:build and exits 1 (BUG-03, BUG-05)",
         :aggregate_failures do
        out, err, status = doctor_text("production")

        expect(status.exitstatus).to eq(1), "#{out}\n#{err}"
        expect(out).to include("[ruact] Health check",
                               "✗ Manifest not found at #{File.realpath(app_root)}/public/react-client-manifest.json " \
                               "— run bin/rails ruact:build")
        expect(err).not_to include("aborted")
      end

      it "reports it in the JSON document and exits 1", :aggregate_failures do
        report, _err, status = doctor_json("production")

        expect(status.exitstatus).to eq(1)
        expect(report["status"]).to eq("fail")
        expect(check(report, "manifest")).to include("status" => "fail",
                                                     "remediation" => a_string_including("bin/rails ruact:build"))
        expect(check(report, "vite")["status"]).to eq("pass")
      end
    end

    context "with a client manifest that is not valid JSON" do
      before { File.write(manifest, "{ not json") }

      it "reports the manifest check failed with bin/rails ruact:build and exits 1 (BUG-04, BUG-05)",
         :aggregate_failures do
        out, err, status = doctor_text("production")

        expect(status.exitstatus).to eq(1), "#{out}\n#{err}"
        expect(out).to match(%r{✗ Manifest at .* is not valid JSON .* — run bin/rails ruact:build})
        expect(err).not_to include("aborted")
      end

      it "reports it in the JSON document and exits 1", :aggregate_failures do
        report, _err, status = doctor_json("production")

        expect(status.exitstatus).to eq(1)
        expect(check(report, "manifest")).to include("status" => "fail",
                                                     "message" => a_string_including("is not valid JSON"),
                                                     "remediation" => a_string_including("bin/rails ruact:build"))
      end
    end

    context "with valid JSON that is not a client manifest" do
      before { File.write(manifest, "[]") }

      it "reports that it could not be loaded and exits 1 (BUG-04)", :aggregate_failures do
        report, _err, status = doctor_json("production")

        expect(status.exitstatus).to eq(1)
        expect(check(report, "manifest")).to include("status" => "fail",
                                                     "message" => a_string_including("could not be loaded"))
      end
    end

    # BUG-06 — only the doctor's own boot tolerates it.
    describe "a server boot" do
      it "still aborts with Ruact::ManifestError without a manifest", :aggregate_failures do
        FileUtils.rm_f(manifest)
        out, err, status = server_boot("production")

        expect(status).not_to be_success
        expect(err).to include("Ruact::ManifestError")
        expect(out).not_to include("booted")
      end

      it "still aborts on a manifest that is not valid JSON", :aggregate_failures do
        File.write(manifest, "{ not json")
        _out, err, status = server_boot("production")

        expect(status).not_to be_success
        expect(err).to include("JSON::ParserError")
      end

      it "boots on the valid build" do
        out, err, status = server_boot("production")

        expect(status).to be_success, err
        expect(out).to include("booted")
      end
    end

    it "keeps the manifest check for another rake task's boot", :aggregate_failures do
      FileUtils.rm_f(manifest)
      _out, err, status = rake("production", "environment")

      expect(status).not_to be_success
      expect(err).to include("Ruact::ManifestError")
    end
  end

  # BUG-07 — outside production the doctor asks the dev server; whether one
  # listens on localhost:5173 depends on the machine, so the exit status is
  # checked against what the report says.
  describe "in development" do
    def expect_vite_checked(report)
      expect(check(report, "vite")["message"]).to match(/\AVite (not )?accessible at localhost:5173/)
    end

    it "checks the dev server, in text and JSON, on a valid build", :aggregate_failures do
      out, = doctor_text("development")
      expect(out).to match(/[✓✗] Vite (not )?accessible at localhost:5173/)

      report, _err, status = doctor_json("development")
      expect_vite_checked(report)
      expect(check(report, "manifest")["status"]).to eq("pass")
      expect(status.exitstatus).to eq(report["status"] == "pass" ? 0 : 1)
    end

    it "reports a missing manifest with the development fix, in text and JSON", :aggregate_failures do
      FileUtils.rm_f(manifest)
      out, _err, status = doctor_text("development")
      expect(status.exitstatus).to eq(1)
      expect(out).to include("✗ Manifest not found — run vite build")

      report, _err, status = doctor_json("development")
      expect(status.exitstatus).to eq(1)
      expect(check(report, "manifest")["status"]).to eq("fail")
      expect_vite_checked(report)
    end

    it "reports a manifest that is not valid JSON instead of stopping at boot, in text and JSON",
       :aggregate_failures do
      File.write(manifest, "{ not json")
      out, err, status = doctor_text("development")
      expect(status.exitstatus).to eq(1), "#{out}\n#{err}"
      expect(out).to match(/✗ Manifest at .* is not valid JSON/)

      report, _err, status = doctor_json("development")
      expect(status.exitstatus).to eq(1)
      expect(check(report, "manifest")["status"]).to eq("fail")
      expect_vite_checked(report)
    end
  end
end
