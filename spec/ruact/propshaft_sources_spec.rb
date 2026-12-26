# frozen_string_literal: true

require "spec_helper"
require "active_support/core_ext/string/starts_ends_with" # Propshaft calls it
require "propshaft"
require "ruact/propshaft_sources"
require "tmpdir"
require "fileutils"

# Issue #143
RSpec.describe Ruact::PropshaftSources do
  let(:root) { Pathname.new(Dir.mktmpdir("ruact_propshaft")).realpath }

  around do |example|
    original = Rails.root
    Rails.root = root
    described_class.install!
    example.run
  ensure
    Rails.root = original
    FileUtils.rm_rf(root)
  end

  def write(relative)
    path = root.join(relative)
    FileUtils.mkdir_p(path.dirname)
    path.write("// #{relative}\n")
  end

  def published(*paths)
    load_path = Propshaft::LoadPath.new(paths.map { |path| root.join(path) }, compilers: nil)
    load_path.assets.map { |asset| asset.logical_path.to_s }
  end

  it "publishes none of the client's sources from app/javascript" do
    %w[components/LikeButton.jsx components/Card.tsx components/format.ts
       .ruact/server-functions.ts .ruact/notes.js].each { |file| write("app/javascript/#{file}") }

    expect(published("app/javascript")).to be_empty
  end

  it "does the same when the app added the load path relative" do
    write("app/javascript/components/LikeButton.jsx")
    write("app/javascript/application.js")

    Dir.chdir(root) do
      load_path = Propshaft::LoadPath.new(["app/javascript"], compilers: nil)

      expect(load_path.assets.map { |asset| asset.logical_path.to_s }).to eq(["application.js"])
    end
  end

  it "keeps the JavaScript an importmap serves" do
    %w[application.js controllers/hello_controller.js components/plain.js].each do |file|
      write("app/javascript/#{file}")
    end

    expect(published("app/javascript"))
      .to contain_exactly("application.js", "controllers/hello_controller.js", "components/plain.js")
  end

  it "leaves a file with one of those extensions outside app/javascript alone" do
    write("app/assets/snippets/example.ts")

    expect(published("app/assets")).to eq(["snippets/example.ts"])
  end
end
