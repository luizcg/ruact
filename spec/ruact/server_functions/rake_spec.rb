# frozen_string_literal: true

require "spec_helper"
require "rake"
require "tmpdir"
require "fileutils"
require "action_controller"
require "ruact/server"
require "ruact/client_build"

# Story 9.9 — exercises `rake ruact:server_functions:generate` end-to-end. The
# task forces the route table to load, then writes the route-driven (v2)
# snapshot to the REAL bridge (tmp/cache/ruact/server-functions.json) and
# renders the TS module. It runs against a tmpdir as Rails.root with a stubbed
# Rails.application providing a route set + a no-op routes_reloader.
module Ruact
  module ServerFunctions
    RSpec.describe "rake ruact:server_functions:generate", :story_9_9 do
      before do
        stub_const("RakeDemoPostsController", Class.new(ActionController::Base) { include Ruact::Server })
        reloader = Object.new
        def reloader.execute_unless_loaded; end
        rs = ActionDispatch::Routing::RouteSet.new
        rs.draw { resources :rake_demo_posts, only: %i[create update destroy] }
        app = Object.new
        app.define_singleton_method(:routes) { rs }
        app.define_singleton_method(:routes_reloader) { reloader }
        allow(Rails).to receive(:application).and_return(app)
      end

      around do |example|
        Dir.mktmpdir do |dir|
          original_root = Rails.root
          Rails.root    = Pathname.new(dir)
          @tmpdir       = dir

          prev = Rake.application
          Rake.application = Rake::Application.new
          Rake.application.define_task(Rake::Task, :environment)
          load File.expand_path("../../../lib/tasks/ruact.rake", __dir__)

          example.run
        ensure
          Rake.application = prev
          Rails.root       = original_root
        end
      end

      let(:json_path) { File.join(@tmpdir, "tmp/cache/ruact/server-functions.json") }
      let(:ts_path)   { File.join(@tmpdir, "app/javascript/.ruact/server-functions.ts") }

      def invoke!
        Rake::Task["ruact:server_functions:generate"].reenable
        Rake::Task["ruact:server_functions:generate"].invoke
      end

      it "registers the task under the documented name" do
        expect(Rake.application.lookup("ruact:server_functions:generate")).not_to be_nil
      end

      # Issue #105 — the build mode is on before Rails' `:environment` boots the
      # app, so a production run does not ask for the manifest it precedes.
      it "switches the build mode on before :environment", :aggregate_failures, :story_21_105 do
        prerequisites = Rake::Task["ruact:server_functions:generate"].prerequisites
        expect(prerequisites.first).to eq("ruact:build_mode")
        expect(prerequisites.index("ruact:build_mode")).to be < prerequisites.index("environment")

        invoke!
        expect(Ruact.build_mode?).to be(true)
      end

      it "puts the build mode first and the client build on assets:precompile", :aggregate_failures, :story_21_105 do
        prerequisites = Rake::Task["assets:precompile"].prerequisites

        expect(prerequisites.first).to eq("ruact:build_mode")
        expect(prerequisites).to include("ruact:build")
      end

      describe "ruact:build", :story_21_105 do
        def build!
          Rake::Task["ruact:build"].reenable
          Rake::Task["ruact:build"].invoke
        end

        # A finished npm install: npm writes its hidden lockfile last.
        def install_node_modules!
          FileUtils.mkdir_p(File.join(@tmpdir, "node_modules"))
          File.write(File.join(@tmpdir, "node_modules/.package-lock.json"), "{}")
        end

        it "runs npm run build from the app root after generating the module", :aggregate_failures do
          install_node_modules!
          commands = []
          allow(Ruact::ClientBuild).to receive(:succeeded?) { |cmd, root| (commands << [cmd, root.to_s]) && true }

          build!

          expect(File).to exist(ts_path)
          expect(commands).to eq([["npm run build", @tmpdir]])
        end

        # Review finding A — NODE_ENV=production would leave out Vite, a devDependency.
        it "installs with npm ci, devDependencies included, when node_modules is missing and a lockfile exists" do
          File.write(File.join(@tmpdir, "package-lock.json"), "{}")
          commands = []
          allow(Ruact::ClientBuild).to receive(:succeeded?) { |cmd, _| (commands << cmd) && true }

          build!

          expect(commands).to eq(["npm ci --include=dev", "npm run build"])
        end

        it "installs with npm install, devDependencies included, when there is no lockfile either" do
          expect(Ruact::ClientBuild.commands(Pathname.new(@tmpdir)))
            .to eq(["npm install --include=dev", "npm run build"])
        end

        # Review finding C — an interrupted install leaves a node_modules
        # without npm's hidden lockfile.
        it "installs again when node_modules is there but the install did not finish" do
          FileUtils.mkdir_p(File.join(@tmpdir, "node_modules/vite"))

          expect(Ruact::ClientBuild.commands(Pathname.new(@tmpdir)))
            .to eq(["npm install --include=dev", "npm run build"])
        end

        it "exits 1 naming the command when npm fails" do
          install_node_modules!
          allow(Ruact::ClientBuild).to receive(:succeeded?).and_return(false)

          expect { build! }
            .to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
            .and output(/\[ruact\] error: `npm run build` failed/).to_stderr
        end
      end

      # Review finding B — RUACT_SKIP_BUILD skips the client build only when it
      # says so: `1` or `true`, in any case. Read when the rake file loads.
      describe "RUACT_SKIP_BUILD", :story_21_105 do
        { nil => false, "" => false, "0" => false, "false" => false, "no" => false,
          "1" => true, "true" => true, "TRUE" => true, " true " => true }.each do |value, skipped|
          it "#{value.inspect} #{skipped ? 'skips' : 'runs'} the client build in assets:precompile",
             :aggregate_failures do
            expect(Ruact::ClientBuild.skip?(value)).to be(skipped)

            original = ENV.fetch("RUACT_SKIP_BUILD", nil)
            begin
              value.nil? ? ENV.delete("RUACT_SKIP_BUILD") : ENV["RUACT_SKIP_BUILD"] = value
              Rake.application = Rake::Application.new
              Rake.application.define_task(Rake::Task, :environment)
              load File.expand_path("../../../lib/tasks/ruact.rake", __dir__)
            ensure
              original.nil? ? ENV.delete("RUACT_SKIP_BUILD") : ENV["RUACT_SKIP_BUILD"] = original
            end

            prerequisites = Rake::Task["assets:precompile"].prerequisites
            expect(prerequisites.first).to eq("ruact:build_mode")
            expect(prerequisites.include?("ruact:build")).to be(!skipped)
          end
        end
      end

      it "writes both the v2 JSON bridge and the TS module on first run", :aggregate_failures do
        invoke!
        expect(File).to exist(json_path)
        expect(File).to exist(ts_path)
        expect(JSON.parse(File.read(json_path)).fetch("version")).to eq(2)
        expect(File.read(ts_path)).to include("// AUTO-GENERATED by vite-plugin-ruact")
        expect(File.read(ts_path)).to include("_makeServerFunction({ method: \"POST\"")
      end

      it "is idempotent: a second run does not change file contents" do
        invoke!
        before = File.read(ts_path)
        invoke!
        expect(File.read(ts_path)).to eq(before)
      end

      it "exits 1 with a `[ruact] error:` line when codegen raises a ConfigurationError" do
        allow(Ruact::ServerFunctions).to receive(:write_v2_snapshot!)
          .and_raise(Ruact::ConfigurationError,
                     "server-function naming collision: PostsController#create and ...")
        expect { invoke! }
          .to raise_error(SystemExit)
          .and output(/\[ruact\] error:.*naming collision/).to_stderr
      end
    end
  end
end
