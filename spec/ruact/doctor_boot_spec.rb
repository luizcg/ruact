# frozen_string_literal: true

require "spec_helper"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require "fileutils"
require "socket"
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
  def doctor_json(env, task = "ruact:doctor")
    out, err, status = rake(env, task, "--", "--json")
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

  # Listens on every address of localhost:5173 (where the doctor and the
  # Railtie's boot check look for the dev server) while the block runs, and
  # returns how many connections it accepted. Skips when the port is taken:
  # the count would then miss connections made to the other listener.
  def connections_to_vite_port
    servers = listen_on_vite_port
    accepted = 0
    done = false
    watcher = Thread.new do
      until done
        ready, = IO.select(servers, nil, nil, 0.05)
        Array(ready).each do |server|
          connection = server.accept_nonblock(exception: false)
          next if connection == :wait_readable

          accepted += 1
          connection.first.close
        end
      end
    end
    yield
    sleep 0.2
    done = true
    watcher.join
    accepted
  ensure
    Array(servers).each(&:close)
  end

  def listen_on_vite_port
    servers = []
    Addrinfo.foreach("localhost", 5173, nil, :STREAM, nil, Socket::AI_PASSIVE) do |address|
      servers << address.listen
    rescue Errno::EADDRNOTAVAIL, Errno::EAFNOSUPPORT
      next
    end
    skip "localhost:5173 answers no address here" if servers.empty?
    servers
  rescue Errno::EADDRINUSE => e
    servers.each(&:close)
    skip "localhost:5173 is in use (#{e.message}), so connections to it cannot be counted"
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
        # What the boot wrote to standard output went to standard error. (What
        # codegen exposes differs by Rails version; where its line goes does not.)
        expect(err).to include("[ruact] codegen: exposing", "[ruact] streaming:",
                               "another gem's notice", "a child process's line")
      end
    end

    # BUG-01 — with something listening where the dev server
    # would be, neither the doctor's Vite check nor the Railtie's boot check
    # connects to it. The development run is the control: the same listener
    # sees its connections.
    it "opens no connection to the Vite dev server port, in text and JSON", :aggregate_failures do
      text = json = nil
      production = connections_to_vite_port do
        text = doctor_text("production")
        json = doctor_json("production")
      end
      development = connections_to_vite_port { doctor_json("development") }

      expect(production).to eq(0)
      expect(text[2].exitstatus).to eq(0), text.first(2).join("\n")
      expect(json[2].exitstatus).to eq(0)
      expect([text[0], text[1], json[1]].join).not_to include("Vite dev server not detected")
      expect(development).to be > 0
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

    # BUG-04 — a manifest that cannot be loaded: JSON of another shape, JSON
    # the server's loader rejects (an entry that is not a component), and a
    # file the system cannot read (a directory at its path).
    {
      "valid JSON that is not a client manifest" => [-> { File.write(manifest, "[]") }, "NoMethodError"],
      "JSON the server's loader rejects" => [-> { File.write(manifest, '{"LikeButton": null}') },
                                             "Ruact::ManifestError"],
      "a directory at the manifest's path" => [-> { FileUtils.mkdir_p(manifest) }, "Errno::EISDIR"]
    }.each do |name, (setup, error)|
      context "with #{name}" do
        before do
          FileUtils.rm_f(manifest)
          instance_exec(&setup)
        end

        it "reports that it could not be loaded with bin/rails ruact:build and exits 1, in text (BUG-04, BUG-05)",
           :aggregate_failures do
          out, err, status = doctor_text("production")

          expect(status.exitstatus).to eq(1), "#{out}\n#{err}"
          reported = %r{✗ Manifest at .* could not be loaded \(#{Regexp.escape(error)}.* — run bin/rails ruact:build}
          expect(out).to match(reported)
          expect(err).not_to include("aborted")
        end

        it "reports it in the JSON document and exits 1", :aggregate_failures do
          report, _err, status = doctor_json("production")

          expect(status.exitstatus).to eq(1)
          expect(report["status"]).to eq("fail")
          expect(check(report, "manifest")).to include(
            "status" => "fail",
            "message" => a_string_including("could not be loaded (#{error}", "— run bin/rails ruact:build"),
            "remediation" => a_string_including("bin/rails ruact:build")
          )
        end
      end
    end

    # Issue #107 — a manifest in the Vite dev server's shape (#106): the text
    # report prints only the message, so the message names the build command,
    # also when the server's loader would reject the manifest too.
    {
      "a manifest in the dev server's shape" => {},
      "a manifest in the dev server's shape the loader also rejects" => { "Broken" => nil }
    }.each do |name, extra|
      context "with #{name}" do
        before do
          dev_entry = { "id" => "/LikeButton.jsx", "name" => "LikeButton", "chunks" => [],
                        "_sourceFile" => "/app/LikeButton.jsx" }
          File.write(manifest, JSON.generate({ "__ruact__" => { "version" => Ruact::VERSION } }
                                               .merge(extra, "LikeButton" => dev_entry)))
        end

        it "names the dev server's shape and bin/rails ruact:build on one line, in text", :aggregate_failures do
          out, err, status = doctor_text("production")

          expect(status.exitstatus).to eq(1), "#{out}\n#{err}"
          line = out.lines.find { |each| each.start_with?("✗ Manifest") }
          expect(line).to include("has the Vite dev server's shape (_sourceFile keys)", "bin/rails ruact:build")
          expect(err).not_to include("aborted")
        end

        it "names them in the JSON document and exits 1", :aggregate_failures do
          report, _err, status = doctor_json("production")

          expect(status.exitstatus).to eq(1)
          expect(check(report, "manifest")).to include(
            "status" => "fail",
            "message" => a_string_including("_sourceFile", "— run bin/rails ruact:build"),
            "remediation" => a_string_including("bin/rails ruact:build")
          )
        end
      end
    end

    # Issue #107 — a bootstrap entry in Vite's manifest that is not an object
    # leaves the head-assets check no CSS to read: the report is printed, and
    # the manifest check fails with the command, with or without a client
    # manifest.
    {
      "a valid client manifest" => "The built bootstrap entry is incomplete: the file of the " \
                                   "virtual:ruact/bootstrap entry in public/assets/.vite/manifest.json is missing",
      "no client manifest" => "Manifest not found at "
    }.each do |name, reported|
      context "with a bootstrap entry that is not an object and #{name}" do
        before do
          write("public/assets/.vite/manifest.json", JSON.generate("virtual:ruact/bootstrap" => []))
          FileUtils.rm_f(manifest) if name == "no client manifest"
        end

        it "prints the report with the manifest check failed and exits 1, in text", :aggregate_failures do
          out, err, status = doctor_text("production")

          expect(status.exitstatus).to eq(1), "#{out}\n#{err}"
          line = out.lines.find { |each| each.start_with?("✗ Manifest", "✗ The built bootstrap entry") }
          expect(line).to include(reported, "— run bin/rails ruact:build")
          expect(out).to include("✓ no client-component CSS in the build (nothing to link)",
                                 "Run rails ruact:doctor -- --json for how to fix each failure")
          expect(err).not_to include("aborted")
          expect(err).not_to match(/TypeError|NoMethodError/)
        end

        it "reports it in the JSON document and exits 1", :aggregate_failures do
          report, err, status = doctor_json("production")

          expect(status.exitstatus).to eq(1)
          expect(report["status"]).to eq("fail")
          expect(report["checks"].map { |c| c["name"] }).to eq(Ruact::Doctor::CHECKS.map(&:to_s))
          expect(check(report, "manifest")).to include(
            "status" => "fail",
            "message" => a_string_including(reported, "— run bin/rails ruact:build"),
            "remediation" => a_string_including("bin/rails ruact:build")
          )
          expect(check(report, "head_assets")["status"]).to eq("pass")
          expect(err).not_to include("aborted")
          expect(err).not_to match(/TypeError|NoMethodError/)
        end
      end
    end

    # Issue #107 — a check that raises is reported as failed, naming the
    # error, and the report is printed with every other check: a NUL in the
    # bootstrap entry's file name (the manifest check), and a directory where
    # Vite's manifest should be (the head-assets check reads it).
    {
      "a NUL in the bootstrap entry's file name" => {
        check: "manifest", error: "ArgumentError",
        build: lambda {
          write("public/assets/.vite/manifest.json", '{"virtual:ruact/bootstrap":{"file":"assets/bad\u0000.js"}}')
        }
      },
      "a directory at Vite's manifest path" => {
        check: "head_assets", error: "Errno::EISDIR",
        build: lambda {
          FileUtils.rm_f(File.join(app_root, "public/assets/.vite/manifest.json"))
          FileUtils.mkdir_p(File.join(app_root, "public/assets/.vite/manifest.json"))
        }
      }
    }.each do |name, failure|
      context "with #{name} and a valid client manifest" do
        before { instance_exec(&failure[:build]) }

        let(:reported) { "The #{failure[:check]} check could not run (#{failure[:error]}: " }

        it "prints the report with that check failed and exits 1, in text", :aggregate_failures do
          out, err, status = doctor_text("production")

          expect(status.exitstatus).to eq(1), "#{out}\n#{err}"
          line = out.lines.find { |each| each.start_with?("✗ #{reported}") }
          expect(line).to include("— run bin/rails ruact:build"), "#{out}\n#{err}"
          expect(out.lines.count { |each| each.start_with?("✓", "⚠", "✗") }).to eq(Ruact::Doctor::CHECKS.length)
          expect(out).to include("Vite dev server not needed",
                                 "Run rails ruact:doctor -- --json for how to fix each failure")
          expect(err).not_to include("aborted")
        end

        it "reports it in the JSON document and exits 1", :aggregate_failures do
          report, err, status = doctor_json("production")

          expect(status.exitstatus).to eq(1)
          expect(report["schema_version"]).to eq(Ruact::Doctor::SCHEMA_VERSION)
          expect(report["status"]).to eq("fail")
          expect(report["checks"].map { |c| c["name"] }).to eq(Ruact::Doctor::CHECKS.map(&:to_s))
          expect(check(report, failure[:check])).to include(
            "status" => "fail",
            "message" => a_string_including(reported, "— run bin/rails ruact:build"),
            "remediation" => a_string_including("bin/rails ruact:build")
          )
          expect(check(report, "vite")["status"]).to eq("pass")
          expect(err).not_to include("aborted")
        end
      end
    end

    # Issue #107 — Rake runs `rake:ruact:doctor` as `ruact:doctor`, so the
    # doctor's boot and its JSON stream are the same under that name.
    it "runs as rake:ruact:doctor with only the JSON document on standard output", :aggregate_failures do
      FileUtils.rm_f(manifest)
      report, err, status = doctor_json("production", "rake:ruact:doctor")

      expect(status.exitstatus).to eq(1)
      expect(check(report, "manifest")).to include("status" => "fail",
                                                   "message" => a_string_including("— run bin/rails ruact:build"))
      expect(err).not_to include("aborted")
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

    it "keeps raising on an unloadable manifest for another rake task's boot", :aggregate_failures do
      File.write(manifest, "{ not json")
      _out, err, status = rake("production", "environment")

      expect(status).not_to be_success
      expect(err).to include("JSON::ParserError")
    end

    # Issue #107 — the doctor's internal task, run by hand in
    # front of another task, does not let that boot through.
    it "keeps the manifest check when ruact:doctor_mode runs without ruact:doctor", :aggregate_failures do
      FileUtils.rm_f(manifest)
      _out, err, status = rake("production", "ruact:doctor_mode", "environment")

      expect(status).not_to be_success
      expect(err).to include("Ruact::ManifestError")
    end
  end

  # BUG-07 — outside production the doctor asks the dev server; whether one
  # listens on localhost:5173 depends on the machine, so the exit status is
  # checked against what the report says.
  describe "in development" do
    # The status agrees with the message: pass when the dev server answered.
    def expect_vite_checked(report)
      vite = check(report, "vite")
      expect(vite["message"]).to match(/\AVite (not )?accessible at localhost:5173/)
      expect(vite["status"]).to eq(vite["message"].start_with?("Vite accessible") ? "pass" : "fail")
    end

    it "checks the dev server, in text and JSON, on a valid build", :aggregate_failures do
      out, _err, status = doctor_text("development")
      expect(out).to match(/[✓✗] Vite (not )?accessible at localhost:5173/)
      expect(status.exitstatus).to eq(out.include?("✗") ? 1 : 0)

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

    it "reports a directory at the manifest's path instead of stopping at boot, in text and JSON",
       :aggregate_failures do
      FileUtils.rm_f(manifest)
      FileUtils.mkdir_p(manifest)
      out, err, status = doctor_text("development")
      expect(status.exitstatus).to eq(1), "#{out}\n#{err}"
      expect(out).to match(/✗ Manifest at .* could not be loaded \(Errno::EISDIR/)
      expect(err).not_to include("aborted")

      report, _err, status = doctor_json("development")
      expect(status.exitstatus).to eq(1)
      expect(check(report, "manifest")).to include("status" => "fail",
                                                   "message" => a_string_including("could not be loaded (Errno::EISDIR"))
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
