# frozen_string_literal: true

# Issue #150 — which instance variables hold records with validation errors,
# for an action that does not call `ruact_errors`.

require "spec_helper"
require "delegate"
require "active_model"
require "ruact/server_functions/record_errors"

RSpec.describe Ruact::ServerFunctions::RecordErrors do
  let(:form_class) do
    Class.new do
      include ActiveModel::Model

      attr_accessor :title

      validates :title, presence: true

      def self.name = "RecordErrorsSpecForm"
    end
  end

  def invalid(**attributes)
    form_class.new(**attributes).tap(&:valid?)
  end

  describe ".reportable" do
    it "drops _-prefixed, hidden and reserved names" do
      assigns = { "post" => 1, "_draft" => 2, "__ruact_errors" => 3, "current_user" => 4, "errors" => 5 }
      expect(described_class.reportable(assigns, hidden: %w[current_user])).to eq("post" => 1)
    end
  end

  describe ".with_errors" do
    it "returns each record with errors once, in order" do
      first = invalid
      second = invalid
      found = described_class.with_errors([first, form_class.new(title: "ok").tap(&:valid?), second, first])
      expect(found.map(&:first)).to eq([first, second])
    end

    it "keeps two records that are == but not the same object" do
      first = invalid
      second = invalid
      form_class.define_method(:==) { |_other| true }
      expect(described_class.with_errors([first, second]).size).to eq(2)
    end

    it "asks nothing of a BasicObject, a delegator or a non-model", :aggregate_failures do
      calls = []
      service = Object.new
      service.define_singleton_method(:errors) do
        calls << :errors
        ActiveModel::Errors.new(self).tap { |errors| errors.add(:base, "from a service") }
      end
      values = [BasicObject.new, SimpleDelegator.new(invalid), service, nil, "text", { errors: ["x"] }]
      expect(described_class.with_errors(values)).to eq([])
      expect(calls).to be_empty
    end

    it "reads a frozen record without raising", :aggregate_failures do
      frozen = invalid.freeze
      expect(described_class.with_errors([frozen, form_class.new.freeze]).map(&:first)).to eq([frozen])
    end

    it "counts a model whose errors raises as having none" do
      model = form_class.new
      def model.errors = raise("broken")
      expect(described_class.with_errors([model])).to eq([])
    end

    it "counts a model whose errors is not an ActiveModel::Errors as having none" do
      model = form_class.new
      def model.errors = { "title" => ["no"] }
      expect(described_class.with_errors([model])).to eq([])
    end

    it "finds no record when ActiveModel is not loaded" do
      record = invalid
      hide_const("ActiveModel")
      expect(described_class.with_errors([record])).to eq([])
    end
  end

  describe ".messages" do
    it "merges the records' messages by attribute, without duplicates" do
      found = described_class.with_errors([invalid, invalid])
      expect(described_class.messages(found)).to eq("title" => ["Title can't be blank"])
    end
  end
end
