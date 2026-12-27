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
    # A collection's rows share one key: no live messages for them.
    "post[comments_attributes][0][body]" => [],
    "post[comments_attributes][1][author_id]" => [],
    "post[comments_attributes][new_1700000000][body]" => [],
    "post[items][0][name]" => [],
    # Singular nested attributes, one level and two.
    "post[author_attributes][name]" => %w[author.name],
    "post[author_attributes][account_id]" => %w[author.account_id author.account],
    "post[author_attributes][address_attributes][city]" => %w[author.address.city],
    "post[author_attributes][address_attributes][country_ids][]" =>
      %w[author.address.country_ids author.address.countries],
    "base" => [],
    "post[base]" => [],
    "" => [],
    "[]" => [],
    "post[0]" => []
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
