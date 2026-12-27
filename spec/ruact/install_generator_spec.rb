# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "stringio"
require "ruact"

RSpec.describe Ruact do # rubocop:disable RSpec/SpecFilePathFormat
  describe ".vite_plugin_path" do
    it "returns a string" do
      expect(described_class.vite_plugin_path).to be_a(String)
    end

    it "points to an existing file (NFR15 — bundled plugin present in gem)" do
      expect(File.exist?(described_class.vite_plugin_path)).to be true
    end

    it "points to the vite-plugin-ruact index.js" do
      expect(described_class.vite_plugin_path).to end_with("vite-plugin-ruact/index.js")
    end

    it "contains the plugin export function" do
      content = File.read(described_class.vite_plugin_path)
      expect(content).to include("export default function ruact")
    end
  end

  describe ".configure / .config" do
    after { described_class.instance_variable_set(:@config, nil) }

    it "returns a Configuration instance" do
      expect(described_class.config).to be_a(Ruact::Configuration)
    end

    it "yields config to configure block" do
      described_class.configure { |c| c.suspense_timeout = 10.0 }
      expect(described_class.config.suspense_timeout).to eq(10.0)
    end

    it "returns the same instance on repeated calls (singleton)" do
      first  = described_class.config
      second = described_class.config
      expect(first).to be(second)
    end

    it "has sensible defaults" do
      config = described_class.config
      expect(config.manifest_path).to be_nil
      expect(config.strict_serialization).to be false
      expect(config.suspense_timeout).to eq(5.0)
      expect(config.vite_dev_server).to eq("http://localhost:5173")
    end
  end

  describe "generator action helpers" do
    # These tests exercise the core file-manipulation logic extracted from the generator
    # using plain Ruby + tmpdir — no Rails::Generators infrastructure required.

    let(:tmpdir) { Dir.mktmpdir("ruact_generator_spec") }

    after { FileUtils.rm_rf(tmpdir) }

    def write_file(relative_path, content)
      full = File.join(tmpdir, relative_path)
      FileUtils.mkdir_p(File.dirname(full))
      File.write(full, content)
      full
    end

    def read_file(relative_path)
      File.read(File.join(tmpdir, relative_path))
    end

    # Story 17.0g — these drive the REAL generator (the reproduction helper that
    # stood here encoded the old always-inject behaviour). The concern goes into
    # ApplicationController only under `--app`.
    describe "ApplicationController injection (Story 17.0g — only under --app)", :story_17_0g do
      require "generators/ruact/install/install_generator"

      let(:controller_content) { "class ApplicationController < ActionController::Base\nend\n" }

      def inject(opts = {})
        original = $stdout
        $stdout = StringIO.new
        Ruact::Generators::InstallGenerator.new([], opts, destination_root: tmpdir).inject_controller_concern
        $stdout.string
      ensure
        $stdout = original
      end

      it "leaves ApplicationController alone by default (island mode)" do
        write_file("app/controllers/application_controller.rb", controller_content)
        inject

        expect(read_file("app/controllers/application_controller.rb")).to eq(controller_content)
      end

      it "injects include Ruact::Controller under --app" do
        write_file("app/controllers/application_controller.rb", controller_content)
        inject(app: true)

        expect(read_file("app/controllers/application_controller.rb")).to include("include Ruact::Controller")
      end

      it "does not duplicate the include when run twice under --app" do
        write_file("app/controllers/application_controller.rb", controller_content)
        inject(app: true)
        inject(app: true)

        expect(read_file("app/controllers/application_controller.rb").scan("Ruact::Controller").size).to eq(1)
      end

      # Review round 1 (17.0g) — the include in another form is still the
      # include: no second one.
      it "recognises include(Ruact::Controller) and ::Ruact::Controller as already there", :aggregate_failures do
        forms = ["  include(Ruact::Controller)", "  include ::Ruact::Controller", "  include Auth, Ruact::Controller"]
        forms.each do |line|
          existing = "class ApplicationController < ActionController::Base\n#{line}\nend\n"
          write_file("app/controllers/application_controller.rb", existing)
          inject(app: true)

          expect(read_file("app/controllers/application_controller.rb")).to eq(existing)
        end
      end

      # Review round 1 (17.0g) — `--app` asked for something; with nowhere to
      # put it, say so.
      it "says where the include goes when --app finds no ApplicationController" do
        expect(inject(app: true))
          .to include("add `include Ruact::Controller` to the controller your pages inherit from")
      end

      # An app installed before 17.0g keeps its include; the install says what
      # mode that is and how to leave it, and removes nothing.
      it "keeps an existing include without --app, and says the app is in whole-app mode", :aggregate_failures do
        existing = "class ApplicationController < ActionController::Base\n  include Ruact::Controller\nend\n"
        write_file("app/controllers/application_controller.rb", existing)

        output = inject

        expect(read_file("app/controllers/application_controller.rb")).to eq(existing)
        expect(output).to include("whole-app mode")
      end
    end

    describe "vite.config.js template (AC#2)" do
      let(:template_path) do
        File.expand_path(
          "../../lib/generators/ruact/install/templates/vite.config.js.tt",
          __dir__
        )
      end

      it "references Ruact.vite_plugin_path in the generated content" do
        expect(File.read(template_path)).to include("Ruact.vite_plugin_path")
      end

      it "does not reference a hardcoded npm package name" do
        content = File.read(template_path)
        expect(content).not_to include("from 'vite-plugin-ruact'")
        expect(content).not_to include('from "vite-plugin-ruact"')
      end
    end

    describe "server-functions scaffold (Story 8.0a — AC8)", :story_8_0a do
      # Reproduces append_gitignore_entries logic from the install generator
      # so the spec can be expressed without a full Rails::Generators::TestCase.
      let(:gitignore_entries) do
        [
          "app/javascript/.ruact/server-functions.ts",
          "tmp/cache/ruact/"
        ]
      end

      # Mirror of the real generator's append_gitignore_entries logic
      # (gem/lib/generators/ruact/install/install_generator.rb). Kept in sync
      # at line-set membership granularity — the previous substring-based
      # version drifted from the real generator after the Chunk 1 review's
      # line-set fix and the Re-run 2026-05-14 patch brings this helper
      # back into parity.
      def append_gitignore_entries(dest_root)
        gitignore = File.join(dest_root, ".gitignore")
        return :no_gitignore unless File.exist?(gitignore)

        existing_lines = File.read(gitignore).each_line.to_set { |line| line.chomp.strip }
        new_entries = gitignore_entries.reject { |e| existing_lines.include?(e) }
        return :already_present if new_entries.empty?

        File.open(gitignore, "a") do |io|
          io.puts
          io.puts "# ruact (Story 8.0a — auto-generated server-functions module)"
          new_entries.each { |entry| io.puts entry }
        end
        :appended
      end

      def create_gitkeep(dest_root)
        keep = File.join(dest_root, "app/javascript/.ruact/.gitkeep")
        FileUtils.mkdir_p(File.dirname(keep))
        return :already_present if File.exist?(keep)

        File.write(keep, "")
        :created
      end

      it "creates .ruact/.gitkeep so the directory is checkable in (Story 8.0a)" do
        result = create_gitkeep(tmpdir)
        expect(result).to eq(:created)
        expect(File).to exist(File.join(tmpdir, "app/javascript/.ruact/.gitkeep"))
      end

      it "appends both .gitignore entries when missing (Story 8.0a)", :aggregate_failures do
        write_file(".gitignore", "/tmp\n")
        append_gitignore_entries(tmpdir)
        content = read_file(".gitignore")
        expect(content).to include("app/javascript/.ruact/server-functions.ts")
        expect(content).to include("tmp/cache/ruact/")
        # Story 9.9 — the v1 parallel `.next` target was demolished; the
        # generator must no longer scaffold its gitignore entry.
        expect(content).not_to include("server-functions.next.ts")
      end

      it "is idempotent — running twice does not duplicate entries (Story 8.0a — pitfall #5)" do
        write_file(".gitignore", "/tmp\n")
        append_gitignore_entries(tmpdir)
        append_gitignore_entries(tmpdir)

        content = read_file(".gitignore")
        expect(content.scan("app/javascript/.ruact/server-functions.ts").size).to eq(1)
        expect(content.scan("tmp/cache/ruact/").size).to eq(1)
      end

      it "does not write to .gitignore when both entries already exist" do
        write_file(".gitignore", "/tmp\napp/javascript/.ruact/server-functions.ts\n" \
                                 "tmp/cache/ruact/\n")
        result = append_gitignore_entries(tmpdir)
        expect(result).to eq(:already_present)
      end

      it "still appends 'tmp/cache/ruact/' when only a longer prefix-matching path is present " \
         "(Re-run 2026-05-14 — line-set semantics, not substring)", :aggregate_failures do
        # The Chunk 1 review's line-set fix makes the real generator append
        # `tmp/cache/ruact/` even when the file already contains a deeper
        # path like `tmp/cache/ruact/some-cache.bin`. The helper used to
        # use substring matching, which would skip the entry — a silent
        # drift between helper and generator. This test pins the helper
        # to the same semantics.
        write_file(".gitignore", "/tmp\ntmp/cache/ruact/some-cache.bin\n")
        append_gitignore_entries(tmpdir)
        content = read_file(".gitignore")
        # Exact-line match: a new "tmp/cache/ruact/" line is appended even
        # though the file already contains "tmp/cache/ruact/some-cache.bin"
        expect(content.each_line.to_a).to include("tmp/cache/ruact/\n")
        expect(content).to include("app/javascript/.ruact/server-functions.ts")
      end
    end

    # REGRESSION (Sprint Change Proposal 2026-06-16 §4.5): a fresh `rails new`
    # crashed `rails generate ruact:install` on Rails 8.1 / Thor because the
    # generator called `destination_root.join(...)` — Thor returns
    # `destination_root` as a String (`File.expand_path`), which has no
    # path-style `#join`, so the installer raised `NoMethodError` before writing
    # a single file. The fix wraps every site in `Pathname(destination_root)`.
    #
    # The "generator action helpers" tests above reimplement the file logic with
    # `File.join`, so they never run Thor's path handling and masked the bug.
    # These tests invoke the REAL generator against a String destination_root, so
    # a revert of the Pathname fix fails loudly here.
    describe "real generator invocation against a String destination_root" do
      require "stringio"
      require "generators/ruact/install/install_generator"

      let(:app_root) { Dir.mktmpdir("ruact_install_real") }

      after { FileUtils.rm_rf(app_root) }

      def build_generator(root)
        Ruact::Generators::InstallGenerator.new([], {}, destination_root: root)
      end

      def silently
        original = $stdout
        $stdout = StringIO.new
        yield
      ensure
        $stdout = original
      end

      before do
        FileUtils.mkdir_p(File.join(app_root, "app/controllers"))
        File.write(File.join(app_root, "app/controllers/application_controller.rb"),
                   "class ApplicationController < ActionController::Base\nend\n")
        FileUtils.mkdir_p(File.join(app_root, "app/views/layouts"))
        File.write(File.join(app_root, "app/views/layouts/application.html.erb"),
                   "<!DOCTYPE html>\n<html>\n  <body>\n    <%= yield %>\n  </body>\n</html>\n")
        File.write(File.join(app_root, ".gitignore"), "/log/*\n")
      end

      it "hands the generator a String destination_root (the exact crashing condition)" do
        expect(build_generator(app_root).destination_root).to be_a(String)
      end

      it "runs every path-touching action without raising and writes the files", :aggregate_failures do
        gen = build_generator(app_root)

        silently do
          expect do
            gen.inject_controller_concern
            gen.advise_app_layout
            gen.create_components_directory
            gen.create_server_functions_directory
            gen.append_gitignore_entries
            gen.create_vite_config
            gen.create_agents_md
          end.not_to raise_error
        end

        # Story 17.0g — island mode by default: ApplicationController untouched.
        expect(File.read(File.join(app_root, "app/controllers/application_controller.rb")))
          .not_to include("Ruact::Controller")
        # Story 17.0b — the install edits no layout of the app.
        expect(File.read(File.join(app_root, "app/views/layouts/application.html.erb")))
          .not_to include("ruact")
        expect(File).to exist(File.join(app_root, "app/javascript/components/.keep"))
        expect(File).to exist(File.join(app_root, "app/javascript/.ruact/.gitkeep"))
        expect(File.read(File.join(app_root, ".gitignore")))
          .to include("app/javascript/.ruact/server-functions.ts")
        # Issue #148 — the runtime types the codegen writes beside it.
        expect(File.read(File.join(app_root, ".gitignore")).lines)
          .to include("app/javascript/.ruact/server-functions-runtime.d.ts\n")
        expect(File).to exist(File.join(app_root, "vite.config.js"))
        expect(File).to exist(File.join(app_root, "AGENTS.md"))
      end
    end
  end

  # Story 14.1 (FR101) — one-command install: `ruact:install` now runs
  # `npm install` by default (behind a stubbable `run_npm_install` seam),
  # skippable via `--skip-npm`, with an npm-on-PATH guard and outcome-aware
  # post-install messaging. The shell-out is ALWAYS stubbed here — no real
  # npm / network call is made in CI. Reuses the "real generator against a
  # String destination_root" pattern (instantiate + call action methods).
  describe "install generator — one-command npm install (Story 14.1 — FR101)", :story_14_1 do
    require "stringio"
    require "generators/ruact/install/install_generator"

    let(:app_root) { Dir.mktmpdir("ruact_install_npm") }

    after { FileUtils.rm_rf(app_root) }

    def build_generator(root, opts = {})
      Ruact::Generators::InstallGenerator.new([], opts, destination_root: root)
    end

    def silently
      original = $stdout
      $stdout = StringIO.new
      yield
    ensure
      $stdout = original
    end

    # Captures and returns the generator's say/say_status stdout for text asserts.
    def capture_stdout
      original = $stdout
      $stdout = StringIO.new
      yield
      $stdout.string
    ensure
      $stdout = original
    end

    describe "--skip-npm class option (AC#2)", :aggregate_failures do
      it "is registered as a boolean class_option defaulting to false" do
        option = Ruact::Generators::InstallGenerator.class_options[:skip_npm]
        expect(option).not_to be_nil
        expect(option.type).to eq(:boolean)
        expect(option.default).to be false
      end
    end

    describe "default run installs JS deps (AC#1, AC#6a)" do
      it "invokes the run_npm_install seam exactly once" do
        gen = build_generator(app_root)
        allow(gen).to receive_messages(npm_on_path?: true, run_npm_install: true)

        silently { gen.install_javascript_dependencies }

        expect(gen).to have_received(:run_npm_install).once
        expect(gen.instance_variable_get(:@npm_outcome)).to eq(:installed)
      end

      it "runs the npm step AFTER the file-producing actions and BEFORE show_post_install_message",
         :aggregate_failures do
        # Thor runs public action methods in SOURCE definition order, so assert
        # on source line numbers (public_instance_methods order is not
        # guaranteed to match definition order). Story 14.2 removed
        # create_javascript_entry; create_vite_config is the last file-writing
        # action before the npm step.
        klass = Ruact::Generators::InstallGenerator
        line = ->(name) { klass.instance_method(name).source_location.last }
        expect(line.call(:create_vite_config)).to be < line.call(:install_javascript_dependencies)
        expect(line.call(:install_javascript_dependencies)).to be < line.call(:show_post_install_message)
      end
    end

    describe "run_npm_install seam (AC#6a)", :aggregate_failures do
      it "shells out `npm install` inside the destination_root" do
        gen = build_generator(app_root)
        allow(gen).to receive(:inside).and_yield
        allow(gen).to receive(:run)

        silently { gen.send(:run_npm_install) }

        expect(gen).to have_received(:inside).with(gen.destination_root)
        expect(gen).to have_received(:run).with("npm install")
      end
    end

    describe "--skip-npm opts out (AC#2, AC#6b)" do
      it "does not invoke the run_npm_install seam and emits a skip notice" do
        gen = build_generator(app_root, { skip_npm: true })
        allow(gen).to receive(:run_npm_install)

        output = capture_stdout { gen.install_javascript_dependencies }

        expect(gen).not_to have_received(:run_npm_install)
        expect(output).to match(/skip/i)
      end
    end

    describe "--pretend dry run", :aggregate_failures do
      # Thor's `run` returns nil under --pretend (the command is previewed, not
      # executed) — that must NOT be misread as an npm failure.
      it "treats a pretend run as a no-op, not an npm failure" do
        gen = build_generator(app_root, { pretend: true })
        allow(gen).to receive_messages(npm_on_path?: true, run_npm_install: nil)

        run_output = capture_stdout { gen.install_javascript_dependencies }

        expect(gen.instance_variable_get(:@npm_outcome)).to eq(:pretend)
        expect(run_output).not_to match(/did not complete|reported a failure/i)
      end
    end

    describe "npm not on PATH (AC#5)", :aggregate_failures do
      it "does not raise, skips the seam, and prints an actionable message naming --skip-npm" do
        gen = build_generator(app_root)
        allow(gen).to receive(:npm_on_path?).and_return(false)
        allow(gen).to receive(:run_npm_install)

        output = nil
        expect { output = capture_stdout { gen.install_javascript_dependencies } }
          .not_to raise_error
        expect(gen).not_to have_received(:run_npm_install)
        expect(output).to include("--skip-npm")
        expect(output).to match(/npm/i)
        expect(output).to match(/node/i)
      end
    end

    describe "post-install message reflects the outcome (AC#3)", :aggregate_failures do
      it "states deps are installed and next step is bin/dev when npm ran" do
        gen = build_generator(app_root)
        allow(gen).to receive_messages(npm_on_path?: true, run_npm_install: true)
        silently { gen.install_javascript_dependencies }

        output = capture_stdout { gen.show_post_install_message }
        expect(output).to include("are installed")
        expect(output).not_to include("not yet installed")
        expect(output).to include("bin/dev")
      end

      # AC#3 — Thor's `run` returns false on a non-zero exit (generators do not
      # exit_on_failure?), so a FAILED `npm install` must NOT report success.
      it "does NOT claim deps are installed when npm install fails (AC#3)" do
        gen = build_generator(app_root)
        allow(gen).to receive_messages(npm_on_path?: true, run_npm_install: false)

        run_output = capture_stdout { gen.install_javascript_dependencies }
        message    = capture_stdout { gen.show_post_install_message }

        expect(gen.instance_variable_get(:@npm_outcome)).to eq(:failed)
        expect(run_output).to match(/did not complete|failure/i)
        expect(message).not_to include("are installed")
        expect(message).to include("not yet installed")
        expect(message).to include("bin/dev")
      end

      # Island mode is the default: "any ERB view" was untrue — a component
      # renders only in a page whose controller includes Ruact::Controller.
      it "does not promise any ERB view in island mode" do
        gen = build_generator(app_root, { skip_npm: true })
        silently { gen.install_javascript_dependencies }

        output = capture_stdout { gen.show_post_install_message }
        expect(output).not_to include("any ERB view")
        expect(output).to include("an ERB view of a ruact page")
      end

      it "tells the developer to install manually then bin/dev when skipped" do
        gen = build_generator(app_root, { skip_npm: true })
        silently { gen.install_javascript_dependencies }

        output = capture_stdout { gen.show_post_install_message }
        expect(output).to include("not yet installed")
        expect(output).to include("npm install")
        expect(output).to include("bin/dev")
      end
    end
  end

  # Story 14.2 (FR104) — the generator no longer leaks ruact plumbing into the
  # user's tree. After a fresh install, `app/javascript/` holds only the user's
  # `components/` (+ the gitignored typed `.ruact/server-functions.ts`); the
  # bootstrap entry is the virtual module `virtual:ruact/bootstrap`, and
  # `flight-client.js` / `ruact-router.js` live inside the gem.
  describe "install generator — hidden plumbing, no app/javascript leak (Story 14.2 — FR104)", :story_14_2 do
    require "stringio"
    require "generators/ruact/install/install_generator"

    let(:app_root) { Dir.mktmpdir("ruact_install_1402") }

    after { FileUtils.rm_rf(app_root) }

    def build_generator(root, opts = {})
      Ruact::Generators::InstallGenerator.new([], opts, destination_root: root)
    end

    def silently
      original = $stdout
      $stdout = StringIO.new
      yield
    ensure
      $stdout = original
    end

    before do
      FileUtils.mkdir_p(File.join(app_root, "app/controllers"))
      File.write(File.join(app_root, "app/controllers/application_controller.rb"),
                 "class ApplicationController < ActionController::Base\nend\n")
      FileUtils.mkdir_p(File.join(app_root, "app/views/layouts"))
      File.write(File.join(app_root, "app/views/layouts/application.html.erb"),
                 "<!DOCTYPE html>\n<html>\n  <body>\n    <%= yield %>\n  </body>\n</html>\n")
      File.write(File.join(app_root, ".gitignore"), "/log/*\n")
    end

    it "does NOT define a create_javascript_entry action (no application.jsx writer)" do
      expect(Ruact::Generators::InstallGenerator.instance_methods).not_to include(:create_javascript_entry)
    end

    it "no longer ships the application.jsx template (its source moved into the gem runtime)" do
      template = File.expand_path(
        "../../lib/generators/ruact/install/templates/application.jsx.tt", __dir__
      )
      expect(File).not_to exist(template)
    end

    it "writes no application.jsx / flight-client.js / ruact-router.js into app/javascript", :aggregate_failures do
      gen = build_generator(app_root)
      silently do
        gen.create_components_directory
        gen.create_server_functions_directory
        gen.append_gitignore_entries
        gen.create_vite_config
      end

      expect(File).not_to exist(File.join(app_root, "app/javascript/application.jsx"))
      expect(File).not_to exist(File.join(app_root, "app/javascript/flight-client.js"))
      expect(File).not_to exist(File.join(app_root, "app/javascript/ruact-router.js"))
      # The user's components dir + the typed registry scaffold still exist.
      expect(File).to exist(File.join(app_root, "app/javascript/components/.keep"))
      expect(File).to exist(File.join(app_root, "app/javascript/.ruact/.gitkeep"))
    end

    it "keeps the .ruact/server-functions.ts gitignore entry unchanged (server-functions.ts stays)" do
      gen = build_generator(app_root)
      silently { gen.append_gitignore_entries }
      expect(File.read(File.join(app_root, ".gitignore")))
        .to include("app/javascript/.ruact/server-functions.ts")
    end

    describe "migration advisory for an earlier-layout app (AC7 — no half-wired state)" do
      def capture_stdout
        original = $stdout
        $stdout = StringIO.new
        yield
        $stdout.string
      ensure
        $stdout = original
      end

      it "prints the exact delete steps + virtual entry when stale plumbing files exist", :aggregate_failures do
        %w[application.jsx flight-client.js ruact-router.js].each do |f|
          FileUtils.mkdir_p(File.join(app_root, "app/javascript"))
          File.write(File.join(app_root, "app/javascript", f), "// stale\n")
        end
        gen = build_generator(app_root)
        output = capture_stdout { gen.advise_plumbing_migration }

        expect(output).to match(/earlier ruact layout detected/i)
        expect(output).to include("delete app/javascript/application.jsx")
        expect(output).to include("delete app/javascript/flight-client.js")
        expect(output).to include("delete app/javascript/ruact-router.js")
        expect(output).to include(described_class.bootstrap_virtual_id)
        expect(output).to include("ruact_js_assets")
      end

      it "is a no-op on a fresh install (no stale files → no notice)" do
        gen = build_generator(app_root)
        output = capture_stdout { gen.advise_plumbing_migration }
        expect(output).to be_empty
      end
    end

    describe "vite.config input targets the virtual bootstrap (AC3 — single source of truth)" do
      let(:template_path) do
        File.expand_path("../../lib/generators/ruact/install/templates/vite.config.js.tt", __dir__)
      end

      it "renders the input from Ruact.bootstrap_virtual_id, not a hardcoded application.jsx", :aggregate_failures do
        content = File.read(template_path)
        expect(content).to include("Ruact.bootstrap_virtual_id")
        # The `input:` line must NOT hardcode the old application.jsx entry
        # (a prose mention in a comment is fine — only the directive matters).
        expect(content).not_to match(%r{input:\s*['"]app/javascript/application\.jsx['"]})
      end

      it "the generated input equals the id the ViewHelper/prod manifest lookup uses (no drift)" do
        gen = build_generator(app_root)
        silently { gen.create_vite_config }
        generated = File.read(File.join(app_root, "vite.config.js"))
        expect(generated).to include("input: '#{described_class.bootstrap_virtual_id}'")
      end

      it "leaves an existing vite.config.js untouched when --force is not passed" do
        File.write(File.join(app_root, "vite.config.js"), "// hand-written\n")
        gen = build_generator(app_root)
        silently { gen.create_vite_config }
        expect(File.read(File.join(app_root, "vite.config.js"))).to eq("// hand-written\n")
      end

      it "actually regenerates an existing vite.config.js under --force (the message's promise)", :aggregate_failures do
        File.write(File.join(app_root, "vite.config.js"), "// hand-written\n")
        gen = build_generator(app_root, { force: true })
        silently { gen.create_vite_config }
        regenerated = File.read(File.join(app_root, "vite.config.js"))
        expect(regenerated).not_to include("hand-written")
        expect(regenerated).to include("input: '#{described_class.bootstrap_virtual_id}'")
      end
    end
  end

  # Story 14.6 (FR101, Epic 14 DoD) — `ruact:install` now emits the missing
  # launch pieces so the literal `bin/dev` produces a working app: a
  # `package.json` (so 14.1's `npm install` resolves React + Vite) and a
  # `Procfile.dev` + foreman `bin/dev` that boot BOTH Rails and the Vite dev
  # server. Each is guarded (non-clobbering, --force overwrites) and idempotent.
  describe "install generator — launch files: package.json + Procfile.dev + bin/dev (Story 14.6)",
           :story_14_6 do
    require "stringio"
    require "generators/ruact/install/install_generator"

    let(:app_root) { Dir.mktmpdir("ruact_install_1406") }

    after { FileUtils.rm_rf(app_root) }

    def build_generator(root, opts = {})
      Ruact::Generators::InstallGenerator.new([], opts, destination_root: root)
    end

    def silently
      original = $stdout
      $stdout = StringIO.new
      yield
    ensure
      $stdout = original
    end

    describe "create_package_json (AC#1 — JS deps to install)", :aggregate_failures do
      it "writes a package.json declaring React + Vite (and a `dev` script)" do
        gen = build_generator(app_root)
        silently { gen.create_package_json }

        path = File.join(app_root, "package.json")
        expect(File).to exist(path)
        pkg = JSON.parse(File.read(path))
        expect(pkg.dig("dependencies", "react")).to be_a(String)
        expect(pkg.dig("dependencies", "react-dom")).to be_a(String)
        expect(pkg.dig("devDependencies", "vite")).to be_a(String)
        expect(pkg.dig("devDependencies", "@vitejs/plugin-react")).to be_a(String)
        expect(pkg.dig("scripts", "dev")).to eq("vite")
        expect(pkg["type"]).to eq("module")
      end

      it "does NOT list the bundled ruact Vite plugin as an npm dependency " \
         "(vite.config loads it from the gem, asking Bundler)" do
        gen = build_generator(app_root)
        silently { gen.create_package_json }
        expect(File.read(File.join(app_root, "package.json"))).not_to include("vite-plugin-ruact")
      end

      it "derives a valid lowercase npm name from the app directory" do
        gen = build_generator(app_root)
        silently { gen.create_package_json }
        name = JSON.parse(File.read(File.join(app_root, "package.json")))["name"]
        expect(name).to match(/\A[a-z0-9._-]+\z/)
      end

      it "leaves an existing package.json untouched without --force (non-clobbering)" do
        File.write(File.join(app_root, "package.json"), %({ "name": "mine" }\n))
        gen = build_generator(app_root)
        silently { gen.create_package_json }
        expect(File.read(File.join(app_root, "package.json"))).to eq(%({ "name": "mine" }\n))
      end

      it "overwrites an existing package.json under --force" do
        File.write(File.join(app_root, "package.json"), %({ "name": "mine" }\n))
        gen = build_generator(app_root, { force: true })
        silently { gen.create_package_json }
        expect(File.read(File.join(app_root, "package.json"))).to include("\"vite\"")
      end
    end

    describe "create_launch_files (Epic DoD — bin/dev boots both processes)", :aggregate_failures do
      it "writes Procfile.dev with BOTH a Rails web process and a Vite process" do
        gen = build_generator(app_root)
        silently { gen.create_launch_files }

        procfile = File.read(File.join(app_root, "Procfile.dev"))
        expect(procfile).to match(/^web:.*rails server/)
        expect(procfile).to match(/^vite:.*npm run dev/)
      end

      it "writes an executable bin/dev that execs foreman against Procfile.dev" do
        gen = build_generator(app_root)
        silently { gen.create_launch_files }

        dev = File.join(app_root, "bin/dev")
        expect(File).to exist(dev)
        expect(File).to be_executable(dev)
        body = File.read(dev)
        expect(body).to include("foreman start -f Procfile.dev")
        expect(body).to include("gem install foreman")
      end

      # Live clean-room fix — ruact OWNS bin/dev. `rails new` (Rails 8.x) writes a
      # bin/dev that starts ONLY `rails server`; left in place, Vite never runs,
      # the client manifest is never written, and the first render 500s. So the
      # foreman launcher must TAKE OVER that default rather than skip it.
      it "takes ownership of the Rails-default bin/dev (one that only runs rails server)" do
        FileUtils.mkdir_p(File.join(app_root, "bin"))
        File.write(File.join(app_root, "bin/dev"),
                   %(#!/usr/bin/env ruby\nexec "./bin/rails", "server", *ARGV\n))

        gen = build_generator(app_root)
        silently { gen.create_launch_files }

        body = File.read(File.join(app_root, "bin/dev"))
        expect(body).to include("foreman start -f Procfile.dev")
        expect(body).not_to include('exec "./bin/rails", "server"')
        expect(File).to be_executable(File.join(app_root, "bin/dev"))
      end

      # Idempotency (invariant 14.1) — re-running the generator must not churn:
      # the bin/dev we wrote already drives Procfile.dev, so the second run skips
      # it. (Detection is content-based: our launcher execs foreman against
      # Procfile.dev, so a marker comment proves the file was NOT rewritten.)
      it "is idempotent — a second run does not rewrite the foreman bin/dev it already wrote" do
        gen = build_generator(app_root)
        silently { gen.create_launch_files }

        marked = "#{File.read(File.join(app_root, 'bin/dev'))}# ruact-idempotency-marker\n"
        File.write(File.join(app_root, "bin/dev"), marked)

        gen2 = build_generator(app_root)
        silently { gen2.create_launch_files }
        expect(File.read(File.join(app_root, "bin/dev"))).to include("# ruact-idempotency-marker")
      end

      # Codex R1 — detection must be stricter than a bare `include?("Procfile.dev")`:
      # a bin/dev that only NAMES Procfile.dev in a comment (but still runs only
      # `rails server`) must be taken over, not skipped — else the 500 survives.
      it "takes ownership when Procfile.dev appears only in a comment (runs only rails server)" do
        FileUtils.mkdir_p(File.join(app_root, "bin"))
        File.write(File.join(app_root, "bin/dev"),
                   %(#!/usr/bin/env ruby\n# TODO: switch to Procfile.dev + foreman one day\n) +
                   %(exec "./bin/rails", "server", *ARGV\n))

        gen = build_generator(app_root)
        silently { gen.create_launch_files }

        body = File.read(File.join(app_root, "bin/dev"))
        expect(body).to include("foreman start -f Procfile.dev")
        expect(body).not_to include('exec "./bin/rails", "server"')
      end

      # Codex R2/R3 — a runner name that is only MENTIONED (not invoked as the
      # command) must not count as a real launcher. Each of these bin/dev files
      # names "foreman"/"Procfile.dev" somewhere but actually runs `rails server`,
      # so each must be taken over (else the original 500 survives).
      [
        ["echoed in a string",
         %(echo "switch to: foreman start -f Procfile.dev"\nexec ./bin/rails server\n)],
        ["assigned to a variable",
         %(MSG="switch to: foreman start -f Procfile.dev"\nexec ./bin/rails server\n)],
        ["named inside a command -v test",
         %(if command -v foreman; then echo Procfile.dev; fi\nexec ./bin/rails server\n)],
        ["referenced only in an inline comment on a runner diagnostic line",
         %(foreman --version # TODO: switch to Procfile.dev\nexec ./bin/rails server\n)],
        ["a runner look-alike command (not the real runner)",
         %(foreman-old start -f Procfile.dev\nexec ./bin/rails server\n)]
      ].each do |(label, contents)|
        it "takes ownership when a foreman command is only #{label} (still runs rails server)" do
          FileUtils.mkdir_p(File.join(app_root, "bin"))
          File.write(File.join(app_root, "bin/dev"), "#!/usr/bin/env bash\n#{contents}")

          gen = build_generator(app_root)
          silently { gen.create_launch_files }

          body = File.read(File.join(app_root, "bin/dev"))
          expect(body).to include("gem install foreman")
          expect(body).not_to include("exec ./bin/rails server")
        end
      end

      # Non-clobbering of a DELIBERATE foreman launcher — a developer's own
      # bin/dev that already drives Procfile.dev is ruact-compatible and is left
      # untouched (it boots Vite via the same Procfile.dev ruact writes).
      it "leaves a developer's existing foreman launcher (driving Procfile.dev) untouched" do
        FileUtils.mkdir_p(File.join(app_root, "bin"))
        File.write(File.join(app_root, "bin/dev"),
                   "#!/usr/bin/env bash\n# my custom launcher\nexec foreman start -f Procfile.dev\n")

        gen = build_generator(app_root)
        silently { gen.create_launch_files }
        expect(File.read(File.join(app_root, "bin/dev"))).to include("# my custom launcher")
      end

      it "overwrites even a Procfile.dev-driving launcher under --force" do
        FileUtils.mkdir_p(File.join(app_root, "bin"))
        File.write(File.join(app_root, "bin/dev"),
                   "#!/usr/bin/env bash\n# my custom launcher\nexec foreman start -f Procfile.dev\n")

        gen = build_generator(app_root, { force: true })
        silently { gen.create_launch_files }
        body = File.read(File.join(app_root, "bin/dev"))
        expect(body).to include("gem install foreman")
        expect(body).not_to include("# my custom launcher")
      end
    end

    describe "action ordering (npm install needs package.json on disk first)" do
      it "defines create_package_json BEFORE install_javascript_dependencies", :aggregate_failures do
        klass = Ruact::Generators::InstallGenerator
        line = ->(name) { klass.instance_method(name).source_location.last }
        expect(line.call(:create_package_json)).to be < line.call(:install_javascript_dependencies)
        expect(line.call(:create_launch_files)).to be < line.call(:install_javascript_dependencies)
      end
    end
  end

  # Story 15.1 (FR105) — `ruact:install` emits an AGENTS.md teaching coding
  # agents the ruact conventions, traps, and verification commands. The ruact
  # content is delimited by explicit markers so re-runs are idempotent, a
  # user-authored AGENTS.md is appended to (never clobbered), and --force
  # refreshes ONLY the marked section. Content assertions grep stable tokens
  # (commands, file paths, API names) — never full-file snapshots, since later
  # stories (15.2/15.3/15.4) deliberately evolve the prose.
  describe "install generator — AGENTS.md emission (Story 15.1 — FR105)", :story_15_1 do
    require "stringio"
    require "generators/ruact/install/install_generator"

    let(:app_root) { Dir.mktmpdir("ruact_install_1501") }
    let(:agents_md_path) { File.join(app_root, "AGENTS.md") }
    let(:begin_marker) { "<!-- ruact:begin -->" }
    let(:end_marker) { "<!-- ruact:end -->" }
    let(:template_path) do
      File.expand_path("../../lib/generators/ruact/install/templates/AGENTS.md.tt", __dir__)
    end

    after { FileUtils.rm_rf(app_root) }

    def build_generator(root, opts = {})
      Ruact::Generators::InstallGenerator.new([], opts, destination_root: root)
    end

    def silently
      original = $stdout
      $stdout = StringIO.new
      yield
    ensure
      $stdout = original
    end

    # Captures and returns the generator's say/say_status stdout for text asserts.
    def capture_stdout
      original = $stdout
      $stdout = StringIO.new
      yield
      $stdout.string
    ensure
      $stdout = original
    end

    describe "fresh emission (AC#1)" do
      it "creates AGENTS.md delimited by the ruact markers", :aggregate_failures do
        silently { build_generator(app_root).create_agents_md }

        expect(File).to exist(agents_md_path)
        content = File.read(agents_md_path)
        expect(content).to start_with(begin_marker)
        expect(content.rstrip).to end_with(end_marker)
      end

      it "covers the model, codegen, queries and verification areas", :aggregate_failures do
        silently { build_generator(app_root).create_agents_md }
        content = File.read(agents_md_path)

        # The verb rule (mutations = non-GET routed actions on Ruact::Server)
        expect(content).to include("Ruact::Server")
        expect(content).to include("non-GET")
        # Route-driven codegen: ground-truth file + regenerate command
        expect(content).to include("app/javascript/.ruact/server-functions.ts")
        expect(content).to include("bin/rails ruact:server_functions:generate")
        # Queries (reads)
        expect(content).to include("Ruact::Query")
        expect(content).to include("app/queries/")
        expect(content).to include("ruact_queries")
        expect(content).to include("useQuery")
        # Verification commands (the only two that exist today)
        expect(content).to include("bin/rails ruact:doctor")
        # Docs pointers
        expect(content).to include("https://ruact.dev")
        expect(content).to include("llms.txt")
      end

      it "covers the five traps and the safety areas", :aggregate_failures do
        silently { build_generator(app_root).create_agents_md }
        content = File.read(agents_md_path)

        # Trap 1 — every component tag closes; a pair passes its ERB as children (Story 18-2)
        expect(content).to include("**Every component tag closes.**")
        expect(content).to include("component as `children`")
        # ... and a loop of items holding components keys each item (Story 18-3)
        expect(content).to include("`data-react-key`")
        # Trap 2 — Ruby (not JS) inside {} props
        expect(content).to include("Ruby, not JavaScript")
        # Trap 3 — Accept-header dual shape (exact application/json)
        expect(content).to include("Accept")
        expect(content).to include("application/json")
        # Trap 4 — ruact_errors fall-through
        expect(content).to include("ruact_errors")
        # ... and, in React, the Form component instead of a form action (Issue #148)
        expect(content).to include("`<Form action={fn}>` (from `@/.ruact/server-functions`")
        expect(content).to include("fall-through")
        # Trap 5 — name derivation from routes
        expect(content).to include("createPost")
        expect(content).to include("ruact_function_name")
        # Serialization allowlist
        expect(content).to include("ruact_props")
        expect(content).to include("strict_serialization")
        # SGID helpers (purpose + expiry required grain)
        expect(content).to include("Ruact.signed_global_id")
        expect(content).to include("Ruact.locate_signed")
      end

      it "makes no claim before its artifact (AC#4 — content honesty)", :aggregate_failures do
        silently { build_generator(app_root).create_agents_md }
        content = File.read(agents_md_path)

        # (The loud children `PreprocessorError` is Story 15.2's shipped
        # artifact, and the `--json` introspection commands are Story 15.3's —
        # both may now be claimed; see the `:story_15_2` / `:story_15_3` guards
        # below that PIN each claim's presence. Story 15.4's public render
        # helpers are now shipped too — see the `:story_15_4` guard below.)
        #
        # tsc does not run in a fresh install (no typescript devDep / tsconfig) —
        # it may only appear conditionally phrased (D1).
        expect(content).to match(/if your app has typescript tooling/i) if content.include?("tsc")
        # Volatile strings must not be quoted: no gem version pins.
        expect(content).not_to match(/\b0\.0\.\d+\b/)
      end

      # Story 15.2 (D2) — now that the loud children error is a shipped artifact,
      # trap #1 truthfully claims it fails LOUDLY (was "fails silently" in 15.1).
      it "trap #1 claims the loud PreprocessorError (Story 15.2 D2)", :aggregate_failures, :story_15_2 do
        silently { build_generator(app_root).create_agents_md }
        content = File.read(agents_md_path)

        expect(content).to include("PreprocessorError")
        expect(content).to match(/fail LOUDLY/i)
        expect(content).not_to match(/fail silently/i)
      end

      # Story 15.3 (D2) — now that the `--json` introspection surface is a shipped
      # artifact, the "Verify your work" section references it (relaxes the 15.1
      # honesty guard above). This PINS the claim AND its EXPERIMENTAL framing so
      # the template never presents the JSON shape as a stable contract.
      it "references --json introspection as EXPERIMENTAL (15.3 D2)", :aggregate_failures, :story_15_3 do
        silently { build_generator(app_root).create_agents_md }
        content = File.read(agents_md_path)

        expect(content).to include("ruact:routes -- --json")
        expect(content).to include("ruact:doctor")
        expect(content).to include("Append `-- --json`")
        expect(content).to match(/EXPERIMENTAL/)
        expect(content).to include("schema_version")
      end

      # Story 15.4 (D6) — now that the public render-assertion helpers are a
      # shipped artifact (FR108), the "Verify your work" section references them.
      # This PINS the claim (name + explicit require + the JSON-vs-Flight rule)
      # so it stays consistent with `website/public/llms.txt`.
      it "references the ruact/testing render helpers (15.4 D6)", :aggregate_failures, :story_15_4 do
        silently { build_generator(app_root).create_agents_md }
        content = File.read(agents_md_path)

        expect(content).to include(%(require "ruact/testing"))
        expect(content).to include("have_ruact_component")
        expect(content).to include("JSON.parse(response.body)")
      end
    end

    describe "idempotency (AC#2 — double-run zero diff)" do
      it "leaves the file byte-identical on a second run and reports a skip", :aggregate_failures do
        silently { build_generator(app_root).create_agents_md }
        first = File.read(agents_md_path)

        output = capture_stdout { build_generator(app_root).create_agents_md }

        expect(File.read(agents_md_path)).to eq(first)
        expect(output).to include("skip")
      end
    end

    describe "append mode (AC#2 — user-authored AGENTS.md)" do
      let(:user_content) { "# My app\n\nUse pnpm here. Never touch config/secrets.yml.\n" }

      it "appends the marked section preserving every pre-existing user byte", :aggregate_failures do
        File.write(agents_md_path, user_content)

        silently { build_generator(app_root).create_agents_md }
        content = File.read(agents_md_path)

        expect(content).to start_with(user_content)
        expect(content.scan(begin_marker).count).to eq(1)
        expect(content.scan(end_marker).count).to eq(1)
        expect(content).to include("\n\n#{begin_marker}")
      end

      it "blank-line separates the section when the user file lacks a trailing newline" do
        File.write(agents_md_path, "# My app — no trailing newline")

        silently { build_generator(app_root).create_agents_md }

        expect(File.read(agents_md_path))
          .to include("# My app — no trailing newline\n\n#{begin_marker}")
      end

      it "appending then re-running is idempotent (skip, zero diff)" do
        File.write(agents_md_path, user_content)
        silently { build_generator(app_root).create_agents_md }
        appended = File.read(agents_md_path)

        silently { build_generator(app_root).create_agents_md }

        expect(File.read(agents_md_path)).to eq(appended)
      end
    end

    describe "--force refresh (AC#2 — marked-block-only)" do
      it "replaces ONLY the between-marker content, never user bytes outside", :aggregate_failures do
        silently { build_generator(app_root).create_agents_md }
        section = File.read(agents_md_path)
        stale = section.sub("## Five traps", "## STALE CONTENT FROM AN OLDER GEM")
        File.write(agents_md_path, "# mine, above\n\n#{stale}\n# mine, below\n")

        silently { build_generator(app_root, { force: true }).create_agents_md }
        content = File.read(agents_md_path)

        expect(content).to start_with("# mine, above\n")
        expect(content).to end_with("# mine, below\n")
        expect(content).to include("## Five traps")
        expect(content).not_to include("STALE CONTENT FROM AN OLDER GEM")
        expect(content.scan(begin_marker).count).to eq(1)
      end

      it "creates the file under --force when none exists" do
        silently { build_generator(app_root, { force: true }).create_agents_md }
        expect(File.read(agents_md_path)).to include(begin_marker)
      end
    end

    # Codex R1 — an incomplete marker state is ambiguous in BOTH directions
    # (appending would duplicate content next to a stray marker; replacing
    # would guess the range), so the only byte-safe move is warn + no-op.
    describe "broken marker pair (byte-safety)" do
      [
        ["a begin marker without its end marker",
         "# mine\n\n<!-- ruact:begin -->\ntruncated ruact section, no end marker\n"],
        ["an end marker without its begin marker",
         "# mine\n\nstray tail of a ruact section\n<!-- ruact:end -->\n"],
        ["an end marker preceding the begin marker",
         "# mine\n\n<!-- ruact:end -->\nreversed\n<!-- ruact:begin -->\n"],
        # Codex R2 — a VALID pair plus stray extra markers is still ambiguous:
        # skip/refresh would leave (or eat past) the unmatched marker.
        ["a stray end marker before a valid pair",
         "<!-- ruact:end -->\nstray\n\n<!-- ruact:begin -->\nsection\n<!-- ruact:end -->\n"],
        ["a stray begin marker after a valid pair",
         "<!-- ruact:begin -->\nsection\n<!-- ruact:end -->\n\nstray\n<!-- ruact:begin -->\n"],
        ["two complete marker pairs",
         "<!-- ruact:begin -->\none\n<!-- ruact:end -->\n\n<!-- ruact:begin -->\ntwo\n<!-- ruact:end -->\n"]
      ].each do |(label, broken)|
        it "warns and leaves the file untouched with #{label} (no --force)", :aggregate_failures do
          File.write(agents_md_path, broken)

          output = capture_stdout { build_generator(app_root).create_agents_md }

          expect(File.read(agents_md_path)).to eq(broken)
          expect(output).to include("warn")
        end

        it "warns and leaves the file untouched with #{label} (--force)", :aggregate_failures do
          File.write(agents_md_path, broken)

          output = capture_stdout { build_generator(app_root, { force: true }).create_agents_md }

          expect(File.read(agents_md_path)).to eq(broken)
          expect(output).to include("warn")
        end
      end
    end

    describe "action ordering + template budget" do
      it "defines create_agents_md BEFORE install_javascript_dependencies" do
        klass = Ruact::Generators::InstallGenerator
        line = ->(name) { klass.instance_method(name).source_location.last }
        expect(line.call(:create_agents_md)).to be < line.call(:install_javascript_dependencies)
      end

      # AC#3 tripwire — the ~150-line budget is the epic's scope probe; the
      # tripwire's tolerance is 160 (the tripwire's, not the product contract's).
      it "keeps the template body at or under 160 lines" do
        expect(File.read(template_path).lines.count).to be <= 160
      end
    end
  end

  # The `--shadcn` prerequisites. The gap these close is concrete: shadcn's CLI
  # aborts on a ruact app with "No Tailwind CSS configuration found" and "Could
  # not find valid path aliases", because a ruact app ships neither Tailwind nor
  # a tsconfig.json. Without them `ruact:scaffold --shadcn` emitted components
  # whose classes resolved to nothing — styled markup with no styles.
  describe "install generator — --shadcn prerequisites" do
    require "stringio"
    require "generators/ruact/install/install_generator"

    let(:app_root) { Dir.mktmpdir("ruact_install_shadcn") }

    after { FileUtils.rm_rf(app_root) }

    def build_generator(root, opts = {})
      Ruact::Generators::InstallGenerator.new([], opts, destination_root: root)
    end

    def silently
      original = $stdout
      $stdout = StringIO.new
      yield
    ensure
      $stdout = original
    end

    def read(relative)
      File.read(File.join(app_root, relative))
    end

    describe "with --shadcn", :aggregate_failures do
      let(:generator) { build_generator(app_root, shadcn: true) }

      it "writes the Tailwind entry shadcn points components.json at" do
        silently { generator.create_shadcn_prerequisites }

        expect(File).to exist(File.join(app_root, "app/javascript/styles/globals.css"))
        expect(read("app/javascript/styles/globals.css")).to include('@import "tailwindcss"')
      end

      it "writes the tsconfig import alias shadcn probes for" do
        silently { generator.create_shadcn_prerequisites }

        tsconfig = JSON.parse(read("tsconfig.json"))
        expect(tsconfig.dig("compilerOptions", "paths", "@/*")).to eq(["app/javascript/*"])
      end

      it "creates the builds directory Propshaft serves the compiled stylesheet from" do
        silently { generator.create_shadcn_prerequisites }

        expect(File).to exist(File.join(app_root, "app/assets/builds/.keep"))
      end

      it "declares Tailwind in package.json with a build:css script" do
        silently { generator.create_package_json }

        pkg = JSON.parse(read("package.json"))
        expect(pkg.dig("devDependencies", "tailwindcss")).to be_a(String)
        expect(pkg.dig("devDependencies", "@tailwindcss/cli")).to be_a(String)
        expect(pkg.dig("devDependencies", "tw-animate-css")).to be_a(String)
        expect(pkg.dig("scripts", "build:css")).to include("app/assets/builds/tailwind.css")
      end

      it "adds a css watch process so bin/dev rebuilds the stylesheet" do
        silently { generator.create_launch_files }

        expect(read("Procfile.dev")).to match(/^css: .*tailwind\.css --watch=always$/)
      end

      # Plain `--watch` exits 0 when stdin closes, and foreman then stops Rails
      # and Vite with it: bin/dev without a terminal (an agent, CI, Docker)
      # went down in silence.
      it "keeps the css watcher alive when stdin is closed (--watch=always)" do
        silently { generator.create_launch_files }

        expect(read("Procfile.dev")).not_to match(/--watch$/)
      end

      it "gitignores the compiled stylesheet (a build artifact of globals.css)" do
        File.write(File.join(app_root, ".gitignore"), "/log/*\n")
        silently { generator.append_gitignore_entries }

        expect(read(".gitignore")).to include("app/assets/builds/tailwind.css")
      end

      # The one thing a reader cannot guess: current shadcn defaults to Base UI,
      # but the components the scaffold generates import Radix primitives.
      it "prints the two shadcn commands, pinning --base radix" do
        expect { generator.send(:show_shadcn_next_steps) }
          .to output(/npx shadcn@latest init --base radix/).to_stdout
      end

      it "prints the complete add-list, so the scaffold pre-flight cannot fail on a gap" do
        expect { generator.send(:show_shadcn_next_steps) }
          .to output(/add button input textarea switch select label badge table alert-dialog dropdown-menu/)
          .to_stdout
      end
    end

    # Adding shadcn to an app that already ran the install is the path Getting
    # Started documents. Both files already exist then, and skipping them left
    # Tailwind undeclared: `shadcn init` aborted with "No Tailwind CSS
    # configuration found" right after the generator said all was in place.
    describe "with --shadcn on an app that already ran the install", :aggregate_failures do
      let(:generator) { build_generator(app_root, shadcn: true) }
      let(:existing_pkg) do
        { "name" => "blog", "private" => true,
          "scripts" => { "dev" => "vite" },
          "devDependencies" => { "vite" => "^6.0.7" } }
      end

      def write(relative, body)
        File.write(File.join(app_root, relative), body)
      end

      it "adds the Tailwind devDependencies and build:css, keeping everything else" do
        write("package.json", JSON.pretty_generate(existing_pkg))
        silently { generator.create_package_json }

        pkg = JSON.parse(read("package.json"))
        expect(pkg["devDependencies"]).to include("vite" => "^6.0.7", "tailwindcss" => "^4.0.0",
                                                  "@tailwindcss/cli" => "^4.0.0", "tw-animate-css" => "^1.0.0")
        expect(pkg.dig("scripts", "build:css")).to include("app/assets/builds/tailwind.css")
        expect(pkg.dig("scripts", "dev")).to eq("vite")
        expect(pkg["name"]).to eq("blog")
      end

      it "never overwrites a version or script the app already declares" do
        existing_pkg["devDependencies"]["tailwindcss"] = "4.1.2"
        existing_pkg["scripts"]["build:css"] = "my-own-build"
        write("package.json", JSON.pretty_generate(existing_pkg))
        silently { generator.create_package_json }

        pkg = JSON.parse(read("package.json"))
        expect(pkg.dig("devDependencies", "tailwindcss")).to eq("4.1.2")
        expect(pkg.dig("scripts", "build:css")).to eq("my-own-build")
      end

      it "leaves an unparseable package.json alone and stops claiming the setup is in place" do
        write("package.json", "{ not json")
        silently { generator.create_package_json }
        expect(read("package.json")).to eq("{ not json")

        expect { generator.send(:show_shadcn_next_steps) }
          .to output(a_string_including("NOT all in place")).to_stdout
        expect { generator.send(:show_shadcn_next_steps) }
          .not_to output(/prerequisites are in place/).to_stdout
      end

      it "appends the css process to an existing Procfile.dev" do
        write("Procfile.dev", "web: bin/rails server -p 3000\nvite: npm run dev")
        silently { generator.create_launch_files }

        expect(read("Procfile.dev")).to eq(
          "web: bin/rails server -p 3000\nvite: npm run dev\n#{Ruact::Generators::InstallGenerator::SHADCN_CSS_PROCESS}\n"
        )
      end

      it "is idempotent: a second run adds nothing" do
        write("package.json", JSON.pretty_generate(existing_pkg))
        write("Procfile.dev", "web: bin/rails server -p 3000\nvite: npm run dev\n")
        2.times do
          silently do
            generator.create_package_json
            generator.create_launch_files
          end
        end

        expect(read("Procfile.dev").scan(/^css:/).size).to eq(1)
        expect(JSON.parse(read("package.json"))["devDependencies"].keys.count("tailwindcss")).to eq(1)
      end

      def next_steps_output
        out = StringIO.new
        original = $stdout
        $stdout = out
        generator.send(:show_shadcn_next_steps)
        out.string
      ensure
        $stdout = original
      end

      # tailwindcss-rails compiles its OWN entry into the same builds file;
      # globals.css (where shadcn writes its tokens) would never be compiled.
      it "reports, rather than accepts, a css process that does not build globals.css" do
        write("Procfile.dev", "web: bin/rails server\ncss: bin/rails tailwindcss:watch\n")
        silently { generator.create_launch_files }

        expect(read("Procfile.dev")).to eq("web: bin/rails server\ncss: bin/rails tailwindcss:watch\n")
        expect(next_steps_output).to include("NOT all in place").and include("tailwindcss:watch")
      end

      it "accepts a Procfile.dev that already builds globals.css" do
        body = "web: bin/rails server\n#{Ruact::Generators::InstallGenerator::SHADCN_CSS_PROCESS}\n"
        write("Procfile.dev", body)
        silently { generator.create_launch_files }

        expect(read("Procfile.dev")).to eq(body)
        expect(next_steps_output).to include("prerequisites are in place")
      end

      it "ignores comment lines that mention tailwind" do
        write("Procfile.dev", "web: bin/rails server\n# TODO: add tailwind\n")
        silently { generator.create_launch_files }

        expect(read("Procfile.dev")).to include(Ruact::Generators::InstallGenerator::SHADCN_CSS_PROCESS)
      end

      it "keeps a Tailwind 3 pin but says the setup is not in place" do
        existing_pkg["devDependencies"]["tailwindcss"] = "^3.4.0"
        write("package.json", JSON.pretty_generate(existing_pkg))
        silently { generator.create_package_json }

        expect(JSON.parse(read("package.json")).dig("devDependencies", "tailwindcss")).to eq("^3.4.0")
        expect(next_steps_output).to include("NOT all in place").and include("Tailwind 4")
      end

      it "merges a package.json that starts with a byte-order mark" do
        write("package.json", "\uFEFF#{JSON.pretty_generate(existing_pkg)}")
        silently { generator.create_package_json }

        expect(JSON.parse(read("package.json")).dig("devDependencies", "tailwindcss")).to eq("^4.0.0")
      end

      it "leaves package.json in place under `rails destroy`" do
        write("package.json", JSON.pretty_generate(existing_pkg))
        revoking = Ruact::Generators::InstallGenerator.new([], { shadcn: true },
                                                           destination_root: app_root, behavior: :revoke)
        silently { revoking.create_package_json }

        expect(JSON.parse(read("package.json"))).to eq(existing_pkg)
      end

      it "still skips an existing package.json without --shadcn" do
        plain = build_generator(app_root)
        write("package.json", %({ "name": "mine" }\n))
        silently { plain.create_package_json }

        expect(read("package.json")).to eq(%({ "name": "mine" }\n))
      end
    end

    # Thor registers every PUBLIC instance method of a generator as a command and
    # runs it in declaration order. A helper left public therefore executes on
    # its own, out of context — this has bitten three times in this branch: a
    # message printed twice, a `--shadcn`-only notice firing on the default
    # path, and a helper taking a required argument being invoked with none.
    # Pin the command list so the next one is caught here rather than in an app.
    describe "Thor command surface" do
      it "registers only the install steps, never the private helpers" do
        expect(Ruact::Generators::InstallGenerator.commands.keys).to contain_exactly(
          "create_initializer",
          "inject_controller_concern",
          "advise_app_layout",
          "create_shadcn_prerequisites",
          "create_components_directory",
          "create_server_functions_directory",
          "append_gitignore_entries",
          "prime_server_functions_codegen",
          "create_vite_config",
          "create_package_json",
          "create_launch_files",
          "advise_plumbing_migration",
          "create_agents_md",
          "install_javascript_dependencies",
          "show_post_install_message"
        )
      end

      it "has no command requiring arguments (Thor invokes them with none)" do
        requiring_args = Ruact::Generators::InstallGenerator.commands.keys.reject do |name|
          Ruact::Generators::InstallGenerator.instance_method(name).arity.zero?
        end

        expect(requiring_args).to be_empty
      end
    end

    # Migrating an existing app is the path that matters most here, and Thor's
    # `template` handles it badly: it raises an overwrite CONFLICT, offering a
    # choice between losing every setting the app already had and ending up
    # half-migrated (layout edited, `config.layout` still off) in silence.
    describe "create_initializer on an app that already has one", :aggregate_failures do
      def write_initializer(body)
        path = File.join(app_root, "config/initializers/ruact.rb")
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, body)
        path
      end

      it "adds config.layout = \"ruact\" without touching the app's existing settings" do
        path = write_initializer(<<~RUBY)
          Ruact.configure do |config|
            config.strict_serialization = true
            config.max_upload_bytes = 25 * 1024 * 1024
          end
        RUBY

        silently { build_generator(app_root).create_initializer }

        result = File.read(path)
        expect(result).to include(%(config.layout = "ruact"))
        expect(result).to include("config.layout_stylesheets = [:app]")
        expect(result).to include("config.strict_serialization = true")
        expect(result).to include("config.max_upload_bytes = 25 * 1024 * 1024")
      end

      # `config.layout = false` is a deliberate choice (keep the built-in
      # shell). Re-running install must not quietly reverse it.
      it "leaves an explicit opt-out alone" do
        path = write_initializer("Ruact.configure do |config|\n  config.layout = false\nend\n")

        silently { build_generator(app_root).create_initializer }

        expect(File.read(path)).to include("config.layout = false")
        expect(File.read(path)).not_to include("config.layout = true")
      end

      it "is idempotent" do
        path = write_initializer("Ruact.configure do |config|\nend\n")

        silently { build_generator(app_root).create_initializer }
        silently { build_generator(app_root).create_initializer }

        expect(File.read(path).scan(/config\.layout\s*=/).size).to eq(1)
      end

      # Review round 1 (17.0g) — whole-app mode wants the app's own layout.
      it "sets config.layout = true under --app, and says so", :aggregate_failures do
        path = write_initializer("Ruact.configure do |config|\nend\n")

        output = capture_generator_output { build_generator(app_root, app: true).create_initializer }

        expect(File.read(path)).to match(/^\s*config\.layout = true$/)
        expect(output).to include("set config.layout = true")
        expect(output).not_to include(%(set config.layout = "ruact"))
      end

      # …and so does an app installed before 17.0g, whose ApplicationController
      # already has the include: every page renders through ruact there.
      it "treats an ApplicationController that already includes the concern as whole-app" do
        write_app_file("app/controllers/application_controller.rb",
                       "class ApplicationController < ActionController::Base\n  include Ruact::Controller\nend\n")
        path = write_initializer("Ruact.configure do |config|\nend\n")

        silently { build_generator(app_root).create_initializer }

        expect(File.read(path)).to match(/^\s*config\.layout = true$/)
      end

      # Review round 1 (17.0g) — `--app` over an island install: the setting is
      # the app's, so it stays; but every page would now lose the app's <head>.
      it "warns, and changes nothing, when --app meets config.layout = \"ruact\"", :aggregate_failures do
        body = %(Ruact.configure do |config|\n  config.layout = "ruact"\nend\n)
        path = write_initializer(body)

        output = capture_generator_output { build_generator(app_root, app: true).create_initializer }

        expect(File.read(path)).to eq(body)
        expect(output).to include("whole-app mode on ruact's own layout")
      end

      def write_app_file(relative, body)
        path = File.join(app_root, relative)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, body)
      end

      # Never guess at an initializer we do not recognise — say what to add,
      # because the silent outcome is an app whose CSS never reaches the page.
      it "tells the user what to add when it cannot find the configure block" do
        write_initializer("# hand-rolled\nRuact.config\n")

        output = capture_generator_output { build_generator(app_root).create_initializer }

        expect(output).to include("could not find the Ruact.configure block")
        expect(output).to include(%(config.layout = "ruact"))
      end

      def capture_generator_output
        original = $stdout
        $stdout = StringIO.new
        yield
        $stdout.string
      ensure
        $stdout = original
      end
    end

    # Story 17.0b — the install READS an app-owned layout and prints what is
    # missing; it never writes it. (The previous `inject_layout_shell` wrote it,
    # through an anchor that took three review rounds without a correct version.)
    describe "advise_app_layout — the REAL generator, read-only", :aggregate_failures, :story_17_0b do
      def write_app_file(relative, body)
        path = File.join(app_root, relative)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, body)
        path
      end

      def advise(layout_setting:, layout_file: "application", layout_body: nil)
        write_app_file("config/initializers/ruact.rb",
                       "Ruact.configure do |config|\n  config.layout = #{layout_setting}\nend\n")
        path = layout_body && write_app_file("app/views/layouts/#{layout_file}.html.erb", layout_body)
        output = capture { build_generator(app_root).advise_app_layout }
        [output, path]
      end

      def capture
        original = $stdout
        $stdout = StringIO.new
        yield
        $stdout.string
      ensure
        $stdout = original
      end

      let(:stock) do
        "<html>\n  <head>\n    <%= stylesheet_link_tag :app %>\n  </head>\n  " \
          "<body>\n    <%= yield %>\n  </body>\n</html>\n"
      end

      it "prints all three lines for an app layout that has none, and leaves the file alone" do
        output, path = advise(layout_setting: "true", layout_body: stock)

        expect(output).to include("<%= ruact_head_assets %>")
        expect(output).to include(%(<div id="root"></div>))
        expect(output).to include("<%= ruact_js_assets %>")
        expect(output).to include("application.html.erb")
        expect(File.read(path)).to eq(stock)
      end

      it "is silent for an app layout that already has all three" do
        wired = "<html><head><%= ruact_head_assets %></head>" \
                "<body><div id=\"root\"></div><%= ruact_js_assets %></body></html>\n"
        output, = advise(layout_setting: "true", layout_body: wired)

        expect(output).to be_empty
      end

      it "prints only what is missing — an app installed before ruact_head_assets existed" do
        pre = "<html><head></head><body><div id=\"root\"></div><%= ruact_js_assets %></body></html>\n"
        output, = advise(layout_setting: "true", layout_body: pre)

        expect(output).to include("<%= ruact_head_assets %>")
        expect(output).not_to include(%(<div id="root"></div>))
      end

      it "does not count a helper mentioned inside a comment" do
        commented = "<html><head><%# ruact_head_assets %></head>" \
                    "<body><div id=\"root\"></div><%= ruact_js_assets %></body></html>\n"
        output, = advise(layout_setting: "true", layout_body: commented)

        expect(output).to include("<%= ruact_head_assets %>")
      end

      it "reads the layout config.layout NAMES, not application" do
        output, = advise(layout_setting: '"layouts/admin"', layout_file: "admin", layout_body: stock)

        expect(output).to include("admin.html.erb")
      end

      it "says nothing when ruact's own layout renders ruact pages" do
        output, = advise(layout_setting: '"ruact"', layout_body: stock)

        expect(output).to be_empty
      end

      it "says nothing under the built-in shell" do
        output, = advise(layout_setting: "false", layout_body: stock)

        expect(output).to be_empty
      end

      it "names a layout that does not exist instead of printing lines for it" do
        output, = advise(layout_setting: '"ghost"')

        expect(output).to include("ghost.html.erb").and include("does not exist")
      end
    end

    # Review round 1 — the install must edit an existing initializer whatever its
    # block variable is called, and never claim an edit it did not make.
    describe "create_initializer on unusual existing initializers", :aggregate_failures, :story_17_0b do
      def write_initializer(body)
        path = File.join(app_root, "config/initializers/ruact.rb")
        FileUtils.mkdir_p(File.dirname(path))
        File.binwrite(path, body)
        path
      end

      def run_create
        out = StringIO.new
        original = $stdout
        $stdout = out
        build_generator(app_root).create_initializer
        out.string
      ensure
        $stdout = original
      end

      it "writes with the block's own variable, so the app still boots" do
        path = write_initializer("Ruact.configure do |c|\n  c.strict_serialization = true\nend\n")

        run_create

        result = File.read(path)
        expect(result).to include(%(c.layout = "ruact"))
        expect(result).not_to include("config.")
        expect { RubyVM::InstructionSequence.compile(result) }.not_to raise_error
      end

      it "sees a setting under any receiver as already set" do
        path = write_initializer("Ruact.configure do |c|\n  c.layout = true\nend\n")

        run_create

        expect(File.read(path).scan(/\.layout\s*=/).size).to eq(1)
      end

      it "edits a block whose opening line carries a comment" do
        path = write_initializer("Ruact.configure do |config| # ruact settings\nend\n")

        output = run_create

        expect(File.read(path)).to include(%(config.layout = "ruact"))
        expect(output).to include("update")
      end

      # Review round 2 — the round-1 pattern swallowed the rest of the line, so a
      # one-line block got the settings written AFTER its `end`, outside it.
      it "never writes after a one-line block's end — it asks instead" do
        body = "Ruact.configure do |config| config.strict_serialization = true end\n"
        path = write_initializer(body)

        output = run_create

        expect(File.read(path)).to eq(body)
        expect(output).to include("could not find the Ruact.configure block")
      end

      it "edits the real block, once, when a commented-out example sits above it" do
        path = write_initializer("# Ruact.configure do |config|\nRuact.configure do |c|\nend\n")

        run_create

        result = File.read(path)
        expect(result.scan('.layout = "ruact"').size).to eq(1)
        expect(result).to include(%(c.layout = "ruact"))
        expect { RubyVM::InstructionSequence.compile(result) }.not_to raise_error
      end

      # The one-line form the configuration docs themselves show.
      it "sees a setting inside a one-line brace block as already set" do
        path = write_initializer("Ruact.configure { |c| c.layout = true }\n")

        output = run_create

        expect(File.read(path)).to eq("Ruact.configure { |c| c.layout = true }\n")
        expect(output).to include("already set")
      end

      it "names the block's own variable when it has to ask" do
        write_initializer("Ruact.configure { |c| c.strict_serialization = true }\n")

        output = run_create

        expect(output).to include(%(c.layout = "ruact")).and include("c.layout_stylesheets")
      end

      it "edits a CRLF initializer" do
        path = write_initializer("Ruact.configure do |config|\r\nend\r\n")

        run_create

        expect(File.read(path)).to include(%(config.layout = "ruact"))
      end
    end

    describe "layout_stylesheets beyond the two common pipelines", :aggregate_failures, :story_17_0b do
      def lock(name, gems)
        File.write(File.join(app_root, name), "GEM\n  specs:\n#{gems.map { |g| "    #{g}\n" }.join}")
      end

      def written
        silently { build_generator(app_root).create_initializer }
        read("config/initializers/ruact.rb")[/config\.layout_stylesheets = (.+)$/, 1]
      end

      # Propshaft learned :app in 0.9.0; on 0.8 it would look for app.css and 500.
      it "writes [\"application\"] for Propshaft older than 0.9" do
        lock("Gemfile.lock", ["propshaft (0.8.0)"])
        expect(written).to eq('["application"]')
      end

      it "writes [:app] for Propshaft 0.9 and later" do
        lock("Gemfile.lock", ["propshaft (0.9.0)"])
        expect(written).to eq("[:app]")
      end

      it "writes [] when the app has neither Propshaft nor Sprockets" do
        lock("Gemfile.lock", ["rails (8.0.0)", "vite_ruby (3.9.0)"])
        expect(written).to eq("[]")
      end

      it "reads gems.locked too" do
        lock("gems.locked", ["sprockets-rails (3.5.0)"])
        expect(written).to eq('["application"]')
      end
    end

    # Story 17.0b — `config.layout_stylesheets` is decided once, at install, by
    # the app's asset pipeline, and written where the app can read it.
    describe "layout_stylesheets written for the app's asset pipeline", :aggregate_failures, :story_17_0b do
      def lockfile(gems)
        File.write(File.join(app_root, "Gemfile.lock"), "GEM\n  specs:\n#{gems.map { |g| "    #{g} (1.0.0)\n" }.join}")
      end

      def fresh_initializer
        silently { build_generator(app_root).create_initializer }
        read("config/initializers/ruact.rb")
      end

      it "writes [:app] for Propshaft" do
        lockfile(%w[propshaft rails])

        expect(fresh_initializer).to include("config.layout_stylesheets = [:app]")
      end

      it "writes [\"application\"] for Sprockets, where :app would be a missing app.css" do
        lockfile(%w[sprockets-rails sprockets rails])

        expect(fresh_initializer).to include('config.layout_stylesheets = ["application"]')
      end

      it "prefers Propshaft when both are locked" do
        lockfile(%w[propshaft sprockets-rails])

        expect(fresh_initializer).to include("config.layout_stylesheets = [:app]")
      end

      it "falls back to the default [:app] with no lockfile" do
        expect(fresh_initializer).to include("config.layout_stylesheets = [:app]")
      end

      it "produces an initializer that is valid Ruby" do
        lockfile(%w[sprockets-rails])
        fresh_initializer

        expect { RubyVM::InstructionSequence.compile_file(File.join(app_root, "config/initializers/ruact.rb")) }
          .not_to raise_error
      end

      it "tells a Sprockets app under --shadcn to add the Tailwind build" do
        lockfile(%w[sprockets-rails])
        gen = build_generator(app_root, shadcn: true)

        expect { gen.create_initializer && gen.create_shadcn_prerequisites }
          .to output(/config\.layout_stylesheets = \["application", "tailwind"\]/).to_stdout
      end
    end

    describe "without --shadcn (the default path is untouched)", :aggregate_failures do
      let(:generator) { build_generator(app_root) }

      it "writes no Tailwind entry and no tsconfig" do
        silently { generator.create_shadcn_prerequisites }

        expect(File).not_to exist(File.join(app_root, "app/javascript/styles/globals.css"))
        expect(File).not_to exist(File.join(app_root, "tsconfig.json"))
      end

      it "leaves package.json free of Tailwind" do
        silently { generator.create_package_json }

        pkg = JSON.parse(read("package.json"))
        expect(pkg["devDependencies"].keys).not_to include("tailwindcss", "@tailwindcss/cli")
        expect(pkg["scripts"]).not_to have_key("build:css")
      end

      it "leaves Procfile.dev at the two processes it always had" do
        silently { generator.create_launch_files }

        expect(read("Procfile.dev")).not_to include("css:")
      end
    end
  end

  # Story 17.0b, Mode A — ruact pages render through a layout the GEM ships, so
  # the install edits NO layout of the app. The previous design injected into
  # application.html.erb and took three review rounds of `high` findings on the
  # anchor alone: matching HTML+ERB with a regex has no correct version.
  describe "install generator — edits no app layout (Story 17.0b)", :story_17_0b do
    require "stringio"
    require "generators/ruact/install/install_generator"

    let(:app_root) { Dir.mktmpdir("ruact_install_17_0b") }
    # Every command the generator runs, minus the two that shell out (npm, and
    # the rake task that primes the server-functions codegen). Enumerated from
    # Thor rather than listed by hand, so a command added later is covered too.
    let(:commands) do
      Ruact::Generators::InstallGenerator.all_commands.keys -
        %w[install_javascript_dependencies prime_server_functions_codegen]
    end
    let(:stock_layout) do
      <<~ERB
        <!DOCTYPE html>
        <html>
          <head>
            <title><%= content_for(:title) || "App" %></title>
            <%= csrf_meta_tags %>
            <%= stylesheet_link_tag :app, "data-turbo-track": "reload" %>
            <%= javascript_importmap_tags %>
          </head>
          <body>
            <%= yield %>
          </body>
        </html>
      ERB
    end

    after { FileUtils.rm_rf(app_root) }

    def run_install(opts = {})
      gen = Ruact::Generators::InstallGenerator.new([], { skip_npm: true }.merge(opts), destination_root: app_root)
      original = $stdout
      $stdout = StringIO.new
      commands.each { |command| gen.public_send(command) }
      $stdout.string
    ensure
      $stdout = original
    end

    def write(relative, body)
      path = File.join(app_root, relative)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, body)
      path
    end

    before do
      write("app/controllers/application_controller.rb", "class ApplicationController < ActionController::Base\nend\n")
      write(".gitignore", "/log/*\n")
    end

    it "leaves application.html.erb byte-identical on a fresh install" do
      path = write("app/views/layouts/application.html.erb", stock_layout)

      run_install

      expect(File.read(path)).to eq(stock_layout)
    end

    it "creates no layout file in the app either" do
      write("app/views/layouts/application.html.erb", stock_layout)

      run_install

      expect(Dir.children(File.join(app_root, "app/views/layouts"))).to eq(["application.html.erb"])
    end

    it "writes config.layout = \"ruact\" into a fresh initializer" do
      write("app/views/layouts/application.html.erb", stock_layout)

      run_install

      expect(File.read(File.join(app_root, "config/initializers/ruact.rb"))).to match(/^\s*config\.layout = "ruact"$/)
    end

    it "does not edit the layout under --shadcn either" do
      path = write("app/views/layouts/application.html.erb", stock_layout)

      run_install(shadcn: true)

      expect(File.read(path)).to eq(stock_layout)
    end
  end

  # Story 19.4 — the generated vite.config.js asks Bundler where the ruact gem
  # is when Vite starts (no path written), and re-running the install replaces
  # a vite.config.js it generated before, while it was not edited.
  describe "install generator — vite.config.js asks Bundler (Story 19.4)", :story_19_4 do
    require "generators/ruact/install/install_generator"

    let(:app_root) { Dir.mktmpdir("ruact_install_1904") }
    let(:config_path) { File.join(app_root, "vite.config.js") }
    let(:fixtures) { File.expand_path("../fixtures/install/vite_configs", __dir__) }

    after { FileUtils.rm_rf(app_root) }

    def build_generator(root, opts = {})
      Ruact::Generators::InstallGenerator.new([], opts, destination_root: root)
    end

    def run_create_vite_config(opts = {})
      original = $stdout
      $stdout = StringIO.new
      build_generator(app_root, opts).create_vite_config
      $stdout.string
    ensure
      $stdout = original
    end

    def fresh_config
      Dir.mktmpdir("ruact_install_1904_fresh") do |root|
        original = $stdout
        $stdout = StringIO.new
        build_generator(root).create_vite_config
        $stdout = original
        File.read(File.join(root, "vite.config.js"))
      end
    end

    describe "the generated file" do
      it "writes no path: the plugin is asked of Bundler, by Ruact.vite_plugin_path", :aggregate_failures do
        run_create_vite_config
        generated = File.read(config_path)
        expect(generated).not_to include(described_class.vite_plugin_path)
        expect(generated).not_to include(described_class.gem_path)
        expect(generated).not_to match(/from\s+['"][^'"]*vite-plugin-ruact/)
        expect(generated).to include(%(bundle exec ruby -e "require 'ruact'; print Ruact.vite_plugin_path"))
        expect(generated).to include("await import(pathToFileURL(ruactPluginPath()).href)")
        expect(generated).to include("export default defineConfig(async () =>")
      end

      it "takes RUACT_VITE_PLUGIN_PATH as is when it is set (a build where Bundler cannot run)",
         :aggregate_failures do
        run_create_vite_config
        generated = File.read(config_path)
        expect(generated).to include("const pinned = process.env.RUACT_VITE_PLUGIN_PATH;")
        expect(generated).to include("if (pinned) return pinned;")
        expect(generated.index("if (pinned) return pinned;")).to be < generated.index("execSync(")
      end

      it "keeps Vite's public dir out of the build" do
        run_create_vite_config
        expect(File.read(config_path)).to include("publicDir: false,")
      end
    end

    describe "an existing vite.config.js" do
      %w[0.0.6 0.0.9 0.0.13 0.0.16].each do |version|
        it "replaces the one #{version} generated, never edited, and says why", :aggregate_failures do
          FileUtils.cp(File.join(fixtures, "generated-#{version}.js"), config_path)
          pinned = File.read(config_path)[/^import ruact from '([^']+)';$/, 1]

          output = run_create_vite_config

          expect(File.read(config_path)).to eq(fresh_config)
          expect(output).to match(/update\s+vite\.config\.js/)
          expect(output).to include(pinned)
        end
      end

      it "recognizes a generated one whatever Ruby's default encoding" do
        FileUtils.cp(File.join(fixtures, "generated-0.0.13.js"), config_path)
        original = Encoding.default_external
        Encoding.default_external = Encoding::US_ASCII
        run_create_vite_config
        Encoding.default_external = original
        expect(File.read(config_path, encoding: Encoding::UTF_8)).to eq(fresh_config)
      ensure
        Encoding.default_external = original
      end

      it "tolerates a different end of file on a generated one" do
        File.write(config_path, "#{File.read(File.join(fixtures, 'generated-0.0.16.js')).rstrip}\n\n\n")
        run_create_vite_config
        expect(File.read(config_path)).to eq(fresh_config)
      end

      it "leaves an edited one as it is and prints the change to make", :aggregate_failures do
        FileUtils.cp(File.join(fixtures, "edited-0.0.16.js"), config_path)
        before = File.binread(config_path)

        output = run_create_vite_config

        expect(File.binread(config_path)).to eq(before)
        expect(output).to include("function ruactPluginPath()")
        expect(output).to include("export default defineConfig(async () =>")
        expect(output).to include("await import(pathToFileURL(ruactPluginPath()).href)")
        expect(output).to include("publicDir: false")
        expect(output).to include("--force")
        expect(output).not_to include(described_class.vite_plugin_path)
      end

      it "prints the same change for one with no ruact import, and leaves it" do
        File.write(config_path, "// hand-written\n")
        output = run_create_vite_config
        expect(File.read(config_path)).to eq("// hand-written\n")
        expect(output).to include("function ruactPluginPath()")
      end

      it "is identical on a second run (the install is idempotent)", :aggregate_failures do
        FileUtils.cp(File.join(fixtures, "generated-0.0.9.js"), config_path)
        run_create_vite_config
        after_first = File.read(config_path)

        output = run_create_vite_config

        expect(File.read(config_path)).to eq(after_first)
        expect(output).to match(/identical\s+vite\.config\.js/)
        expect(output).not_to include("function ruactPluginPath()")
      end

      it "writes no vite.config.js beside another vite.config of the app's, and prints the change",
         :aggregate_failures do
        File.write(File.join(app_root, "vite.config.ts"), "// the app's, renamed and edited\n")

        output = run_create_vite_config

        expect(File).not_to exist(config_path)
        expect(output).to include("vite.config.ts")
        expect(output).to include("function ruactPluginPath()")
        expect(output).not_to include("--force")
      end

      it "says, under --force, that the vite.config.js it writes sets the app's other one aside",
         :aggregate_failures do
        File.write(File.join(app_root, "vite.config.ts"), "// the app's\n")

        output = run_create_vite_config(force: true)

        expect(File.read(config_path)).to eq(fresh_config)
        expect(output).to include("Vite reads it first: vite.config.ts is no longer used")
      end

      it "leaves a generated one as it is under --skip" do
        FileUtils.cp(File.join(fixtures, "generated-0.0.6.js"), config_path)
        before = File.binread(config_path)
        output = run_create_vite_config(skip: true)
        expect(File.binread(config_path)).to eq(before)
        expect(output).to match(/skip\s+vite\.config\.js/)
      end

      describe "rails destroy ruact:install" do
        def destroy_vite_config
          original = $stdout
          $stdout = StringIO.new
          Ruact::Generators::InstallGenerator.new([], {}, destination_root: app_root, behavior: :revoke)
                                             .create_vite_config
          $stdout.string
        ensure
          $stdout = original
        end

        it "removes the vite.config.js the install writes" do
          File.write(config_path, fresh_config)
          destroy_vite_config
          expect(File).not_to exist(config_path)
        end

        it "leaves any other vite.config.js, and says nothing of an update", :aggregate_failures do
          FileUtils.cp(File.join(fixtures, "generated-0.0.6.js"), config_path)
          before = File.binread(config_path)
          output = destroy_vite_config
          expect(File.binread(config_path)).to eq(before)
          expect(output).not_to include("update")
          expect(output).to include("not the one the install writes, left as it is")
        end
      end

      it "overwrites an edited one under --force, as before" do
        FileUtils.cp(File.join(fixtures, "edited-0.0.16.js"), config_path)
        run_create_vite_config(force: true)
        expect(File.read(config_path)).to eq(fresh_config)
      end
    end
  end
end
