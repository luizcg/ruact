# frozen_string_literal: true

require "spec_helper"
require "tempfile"

module Ruact
  RSpec.describe ClientManifest do
    let(:manifest_data) do
      {
        "LikeButton" => {
          "id" => "/LikeButton.jsx",
          "name" => "LikeButton",
          "chunks" => ["/LikeButton.jsx"]
        }
      }
    end

    let(:dual_manifest_data) do
      {
        "LikeButton" => {
          "id" => "/LikeButton.jsx",
          "name" => "LikeButton",
          "chunks" => ["/LikeButton.jsx"]
        },
        "posts/_like_button" => {
          "id" => "/posts/_like_button.jsx",
          "name" => "default",
          "chunks" => ["/posts/_like_button.jsx"]
        }
      }
    end

    describe "#include?" do
      let(:manifest) { described_class.from_hash(manifest_data) }

      it "returns true for a key present in the manifest" do
        expect(manifest.include?("LikeButton")).to be true
      end

      it "returns false for a key absent from the manifest" do
        expect(manifest.include?("posts/_like_button")).to be false
      end
    end

    describe "#reference_for with controller_path:" do
      let(:shared_only_manifest) { described_class.from_hash(manifest_data) }
      let(:dual_manifest)        { described_class.from_hash(dual_manifest_data) }

      it "uses shared key when no controller_path given (AC#1)" do
        ref = shared_only_manifest.reference_for("LikeButton")
        expect(ref.module_id).to eq("/LikeButton.jsx")
      end

      it "uses co-located key when it exists in the manifest (AC#2)" do
        ref = dual_manifest.reference_for("LikeButton", controller_path: "posts")
        expect(ref.module_id).to eq("/posts/_like_button.jsx")
      end

      it "co-located takes precedence over shared when both exist (AC#3)" do
        ref = dual_manifest.reference_for("LikeButton", controller_path: "posts")
        expect(ref.module_id).to eq("/posts/_like_button.jsx")
        expect(ref.module_id).not_to eq("/LikeButton.jsx")
      end

      it "falls back to shared when co-located key absent (AC#4)" do
        ref = dual_manifest.reference_for("LikeButton", controller_path: "articles")
        expect(ref.module_id).to eq("/LikeButton.jsx")
      end

      it "looks in comments/ first, finds none, uses shared (AC#5)" do
        ref = dual_manifest.reference_for("LikeButton", controller_path: "comments")
        expect(ref.module_id).to eq("/LikeButton.jsx")
      end

      it "returns the same object for repeated calls (dedup by object_id)" do
        ref1 = dual_manifest.reference_for("LikeButton", controller_path: "posts")
        ref2 = dual_manifest.reference_for("LikeButton", controller_path: "posts")
        expect(ref1).to equal(ref2)
      end

      it "shared and co-located references are different objects" do
        shared = dual_manifest.reference_for("LikeButton")
        co_loc = dual_manifest.reference_for("LikeButton", controller_path: "posts")
        expect(shared).not_to equal(co_loc)
      end
    end

    describe ".load" do
      let(:loaded_manifest) do
        Tempfile.create(["manifest", ".json"]) do |f|
          f.write(manifest_data.to_json)
          f.flush
          described_class.load(f.path)
        end
      end

      it "returns a frozen manifest (AC#5)" do
        expect(loaded_manifest).to be_frozen
      end

      it "allows reference_for on a frozen manifest without raising (AC#5)" do
        expect { loaded_manifest.reference_for("LikeButton") }.not_to raise_error
      end

      it "resolves the correct ClientReference from a frozen manifest (AC#5)" do
        ref = loaded_manifest.reference_for("LikeButton")
        expect(ref).to be_a(Flight::ClientReference)
        expect(ref.module_id).to eq("/LikeButton.jsx")
      end

      it "raises ManifestError for unknown component with actionable message (AC#1)" do
        expect { loaded_manifest.reference_for("Unknown") }
          .to raise_error(Ruact::ManifestError, /Unknown/)
        expect { loaded_manifest.reference_for("Unknown") }
          .to raise_error(Ruact::ManifestError, /Did you run the Vite build\?/)
      end
    end

    # Issue #107 — `.load` reads the file and hands its text to `.parse`, the
    # check `ruact:doctor` runs on the one copy of the manifest it read. Both
    # build the same manifest and raise the same errors.
    describe ".parse", :story_21_107 do
      def load_text(text)
        Tempfile.create(["manifest", ".json"]) do |f|
          f.write(text)
          f.flush
          described_class.load(f.path)
        end
      end

      def outcome
        manifest = yield
        [:ok, manifest.frozen?, manifest.build_version, manifest.reference_for("LikeButton").module_id]
      rescue StandardError => e
        [e.class, e.message]
      end

      [
        { "LikeButton" => { "id" => "/LikeButton.jsx", "name" => "LikeButton", "chunks" => [] },
          "__ruact__" => { "version" => "1.2.3" } }.to_json,
        "{ not json",
        "[]",
        '{"LikeButton": null}'
      ].each do |text|
        it "behaves as .load on #{text[0, 30].inspect}" do
          expect(outcome { described_class.parse(text) }).to eq(outcome { load_text(text) })
        end
      end

      it "returns the frozen manifest .load returns", :aggregate_failures do
        manifest = described_class.parse(manifest_data.to_json)

        expect(manifest).to be_frozen
        expect(manifest.reference_for("LikeButton").module_id).to eq("/LikeButton.jsx")
      end
    end

    # Story 18-3: one file exporting several components, as shadcn/ui's
    # components/ui/dialog.tsx does. Each tag must import its own export; the
    # import row used to carry the file's first export for every one of them.
    describe "#resolve with several components exported by one file" do
      let(:manifest) do
        described_class.from_hash(
          %w[Dialog DialogTrigger DialogContent].to_h do |name|
            [name, { "id" => "/ui/dialog.jsx", "name" => name, "chunks" => ["/ui/dialog.jsx"] }]
          end
        )
      end

      it "returns each export's own name" do
        %w[Dialog DialogTrigger DialogContent].each do |name|
          ref = manifest.reference_for(name)
          expect(manifest.resolve(ref.module_id, ref.export_name)).to eq(["/ui/dialog.jsx", [], name])
        end
      end

      it "imports each tag's own export on the wire" do
        tree = %w[Dialog DialogTrigger DialogContent].map do |name|
          Flight::ReactElement.new(type: manifest.reference_for(name), key: nil, props: {})
        end
        wire = Flight::Renderer.render(tree, manifest)
        imports = wire.lines.grep(/\A\h+:I/).map { |row| JSON.parse(row.split(":I", 2).last).last }
        expect(imports).to eq(%w[Dialog DialogTrigger DialogContent])
      end

      it "refuses an export the module does not have" do
        expect { manifest.resolve("/ui/dialog.jsx", "DialogFooter") }
          .to raise_error(%r{no entry for module_id="/ui/dialog.jsx" export="DialogFooter"})
      end
    end

    describe ".from_hash" do
      it "returns a mutable manifest (not frozen)" do
        manifest = described_class.from_hash(manifest_data)
        expect(manifest).not_to be_frozen
      end
    end

    describe "#contract_for (Story 13.5)", :story_13_5 do
      let(:contract) { { "props" => { "postId" => "required" } } }

      it "returns the optional contract Hash when present" do
        manifest = described_class.from_hash(
          "LikeButton" => manifest_data["LikeButton"].merge("contract" => contract)
        )
        expect(manifest.contract_for("LikeButton")).to eq(contract)
      end

      it "returns nil when the component declares no contract (back-compat)" do
        manifest = described_class.from_hash(manifest_data)
        expect(manifest.contract_for("LikeButton")).to be_nil
      end

      it "returns nil for an unknown component (never raises — fail open)" do
        manifest = described_class.from_hash(manifest_data)
        expect(manifest.contract_for("Nope")).to be_nil
      end

      it "honors the co-located/shared resolve_key precedence" do
        data = dual_manifest_data.dup
        data["posts/_like_button"] = data["posts/_like_button"].merge("contract" => contract)
        manifest = described_class.from_hash(data)
        expect(manifest.contract_for("LikeButton", controller_path: "posts")).to eq(contract)
        expect(manifest.contract_for("LikeButton")).to be_nil
      end

      it "reads cleanly from a frozen manifest" do
        manifest = described_class.from_hash(
          "LikeButton" => manifest_data["LikeButton"].merge("contract" => contract)
        ).freeze
        expect(manifest.contract_for("LikeButton")).to eq(contract)
      end
    end

    describe "#reference_for closest-match suggestion (Story 7.4)" do
      let(:shared_only_manifest) { described_class.from_hash(manifest_data) }
      let(:dual_manifest)        { described_class.from_hash(dual_manifest_data) }

      it "suggests the shared key for a one-character typo" do
        expect { shared_only_manifest.reference_for("LikeButtonn") }
          .to raise_error(Ruact::ManifestError, /Did you mean "LikeButton"\?/)
      end

      it "suggests the shared key for a two-character typo (boundary)" do
        # "LiekButtoon" is the AC7 spec 13 boundary case (transposition + one
        # insertion); under Damerau-Levenshtein its distance from "LikeButton"
        # is 2, so the suggestion fires.
        expect { shared_only_manifest.reference_for("LiekButtoon") }
          .to raise_error(Ruact::ManifestError, /Did you mean "LikeButton"\?/)
      end

      it "falls back to the file-path hint when the typo is over distance 2" do
        expect { shared_only_manifest.reference_for("LkkButttn") }
          .to raise_error(Ruact::ManifestError) do |error|
            expect(error.message)
              .to match(%r{Did you mean to add app/javascript/components/LkkButttn\.jsx and rebuild Vite\?})
            expect(error.message).not_to match(/Did you mean "LikeButton"\?/)
          end
      end

      it "falls back to the file-path hint for a totally unrelated name" do
        expect { shared_only_manifest.reference_for("Whatever") }
          .to raise_error(Ruact::ManifestError,
                          %r{Did you mean to add app/javascript/components/Whatever\.jsx and rebuild Vite\?})
      end

      it "suggests a co-located key (with original key shown) when it is the closest match" do
        co_located_only = described_class.from_hash(
          "posts/_like_button" => {
            "id" => "/posts/_like_button.jsx",
            "name" => "default",
            "chunks" => ["/posts/_like_button.jsx"]
          }
        )
        expect { co_located_only.reference_for("LikeButtoon") }
          .to raise_error(Ruact::ManifestError, %r{Did you mean "posts/_like_button"\?})
      end

      it "biases the suggestion toward co-located keys when controller_path is given" do
        # Both "LikeButton" (shared) and "posts/_like_button" (co-located) tie
        # at distance 1 from "LikeButtoon". Without controller_path the first
        # one encountered wins (hash-iteration order); with controller_path:"posts"
        # the co-located key is preferred so the suggestion is contextual.
        expect { dual_manifest.reference_for("LikeButtoon", controller_path: "posts") }
          .to raise_error(Ruact::ManifestError, %r{Did you mean "posts/_like_button"\?})
      end

      it "preserves the existing 'Did you run the Vite build?' hint in every variant" do
        vite_hint = /Did you run the Vite build\? Run 'npm run build' or start the Vite dev server\./
        expect { shared_only_manifest.reference_for("LikeButtonn") }
          .to raise_error(Ruact::ManifestError, vite_hint)
        expect { shared_only_manifest.reference_for("Whatever") }
          .to raise_error(Ruact::ManifestError, vite_hint)
      end

      it "uses the AC3 verbatim multi-line 'ruact:' message shape" do
        expect { shared_only_manifest.reference_for("LikeButtonn") }
          .to raise_error(Ruact::ManifestError) do |error|
            expect(error.message).to eq(<<~MSG.strip)
              ruact: Component "LikeButtonn" not found in manifest.
                Did you mean "LikeButton"?
                Did you run the Vite build? Run 'npm run build' or start the Vite dev server.
            MSG
          end
      end
    end

    describe "edge cases (Story 7.4)" do
      it "does not raise FrozenError when an empty loaded manifest looks up an unknown component" do
        empty_manifest = Tempfile.create(["empty_manifest", ".json"]) do |f|
          f.write("{}")
          f.flush
          described_class.load(f.path)
        end

        expect(empty_manifest).to be_frozen
        expect { empty_manifest.reference_for("LikeButton") }
          .to raise_error(Ruact::ManifestError, /not found in manifest/)
      end

      it "uses entry['name'] (not the lookup key) for ClientReference#export_name" do
        manifest = described_class.from_hash(
          "LikeButton" => {
            "id" => "/LikeButton.jsx",
            "name" => "LikeButton",
            "chunks" => ["/LikeButton.jsx"]
          },
          "posts/_like_button" => {
            "id" => "/posts/_like_button.jsx",
            "name" => "default",
            "chunks" => ["/posts/_like_button.jsx"]
          }
        )

        shared_ref     = manifest.reference_for("LikeButton")
        co_located_ref = manifest.reference_for("LikeButton", controller_path: "posts")

        expect(shared_ref.export_name).to eq("LikeButton")
        expect(co_located_ref.export_name).to eq("default")
      end
    end

    # Story 19-3 — the Vite plugin records which ruact built the JavaScript under
    # "__ruact__"; it is the build's version, never a component.
    describe "the build's record (Story 19-3)", :story_19_3 do
      let(:recorded) { { "__ruact__" => { "version" => "9.9.9" } }.merge(manifest_data) }

      it "reads the version the plugin recorded" do
        expect(described_class.from_hash(recorded).build_version).to eq("9.9.9")
      end

      it "is nil for a manifest written by 0.0.21 or before" do
        expect(described_class.from_hash(manifest_data).build_version).to be_nil
      end

      it "is nil when the record is not an object with a version" do
        expect(described_class.from_hash(manifest_data.merge("__ruact__" => nil)).build_version).to be_nil
        expect(described_class.from_hash(manifest_data.merge("__ruact__" => "9.9.9")).build_version).to be_nil
        expect(described_class.from_hash(manifest_data.merge("__ruact__" => {})).build_version).to be_nil
      end

      it "is no component for the preprocessor's lookups" do
        manifest = described_class.from_hash(recorded)
        expect(manifest.include?("__ruact__")).to be(false)
        expect(manifest.component?("__ruact__")).to be(false)
        expect(manifest.contract_for("__ruact__")).to be_nil
      end

      it "is no component for the render's lookups" do
        manifest = described_class.from_hash(recorded)
        expect { manifest.reference_for("__ruact__") }.to raise_error(Ruact::ManifestError)
        expect { manifest.resolve(nil, nil) }.to raise_error(/no entry/)
        expect { manifest.reference_for("__ruact_") }.to raise_error(Ruact::ManifestError) { |e|
          expect(e.message).not_to include('"__ruact__"')
        }
        expect(manifest.reference_for("LikeButton").module_id).to eq("/LikeButton.jsx")
      end

      it "leaves the Hash it was given as it was" do
        described_class.from_hash(recorded)
        expect(recorded).to have_key("__ruact__")
      end

      it "loads from a file, frozen, with the version and without the record in the entries" do
        manifest = Tempfile.create(["manifest", ".json"]) do |f|
          f.write(recorded.to_json)
          f.flush
          described_class.load(f.path)
        end
        expect(manifest).to be_frozen
        expect(manifest.build_version).to eq("9.9.9")
        expect(manifest.include?("__ruact__")).to be(false)
        expect(manifest.reference_for("LikeButton").module_id).to eq("/LikeButton.jsx")
      end
    end
  end
end
