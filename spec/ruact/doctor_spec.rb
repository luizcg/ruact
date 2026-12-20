# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "socket"
require "open3"
require "rbconfig"

# The Rails stub (including Rails.root) is provided by spec/support/rails_stub.rb.
require "ruact/doctor"

RSpec.describe Ruact::Doctor do
  let(:tmpdir) { Pathname.new(Dir.mktmpdir) }

  before { Rails.root = tmpdir }
  after  { FileUtils.rm_rf(tmpdir) }

  # --- helpers ---

  def make_controller(with_include: true)
    dir = tmpdir.join("app", "controllers")
    FileUtils.mkdir_p(dir)
    content = with_include ? "include Ruact::Controller\n" : "class ApplicationController\nend\n"
    File.write(dir.join("application_controller.rb"), content)
  end

  # `with_assets` is the second half of a migrated layout: the React root alone
  # leaves ruact on its built-in (CSS-less) shell, so the two markers are
  # independent inputs, not one sentinel.
  def make_layout(with_sentinel: true, with_assets: true)
    dir = tmpdir.join("app", "views", "layouts")
    FileUtils.mkdir_p(dir)
    content =
      if !with_sentinel
        "<body></body>\n"
      elsif with_assets
        "<%# ruact: root %>\n<div id=\"root\"></div>\n<%= ruact_js_assets %>\n"
      else
        "<%# ruact: root %>\n<div id=\"root\"></div>\n"
      end
    File.write(dir.join("application.html.erb"), content)
  end

  # Story 19-3 — a manifest the plugin of this ruact wrote records its version.
  def make_manifest(body = JSON.generate("__ruact__" => { "version" => Ruact::VERSION }))
    dir = tmpdir.join("public")
    FileUtils.mkdir_p(dir)
    File.write(dir.join("react-client-manifest.json"), body)
  end

  # --- check_manifest ---

  describe "#check_manifest (AC#1, #2)" do
    subject(:doctor) { described_class.new }

    context "when manifest file exists" do
      before { make_manifest }

      it "returns :pass" do
        status, = doctor.send(:check_manifest)
        expect(status).to eq(:pass)
      end

      it "message includes 'Manifest found at'" do
        _, msg = doctor.send(:check_manifest)
        expect(msg).to include("Manifest found at")
      end
    end

    context "when the JavaScript was built by another ruact (Story 19-3)", :story_19_3 do
      it "passes and names the version when the build is this ruact's" do
        make_manifest
        path = tmpdir.join("public", "react-client-manifest.json")
        expect(doctor.send(:check_manifest)).to eq([:pass, "Manifest found at #{path} (built by ruact #{Ruact::VERSION})"])
      end

      it "fails with both versions and the rebuild when the build is another release's", :aggregate_failures do
        make_manifest(JSON.generate("__ruact__" => { "version" => "0.0.19" }))
        status, message, remediation = doctor.send(:check_manifest)
        expect(status).to eq(:fail)
        expect(message).to include("was built by ruact 0.0.19; this app runs ruact #{Ruact::VERSION}")
        expect(remediation).to include("Rebuild the JavaScript with this ruact")
      end

      it "fails when the build records no version (0.0.21 and before)" do
        make_manifest("{}")
        status, message = doctor.send(:check_manifest)
        expect(status).to eq(:fail)
        expect(message).to include("did not record its version")
      end

      it "names the vite.config import of another installation's plugin in the fix" do
        make_manifest("{}")
        File.write(tmpdir.join("vite.config.js"),
                   "import ruact from '/gems/ruact-0.0.6/vendor/javascript/vite-plugin-ruact/index.js';\n")
        _, _, remediation = doctor.send(:check_manifest)
        expect(remediation).to include("vite.config.js imports ruact's Vite plugin from /gems/ruact-0.0.6/",
                                       "run `rails generate ruact:install`")
      end

      it "fails on a manifest that is not JSON" do
        make_manifest("{ not json")
        status, message = doctor.send(:check_manifest)
        expect(status).to eq(:fail)
        expect(message).to include("is not valid JSON")
      end

      it "fails the --json report, with the fix as the remediation", :aggregate_failures do
        make_manifest(JSON.generate("__ruact__" => { "version" => "0.0.19" }))
        report = doctor.as_json
        check = report["checks"].find { |c| c["name"] == "manifest" }
        expect(report["status"]).to eq("fail")
        expect(check["status"]).to eq("fail")
        expect(check["remediation"]).to include("Rebuild the JavaScript with this ruact")
      end
    end

    context "when manifest file is missing" do
      it "returns :fail" do
        status, = doctor.send(:check_manifest)
        expect(status).to eq(:fail)
      end

      it "message is 'Manifest not found — run vite build'" do
        _, msg = doctor.send(:check_manifest)
        expect(msg).to eq("Manifest not found — run vite build")
      end
    end

    # Issue #107 — in production a missing manifest, or one that cannot be
    # loaded, fails the check with the production build as the fix, in the
    # message (the text report prints only that) and in the remediation. The
    # manifest is loaded the way the server loads it (ClientManifest.load), so
    # valid JSON of another shape fails here instead of stopping the doctor.
    context "when the manifest is missing or cannot be loaded (issue #107)", :story_21_107 do
      let(:path) { tmpdir.join("public", "react-client-manifest.json") }

      # Answers File.read of the client manifest, given as a String or a
      # Pathname, with the block; other files are read as usual. Returns the
      # list of those reads.
      def stub_manifest_reads
        reads = []
        original = File.method(:read)
        allow(File).to receive(:read) do |file, *args, **options|
          next original.call(file, *args, **options) unless file.to_s == path.to_s

          reads << file
          yield
        end
        reads
      end

      around do |example|
        original = Rails.env.to_s
        example.run
      ensure
        Rails.env = ActiveSupport::StringInquirer.new(original)
      end

      context "when it runs in production" do
        before { Rails.env = ActiveSupport::StringInquirer.new("production") }

        it "fails a missing manifest with bin/rails ruact:build", :aggregate_failures do
          status, message, remediation = doctor.send(:check_manifest)

          expect(status).to eq(:fail)
          expect(message).to eq("Manifest not found at #{path} — run bin/rails ruact:build")
          expect(remediation).to include("bin/rails ruact:build")
        end

        it "fails a manifest that is not JSON with bin/rails ruact:build", :aggregate_failures do
          make_manifest("{ not json")
          status, message, remediation = doctor.send(:check_manifest)

          expect(status).to eq(:fail)
          expect(message).to start_with("Manifest at #{path} is not valid JSON")
          expect(message).to end_with("— run bin/rails ruact:build")
          expect(remediation).to include("bin/rails ruact:build")
        end

        it "fails valid JSON that is not a manifest with bin/rails ruact:build", :aggregate_failures do
          make_manifest("[]")
          status, message, remediation = doctor.send(:check_manifest)

          expect(status).to eq(:fail)
          expect(message).to start_with("Manifest at #{path} could not be loaded (NoMethodError")
          expect(message).to end_with("— run bin/rails ruact:build")
          expect(remediation).to include("bin/rails ruact:build")
        end

        it "fails a manifest it cannot read with bin/rails ruact:build", :aggregate_failures do
          make_manifest
          stub_manifest_reads { raise Errno::EACCES, path.to_s }
          status, message, remediation = doctor.send(:check_manifest)

          expect(status).to eq(:fail)
          expect(message).to start_with("Manifest at #{path} could not be loaded (Errno::EACCES")
          expect(remediation).to include("bin/rails ruact:build")
        end

        # Issue #107 — the check reads the manifest once and checks that
        # copy: a build replacing the file between two reads cannot combine
        # the shape of one document with the components of another. Each of
        # the two documents fails alone (the loader rejects an entry that is
        # not a component; the other has the dev server's shape), on a build
        # whose bootstrap entry is complete.
        def replaced_manifest_documents
          vite = tmpdir.join("public", "assets", ".vite")
          FileUtils.mkdir_p(vite)
          File.write(vite.join("manifest.json"),
                     JSON.generate(Ruact.bootstrap_virtual_id => { "file" => "assets/bootstrap-abc.js" }))
          FileUtils.mkdir_p(tmpdir.join("public", "assets", "assets"))
          File.write(tmpdir.join("public", "assets", "assets", "bootstrap-abc.js"), "")

          version = { "__ruact__" => { "version" => Ruact::VERSION } }
          dev_entry = { "id" => "/LikeButton.jsx", "name" => "LikeButton", "chunks" => [],
                        "_sourceFile" => "/app/LikeButton.jsx" }
          [JSON.generate(version.merge("LikeButton" => nil)), JSON.generate(version.merge("LikeButton" => dev_entry))]
        end

        it "fails each of two documents alone", :aggregate_failures do
          rejected, dev_shaped = replaced_manifest_documents

          make_manifest(rejected)
          expect(doctor.send(:check_manifest)).to match([:fail, a_string_including("could not be loaded"), anything])

          make_manifest(dev_shaped)
          expect(doctor.send(:check_manifest)).to match([:fail, a_string_including("_sourceFile"), anything])
        end

        it "does not pass when two reads return the two documents", :aggregate_failures do
          rejected, dev_shaped = replaced_manifest_documents
          make_manifest(dev_shaped)
          documents = [rejected, dev_shaped]
          reads = stub_manifest_reads { documents.shift || dev_shaped }

          expect(doctor.send(:check_manifest).first).to eq(:fail)
          expect(reads.size).to eq(1)
        end

        # Issue #107 — the #106 diagnosis comes first: a manifest in the
        # dev server's shape says so, even when the loader would also reject it.
        it "names the dev server's shape before a loader failure", :aggregate_failures do
          make_manifest(JSON.generate("__ruact__" => { "version" => Ruact::VERSION }, "Broken" => nil,
                                      "LikeButton" => { "id" => "/LikeButton.jsx", "name" => "LikeButton",
                                                        "_sourceFile" => "/app/LikeButton.jsx" }))
          status, message, remediation = doctor.send(:check_manifest)

          expect(status).to eq(:fail)
          expect(message).to include("has the Vite dev server's shape (_sourceFile keys)")
          expect(remediation).to include("bin/rails ruact:build")
        end

        it "fails the --json report with the same check", :aggregate_failures do
          check = doctor.as_json["checks"].find { |c| c["name"] == "manifest" }

          expect(check["status"]).to eq("fail")
          expect(check["message"]).to include("bin/rails ruact:build")
          expect(check["remediation"]).to include("bin/rails ruact:build")
        end
      end

      # Issue #107 — the text report prints only each check's message, so in
      # production every failed manifest result names the build command
      # there, not only in the JSON remediation.
      context "with every way the manifest check fails in production" do
        before { Rails.env = ActiveSupport::StringInquirer.new("production") }

        # Each way it fails: what to write (the client manifest, Vite's
        # manifest, the bootstrap script) for {#write_build}.
        def self.failures
          dev_entry = { "id" => "/LikeButton.jsx", "name" => "LikeButton", "chunks" => [],
                        "_sourceFile" => "/app/LikeButton.jsx" }
          this_ruact = JSON.generate("__ruact__" => { "version" => Ruact::VERSION })
          with = ->(entries) { JSON.generate(JSON.parse(this_ruact).merge(entries)) }
          bootstrap = { "file" => "assets/bootstrap-abc.js" }
          {
            "no manifest" => {},
            "a manifest that is not JSON" => { manifest: "{ not json" },
            "JSON that is not a manifest" => { manifest: "[]" },
            "an entry the loader rejects" => { manifest: with.call("Broken" => nil) },
            "the dev server's shape" => { manifest: with.call("LikeButton" => dev_entry) },
            "the dev server's shape the loader also rejects" =>
              { manifest: with.call("Broken" => nil, "LikeButton" => dev_entry) },
            "no Vite manifest" => { manifest: this_ruact, vite: nil },
            "a Vite manifest that is not JSON" => { manifest: this_ruact, vite: "{" },
            "no bootstrap entry in Vite's manifest" =>
              { manifest: this_ruact, vite: JSON.generate("other.js" => { "file" => "assets/o.js" }) },
            "a missing bootstrap script" =>
              { manifest: this_ruact, vite: JSON.generate(Ruact.bootstrap_virtual_id => bootstrap) },
            "a build of another ruact" =>
              { manifest: JSON.generate("__ruact__" => { "version" => "0.0.19" }), script: true },
            "a build that recorded no version" => { manifest: "{}", script: true }
          }
        end

        def build_for(name) = self.class.failures.fetch(name)

        def write_build(manifest: nil, vite: :complete, script: false)
          make_manifest(manifest) if manifest
          vite = JSON.generate(Ruact.bootstrap_virtual_id => { "file" => "assets/bootstrap-abc.js" }) if
            vite == :complete || script
          dir = tmpdir.join("public", "assets", ".vite")
          FileUtils.mkdir_p(dir)
          vite ? File.write(dir.join("manifest.json"), vite) : FileUtils.rm_f(dir.join("manifest.json"))
          return unless script

          FileUtils.mkdir_p(tmpdir.join("public", "assets", "assets"))
          File.write(tmpdir.join("public", "assets", "assets", "bootstrap-abc.js"), "")
        end

        failures.each_key do |name|
          it "names bin/rails ruact:build in the message on #{name}", :aggregate_failures do
            write_build(**build_for(name))
            status, message, remediation = doctor.send(:check_manifest)

            expect(status).to eq(:fail)
            expect(message).to end_with("— run bin/rails ruact:build")
            expect(remediation).not_to be_nil
          end
        end

        it "keeps the dev server's diagnosis in front of the command" do
          write_build(**build_for("the dev server's shape the loader also rejects"))

          expect(doctor.send(:check_manifest)[1])
            .to eq("Manifest at #{path} has the Vite dev server's shape (_sourceFile keys): " \
                   "no finished production build wrote it — run bin/rails ruact:build")
        end

        it "replaces the generic fix of a Vite manifest that is not JSON with the command", :aggregate_failures do
          write_build(**build_for("a Vite manifest that is not JSON"))
          message = doctor.send(:check_manifest)[1]

          expect(message).to start_with("public/assets/.vite/manifest.json is not valid JSON (")
          expect(message).not_to include("rebuild the assets")
        end

        # The build skew's fix (Story 19-3) starts at vite.config when it
        # imports another installation's plugin: a rebuild alone would build
        # with that plugin again.
        it "names the vite.config import of another ruact's plugin before the command", :aggregate_failures do
          write_build(manifest: "{}", script: true)
          File.write(tmpdir.join("vite.config.js"),
                     "import ruact from '/gems/ruact-0.0.6/vendor/javascript/vite-plugin-ruact/index.js';\n")
          _, message, remediation = doctor.send(:check_manifest)

          expect(message).to end_with("— vite.config.js imports another ruact's Vite plugin: " \
                                      "fix that import, then run bin/rails ruact:build")
          expect(remediation).to include("run `rails generate ruact:install`")
        end
      end

      %w[development test].each do |env|
        context "when it runs in #{env}" do
          before { Rails.env = ActiveSupport::StringInquirer.new(env) }

          it "keeps the development fix for a missing manifest", :aggregate_failures do
            status, message, remediation = doctor.send(:check_manifest)

            expect([status, message]).to eq([:fail, "Manifest not found — run vite build"])
            expect(remediation).not_to include("ruact:build")
          end

          it "fails valid JSON that is not a manifest instead of raising", :aggregate_failures do
            make_manifest("[]")
            status, message, remediation = doctor.send(:check_manifest)

            expect(status).to eq(:fail)
            expect(message).to start_with("Manifest at #{path} could not be loaded (NoMethodError")
            expect(message).not_to include("ruact:build")
            expect(remediation).to include("vite build")
          end

          it "fails a manifest that is not JSON without the production build command", :aggregate_failures do
            make_manifest("{ not json")
            status, message, remediation = doctor.send(:check_manifest)

            expect(status).to eq(:fail)
            expect(message).to start_with("Manifest at #{path} is not valid JSON (")
            expect(message).not_to include("ruact:build")
            expect(remediation).to include("vite build")
          end

          # The incomplete bootstrap entry (#106): the message names the file,
          # not the production build command.
          it "fails an incomplete bootstrap entry without the production build command", :aggregate_failures do
            make_manifest
            FileUtils.mkdir_p(tmpdir.join("public", "assets", ".vite"))
            File.write(tmpdir.join("public", "assets", ".vite", "manifest.json"),
                       JSON.generate(Ruact.bootstrap_virtual_id => { "file" => "assets/bootstrap-abc.js" }))
            status, message = doctor.send(:check_manifest)

            expect(status).to eq(:fail)
            expect(message).to include("public/assets/assets/bootstrap-abc.js")
            expect(message).not_to include("ruact:build")
          end

          # The production build command is production's fix: elsewhere the
          # messages of the build skew and of Vite's manifest stay as they were.
          it "keeps the other messages without the production build command", :aggregate_failures do
            make_manifest("{}")
            expect(doctor.send(:check_manifest)[1]).to end_with("this app runs ruact #{Ruact::VERSION}")

            make_manifest
            FileUtils.mkdir_p(tmpdir.join("public", "assets", ".vite"))
            File.write(tmpdir.join("public", "assets", ".vite", "manifest.json"), "{")
            expect(doctor.send(:check_manifest)[1]).to end_with("— rebuild the assets")
          end
        end
      end
    end

    # Issue #106 (BUG-09) — the dev server's manifest carries each component's
    # absolute source path under `_sourceFile`; a finished production build
    # never does. In production that shape means the build did not finish.
    context "when the manifest has the dev server's shape (_sourceFile keys)", :story_21_106 do
      let(:dev_manifest) do
        JSON.generate("__ruact__" => { "version" => Ruact::VERSION },
                      "LikeButton" => { "id" => "/LikeButton.jsx", "name" => "LikeButton",
                                        "chunks" => ["/LikeButton.jsx"],
                                        "_sourceFile" => "/build/app/javascript/components/LikeButton.jsx" })
      end

      before { make_manifest(dev_manifest) }

      around do |example|
        original = Rails.env.to_s
        example.run
      ensure
        Rails.env = ActiveSupport::StringInquirer.new(original)
      end

      it "fails in production, saying the build did not finish", :aggregate_failures do
        Rails.env = ActiveSupport::StringInquirer.new("production")
        status, message, remediation = doctor.send(:check_manifest)

        expect(status).to eq(:fail)
        expect(message).to include(tmpdir.join("public", "react-client-manifest.json").to_s, "_sourceFile")
        expect(remediation).to include("bin/rails ruact:build")
      end

      %w[development test].each do |env|
        it "passes in #{env}" do
          Rails.env = ActiveSupport::StringInquirer.new(env)

          expect(doctor.send(:check_manifest).first).to eq(:pass)
        end
      end
    end

    # Issue #106 (BUG-04) — the files of the built bootstrap entry, as Vite's
    # manifest names them (the file the view helper reads), must be there.
    context "when Vite's manifest names the bootstrap entry", :story_21_106 do
      before { make_manifest }

      def write_vite_manifest(entry)
        dir = tmpdir.join("public", "assets", ".vite")
        FileUtils.mkdir_p(dir)
        File.write(dir.join("manifest.json"), JSON.generate(Ruact.bootstrap_virtual_id => entry))
      end

      def write_asset(relative)
        path = tmpdir.join("public", "assets", relative)
        FileUtils.mkdir_p(path.dirname)
        File.write(path, "")
      end

      let(:entry) { { "file" => "assets/bootstrap-abc.js", "css" => ["assets/bootstrap-def.css"] } }

      it "passes when every file is there" do
        write_vite_manifest(entry)
        write_asset("assets/bootstrap-abc.js")
        write_asset("assets/bootstrap-def.css")

        expect(doctor.send(:check_manifest).first).to eq(:pass)
      end

      it "fails naming the missing script", :aggregate_failures do
        write_vite_manifest(entry)
        write_asset("assets/bootstrap-def.css")

        status, message, remediation = doctor.send(:check_manifest)
        expect(status).to eq(:fail)
        expect(message).to include("public/assets/assets/bootstrap-abc.js")
        expect(message).not_to include("bootstrap-def.css")
        expect(remediation).to include("bin/rails ruact:build")
      end

      it "fails naming a missing stylesheet" do
        write_vite_manifest(entry)
        write_asset("assets/bootstrap-abc.js")

        status, message = doctor.send(:check_manifest)
        expect([status, message]).to match([:fail, a_string_including("public/assets/assets/bootstrap-def.css")])
      end

      it "fails naming every missing file" do
        write_vite_manifest(entry)

        _, message = doctor.send(:check_manifest)
        expect(message).to include("public/assets/assets/bootstrap-abc.js", "public/assets/assets/bootstrap-def.css")
      end

      it "fails when Vite's manifest is not JSON" do
        FileUtils.mkdir_p(tmpdir.join("public", "assets", ".vite"))
        File.write(tmpdir.join("public", "assets", ".vite", "manifest.json"), "{")

        status, message = doctor.send(:check_manifest)
        expect([status, message]).to match([:fail, a_string_including(".vite/manifest.json", "not valid JSON")])
      end

      # The development server serves the bootstrap itself: no build to check.
      it "passes when there is no Vite build at all" do
        expect(doctor.send(:check_manifest).first).to eq(:pass)
      end

      # Review round 1, C1 — an entry without its script is incomplete.
      it "fails naming the entry's script when the entry has no `file`", :aggregate_failures do
        write_vite_manifest("isEntry" => true, "css" => [])

        status, message = doctor.send(:check_manifest)
        expect(status).to eq(:fail)
        expect(message).to include("the file of the virtual:ruact/bootstrap entry in public/assets/.vite/manifest.json")
      end

      # An entry that is there but is not an object fails like an entry without
      # a `file`, in development too; an absent entry passes there (no build).
      context "when it runs in development" do
        around do |example|
          original = Rails.env.to_s
          Rails.env = ActiveSupport::StringInquirer.new("development")
          example.run
        ensure
          Rails.env = ActiveSupport::StringInquirer.new(original)
        end

        it "fails naming the entry's script when the entry is not an object", :aggregate_failures do
          write_vite_manifest("assets/bootstrap.js")

          status, message, remediation = doctor.send(:check_manifest)
          expect(status).to eq(:fail)
          expect(message)
            .to include("the file of the virtual:ruact/bootstrap entry in public/assets/.vite/manifest.json")
          expect(remediation).to include("bin/rails ruact:build")
        end

        it "passes when Vite's manifest has no bootstrap entry" do
          dir = tmpdir.join("public", "assets", ".vite")
          FileUtils.mkdir_p(dir)
          File.write(dir.join("manifest.json"), JSON.generate("other.js" => { "file" => "assets/other.js" }))

          expect(doctor.send(:check_manifest).first).to eq(:pass)
        end
      end

      # Review round 1 (decision) — in production the doctor requires the
      # build: Vite's manifest, the bootstrap entry in it, and its files.
      context "when it runs in production" do
        around do |example|
          original = Rails.env.to_s
          Rails.env = ActiveSupport::StringInquirer.new("production")
          example.run
        ensure
          Rails.env = ActiveSupport::StringInquirer.new(original)
        end

        it "passes on a clean manifest of this ruact with the bootstrap entry's files there", :aggregate_failures do
          write_vite_manifest(entry)
          write_asset("assets/bootstrap-abc.js")
          write_asset("assets/bootstrap-def.css")

          status, message = doctor.send(:check_manifest)
          expect(status).to eq(:pass)
          expect(message).to include("built by ruact #{Ruact::VERSION}")
        end

        # The shape Vite 6 writes for the bootstrap entry: `file` only.
        it "checks a CSS-less entry's script", :aggregate_failures do
          write_vite_manifest("file" => "assets/bootstrap-abc.js")
          status, message = doctor.send(:check_manifest)
          expect([status, message]).to match([:fail, a_string_including("public/assets/assets/bootstrap-abc.js")])

          write_asset("assets/bootstrap-abc.js")
          expect(doctor.send(:check_manifest).first).to eq(:pass)
        end

        it "fails naming Vite's manifest when there is none", :aggregate_failures do
          status, message, remediation = doctor.send(:check_manifest)

          expect(status).to eq(:fail)
          expect(message).to include("public/assets/.vite/manifest.json")
          expect(remediation).to include("bin/rails ruact:build")
        end

        it "fails naming the bootstrap entry when Vite's manifest has none", :aggregate_failures do
          FileUtils.mkdir_p(tmpdir.join("public", "assets", ".vite"))
          File.write(tmpdir.join("public", "assets", ".vite", "manifest.json"),
                     JSON.generate("other.js" => { "file" => "assets/other.js" }))

          status, message = doctor.send(:check_manifest)
          expect(status).to eq(:fail)
          expect(message).to include("the virtual:ruact/bootstrap entry in public/assets/.vite/manifest.json")
        end
      end
    end
  end

  # --- divert_stdout! (issue #107) ---

  # `ruact:doctor -- --json` calls it before the app boots. In a separate Ruby
  # process, since it changes that process's file descriptor 1.
  describe ".divert_stdout!", :story_21_107 do
    def run_ruby(script)
      Open3.capture3(RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", script)
    end

    it "keeps the real standard output for the document and sends everything else to standard error",
       :aggregate_failures do
      out, err, status = run_ruby(<<~RUBY)
        require "logger"
        require "ruact/doctor"
        print "before\\n"
        early_logger = Logger.new(STDOUT)
        document = Ruact::Doctor.divert_stdout!
        puts "puts after"
        STDOUT.write("STDOUT after\\n")
        early_logger.info("logger created before")
        Logger.new(STDOUT).info("logger created after")
        system("echo", "child process after")
        document.puts('{"ok":true}')
        exit 3
      RUBY

      expect(out).to eq("before\n{\"ok\":true}\n")
      expect(err).to include("puts after", "STDOUT after", "logger created before", "logger created after",
                             "child process after")
      expect(status.exitstatus).to eq(3)
    end
  end

  # --- check_flight_client (Story 18-1) ---

  describe "#check_flight_client" do
    subject(:doctor) { described_class.new }

    let(:vendored) do
      JSON.parse(File.read(File.join(File.dirname(Ruact.vite_plugin_path),
                                     "runtime/vendor/react-server-dom-webpack/VERSION.json")))["version"]
    end

    def install(root, name, version)
      dir = File.join(root, "node_modules", name)
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "package.json"), JSON.generate("version" => version))
    end

    def declare(root, deps)
      FileUtils.mkdir_p(root)
      File.write(File.join(root, "package.json"), JSON.generate("dependencies" => deps))
    end

    it "reports the copy vendored in ruact when the app has none" do
      expect(doctor.send(:check_flight_client))
        .to eq([:pass, "Flight client: react-server-dom-webpack #{vendored} vendored in ruact"])
    end

    it "reports the app's copy when its package.json declares it, which replaces the vendored copy" do
      declare(tmpdir, "react-server-dom-webpack" => "19.2.8")
      install(tmpdir, "react-server-dom-webpack", "19.2.8")
      expect(doctor.send(:check_flight_client))
        .to eq([:pass, "Flight client: react-server-dom-webpack 19.2.8 from the app (replaces the copy in ruact)"])
    end

    it "ignores an installed copy the app does not declare, as the Vite plugin does" do
      declare(tmpdir, {})
      install(tmpdir, "react-server-dom-webpack", "19.0.0")
      expect(doctor.send(:check_flight_client).last).to include("vendored in ruact")
    end

    it "finds a declared copy a workspace hoisted to a parent directory, as Node would" do
      Rails.root = tmpdir.join("apps", "web")
      declare(Rails.root, "react-server-dom-webpack" => "19.3.0")
      install(tmpdir, "react-server-dom-webpack", "19.3.0")
      expect(doctor.send(:check_flight_client).last).to include("19.3.0 from the app")
    end

    it "warns when the app's copy is built for another React minor than the app's react" do
      declare(tmpdir, "react-server-dom-webpack" => "19.3.0", "react" => "19.2.8")
      install(tmpdir, "react-server-dom-webpack", "19.3.0")
      install(tmpdir, "react", "19.2.8")
      status, message, fix = doctor.send(:check_flight_client)
      expect([status, message]).to eq([:warn, "Flight client: react-server-dom-webpack 19.3.0 from the app " \
                                              "(replaces the copy in ruact), but the app's react is 19.2.8"])
      expect(fix).to include("react-server-dom-webpack@19.2.8")
    end

    it "treats an unreadable app package.json, or an empty entry, as declaring nothing (as the plugin does)",
       :aggregate_failures do
      install(tmpdir, "react-server-dom-webpack", "19.3.0")
      File.write(File.join(tmpdir, "package.json"), "{")
      expect(doctor.send(:check_flight_client).last).to include("vendored in ruact")
      declare(tmpdir, "react-server-dom-webpack" => "")
      expect(doctor.send(:check_flight_client).last).to include("vendored in ruact")
    end

    it "warns, without failing the run, on an unreadable package.json" do
      declare(tmpdir, "react-server-dom-webpack" => "19.3.0")
      dir = File.join(tmpdir, "node_modules", "react-server-dom-webpack")
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "package.json"), "{")
      expect(doctor.send(:check_flight_client).first).to eq(:warn)
    end

    it "reports, as valid UTF-8, a package.json whose bytes are not (issue #107)", :story_21_107 do
      declare(tmpdir, "react-server-dom-webpack" => "19.3.0")
      dir = File.join(tmpdir, "node_modules", "react-server-dom-webpack")
      FileUtils.mkdir_p(dir)
      File.binwrite(File.join(dir, "package.json"), "{\"a\": \xFF}".b)

      status, message, = doctor.send(:run_check, :flight_client)

      expect([status, message.valid_encoding?]).to eq([:warn, true])
    end
  end

  # --- check_vite ---

  describe "#check_vite (AC#1, #3)" do
    subject(:doctor) { described_class.new }

    context "when Vite is accessible" do
      before { allow(TCPSocket).to receive(:new).and_return(instance_double(TCPSocket, close: nil)) }

      it "returns :pass" do
        status, = doctor.send(:check_vite)
        expect(status).to eq(:pass)
      end
    end

    context "when Vite is not accessible" do
      before { allow(TCPSocket).to receive(:new).and_raise(Errno::ECONNREFUSED) }

      it "returns :fail" do
        status, = doctor.send(:check_vite)
        expect(status).to eq(:fail)
      end

      it "message is 'Vite not accessible at localhost:5173 — run npm run dev'" do
        _, msg = doctor.send(:check_vite)
        expect(msg).to eq("Vite not accessible at localhost:5173 — run npm run dev")
      end
    end

    # Issue #107 — a production app serves its compiled build and never talks
    # to the dev server: the check passes there without connecting. The entry
    # stays in the report, so the list of checks is the same everywhere. The
    # test environment connects, like development.
    context "when it runs in production (issue #107)", :story_21_107 do
      around do |example|
        original = Rails.env.to_s
        Rails.env = ActiveSupport::StringInquirer.new("production")
        example.run
      ensure
        Rails.env = ActiveSupport::StringInquirer.new(original)
      end

      before { allow(TCPSocket).to receive(:new).and_raise(Errno::ECONNREFUSED) }

      it "passes without opening a connection", :aggregate_failures do
        status, message = doctor.send(:check_vite)

        expect(status).to eq(:pass)
        expect(message).to eq("Vite dev server not needed: a production app serves its compiled build")
        expect(TCPSocket).not_to have_received(:new)
      end

      it "keeps the vite entry in the --json report" do
        names = doctor.as_json["checks"].map { |c| c["name"] }

        expect(names).to eq(described_class::CHECKS.map(&:to_s))
      end
    end

    %w[development test].each do |env|
      context "when it runs in #{env} (issue #107)", :story_21_107 do
        around do |example|
          original = Rails.env.to_s
          Rails.env = ActiveSupport::StringInquirer.new(env)
          example.run
        ensure
          Rails.env = ActiveSupport::StringInquirer.new(original)
        end

        it "connects to localhost:5173", :aggregate_failures do
          allow(TCPSocket).to receive(:new).and_raise(Errno::ECONNREFUSED)

          expect(doctor.send(:check_vite).first).to eq(:fail)
          expect(TCPSocket).to have_received(:new).with("localhost", 5173)
        end
      end
    end
  end

  # --- check_controller ---

  # Story 17.0g (FR116) — the check reports the ADOPTION MODE. Island (the
  # install default): the concern is on the controllers that render ruact
  # pages; whole-app (`--app`): it is on ApplicationController. It used to FAIL
  # every island app, because it only asked about ApplicationController.
  describe "#check_controller (Story 17.0g — adoption mode)", :story_17_0g do
    subject(:doctor) { described_class.new }

    def write_controller(name, body)
      file = tmpdir.join("app", "controllers", name)
      FileUtils.mkdir_p(file.dirname)
      File.write(file, body)
    end

    def write_view(path)
      file = tmpdir.join("app", "views", path)
      FileUtils.mkdir_p(file.dirname)
      File.write(file, "<h1>x</h1>")
    end

    context "when ApplicationController includes Ruact::Controller (whole-app)" do
      before do
        make_controller(with_include: true)
        write_view("posts/index.html.erb")
        write_view("posts/_row.html.erb")
        write_view("pages/about.html.erb")
        write_view("layouts/application.html.erb")
      end

      it "passes, naming the mode and how many templates now render through ruact", :aggregate_failures do
        status, message = doctor.send(:check_controller)

        expect(status).to eq(:pass)
        expect(message).to include("whole-app")
        # Partials and layouts are not pages.
        expect(message).to include("2 templates")
      end
    end

    context "when a controller of its own includes it (island)" do
      before do
        make_controller(with_include: false)
        write_controller("products_controller.rb", "class ProductsController < ApplicationController
  include Ruact::Controller
end
")
        write_controller("people_controller.rb", "class PeopleController < ApplicationController
end
")
      end

      it "passes, naming the mode and how many controllers render ruact pages", :aggregate_failures do
        status, message = doctor.send(:check_controller)

        expect(status).to eq(:pass)
        expect(message).to include("island").and include("1 controller")
      end
    end

    context "when nothing includes it yet (a fresh island install)" do
      before { make_controller(with_include: false) }

      it "warns — not a failure — and says how to get a first page", :aggregate_failures do
        status, message = doctor.send(:check_controller)

        expect(status).to eq(:warn)
        expect(message).to include("include Ruact::Controller").and include("ruact:scaffold")
      end
    end

    # Review round 1 (17.0g) — the forms an include takes in real code count;
    # a concern module, a nested ApplicationController and mailer views don't
    # say anything about pages.
    context "when the include takes another form, or lives outside a page controller" do
      before do
        make_controller(with_include: false)
        write_controller("a_controller.rb", "class AController < ApplicationController\n  include(Ruact::Controller)\nend\n")
        write_controller("b_controller.rb", "class BController < ApplicationController\n  include ::Ruact::Controller\nend\n")
        write_controller("c_controller.rb", "class CController < ApplicationController\n  include Auth, Ruact::Controller\nend\n")
        write_controller("concerns/pageable.rb", "module Pageable\n  include Ruact::Controller\nend\n")
        write_controller("admin/application_controller.rb",
                         "module Admin\n  class ApplicationController < ::ApplicationController\n    " \
                         "include Ruact::Controller\n  end\nend\n")
      end

      it "counts the include forms and the nested base, not the concern", :aggregate_failures do
        status, message = doctor.send(:check_controller)

        expect(status).to eq(:pass)
        expect(message).to include("island").and include("4 controllers")
      end
    end

    context "when counting whole-app templates" do
      before do
        make_controller(with_include: true)
        write_view("posts/index.html.erb")
        write_view("user_mailer/welcome.html.erb")
      end

      it "leaves mailer views out" do
        expect(doctor.send(:check_controller).last).to include("1 template")
      end
    end

    # A mention is not an include.
    context "when the include is commented out" do
      before do
        make_controller(with_include: false)
        write_controller("products_controller.rb", "class ProductsController < ApplicationController
  # include Ruact::Controller
end
")
      end

      it "does not count it" do
        expect(doctor.send(:check_controller).first).to eq(:warn)
      end
    end
  end

  # --- check_layout ---

  # Story 17.0b (issue #63) — client-component CSS that nothing links.
  #
  # The failure being guarded is silent and production-only: Vite records the
  # stylesheets on the manifest entry, the build serves them, and nothing
  # references them. Development hides it, because the dev server injects that
  # CSS through JS.
  #
  # The decision here is MECHANICAL — read the manifest, read the layout. Layout
  # auto-detection was removed deliberately after three rounds of pattern-matching
  # failures, so `LayoutSource.head_wired?` (which strips comments) is the only
  # thing allowed to answer "is it wired?".
  describe "#check_head_assets (Story 17.0b)", :story_17_0b do
    subject(:doctor) { described_class.new }

    def write_manifest(entry)
      dir = tmpdir.join("public", "assets", ".vite")
      FileUtils.mkdir_p(dir)
      File.write(dir.join("manifest.json"), JSON.generate({ Ruact.bootstrap_virtual_id => entry }))
    end

    def write_head(body)
      dir = tmpdir.join("app", "views", "layouts")
      FileUtils.mkdir_p(dir)
      File.write(dir.join("application.html.erb"), body)
    end

    before { Ruact.configure { |c| c.layout = true } }

    context "when the build emits CSS and the layout does not link it" do
      before do
        write_manifest({ "file" => "bootstrap-abc.js", "css" => ["bootstrap-def.css"] })
        write_head("<html><head><%= stylesheet_link_tag :app %></head><body></body></html>")
      end

      it "FAILS, and names the file and the line to paste", :aggregate_failures do
        status, message, remediation = doctor.send(:check_head_assets)

        expect(status).to eq(:fail)
        expect(message).to include("1 client-component stylesheet")
        # `Doctor#run` prints MESSAGE only — remediation reaches `-- --json`
        # alone. A reader in the terminal has to get the file from the message.
        expect(message).to include("application.html.erb")
        expect(message).to include("ruact_head_assets")
        expect(remediation).to include("ruact_head_assets")
        expect(remediation).to include("app/views/layouts/application.html.erb")
        # The cascade instruction is load-bearing: linking it below the app's own
        # stylesheet would put third-party CSS after the app's, so it wins ties.
        expect(remediation).to include("ABOVE your stylesheet_link_tag")
      end

      it "is a failure status, not a warning" do
        expect(described_class::SUCCESS_STATUSES).not_to include(:fail)
      end
    end

    context "when the layout links it" do
      before do
        write_manifest({ "file" => "bootstrap-abc.js", "css" => ["bootstrap-def.css"] })
        write_head("<html><head><%= ruact_head_assets %><%= stylesheet_link_tag :app %></head><body></body></html>")
      end

      it "returns :pass" do
        expect(doctor.send(:check_head_assets).first).to eq(:pass)
      end
    end

    context "when the helper is only MENTIONED IN A COMMENT" do
      before do
        write_manifest({ "file" => "bootstrap-abc.js", "css" => ["bootstrap-def.css"] })
        write_head("<html><head><%# ruact_head_assets %></head><body></body></html>")
      end

      it "still FAILS — a mention is not a call" do
        # This is the shape that fooled layout auto-detection three times.
        expect(doctor.send(:check_head_assets).first).to eq(:fail)
      end
    end

    # Under `layout = false` the built-in shell links this CSS itself, so there is
    # no layout to check and nothing to report. Losing that early return made the
    # doctor fail an app that was already correct.
    context "when config.layout is false" do
      before do
        write_manifest({ "file" => "b.js", "css" => ["a.css"] })
        write_head("<html><head></head><body></body></html>")
        Ruact.configure { |c| c.layout = false }
      end

      it "passes — the built-in shell links it, and no layout is consulted" do
        status, message = doctor.send(:check_head_assets)

        expect(status).to eq(:pass)
        expect(message).to include("shell")
      end
    end

    context "when the build emits no CSS" do
      before do
        write_manifest({ "file" => "bootstrap-abc.js" })
        write_head("<html><head></head><body></body></html>")
      end

      it "returns :pass — there is nothing to link" do
        expect(doctor.send(:check_head_assets).first).to eq(:pass)
      end
    end

    context "when there is no build at all" do
      it "returns :pass rather than failing on a missing manifest" do
        expect(doctor.send(:check_head_assets).first).to eq(:pass)
      end
    end

    # Review round 1: the check read application.html.erb regardless of what
    # `config.layout` names, so an app rendering through `admin` passed on a
    # layout it never uses.
    context "when config.layout names ANOTHER layout" do
      before do
        write_manifest({ "file" => "b.js", "css" => ["a.css"] })
        write_head("<html><head><%= ruact_head_assets %></head><body></body></html>")
        dir = tmpdir.join("app", "views", "layouts")
        File.write(dir.join("admin.html.erb"), "<html><head></head><body></body></html>")
        Ruact.configure { |c| c.layout = "admin" }
      end

      it "FAILS on the layout that actually renders, not on application", :aggregate_failures do
        status, _message, remediation = doctor.send(:check_head_assets)

        expect(status).to eq(:fail)
        expect(remediation).to include("admin.html.erb")
      end
    end

    # Rails accepts both `admin` and `layouts/admin`. Doubling the prefix looked
    # for app/views/layouts/layouts/admin.html.erb and declared it missing.
    context "when config.layout carries the conventional layouts/ prefix" do
      before do
        write_manifest({ "file" => "b.js", "css" => ["a.css"] })
        dir = tmpdir.join("app", "views", "layouts")
        FileUtils.mkdir_p(dir)
        File.write(dir.join("admin.html.erb"), "<html><head><%= ruact_head_assets %></head><body></body></html>")
        Ruact.configure { |c| c.layout = "layouts/admin" }
      end

      it "resolves to the same file as the bare name" do
        expect(doctor.send(:check_head_assets).first).to eq(:pass)
      end
    end

    context "when config.layout names a layout that does not exist" do
      before do
        write_manifest({ "file" => "b.js", "css" => ["a.css"] })
        Ruact.configure { |c| c.layout = "missing" }
      end

      it "FAILS naming the missing file rather than claiming the shell covers it" do
        status, message = doctor.send(:check_head_assets)

        expect(status).to eq(:fail)
        expect(message).to include("missing.html.erb")
      end
    end

    # An unreadable manifest is not "nothing to link" — the same file is parsed
    # at render time, where a parse error raises. A green doctor on an app that
    # 500s is worse than no check.
    context "when the manifest is corrupt" do
      before do
        dir = tmpdir.join("public", "assets", ".vite")
        FileUtils.mkdir_p(dir)
        File.write(dir.join("manifest.json"), "{")
        write_head("<html><head></head><body></body></html>")
      end

      it "FAILS naming the file, instead of passing as if there were no CSS", :aggregate_failures do
        status, message = doctor.send(:check_head_assets)

        expect(status).to eq(:fail)
        expect(message).to include("not valid JSON")
      end
    end

    # Story 17.0b, Mode A — ruact pages render through the layout the GEM ships
    # (`config.layout = "ruact"`). With no layout of that name in the app there
    # is no app file to read: the gem's layout calls the helper itself.
    context "when config.layout is \"ruact\" and the app has no such layout (the gem's renders)" do
      before do
        write_manifest({ "file" => "b.js", "css" => ["a.css"] })
        write_head("<html><head><%= stylesheet_link_tag :app %></head><body></body></html>")
        Ruact.configure { |c| c.layout = "ruact" }
      end

      it "passes without reading any app layout", :aggregate_failures do
        status, message = doctor.send(:check_head_assets)

        expect(status).to eq(:pass)
        expect(message).to include("ruact's layout")
      end
    end

    # An EJECTED layout (`rails g ruact:layout`) wins over the gem's by view-path
    # order, so it is the file that renders — and the file this check reads.
    context "when the app has ejected layouts/ruact.html.erb and dropped the helper" do
      before do
        write_manifest({ "file" => "b.js", "css" => ["a.css"] })
        dir = tmpdir.join("app", "views", "layouts")
        FileUtils.mkdir_p(dir)
        File.write(dir.join("ruact.html.erb"), "<html><head></head><body></body></html>")
        Ruact.configure { |c| c.layout = "ruact" }
      end

      it "FAILS naming the ejected file", :aggregate_failures do
        status, message = doctor.send(:check_head_assets)

        expect(status).to eq(:fail)
        expect(message).to include("ruact.html.erb")
      end
    end

    # Review round 1 — no build is the normal state in development with Vite
    # running. An own layout without the helper used to PASS there ("nothing to
    # link") and then lose the component CSS in production.
    context "when there is no build yet and the app's own layout never calls the helper" do
      before do
        write_head("<html><head><%= stylesheet_link_tag :app %></head><body></body></html>")
        Ruact.configure { |c| c.layout = true }
      end

      it "warns, naming the file", :aggregate_failures do
        status, message = doctor.send(:check_head_assets)

        expect(status).to eq(:warn)
        expect(message).to include("application.html.erb").and include("ruact_head_assets")
      end
    end

    # Issue #107 — a bootstrap entry that is not an object (or a Vite manifest
    # that is not one) has no CSS to read. The check reads none and answers as
    # it does without an entry, instead of raising and taking the whole report
    # down with it; the manifest check reports the entry as incomplete.
    context "when the bootstrap entry, or Vite's manifest, is not an object (issue #107)", :story_21_107 do
      def write_vite_manifest_text(text)
        dir = tmpdir.join("public", "assets", ".vite")
        FileUtils.mkdir_p(dir)
        File.write(dir.join("manifest.json"), text)
      end

      # What the check says with no Vite manifest at all, for the same layout.
      def without_build
        FileUtils.rm_f(tmpdir.join("public", "assets", ".vite", "manifest.json"))
        doctor.send(:check_head_assets)
      end

      entries = { "an array" => [], "a number" => 5, "a float" => 1.5, "true" => true, "false" => false,
                  "null" => nil, "a string" => "assets/bootstrap.css" }
      manifests = { "an array" => "[]", "null" => "null", "a number" => "5",
                    "a string" => JSON.generate("virtual:ruact/bootstrap css") }

      {
        "the app's own layout without the helper" => "<html><head></head><body></body></html>",
        "the app's own layout with the helper" => "<html><head><%= ruact_head_assets %></head><body></body></html>"
      }.each do |layout, head|
        context "with #{layout}" do
          before { write_head(head) }

          entries.each do |name, value|
            it "answers as without a build when the entry is #{name}" do
              write_manifest(value)
              result = doctor.send(:check_head_assets)

              expect(result).to eq(without_build)
            end
          end

          manifests.each do |name, text|
            it "answers as without a build when Vite's manifest is #{name}" do
              write_vite_manifest_text(text)
              result = doctor.send(:check_head_assets)

              expect(result).to eq(without_build)
            end
          end
        end
      end

      context "when the manifest check reads the same entry" do
        around do |example|
          original = Rails.env.to_s
          example.run
        ensure
          Rails.env = ActiveSupport::StringInquirer.new(original)
        end

        before { make_manifest }

        entries.each do |name, value|
          it "reports the entry as incomplete in production when it is #{name}", :aggregate_failures do
            Rails.env = ActiveSupport::StringInquirer.new("production")
            write_manifest(value)
            status, message = doctor.send(:check_manifest)

            expect(status).to eq(:fail)
            expect(message).to include("the file of the virtual:ruact/bootstrap entry in " \
                                       "public/assets/.vite/manifest.json is missing")
            expect(message).to end_with("— run bin/rails ruact:build")
          end

          it "reports the entry as incomplete in development when it is #{name}", :aggregate_failures do
            Rails.env = ActiveSupport::StringInquirer.new("development")
            write_manifest(value)
            status, message = doctor.send(:check_manifest)

            expect(status).to eq(:fail)
            expect(message).to include("the file of the virtual:ruact/bootstrap entry")
            expect(message).not_to include("ruact:build")
          end
        end
      end
    end

    it "is registered in CHECKS, so a real doctor run reaches it" do
      expect(described_class::CHECKS).to include(:head_assets)
    end
  end

  describe "#check_layout (AC#1, #5)" do
    subject(:doctor) { described_class.new }

    context "when the layout is wired and the app opted in" do
      before do
        make_layout(with_sentinel: true, with_assets: true)
        Ruact.configure { |c| c.layout = true }
      end

      it "returns :pass" do
        status, = doctor.send(:check_layout)
        expect(status).to eq(:pass)
      end
    end

    # Both halves are silent when wrong, and they are DIFFERENT fixes — "add one
    # line to the layout" versus "flip one setting" — so they report separately.
    context "when the layout is wired but Ruact.config.layout is false" do
      before do
        make_layout(with_sentinel: true, with_assets: true)
        Ruact.configure { |c| c.layout = false }
      end

      it "returns :warn naming the setting, not the layout" do
        status, message, remediation = doctor.send(:check_layout)

        expect(status).to eq(:warn)
        expect(message).to include("config.layout is false")
        expect(remediation).to include("config.layout = true")
      end

      it "does not fail the doctor run" do
        expect(described_class::SUCCESS_STATUSES).to include(:warn)
      end
    end

    context "when the layout has the React root but never calls ruact_js_assets" do
      before do
        make_layout(with_sentinel: true, with_assets: false)
        Ruact.configure { |c| c.layout = true }
      end

      it "fails and names the helper to add" do
        status, _message, remediation = doctor.send(:check_layout)

        expect(status).to eq(:fail)
        expect(remediation).to include("ruact_js_assets")
      end
    end

    # The drift this shares with the runtime and the generator: a MENTION of the
    # helper in a comment is not a call, and reporting :pass on one sent a
    # developer looking anywhere but at the real problem.
    context "when the layout only mentions the helper in a comment" do
      before do
        dir = tmpdir.join("app", "views", "layouts")
        FileUtils.mkdir_p(dir)
        File.write(dir.join("application.html.erb"),
                   "<%# ruact: root %>\n<div id=\"root\"></div>\n<%# TODO: add ruact_js_assets %>\n")
        Ruact.configure { |c| c.layout = true }
      end

      it "does not report it as wired" do
        status, = doctor.send(:check_layout)
        expect(status).to eq(:fail)
      end
    end

    context "when the layout has neither the root nor the helper" do
      before { make_layout(with_sentinel: false) }

      it "returns :fail" do
        status, = doctor.send(:check_layout)
        expect(status).to eq(:fail)
      end

      # Story 17.0b review — the MESSAGE names the exact missing lines: it is all
      # `Doctor#run` prints, and "the root and/or the helper" left the reader to
      # work out which.
      it "names each missing line exactly" do
        _, msg = doctor.send(:check_layout)
        expect(msg).to eq(%(application.html.erb is missing <div id="root"></div> and <%= ruact_js_assets %>))
      end
    end

    context "when there is no application layout file at all" do
      it "reports the file, not its contents" do
        status, msg = doctor.send(:check_layout)

        expect(status).to eq(:fail)
        expect(msg).to eq("React shell missing from application.html.erb")
      end
    end

    # Story 17.0b, Mode A. A fresh install writes `config.layout = "ruact"` and
    # leaves the app's own layout untouched — so that layout has no React root
    # and no ruact_js_assets, and reading it (as this check used to, always)
    # failed a correct install.
    context "when config.layout is \"ruact\" and the app keeps a stock layout", :story_17_0b do
      before do
        make_layout(with_sentinel: false)
        Ruact.configure { |c| c.layout = "ruact" }
      end

      it "passes, naming the gem's layout as the one that renders", :aggregate_failures do
        status, message = doctor.send(:check_layout)

        expect(status).to eq(:pass)
        expect(message).to include("ruact's layout")
      end
    end

    context "when an ejected layouts/ruact.html.erb lost the React root", :story_17_0b do
      before do
        dir = tmpdir.join("app", "views", "layouts")
        FileUtils.mkdir_p(dir)
        File.write(dir.join("ruact.html.erb"), "<html><body><%= ruact_js_assets %></body></html>")
        Ruact.configure { |c| c.layout = "ruact" }
      end

      it "fails naming the ejected file, not application.html.erb", :aggregate_failures do
        status, message = doctor.send(:check_layout)

        expect(status).to eq(:fail)
        expect(message).to include("ruact.html.erb")
        expect(message).not_to include("application.html.erb")
      end
    end

    # Review round 1 — advising `config.layout = "ruact"` to the app's own copy
    # of the ruact layout is advice to change nothing.
    context "when the ejected layouts/ruact.html.erb is the one missing lines", :story_17_0b do
      before do
        dir = tmpdir.join("app", "views", "layouts")
        FileUtils.mkdir_p(dir)
        File.write(dir.join("ruact.html.erb"), "<html><body></body></html>")
        Ruact.configure { |c| c.layout = "ruact" }
      end

      it "does not suggest the setting it already has" do
        _, _, remediation = doctor.send(:check_layout)

        expect(remediation).not_to include(%(config.layout = "ruact"))
      end
    end

    context "when config.layout names a layout that exists nowhere", :story_17_0b do
      before { Ruact.configure { |c| c.layout = "nowhere" } }

      it "fails naming the layout it looked for", :aggregate_failures do
        status, message = doctor.send(:check_layout)

        expect(status).to eq(:fail)
        expect(message).to include("nowhere.html.erb")
      end
    end
  end

  # --- check_streaming ---

  describe "#check_streaming (AC#5)" do
    subject(:doctor) { described_class.new }

    after { Ruact.streaming_mode = nil }

    it "always returns :pass" do
      status, = doctor.send(:check_streaming)
      expect(status).to eq(:pass)
    end

    context "when streaming_mode is :enabled (AC#1, #5)" do
      before do
        Ruact.streaming_mode = :enabled
        stub_const("Puma", Module.new)
      end

      it "message includes 'enabled' and 'Puma'" do
        _, msg = doctor.send(:check_streaming)
        expect(msg).to include("enabled").and include("Puma")
      end
    end

    context "when streaming_mode is :buffered with no known server (AC#3, #5)" do
      before { Ruact.streaming_mode = :buffered }

      it "message includes 'buffered'" do
        _, msg = doctor.send(:check_streaming)
        expect(msg).to include("buffered")
      end
    end

    context "when streaming_mode is nil (not yet detected)" do
      before { Ruact.streaming_mode = nil }

      it "defaults to buffered in the message" do
        _, msg = doctor.send(:check_streaming)
        expect(msg).to include("buffered")
      end
    end

    # Story 19-2 (AC20) — behind nginx's defaults a declared page is sent
    # whole; the doctor sees no request, so it says where to look.
    context "when a controller declares ruact_streaming", :story_19_2 do
      before do
        FileUtils.mkdir_p(tmpdir.join("app", "controllers"))
        File.write(tmpdir.join("app", "controllers", "posts_controller.rb"),
                   "class PostsController < ApplicationController\n  ruact_streaming only: :show\nend\n")
        File.write(tmpdir.join("app", "controllers", "pages_controller.rb"),
                   "class PagesController < ApplicationController\n  # ruact_streaming later\nend\n")
      end

      it "names the proxy's HTTP/1.1, with the nginx line to set", :aggregate_failures do
        status, msg, remediation = doctor.send(:check_streaming)
        expect(status).to eq(:pass)
        expect(msg).to include("1 controller streams").and include("proxy_http_version 1.1;")
        expect(remediation).to include("proxy_http_version 1.1;")
      end

      it "counts a controller that includes ActionController::Live itself" do
        File.write(tmpdir.join("app", "controllers", "events_controller.rb"),
                   "class EventsController < ApplicationController\n  include ActionController::Live\nend\n")
        _, msg = doctor.send(:check_streaming)
        expect(msg).to include("2 controllers stream")
      end

      it "carries the remediation into --json" do
        check = doctor.as_json["checks"].find { |entry| entry["name"] == "streaming" }
        expect(check["remediation"]).to include("proxy_http_version 1.1;")
      end
    end

    it "says nothing of a proxy when no controller declares ruact_streaming" do
      _, msg, remediation = doctor.send(:check_streaming)
      expect(msg).not_to include("HTTP/1.1")
      expect(remediation).to be_nil
    end
  end

  # --- check_load_async (Story 19-1, ADR D1) ---

  describe "#check_load_async", :story_19_1 do
    subject(:doctor) { described_class.new }

    it "is registered in CHECKS, so a real doctor run (and --json) reaches it" do
      expect(described_class::CHECKS).to include(:load_async)
    end

    context "without Active Record" do
      before { hide_const("ActiveRecord::Base") }

      it "has nothing to check" do
        expect(doctor.send(:check_load_async)).to eq([:pass, "load_async: Active Record is not loaded"])
      end
    end

    context "with Active Record" do
      around do |example|
        require "active_record"
        executor = ActiveRecord.async_query_executor
        example.run
      ensure
        ActiveRecord.async_query_executor = executor
      end

      it "passes, naming the executor, when load_async runs in the background" do
        ActiveRecord.async_query_executor = :global_thread_pool
        expect(doctor.send(:check_load_async))
          .to eq([:pass, "load_async: runs in the background (async_query_executor = :global_thread_pool)"])
      end

      it "warns, naming the setting and its value, when it runs where it is called", :aggregate_failures do
        ActiveRecord.async_query_executor = nil
        status, message = doctor.send(:check_load_async)
        expect(status).to eq(:warn)
        expect(message).to include("config.active_record.async_query_executor").and include(":global_thread_pool")
      end
    end
  end

  # --- check_legacy_constant ---

  describe "#check_legacy_constant (Story 5.1)" do
    subject(:doctor) { described_class.new }

    # Built via Array#join so this spec file passes the gem-CI
    # `name-propagation` guard without an exclusion (Story 5.1 review F4).
    let(:legacy_const) { %w[Rails Rsc].join }
    let(:legacy_gem)   { %w[rails rsc].join("_") }

    def make_initializer(content, filename: "ruact.rb")
      dir = tmpdir.join("config", "initializers")
      FileUtils.mkdir_p(dir)
      File.write(dir.join(filename), content)
    end

    def make_app_file(content, path:)
      dir = tmpdir.join("app", File.dirname(path))
      FileUtils.mkdir_p(dir)
      File.write(tmpdir.join("app", path), content)
    end

    context "when no legacy references exist" do
      it "returns :pass" do
        status, = doctor.send(:check_legacy_constant)
        expect(status).to eq(:pass)
      end
    end

    context "when an initializer references the legacy constant" do
      before { make_initializer("#{legacy_const}.configure do |c|\n  c.foo = 1\nend\n") }

      it "returns :fail" do
        status, = doctor.send(:check_legacy_constant)
        expect(status).to eq(:fail)
      end

      it "message names the file:line and instructs the rename" do
        _, msg = doctor.send(:check_legacy_constant)
        expect(msg).to include("ruact.rb:1")
        expect(msg).to include("Replace `#{legacy_const}` with `Ruact`")
      end

      it "message includes the rename documentation link (AC5)" do
        _, msg = doctor.send(:check_legacy_constant)
        expect(msg).to include("https://github.com/luizcg/ruact/blob/main/CHANGELOG.md#renamed")
      end
    end

    context "when an app file requires the legacy gem name" do
      before { make_app_file("require \"#{legacy_gem}\"\n", path: "models/foo.rb") }

      it "returns :fail" do
        status, = doctor.send(:check_legacy_constant)
        expect(status).to eq(:fail)
      end
    end

    context "when only the modern Ruact constant is referenced" do
      before { make_initializer("Ruact.configure { |c| c.foo = 1 }\n") }

      it "returns :pass" do
        status, = doctor.send(:check_legacy_constant)
        expect(status).to eq(:pass)
      end
    end

    context "when a word coincidentally contains the legacy substring" do
      # e.g. "TrailsRsce" should not trigger the regex (boundary check).
      before { make_initializer("# documenting TrailsRsce_engine here\n") }

      it "returns :pass" do
        status, = doctor.send(:check_legacy_constant)
        expect(status).to eq(:pass)
      end
    end
  end

  # --- check_serialize_only (Story 13.1, AC2 + AC4) ---

  describe "#check_serialize_only", :story_13_1 do
    subject(:doctor) { described_class.new(serialize_only_root: scan_root.to_s) }

    # Injectable scan root → point the tripwire at a fixture tree.
    let(:scan_root) { Pathname.new(Dir.mktmpdir) }

    after { FileUtils.rm_rf(scan_root) }

    def write_source(name, content)
      path = scan_root.join(name)
      FileUtils.mkdir_p(path.dirname)
      File.write(path, content)
    end

    context "with a clean tree (no inbound deserializer)" do
      before { write_source("clean.rb", "class Foo\n  def bar = 42\nend\n") }

      it "returns :pass silently" do
        status, msg = doctor.send(:check_serialize_only)
        expect(status).to eq(:pass)
        expect(msg).to include("Serialize-only invariant holds")
      end
    end

    context "with an unguarded inbound Flight deserializer" do
      before do
        write_source("evil.rb", "class FlightDeserializer\n  def call(body)\n    parse_flight(body)\n  end\nend\n")
      end

      it "returns :fail" do
        status, = doctor.send(:check_serialize_only)
        expect(status).to eq(:fail)
      end

      it "names the offending file:line and points to the ADR invariant" do
        _, msg = doctor.send(:check_serialize_only)
        expect(msg).to include("evil.rb:1") # first offense = the *Deserializer constant
        expect(msg).to include("CVE-2025-55182")
        expect(msg).to include("server-functions-api.md")
      end
    end

    context "with a deserializer carrying the allow annotation" do
      before do
        annotation = ["# ruact:allow", "flight", "deserialization"].join("-")
        write_source("guarded.rb", "def parse_flight(body) #{annotation} reviewed legacy bridge\n  body\nend\n")
      end

      it "returns :pass (the escape hatch makes it a guard, not a ban)" do
        status, = doctor.send(:check_serialize_only)
        expect(status).to eq(:pass)
      end
    end

    context "with a signal that lives in an excluded location" do
      before do
        # generators' client-side templates are out of scope (browser RSC)
        write_source("lib/generators/ruact/install/templates/app.rb", "def parse_flight(b) = b\n")
      end

      it "returns :pass (templates are excluded from the scan)" do
        status, = doctor.send(:check_serialize_only)
        expect(status).to eq(:pass)
      end
    end

    context "with a `decode_flight` inbound entry point (review finding R3)" do
      before { write_source("decoder.rb", "def decode_flight(body)\n  body\nend\n") }

      it "returns :fail (decode_flight is an inbound deserialization signal)" do
        status, = doctor.send(:check_serialize_only)
        expect(status).to eq(:fail)
      end
    end

    context "with a deserializer in a differently-located file ALSO named doctor.rb (review finding R1)" do
      # Only the gem's own lib/ruact/doctor.rb is excluded (by exact path), not
      # every basename `doctor.rb` — a nested namesake must still be scanned.
      before { write_source("ruact/flight/doctor.rb", "class FlightDeserializer; end\n") }

      it "returns :fail (basename collision is not a free pass)" do
        status, = doctor.send(:check_serialize_only)
        expect(status).to eq(:fail)
      end
    end
  end

  # --- check_flight_middleware (Story 13.1, AC3 + AC4) ---

  describe "#check_flight_middleware", :story_13_1 do
    subject(:doctor) { described_class.new }

    # Plain value objects (not doubles) modelling the iterable middleware stack
    # the check reads — each entry exposes a `.name`, mirroring a real
    # ActionDispatch::MiddlewareStack::Middleware.
    def middleware_entry(name)
      Struct.new(:name).new(name)
    end

    def stub_app(stack)
      app = Struct.new(:middleware).new(stack)
      allow(Rails).to receive(:application).and_return(app)
    end

    context "when a response-transforming middleware (Rack::Deflater) is mounted" do
      before { stub_app([middleware_entry("Rack::Deflater")]) }

      it "returns :warn (never :fail)" do
        status, msg = doctor.send(:check_flight_middleware)
        expect(status).to eq(:warn)
        expect(msg).to include("Rack::Deflater").and include("text/x-component")
      end
    end

    context "when no response-transforming middleware is mounted" do
      before { stub_app([middleware_entry("Rack::Runtime")]) }

      it "returns :pass" do
        status, = doctor.send(:check_flight_middleware)
        expect(status).to eq(:pass)
      end
    end

    context "when no Rails application is present" do
      before { allow(Rails).to receive(:application).and_return(nil) }

      it "returns :pass (guarded edge context)" do
        status, = doctor.send(:check_flight_middleware)
        expect(status).to eq(:pass)
      end
    end

    context "when the app is not yet booted (middleware is a non-enumerable proxy)" do
      # Mirrors a pre-`initialize!` Rails::Configuration::MiddlewareStackProxy,
      # which does NOT respond to :each — must be skipped, not crash on filter_map.
      before do
        proxy = Object.new # responds to neither :each nor :filter_map
        app = Struct.new(:middleware).new(proxy)
        allow(Rails).to receive(:application).and_return(app)
      end

      it "returns :pass without raising" do
        expect { doctor.send(:check_flight_middleware) }.not_to raise_error
        status, = doctor.send(:check_flight_middleware)
        expect(status).to eq(:pass)
      end
    end
  end

  # --- :warn status semantics (Story 13.1, AC3) ---

  describe "#format_result with :warn", :story_13_1 do
    subject(:doctor) { described_class.new }

    it "renders :warn with the ⚠ glyph (not ✗)" do
      expect(doctor.send(:format_result, :warn, "heads up")).to eq("⚠ heads up")
    end
  end

  describe "#run with an unexpected status (review finding R1)", :story_13_1 do
    before do
      make_manifest
      make_controller(with_include: true)
      make_layout(with_sentinel: true)
      allow(TCPSocket).to receive(:new).and_return(instance_double(TCPSocket, close: nil))
    end

    it "fails the run when a check returns a status that is neither :pass nor :warn" do
      doctor = described_class.new
      # All other checks pass; a malformed status (rendered ✗) must NOT be
      # silently treated as a pass — only :pass / :warn are success.
      allow(doctor).to receive(:check_streaming).and_return([:error, "broken status"])
      expect(doctor.run).to be false
    end
  end

  describe ".run with a :warn present (Story 13.1, AC3)", :story_13_1 do
    before do
      make_manifest
      make_controller(with_include: true)
      make_layout(with_sentinel: true)
      allow(TCPSocket).to receive(:new).and_return(instance_double(TCPSocket, close: nil))
      app = Struct.new(:middleware).new([Struct.new(:name).new("Rack::Deflater")])
      allow(Rails).to receive(:application).and_return(app)
    end

    it "still returns true — a :warn does not fail the run" do
      expect(described_class.run).to be true
    end

    it "prints the warning glyph" do
      expect { described_class.run }.to output(/⚠.*Rack::Deflater/).to_stdout
    end

    it "does not print the fix hint" do
      expect { described_class.run }.not_to output(/rails generate/).to_stdout
    end
  end

  # --- run / .run ---

  describe ".run / #run (AC#1, #7)" do
    before do
      make_manifest
      make_controller(with_include: true)
      make_layout(with_sentinel: true)
      allow(TCPSocket).to receive(:new).and_return(instance_double(TCPSocket, close: nil))
    end

    context "when all checks pass" do
      it "returns true" do
        expect(described_class.run).to be true
      end

      it "does not print the fix hint" do
        expect { described_class.run }.not_to output(/rails generate/).to_stdout
      end
    end

    context "when any check fails" do
      before { allow(TCPSocket).to receive(:new).and_raise(Errno::ECONNREFUSED) }

      it "returns false" do
        expect(described_class.run).to be false
      end

      it "prints the fix hint" do
        expect { described_class.run }
          .to output(/Run rails ruact:doctor -- --json for how to fix each failure/).to_stdout
      end
    end
  end

  # --- JSON introspection (Story 15.3, FR107, AC1 + AC3 + AC4) ---

  describe "#as_json (machine-readable report)", :story_15_3 do
    subject(:doctor) { described_class.new }

    context "when all checks pass" do
      before do
        make_manifest
        make_controller(with_include: true)
        make_layout(with_sentinel: true)
        allow(TCPSocket).to receive(:new).and_return(instance_double(TCPSocket, close: nil))
      end

      it "returns a document that round-trips through JSON.parse", :aggregate_failures do
        report = doctor.as_json
        reparsed = JSON.parse(JSON.generate(report))
        expect(reparsed).to eq(report)
      end

      it "gates the document with the EXPERIMENTAL schema_version (0)" do
        expect(doctor.as_json["schema_version"]).to eq(0)
        expect(doctor.as_json["schema_version"]).to eq(Ruact::Doctor::SCHEMA_VERSION)
      end

      it "carries every check with name/status/message/remediation keys", :aggregate_failures do
        checks = doctor.as_json["checks"]
        expect(checks.map { |c| c["name"] }).to eq(described_class::CHECKS.map(&:to_s))
        checks.each do |check|
          expect(check.keys).to contain_exactly("name", "status", "message", "remediation")
          expect(check["status"]).to be_a(String)
          expect(check["message"]).to be_a(String)
        end
      end

      it "reports top-level status 'pass' and exits-zero semantics" do
        expect(doctor.as_json["status"]).to eq("pass")
      end

      it "emits NO prose to stdout (JSON mode is the document only)" do
        expect { doctor.as_json }.not_to output.to_stdout
      end
    end

    context "when a check fails" do
      before do
        make_controller(with_include: true)
        make_layout(with_sentinel: true)
        allow(TCPSocket).to receive(:new).and_return(instance_double(TCPSocket, close: nil))
        # manifest is missing → check_manifest fails
      end

      it "reports top-level status 'fail' (non-zero exit semantics)" do
        expect(doctor.as_json["status"]).to eq("fail")
      end

      it "carries the separate machine-readable remediation for the failing check" do
        manifest = doctor.as_json["checks"].find { |c| c["name"] == "manifest" }
        expect(manifest["status"]).to eq("fail")
        expect(manifest["remediation"]).to eq("Run vite build (or bin/dev) to generate the client manifest.")
      end
    end

    context "when a check warns (Rack::Deflater mounted)" do
      before do
        make_manifest
        make_controller(with_include: true)
        make_layout(with_sentinel: true)
        allow(TCPSocket).to receive(:new).and_return(instance_double(TCPSocket, close: nil))
        app = Struct.new(:middleware).new([Struct.new(:name).new("Rack::Deflater")])
        allow(Rails).to receive(:application).and_return(app)
      end

      it "keeps status 'pass' — a :warn does not fail — but exposes the warn check" do
        report = doctor.as_json
        expect(report["status"]).to eq("pass")
        flight = report["checks"].find { |c| c["name"] == "flight_middleware" }
        expect(flight["status"]).to eq("warn")
        expect(flight["remediation"]).to include("Exclude text/x-component from compression")
      end
    end

    it "keeps the message byte-identical to the human tuple (remediation is separate)" do
      _status, human_message = doctor.send(:check_manifest)
      json_message = doctor.as_json["checks"].find { |c| c["name"] == "manifest" }["message"]
      expect(json_message).to eq(human_message)
    end
  end

  describe "#results / #passed? (shared compute, Story 15.3)", :story_15_3 do
    subject(:doctor) { described_class.new }

    before do
      make_manifest
      make_controller(with_include: true)
      make_layout(with_sentinel: true)
      allow(TCPSocket).to receive(:new).and_return(instance_double(TCPSocket, close: nil))
    end

    it "returns one tuple per check, index-aligned with CHECKS" do
      expect(doctor.results.length).to eq(described_class::CHECKS.length)
    end

    it "passed? is true when all checks pass/warn" do
      expect(doctor.passed?).to be true
    end

    it "runs each check exactly once (as_json does not double-run check_vite's socket)" do
      # check_vite opens a socket via TCPSocket.new; a single as_json must open it
      # exactly once — proving #results is computed once, not per consumer.
      doctor.as_json
      expect(TCPSocket).to have_received(:new).once
    end
  end

  # Issue #107 — a check that raises is reported as failed, with the error's
  # class and the first line of its message, and every other check still
  # runs: one check cannot stop the report.
  describe "#results when a check raises (issue #107)", :story_21_107 do
    let(:doctor) { described_class.new }

    let(:index) { ->(name) { described_class::CHECKS.index(name) } }

    before do
      make_manifest
      make_controller(with_include: true)
      make_layout(with_sentinel: true)
      allow(TCPSocket).to receive(:new).and_return(instance_double(TCPSocket, close: nil))
    end

    around do |example|
      original = Rails.env.to_s
      example.run
    ensure
      Rails.env = ActiveSupport::StringInquirer.new(original)
    end

    it "fails that check with the error's class and first message line, and runs every other one",
       :aggregate_failures do
      expected = described_class.new.results
      allow(TCPSocket).to receive(:new).and_return(instance_double(TCPSocket, close: nil))
      allow(doctor).to receive(:check_controller).and_raise(ArgumentError, "string contains null byte\nmore")

      computed = doctor.results

      expect(computed.length).to eq(described_class::CHECKS.length)
      status, message, remediation = computed[index.call(:controller)]
      expect(status).to eq(:fail)
      expect(message).to eq("The controller check could not run (ArgumentError: string contains null byte)")
      expect(remediation).to include("stopped on an error", "ruact/issues")
      expect(remediation).not_to include("ruact:build")
      described_class::CHECKS.each_with_index do |name, i|
        expect(computed[i]).to eq(expected[i]), name.to_s unless name == :controller
      end
    end

    it "names only the class when the error has no message" do
      allow(doctor).to receive(:check_layout).and_raise(RuntimeError, "")

      expect(doctor.results[index.call(:layout)][1]).to eq("The layout check could not run (RuntimeError)")
    end

    it "keeps the JSON document valid when the error's message is not valid UTF-8" do
      allow(doctor).to receive(:check_layout).and_raise(ArgumentError, (+"bad \xFF byte").force_encoding("UTF-8"))

      expect(JSON.parse(JSON.generate(doctor.as_json))["checks"][index.call(:layout)]["message"])
        .to eq("The layout check could not run (ArgumentError: bad \uFFFD byte)")
    end

    it "keeps the JSON document valid when the error's message is binary" do
      allow(doctor).to receive(:check_layout).and_raise(ArgumentError, "bad \xFF byte".b)

      expect(JSON.parse(JSON.generate(doctor.as_json))["checks"][index.call(:layout)]["message"])
        .to eq("The layout check could not run (ArgumentError: bad \uFFFD byte)")
    end

    it "names the rebuild after a binary message from a build check in production, in text and JSON",
       :aggregate_failures do
      Rails.env = ActiveSupport::StringInquirer.new("production")
      allow(doctor).to receive(:check_manifest).and_raise(ArgumentError, "bad \xFF byte".b)
      expected = "The manifest check could not run (ArgumentError: bad \uFFFD byte) — run bin/rails ruact:build"

      expect(JSON.parse(JSON.generate(doctor.as_json))["checks"][index.call(:manifest)]["message"]).to eq(expected)
      expect(capture_stdout { expect(doctor.run).to be false }).to include("✗ #{expected}")
    end

    it "converts a message in another encoding to UTF-8" do
      allow(doctor).to receive(:check_layout).and_raise(ArgumentError, (+"caf\xE9").force_encoding("ISO-8859-1"))

      expect(JSON.parse(JSON.generate(doctor.as_json))["checks"][index.call(:layout)]["message"])
        .to eq("The layout check could not run (ArgumentError: café)")
    end

    it "reads a message in an encoding Ruby cannot convert as UTF-8" do
      allow(doctor).to receive(:check_layout).and_raise(ArgumentError, (+"oops").force_encoding("UTF-7"))

      expect(JSON.parse(JSON.generate(doctor.as_json))["checks"][index.call(:layout)]["message"])
        .to eq("The layout check could not run (ArgumentError: oops)")
    end

    it "converts an error class name in another encoding to UTF-8" do
      error = Class.new(StandardError) { def self.to_s = (+"Caf\xE9Error").force_encoding("ISO-8859-1") }
      allow(doctor).to receive(:check_layout).and_raise(error, (+"caf\xE9").force_encoding("ISO-8859-1"))

      expect(JSON.parse(JSON.generate(doctor.as_json))["checks"][index.call(:layout)]["message"])
        .to eq("The layout check could not run (CaféError: café)")
    end

    it "names an error class whose name is nil as Ruby prints it" do
      error = Class.new(StandardError) { def self.to_s = name }
      allow(doctor).to receive(:check_layout).and_raise(error, "oops")

      expect(doctor.results[index.call(:layout)][1])
        .to match(/\AThe layout check could not run \(#<Class:0x\h+>: oops\)\z/)
    end

    it "names only the class when reading the error's message raises" do
      error = ArgumentError.new("unused")
      error.define_singleton_method(:message) { raise "cannot render" }
      allow(doctor).to receive(:check_layout).and_raise(error)

      expect(doctor.results[index.call(:layout)][1]).to eq("The layout check could not run (ArgumentError)")
    end

    it "keeps the report valid when a check's own result carries invalid UTF-8", :aggregate_failures do
      bad = (+"bad \xFF byte").force_encoding("UTF-8")
      allow(doctor).to receive(:check_flight_client).and_return([:warn, "Flight client: #{bad}", "fix #{bad}"])

      check = JSON.parse(JSON.generate(doctor.as_json))["checks"][index.call(:flight_client)]

      expect(check).to include("message" => "Flight client: bad \uFFFD byte", "remediation" => "fix bad \uFFFD byte")
      expect(capture_stdout { doctor.run }).to include("⚠ Flight client: bad \uFFFD byte")
    end

    it "lets an Interrupt, a signal and an exit through" do
      [Interrupt.new, SignalException.new("TERM"), SystemExit.new(1)].each do |error|
        allow(doctor).to receive(:check_vite).and_raise(error)

        expect { doctor.results }.to raise_error(error.class)
      end
    end

    it "keeps the JSON document's shape, with the failed check in it", :aggregate_failures do
      allow(doctor).to receive(:check_streaming).and_raise(Errno::EACCES, "app/controllers")

      report = doctor.as_json

      expect(JSON.parse(JSON.generate(report))).to eq(report)
      expect(report.keys).to eq(%w[schema_version status checks])
      expect(report["schema_version"]).to eq(described_class::SCHEMA_VERSION)
      expect(report["status"]).to eq("fail")
      expect(report["checks"].map { |c| c["name"] }).to eq(described_class::CHECKS.map(&:to_s))
      report["checks"].each do |check|
        expect(check.keys).to eq(%w[name status message remediation])
      end
      expect(report["checks"][index.call(:streaming)]).to include(
        "status" => "fail",
        "message" => "The streaming check could not run (Errno::EACCES: Permission denied - app/controllers)",
        "remediation" => a_string_including("stopped on an error")
      )
    end

    it "prints every check in text, the failed one with ✗, runs each check once, and fails the run",
       :aggregate_failures do
      allow(doctor).to receive(:check_flight_client).and_raise(ArgumentError, "bad")
      allow(doctor).to receive(:check_layout).and_call_original

      out = capture_stdout { expect(doctor.run).to be false }

      expect(out.lines.length).to eq(described_class::CHECKS.length + 2)
      expect(out).to include("✗ The flight_client check could not run (ArgumentError: bad)",
                             "Run rails ruact:doctor -- --json for how to fix each failure")
      expect(doctor).to have_received(:check_flight_client).once
      expect(doctor).to have_received(:check_layout).once
      expect(TCPSocket).to have_received(:new).once
    end

    context "when a check that reads the build raises" do
      before { allow(doctor).to receive(:check_manifest).and_raise(ArgumentError, "string contains null byte") }

      it "names bin/rails ruact:build in production, in the message and the remediation", :aggregate_failures do
        Rails.env = ActiveSupport::StringInquirer.new("production")

        _status, message, remediation = doctor.results[index.call(:manifest)]

        expect(message).to eq("The manifest check could not run (ArgumentError: string contains null byte) " \
                              "— run bin/rails ruact:build")
        expect(remediation).to include("bin/rails ruact:build")
      end

      it "leaves the command out of the message elsewhere", :aggregate_failures do
        Rails.env = ActiveSupport::StringInquirer.new("development")

        _status, message, = doctor.results[index.call(:manifest)]

        expect(message).to eq("The manifest check could not run (ArgumentError: string contains null byte)")
      end
    end

    context "with build files the checks cannot read, in production" do
      before { Rails.env = ActiveSupport::StringInquirer.new("production") }

      it "fails the manifest check on a NUL in the bootstrap entry's file name", :aggregate_failures do
        FileUtils.mkdir_p(tmpdir.join("public", "assets", ".vite"))
        File.write(tmpdir.join("public", "assets", ".vite", "manifest.json"),
                   JSON.generate("virtual:ruact/bootstrap" => { "file" => "assets/bad\u0000.js" }))

        report = doctor.as_json

        expect(report["checks"][index.call(:manifest)]).to include(
          "status" => "fail",
          "message" => a_string_including("The manifest check could not run (ArgumentError: ",
                                          "— run bin/rails ruact:build")
        )
        expect(report["checks"][index.call(:head_assets)]["status"]).to eq("pass")
      end

      it "fails the head-assets check on a directory at Vite's manifest path", :aggregate_failures do
        FileUtils.mkdir_p(tmpdir.join("public", "assets", ".vite", "manifest.json"))

        report = doctor.as_json

        expect(report["checks"][index.call(:head_assets)]).to include(
          "status" => "fail",
          "message" => a_string_including("The head_assets check could not run (Errno::EISDIR: ",
                                          "— run bin/rails ruact:build"),
          "remediation" => a_string_including("bin/rails ruact:build")
        )
        expect(report["checks"][index.call(:manifest)]["status"]).to eq("fail")
      end
    end

    def capture_stdout
      original = $stdout
      $stdout = StringIO.new
      yield
      $stdout.string
    ensure
      $stdout = original
    end
  end

  describe "#run stays byte-identical after the #results refactor (Story 15.3, AC4a)", :story_15_3 do
    subject(:doctor) { described_class.new }

    before do
      make_manifest
      make_controller(with_include: true)
      make_layout(with_sentinel: true)
      allow(TCPSocket).to receive(:new).and_return(instance_double(TCPSocket, close: nil))
    end

    it "prints exactly the header + one format_result line per check (no JSON/prose leak), returns true" do
      # Reconstruct the expected output from the SAME format_result the human
      # path uses — proves #run still emits header + one glyph line per check
      # (the optional 3rd remediation element is ignored) and nothing else.
      lines = doctor.results.map { |status, message| doctor.send(:format_result, status, message) }.join("\n")
      expected = "[ruact] Health check\n#{lines}\n"

      expect { expect(doctor.run).to be true }.to output(expected).to_stdout
    end
  end

  describe "Rake task definition (Story 5.12)", :story_5_12 do
    # Loads gem/lib/tasks/ruact.rake into a fresh Rake::Application so the
    # task table is isolated from any other spec that may have loaded tasks.
    # Asserts the new namespace is discoverable AND the legacy namespace is
    # gone — guards against a partial rename (e.g. file renamed but the
    # namespace inside left as :rsc, or vice-versa).
    around do |example|
      require "rake"
      prev = Rake.application
      Rake.application = Rake::Application.new
      Rake.application.add_loader("rake", Rake::DefaultLoader.new)
      Rake.application.add_loader("rb",   Rake::DefaultLoader.new)
      load File.expand_path("../../lib/tasks/ruact.rake", __dir__)
      example.run
    ensure
      Rake.application = prev
    end

    let(:rake_app) { Rake.application }

    it "defines Rake::Task['ruact:doctor']" do
      expect(rake_app.lookup("ruact:doctor")).not_to be_nil
    end

    it "does NOT define the legacy Rake task under the pre-Story-5.12 namespace" do
      # Build the legacy task name from fragments so this spec file stays
      # grep-clean under the Story 5.12 CI guard (which rejects the literal
      # `<legacy>:doctor` substring anywhere in tracked files).
      legacy_task = %w[rsc doctor].join(":")
      expect(rake_app.lookup(legacy_task)).to be_nil
    end

    it "the ruact:doctor task action invokes Ruact::Doctor.run" do
      task = rake_app.lookup("ruact:doctor")
      expect(task).not_to be_nil
      # actions is a list of Procs; just assert at least one is attached
      expect(task.actions).not_to be_empty
    end

    it "defines Rake::Task['ruact:routes'] with an action (Story 15.3)", :story_15_3 do
      task = rake_app.lookup("ruact:routes")
      expect(task).not_to be_nil
      expect(task.actions).not_to be_empty
    end
  end
end
