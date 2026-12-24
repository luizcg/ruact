# frozen_string_literal: true

require "spec_helper"
require "pathname"
require "logger"
require "socket"
require "tmpdir"
require "fileutils"

# The Rails stub is provided by spec/support/rails_stub.rb.
# We explicitly require the railtie here (was skipped in ruact.rb because
# Rails was not defined when that file loaded).
require "ruact/railtie"

RSpec.describe Ruact::Railtie do
  let(:missing_path) { Pathname.new("/nonexistent/path/react-client-manifest.json") }
  let(:fake_logger) { instance_double(Logger, warn: nil, info: nil) }

  before do
    Rails.logger = fake_logger
  end

  describe ".detect_streaming_mode! (AC#1–3)" do
    after { Ruact.streaming_mode = nil }

    context "when Puma is defined" do
      before do
        puma = Module.new { const_set(:Server, Class.new) }
        stub_const("Puma", puma)
      end

      it "sets streaming_mode to :enabled" do
        described_class.detect_streaming_mode!
        expect(Ruact.streaming_mode).to eq(:enabled)
      end

      it "logs streaming: enabled (Puma detected)" do
        described_class.detect_streaming_mode!
        expect(fake_logger).to have_received(:info)
          .with(a_string_including("streaming: enabled (Puma detected)"))
      end
    end

    context "when Unicorn is defined" do
      before { stub_const("Unicorn", Module.new) }

      it "sets streaming_mode to :buffered" do
        described_class.detect_streaming_mode!
        expect(Ruact.streaming_mode).to eq(:buffered)
      end

      it "logs streaming: buffered (Unicorn detected)" do
        described_class.detect_streaming_mode!
        expect(fake_logger).to have_received(:info)
          .with(a_string_including("streaming: buffered (Unicorn detected)"))
      end
    end

    context "when PhusionPassenger is defined" do
      before { stub_const("PhusionPassenger", Module.new) }

      it "sets streaming_mode to :buffered" do
        described_class.detect_streaming_mode!
        expect(Ruact.streaming_mode).to eq(:buffered)
      end

      it "logs streaming: buffered (Passenger detected)" do
        described_class.detect_streaming_mode!
        expect(fake_logger).to have_received(:info)
          .with(a_string_including("streaming: buffered (Passenger detected)"))
      end
    end

    context "when no recognized server constant is defined" do
      it "sets streaming_mode to :buffered" do
        described_class.detect_streaming_mode!
        expect(Ruact.streaming_mode).to eq(:buffered)
      end

      it "logs server unknown — defaulting to safe mode" do
        described_class.detect_streaming_mode!
        expect(fake_logger).to have_received(:info)
          .with(a_string_including("server unknown — defaulting to safe mode"))
      end
    end
  end

  describe ".check_manifest!" do
    context "with missing manifest in development (AC#5, #7)" do
      before do
        Rails.env = ActiveSupport::StringInquirer.new("development")
      end

      it "does not raise" do
        expect { described_class.check_manifest!(missing_path) }.not_to raise_error
      end

      it "logs a [ruact] prefixed warning" do
        described_class.check_manifest!(missing_path)
        expect(fake_logger).to have_received(:warn)
          .with(a_string_starting_with("[ruact]"))
      end

      it "includes the manifest path in the warning" do
        described_class.check_manifest!(missing_path)
        expect(fake_logger).to have_received(:warn)
          .with(a_string_including(missing_path.to_s))
      end
    end

    context "with missing manifest in the test environment (issue #108)", :story_21_108 do
      before { Rails.env = ActiveSupport::StringInquirer.new("test") }
      after { Rails.env = ActiveSupport::StringInquirer.new("development") }

      it "warns with the path and bin/rails ruact:build, not the Vite dev server", :aggregate_failures do
        expect { described_class.check_manifest!(missing_path) }.not_to raise_error

        expect(fake_logger).to have_received(:warn)
          .with(a_string_including(missing_path.to_s).and(including("bin/rails ruact:build")))
        expect(fake_logger).not_to have_received(:warn).with(a_string_including("Vite dev server"))
      end

      it "only notes it under the test build, which writes it" do
        Ruact.build_mode = true
        described_class.check_manifest!(missing_path)

        expect(fake_logger).to have_received(:info).with(a_string_including("a build task is running"))
        expect(fake_logger).not_to have_received(:warn)
      ensure
        Ruact.build_mode = false
      end
    end

    context "with missing manifest in production (AC#6)" do
      before { Rails.env = ActiveSupport::StringInquirer.new("production") }
      after  { Rails.env = ActiveSupport::StringInquirer.new("development") }

      it "raises ManifestError" do
        expect { described_class.check_manifest!(missing_path) }
          .to raise_error(Ruact::ManifestError)
      end

      it "error message contains 'run vite build before deploying'" do
        expect { described_class.check_manifest!(missing_path) }
          .to raise_error(Ruact::ManifestError, /run vite build before deploying/)
      end
    end

    context "with missing manifest in production under a build task (issue #105)", :story_21_105 do
      before do
        Rails.env = ActiveSupport::StringInquirer.new("production")
        Ruact.build_mode = true
      end

      after { Rails.env = ActiveSupport::StringInquirer.new("development") }

      it "does not raise, and says why in the log", :aggregate_failures do
        expect { described_class.check_manifest!(missing_path) }.not_to raise_error
        expect(fake_logger).to have_received(:info).with(a_string_including("a build task is running"))
      end

      it "raises again once the build mode is off (a server boot)" do
        Ruact.build_mode = false

        expect { described_class.check_manifest!(missing_path) }.to raise_error(Ruact::ManifestError)
      end
    end

    # Issue #107 — `ruact:doctor` boots the app to report on it, a missing
    # manifest included, so its boot logs instead of raising.
    context "with missing manifest in production under ruact:doctor (issue #107)", :story_21_107 do
      before do
        Rails.env = ActiveSupport::StringInquirer.new("production")
        Ruact.doctor_mode = true
      end

      after { Rails.env = ActiveSupport::StringInquirer.new("development") }

      it "does not raise, and says why in the log", :aggregate_failures do
        expect { described_class.check_manifest!(missing_path) }.not_to raise_error
        expect(fake_logger).to have_received(:info).with(
          a_string_including(missing_path.to_s, "ruact:doctor is running and reports it")
            .and(satisfy { |line| !line.include?("a build task") })
        )
      end

      it "raises again once the doctor mode is off (a server boot)" do
        Ruact.doctor_mode = false

        expect { described_class.check_manifest!(missing_path) }.to raise_error(Ruact::ManifestError)
      end
    end
  end

  # Issue #105, review finding D — an existing manifest that does not parse
  # (a build interrupted while writing it) is what a build task replaces.
  describe ".load_manifest!", :story_21_105 do
    # A manifest without a build record makes the build-skew note log an error.
    let(:fake_logger) { instance_double(Logger, warn: nil, info: nil, error: nil) }
    let(:dir) { Pathname.new(Dir.mktmpdir("ruact_manifest")) }
    let(:truncated) { dir.join("react-client-manifest.json").tap { |p| p.write('{"truncated') } }

    # Other specs read the manifest the suite loaded: put it back.
    around do |example|
      original = Ruact.manifest
      example.run
    ensure
      Ruact.manifest = original
    end

    before { Rails.env = ActiveSupport::StringInquirer.new("production") }

    after do
      Rails.env = ActiveSupport::StringInquirer.new("development")
      FileUtils.rm_rf(dir)
    end

    it "loads a readable manifest" do
      dir.join("ok.json").write("{}")

      described_class.load_manifest!(dir.join("ok.json"))

      expect(Ruact.manifest).to be_a(Ruact::ClientManifest)
    end

    it "raises on an unreadable manifest outside a build task (a server boot)" do
      expect { described_class.load_manifest!(truncated) }.to raise_error(JSON::ParserError)
    end

    it "does not raise under a build task, and says why in the log", :aggregate_failures do
      Ruact.build_mode = true

      expect { described_class.load_manifest!(truncated) }.not_to raise_error
      expect(Ruact.manifest).to be_nil
      expect(fake_logger).to have_received(:warn).with(a_string_including("a build task is running"))
    end

    # Review round 2, finding 5 — a manifest loaded earlier in the process (a
    # development reload) must not survive a failed load under a build task.
    it "clears a manifest loaded before, under a build task", :aggregate_failures do
      Ruact.manifest = Ruact::ClientManifest.from_hash({})
      Ruact.build_mode = true

      described_class.load_manifest!(truncated)

      expect(Ruact.manifest).to be_nil
    end

    # Issue #107 — the doctor reports an unloadable manifest instead of
    # stopping at boot, in every environment.
    %w[production development].each do |env|
      it "does not raise under ruact:doctor in #{env}, and says why in the log", :aggregate_failures,
         :story_21_107 do
        Rails.env = ActiveSupport::StringInquirer.new(env)
        Ruact.manifest = Ruact::ClientManifest.from_hash({})
        Ruact.doctor_mode = true

        expect { described_class.load_manifest!(truncated) }.not_to raise_error
        expect(Ruact.manifest).to be_nil
        expect(fake_logger).to have_received(:warn).with(
          a_string_including("JSON::ParserError", "ruact:doctor is running and reports it")
            .and(satisfy { |line| !line.include?("a build task") })
        )
      end
    end

    # Valid JSON of the wrong shape: as unusable as a truncated file.
    context "with valid JSON that is not a manifest ([])" do
      let(:wrong_shape) { dir.join("react-client-manifest.json").tap { |p| p.write("[]") } }

      it "raises outside a build task (a server boot)" do
        expect { described_class.load_manifest!(wrong_shape) }.to raise_error(NoMethodError)
      end

      it "is logged and cleared under a build task", :aggregate_failures do
        Ruact.manifest = Ruact::ClientManifest.from_hash({})
        Ruact.build_mode = true

        expect { described_class.load_manifest!(wrong_shape) }.not_to raise_error
        expect(Ruact.manifest).to be_nil
        expect(fake_logger).to have_received(:warn)
          .with(a_string_including("NoMethodError").and(including("a build task is running")))
      end
    end
  end

  describe ".note_build_skew! (Story 19-3)", :story_19_3 do
    let(:fake_logger) { instance_double(Logger, warn: nil, info: nil, error: nil) }
    let(:entries) { { "LikeButton" => { "id" => "/LikeButton.jsx", "name" => "LikeButton", "chunks" => [] } } }

    before { Ruact::BuildSkew.reset! }
    after { Ruact::BuildSkew.reset! }

    it "logs one error line, in any environment, when the build is another ruact's — and does not raise" do
      Rails.env = ActiveSupport::StringInquirer.new("production")
      manifest = Ruact::ClientManifest.from_hash({ "__ruact__" => { "version" => "0.0.1" } }.merge(entries))
      expect { 2.times { described_class.note_build_skew!(manifest) } }.not_to raise_error
      expect(fake_logger).to have_received(:error)
        .with(a_string_starting_with("[ruact] The page's JavaScript was built by ruact 0.0.1")).once
    ensure
      Rails.env = ActiveSupport::StringInquirer.new("development")
    end

    it "logs for a build that records no version" do
      described_class.note_build_skew!(Ruact::ClientManifest.from_hash(entries))
      expect(fake_logger).to have_received(:error).with(a_string_including("did not record its version"))
    end

    it "says nothing when the build is this ruact's" do
      manifest = Ruact::ClientManifest.from_hash({ "__ruact__" => { "version" => Ruact::VERSION } }.merge(entries))
      described_class.note_build_skew!(manifest)
      expect(fake_logger).not_to have_received(:error)
    end
  end

  describe ".check_vite!" do
    context "when Vite is running (AC#4)" do
      before do
        allow(TCPSocket).to receive(:new).and_return(instance_double(TCPSocket, close: nil))
      end

      it "does not log a warning" do
        described_class.check_vite!
        expect(fake_logger).not_to have_received(:warn)
      end
    end

    context "when Vite is not running (AC#4)" do
      before do
        allow(TCPSocket).to receive(:new).and_raise(Errno::ECONNREFUSED)
      end

      it "logs a [ruact] prefixed warning" do
        described_class.check_vite!
        expect(fake_logger).to have_received(:warn)
          .with(a_string_starting_with("[ruact]"))
      end

      it "mentions Vite and port 5173" do
        described_class.check_vite!
        expect(fake_logger).to have_received(:warn)
          .with(a_string_including("localhost:5173"))
      end
    end
  end
end
