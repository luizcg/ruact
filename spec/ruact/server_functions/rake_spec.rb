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

        # A stand-in for `npm run build`: records the command and, for the
        # build itself, writes the manifest and the bootstrap entry as Vite does.
        def record_commands_into(commands)
          allow(Ruact::ClientBuild).to receive(:succeeded?) do |cmd, root|
            commands << [cmd, root.to_s]
            if cmd == "npm run build"
              FileUtils.mkdir_p(File.join(@tmpdir, "public"))
              File.write(File.join(@tmpdir, "public/react-client-manifest.json"), "{}")
              write_vite_build!
            end
            true
          end
        end

        # Issue #106 — what `vite build` writes for the bootstrap entry: Vite's
        # manifest naming it, and its files. Vite 6 writes only `file` for it.
        def write_vite_build!(entry = { "file" => "assets/bootstrap-abc.js" })
          write_file!("public/assets/.vite/manifest.json", JSON.generate(Ruact.bootstrap_virtual_id => entry))
          [entry["file"], *entry["css"]].each { |file| write_file!("public/assets/#{file}") }
        end

        def write_file!(relative, body = "")
          FileUtils.mkdir_p(File.dirname(File.join(@tmpdir, relative)))
          File.write(File.join(@tmpdir, relative), body)
        end

        let(:root) { Pathname.new(@tmpdir) }

        it "installs with npm, then runs npm run build from the app root, after generating the module",
           :aggregate_failures do
          commands = []
          record_commands_into(commands)

          build!

          expect(File).to exist(ts_path)
          expect(commands).to eq([["npm install --include=dev", @tmpdir], ["npm run build", @tmpdir]])
        end

        # Review finding A — NODE_ENV=production would leave out Vite, a devDependency.
        it "installs with npm ci, devDependencies included, when package-lock.json exists" do
          write_file!("package-lock.json", "{}")
          commands = []
          record_commands_into(commands)

          build!

          expect(commands.map(&:first)).to eq(["npm ci --include=dev", "npm run build"])
        end

        it "installs with npm install, devDependencies included, when there is no lockfile" do
          expect(Ruact::ClientBuild.commands(root)).to eq(["npm install --include=dev", "npm run build"])
        end

        # Decision 2026-12-18 — always install, like jsbundling-rails: a
        # finished npm install of every package is installed again.
        it "installs even when node_modules holds a finished npm install" do
          write_file!("package.json", JSON.generate("devDependencies" => { "vite" => "^6.0.0" }))
          write_file!("package-lock.json", "{}")
          write_file!("node_modules/.package-lock.json", "{}")
          write_file!("node_modules/vite/package.json", JSON.generate("name" => "vite"))

          expect(Ruact::ClientBuild.commands(root)).to eq(["npm ci --include=dev", "npm run build"])
        end

        # Issue #108 — the test build installs only when node_modules/ is absent.
        describe "the test build's commands", :story_21_108 do
          it "installs when node_modules/ is absent, as ruact:build does" do
            expect(Ruact::ClientBuild.test_commands(root)).to eq(Ruact::ClientBuild.commands(root))
          end

          it "only builds when node_modules/ exists, whoever installed it", :aggregate_failures do
            write_file!("node_modules/.keep")
            write_file!("yarn.lock")

            expect(Ruact::ClientBuild.test_commands(root)).to eq(["npm run build"])
            expect { Ruact::ClientBuild.commands(root) }.to raise_error(Ruact::ClientBuild::Error)
          end

          it "knows whether the app has a package.json", :aggregate_failures do
            expect(Ruact::ClientBuild.package_json?(root)).to be(false)
            write_file!("package.json", "{}")
            expect(Ruact::ClientBuild.package_json?(root)).to be(true)
          end

          # The Vite plugin reads this literal (vite-plugin-ruact's TEST_BUILD_ENV).
          it "tells the Vite plugin through RUACT_TEST_BUILD=1" do
            expect(Ruact::ClientBuild::TEST_BUILD_ENV).to eq("RUACT_TEST_BUILD" => "1")
          end
        end

        # The app boots before the generation of the server functions, outside
        # what the test build reports as the generation's failure.
        describe "ruact:test_build's failures", :story_21_108 do
          def test_build!
            Rake::Task["ruact:test_build"].reenable
            Rake::Task["ruact:test_build"].invoke
          end

          before { write_file!("package.json", "{}") }
          after { Ruact.build_mode = false }

          it "leaves an error of the app's boot as it was raised", :aggregate_failures do
            boot_error = NameError.new("uninitialized constant Typo")
            Rake::Task["environment"].enhance { raise boot_error }

            expect do
              expect { test_build! }.to(raise_error { |e| expect(e).to be(boot_error) })
            end.not_to output(/test build failed/).to_stderr
          end

          it "names bin/rails ruact:server_functions:generate when the generation exits 1", :aggregate_failures do
            allow(Ruact::ServerFunctions).to receive(:write_v2_snapshot!)
              .and_raise(Ruact::ConfigurationError, "server-function naming collision: PostsController#create")

            expect { test_build! }
              .to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
              .and output(%r{naming collision.*\n.*test build failed at `bin/rails ruact:server_functions:generate`})
              .to_stderr
          end

          it "names it, and keeps the error, when the generation raises", :aggregate_failures do
            generation_error = Errno::EACCES.new("app/javascript/.ruact")
            allow(Ruact::ServerFunctions).to receive(:write_v2_snapshot!).and_raise(generation_error)

            expect { test_build! }
              .to raise_error { |e| expect(e).to be(generation_error) }
              .and output(%r{the test build failed at `bin/rails ruact:server_functions:generate`}).to_stderr
          end
        end

        # npm only: another package manager's tree is never installed over.
        describe "the package manager guard" do
          it "installs with npm ci when package-lock.json sits beside a leftover foreign lockfile" do
            write_file!("package-lock.json", "{}")
            write_file!("yarn.lock")

            expect(Ruact::ClientBuild.commands(root)).to eq(["npm ci --include=dev", "npm run build"])
          end

          { "yarn.lock" => "yarn", "pnpm-lock.yaml" => "pnpm", "bun.lockb" => "bun", "bun.lock" => "bun" }
            .each do |lockfile, manager|
              it "refuses #{lockfile} without package-lock.json, naming #{manager}, even with a complete tree" do
                write_file!(lockfile)
                write_file!("node_modules/vite/package.json", JSON.generate("name" => "vite"))

                expect { Ruact::ClientBuild.commands(root) }.to raise_error(Ruact::ClientBuild::Error) { |e|
                  expect(e.message).to include(manager, lockfile, "package-lock.json", "RUACT_SKIP_BUILD=1")
                }
              end
            end

          it "exits 1 with the [ruact] error line from ruact:build, before running anything", :aggregate_failures do
            write_file!("yarn.lock")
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
          # The second the build started, and moments inside it.
          let(:start_second) { Time.now.to_i - 60 }
          let(:started) { Time.at(start_second, 100_000_000, :nsec) }

          it "is the default path unless Ruact.config.manifest_path says otherwise", :aggregate_failures do
            expect(Ruact::ClientBuild.manifest_path(root)).to eq(default_manifest)

            Ruact.configure { |config| config.manifest_path = "public/custom.json" }
            expect(Ruact::ClientBuild.manifest_path(root)).to eq(root.join("public/custom.json"))

            Ruact.configure { |config| config.manifest_path = "/srv/manifest.json" }
            expect(Ruact::ClientBuild.manifest_path(root)).to eq(Pathname.new("/srv/manifest.json"))
          end

          def write_manifest!(body = "{}", mtime: nil)
            FileUtils.mkdir_p(default_manifest.dirname)
            default_manifest.write(body)
            File.utime(mtime, mtime, default_manifest) if mtime
          end

          def verify!(before:, since:, **vite)
            Ruact::ClientBuild.verify_manifest!(default_manifest, before:, since:, root:, **vite)
          end

          def within_start_second(nsec) = Time.at(start_second, nsec, :nsec)

          it "records nil before the build when there is no manifest, then its mtime, size and inode",
             :aggregate_failures do
            expect(Ruact::ClientBuild.manifest_state(default_manifest)).to be_nil

            write_manifest!
            stat = default_manifest.stat
            expect(Ruact::ClientBuild.manifest_state(default_manifest)).to eq([stat.mtime, 2, stat.ino])
          end

          it "accepts a manifest the build wrote where there was none" do
            write_manifest!
            write_vite_build!

            expect { verify!(before: nil, since: Time.now) }.not_to raise_error
          end

          it "rejects a missing manifest" do
            expect { verify!(before: nil, since: Time.now) }
              .to raise_error(Ruact::ClientBuild::Error, /wrote no client manifest at .*react-client-manifest\.json/)
          end

          it "rejects a manifest older than the build, untouched by it" do
            write_manifest!(mtime: Time.at(start_second - 3600))
            before = Ruact::ClientBuild.manifest_state(default_manifest)

            expect { verify!(before:, since: started) }
              .to raise_error(Ruact::ClientBuild::Error, /not written by this build/)
          end

          # Sub-second precision: the whole-second check this replaces let this through.
          it "rejects an untouched manifest last modified in the second the build started" do
            write_manifest!(mtime: within_start_second(700_000_000))
            before = Ruact::ClientBuild.manifest_state(default_manifest)

            expect { verify!(before:, since: started) }
              .to raise_error(Ruact::ClientBuild::Error, /not written by this build/)
          end

          it "accepts a manifest rewritten in place, same size, within the second the build started" do
            write_manifest!(mtime: within_start_second(200_000_000))
            before = Ruact::ClientBuild.manifest_state(default_manifest)
            write_manifest!(mtime: within_start_second(600_000_000))
            write_vite_build!

            expect { verify!(before:, since: started) }.not_to raise_error
          end

          # A filesystem that keeps whole seconds cannot tell an untouched
          # manifest from one rewritten in place within the same second.
          it "accepts an unchanged whole-second mtime from the second the build started (coarse filesystem)" do
            write_manifest!(mtime: Time.at(start_second))
            before = Ruact::ClientBuild.manifest_state(default_manifest)
            write_vite_build!

            expect { verify!(before:, since: started) }.not_to raise_error
          end

          # Issue #108 — the test build passes Vite's manifest's state before
          # the build: one this build did not write is an earlier build's.
          describe "Vite's manifest, given its state before the build", :story_21_108 do
            let(:vite_manifest) { Ruact::ClientBuild.vite_manifest_path(root) }

            before do
              write_vite_build!
              File.utime(Time.at(start_second - 3600), Time.at(start_second - 3600), vite_manifest)
              write_manifest!
            end

            it "rejects one this build did not write" do
              vite_before = Ruact::ClientBuild.manifest_state(vite_manifest)

              expect { verify!(before: nil, since: started, vite_before:) }
                .to raise_error(Ruact::ClientBuild::Error,
                                %r{public/assets/\.vite/manifest\.json was not written by this build})
            end

            it "accepts one this build wrote" do
              vite_before = Ruact::ClientBuild.manifest_state(vite_manifest)
              write_vite_build!

              expect { verify!(before: nil, since: started, vite_before:) }.not_to raise_error
            end

            it "is not checked without it, as ruact:build calls it" do
              expect { verify!(before: nil, since: started) }.not_to raise_error
            end
          end

          ['{"truncated', "[]"].each do |body|
            it "rejects a manifest that does not load (#{body})" do
              write_manifest!(body)

              expect { verify!(before: nil, since: Time.now - 1) }
                .to raise_error(Ruact::ClientBuild::Error, /could not be loaded/)
            end
          end

          it "exits 1 from ruact:build when npm run build writes nothing", :aggregate_failures do
            allow(Ruact::ClientBuild).to receive(:succeeded?).and_return(true)

            expect { build! }
              .to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
              .and output(/\[ruact\] error: .*wrote no client manifest/).to_stderr
          end

          it "exits 1 from ruact:build when npm run build leaves an older manifest untouched", :aggregate_failures do
            write_manifest!(mtime: Time.now - 3600)
            allow(Ruact::ClientBuild).to receive(:succeeded?).and_return(true)

            expect { build! }
              .to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
              .and output(/\[ruact\] error: .*not written by this build/).to_stderr
          end

          # Issue #106 (BUG-05) — the files of the built bootstrap entry, as
          # Vite's own manifest names them, must be on disk too: the check the
          # doctor's manifest check shares.
          describe "the bootstrap entry's files", :story_21_106 do
            let(:entry) { { "file" => "assets/bootstrap-abc.js", "css" => ["assets/bootstrap-def.css"] } }

            def write_vite_manifest!(body)
              write_file!("public/assets/.vite/manifest.json", body.is_a?(String) ? body : JSON.generate(body))
            end

            it "reads Vite's manifest where the view helper does" do
              expect(Ruact::ClientBuild.vite_manifest_path(root)).to eq(root.join("public/assets/.vite/manifest.json"))
            end

            # Review round 1 — required in production (the doctor there, and
            # ruact:build); the development server serves the bootstrap itself.
            it "names Vite's manifest when there is none and a build is required", :aggregate_failures do
              expect(Ruact::ClientBuild.missing_bootstrap_files(root, required: true))
                .to eq(["public/assets/.vite/manifest.json"])
              expect(Ruact::ClientBuild.missing_bootstrap_files(root, required: false)).to eq([])
            end

            it "names the bootstrap entry when Vite's manifest has none and a build is required",
               :aggregate_failures do
              write_vite_manifest!("other.js" => { "file" => "assets/other.js" })

              expect(Ruact::ClientBuild.missing_bootstrap_files(root, required: true))
                .to eq(["the virtual:ruact/bootstrap entry in public/assets/.vite/manifest.json"])
              expect(Ruact::ClientBuild.missing_bootstrap_files(root, required: false)).to eq([])
            end

            # Review round 1, C1 — an entry without its script is incomplete. An
            # entry that is there but is not an object has no `file` either: it
            # fails in every environment, unlike an entry that is absent.
            [{ "isEntry" => true, "css" => [] }, { "file" => nil }, { "file" => 3 }, { "file" => "" },
             "assets/bootstrap.js", nil, 3, ["assets/bootstrap.js"], true].each do |bad|
              it "names the entry's script when the entry has no usable `file` (#{bad.inspect})", :aggregate_failures do
                write_vite_manifest!(Ruact.bootstrap_virtual_id => bad)

                named = ["the file of the virtual:ruact/bootstrap entry in public/assets/.vite/manifest.json"]
                expect(Ruact::ClientBuild.missing_bootstrap_files(root, required: true)).to eq(named)
                expect(Ruact::ClientBuild.missing_bootstrap_files(root, required: false)).to eq(named)
              end
            end

            it "names each file of the entry that is not on disk, its script and its stylesheets",
               :aggregate_failures do
              write_vite_manifest!(Ruact.bootstrap_virtual_id => entry)
              expect(Ruact::ClientBuild.missing_bootstrap_files(root, required: true))
                .to eq(["public/assets/assets/bootstrap-abc.js", "public/assets/assets/bootstrap-def.css"])

              write_file!("public/assets/assets/bootstrap-abc.js")
              expect(Ruact::ClientBuild.missing_bootstrap_files(root, required: true))
                .to eq(["public/assets/assets/bootstrap-def.css"])

              write_file!("public/assets/assets/bootstrap-def.css")
              expect(Ruact::ClientBuild.missing_bootstrap_files(root, required: true)).to eq([])
            end

            # Review round 1, C3 — the shape Vite 6 writes: `file` only.
            it "checks a CSS-less entry's script", :aggregate_failures do
              write_vite_manifest!(Ruact.bootstrap_virtual_id => { "file" => "assets/bootstrap-abc.js" })
              expect(Ruact::ClientBuild.missing_bootstrap_files(root, required: true))
                .to eq(["public/assets/assets/bootstrap-abc.js"])

              write_file!("public/assets/assets/bootstrap-abc.js")
              expect(Ruact::ClientBuild.missing_bootstrap_files(root, required: true)).to eq([])
            end

            it "raises when Vite's manifest is not JSON" do
              write_vite_manifest!("{")

              expect { Ruact::ClientBuild.missing_bootstrap_files(root, required: true) }
                .to raise_error(Ruact::ClientBuild::Error, %r{public/assets/\.vite/manifest\.json is not valid JSON})
            end

            it "makes the verification fail naming Vite's manifest when the build wrote none" do
              write_manifest!

              expect { verify!(before: nil, since: Time.now - 1) }
                .to raise_error(Ruact::ClientBuild::Error) { |e|
                  expect(e.message).to include("public/assets/.vite/manifest.json", "build.manifest")
                }
            end

            it "makes the verification fail naming the missing file" do
              write_manifest!
              write_vite_manifest!(Ruact.bootstrap_virtual_id => entry)
              write_file!("public/assets/assets/bootstrap-abc.js")

              expect { verify!(before: nil, since: Time.now - 1) }
                .to raise_error(Ruact::ClientBuild::Error, %r{public/assets/assets/bootstrap-def\.css})
            end

            it "exits 1 from ruact:build when npm run build writes the client manifest but no Vite manifest",
               :aggregate_failures do
              allow(Ruact::ClientBuild).to receive(:succeeded?) do |cmd, _root|
                write_manifest! if cmd == "npm run build"
                true
              end

              expect { build! }
                .to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
                .and output(%r{\[ruact\] error: .*public/assets/\.vite/manifest\.json}).to_stderr
            end

            it "exits 1 from ruact:build when npm run build leaves one out", :aggregate_failures do
              allow(Ruact::ClientBuild).to receive(:succeeded?) do |cmd, _root|
                if cmd == "npm run build"
                  write_manifest!
                  write_vite_manifest!(Ruact.bootstrap_virtual_id => entry)
                  write_file!("public/assets/assets/bootstrap-def.css")
                end
                true
              end

              expect { build! }
                .to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
                .and output(%r{\[ruact\] error: .*public/assets/assets/bootstrap-abc\.js}).to_stderr
            end
          end
        end

        it "exits 1 naming the command when npm fails" do
          allow(Ruact::ClientBuild).to receive(:succeeded?).and_return(false)

          expect { build! }
            .to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
            .and output(/\[ruact\] error: `npm install --include=dev` failed/).to_stderr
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
            # Issue #108 — test:prepare reads it when it runs, not here.
            expect(Rake::Task["test:prepare"].prerequisites).to include("ruact:test_build")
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
