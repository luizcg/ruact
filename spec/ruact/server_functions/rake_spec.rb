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

        # A stand-in for `npm run build`: records the command and, for the
        # build itself, writes the manifest as Vite does.
        def record_commands_into(commands)
          allow(Ruact::ClientBuild).to receive(:succeeded?) do |cmd, root|
            commands << [cmd, root.to_s]
            if cmd == "npm run build"
              FileUtils.mkdir_p(File.join(@tmpdir, "public"))
              File.write(File.join(@tmpdir, "public/react-client-manifest.json"), "{}")
            end
            true
          end
        end

        def write_package_json!(json)
          File.write(File.join(@tmpdir, "package.json"), JSON.generate(json))
        end

        def install_package!(name)
          FileUtils.mkdir_p(File.join(@tmpdir, "node_modules", name))
          File.write(File.join(@tmpdir, "node_modules", name, "package.json"), JSON.generate("name" => name))
        end

        let(:root) { Pathname.new(@tmpdir) }

        it "runs npm run build from the app root after generating the module", :aggregate_failures do
          install_node_modules!
          commands = []
          record_commands_into(commands)

          build!

          expect(File).to exist(ts_path)
          expect(commands).to eq([["npm run build", @tmpdir]])
        end

        # Review finding A — NODE_ENV=production would leave out Vite, a devDependency.
        it "installs with npm ci, devDependencies included, when node_modules is missing and a lockfile exists" do
          File.write(File.join(@tmpdir, "package-lock.json"), "{}")
          commands = []
          record_commands_into(commands)

          build!

          expect(commands.map(&:first)).to eq(["npm ci --include=dev", "npm run build"])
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

        # Review round 2, finding 1 — what "a usable install" means.
        describe "the install check" do
          let(:declared) { %w[react vite @vitejs/plugin-react] }

          before do
            write_package_json!("dependencies" => { "react" => "^19.0.0" },
                                "devDependencies" => { "vite" => "^6.0.0", "@vitejs/plugin-react" => "^4.0.0" })
            File.write(File.join(@tmpdir, "package-lock.json"), "{}")
          end

          it "accepts a finished npm install of every declared package" do
            install_node_modules!
            declared.each { |name| install_package!(name) }

            expect(Ruact::ClientBuild.commands(root)).to eq(["npm run build"])
          end

          it "installs the devDependencies a production-only npm install left out" do
            install_node_modules!
            install_package!("react")

            expect(Ruact::ClientBuild.commands(root)).to eq(["npm ci --include=dev", "npm run build"])
          end

          it "installs again when every package is there but npm did not finish" do
            declared.each { |name| install_package!(name) }

            expect(Ruact::ClientBuild.commands(root)).to eq(["npm ci --include=dev", "npm run build"])
          end

          { "yarn.lock" => "yarn", "pnpm-lock.yaml" => "pnpm", "bun.lockb" => "bun", "bun.lock" => "bun" }
            .each do |lockfile, manager|
              context "with #{lockfile} and no package-lock.json (#{manager})" do
                before do
                  FileUtils.rm_f(File.join(@tmpdir, "package-lock.json"))
                  File.write(File.join(@tmpdir, lockfile), "")
                end

                it "runs only the build over a complete tree, without npm's marker" do
                  declared.each { |name| install_package!(name) }

                  expect(Ruact::ClientBuild.commands(root)).to eq(["npm run build"])
                end

                it "refuses to install over an incomplete tree, naming #{manager} and the missing packages",
                   :aggregate_failures do
                  install_package!("react")

                  expect { Ruact::ClientBuild.commands(root) }.to raise_error(Ruact::ClientBuild::Error) { |e|
                    expect(e.message)
                      .to include(manager, lockfile, "vite", "@vitejs/plugin-react", "RUACT_SKIP_BUILD=1")
                  }
                end
              end
            end

          it "names package.json when it does not parse" do
            File.write(File.join(@tmpdir, "package.json"), "{")

            expect { Ruact::ClientBuild.commands(root) }.to raise_error(Ruact::ClientBuild::Error, /package\.json/)
          end

          it "exits 1 with the [ruact] error line from ruact:build, before running anything", :aggregate_failures do
            FileUtils.rm_f(File.join(@tmpdir, "package-lock.json"))
            File.write(File.join(@tmpdir, "yarn.lock"), "")
            commands = []
            record_commands_into(commands)

            expect { build! }
              .to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
              .and output(/\[ruact\] error: .*yarn/).to_stderr
            expect(commands).to be_empty
          end
        end

        # Review round 2, finding 2 — a build that exits 0 must have written
        # the manifest the server loads.
        describe "the manifest check" do
          let(:default_manifest) { root.join("public/react-client-manifest.json") }

          it "is the default path unless Ruact.config.manifest_path says otherwise", :aggregate_failures do
            expect(Ruact::ClientBuild.manifest_path(root)).to eq(default_manifest)

            Ruact.configure { |config| config.manifest_path = "public/custom.json" }
            expect(Ruact::ClientBuild.manifest_path(root)).to eq(root.join("public/custom.json"))

            Ruact.configure { |config| config.manifest_path = "/srv/manifest.json" }
            expect(Ruact::ClientBuild.manifest_path(root)).to eq(Pathname.new("/srv/manifest.json"))
          end

          it "accepts a manifest written since the build started" do
            started = Time.now
            FileUtils.mkdir_p(default_manifest.dirname)
            default_manifest.write("{}")

            expect { Ruact::ClientBuild.verify_manifest!(default_manifest, since: started) }.not_to raise_error
          end

          it "rejects a missing manifest" do
            expect { Ruact::ClientBuild.verify_manifest!(default_manifest, since: Time.now) }
              .to raise_error(Ruact::ClientBuild::Error, /wrote no client manifest at .*react-client-manifest\.json/)
          end

          it "rejects a manifest older than the build" do
            FileUtils.mkdir_p(default_manifest.dirname)
            default_manifest.write("{}")
            an_hour_ago = Time.now - 3600
            File.utime(an_hour_ago, an_hour_ago, default_manifest)

            expect { Ruact::ClientBuild.verify_manifest!(default_manifest, since: Time.now) }
              .to raise_error(Ruact::ClientBuild::Error, /not written by this build/)
          end

          ['{"truncated', "[]"].each do |body|
            it "rejects a manifest that does not load (#{body})" do
              FileUtils.mkdir_p(default_manifest.dirname)
              default_manifest.write(body)

              expect { Ruact::ClientBuild.verify_manifest!(default_manifest, since: Time.now - 1) }
                .to raise_error(Ruact::ClientBuild::Error, /could not be loaded/)
            end
          end

          it "exits 1 from ruact:build when npm run build writes nothing", :aggregate_failures do
            install_node_modules!
            allow(Ruact::ClientBuild).to receive(:succeeded?).and_return(true)

            expect { build! }
              .to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
              .and output(/\[ruact\] error: .*wrote no client manifest/).to_stderr
          end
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
