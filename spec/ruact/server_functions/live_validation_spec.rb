# frozen_string_literal: true

require "spec_helper"
require "active_support/core_ext/string/inflections"
require "ruact/server_functions/live_validation"

# Issue #149 — which attributes' messages an input name shows in a live
# validation answer.
RSpec.describe Ruact::ServerFunctions::LiveValidation, :live_validation do
  {
    "title" => %w[title],
    "post[title]" => %w[title],
    "title[]" => %w[title],
    "post[tag_ids][]" => %w[tag_ids tags],
    "post[category_ids][]" => %w[category_ids categories],
    "author_id" => %w[author_id author],
    "post[author_id]" => %w[author_id author],
    "post[comments_attributes][0][body]" => %w[comments.body],
    "post[comments_attributes][1][author_id]" => %w[comments.author_id comments.author],
    "base" => [],
    "post[base]" => [],
    "" => [],
    "[]" => [],
    "post[0]" => %w[post]
  }.each do |name, attributes|
    it "maps #{name.inspect} to #{attributes.inspect}" do
      expect(described_class.attributes_for(name)).to eq(attributes)
    end
  end

  it "lists the attributes of several names once, in order" do
    expect(described_class.attributes_of(["post[title]", "title", "post[author_id]"]))
      .to eq(%w[title author_id author])
  end
end
