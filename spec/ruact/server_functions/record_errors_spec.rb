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

    it "reads a model with an attribute named method, built errors or not", :aggregate_failures do
      form_class.class_eval { attr_accessor :method }
      record = invalid(method: "card")
      untouched = form_class.new(method: "card")
      expect(described_class.with_errors([record, untouched]).map(&:first)).to eq([record])
      expect(untouched.instance_variable_get(:@errors)).to be_nil
    end

    it "leaves a record that never built its errors as it was", :aggregate_failures do
      form = form_class.new
      expect(described_class.with_errors([form])).to eq([])
      expect(form.instance_variable_get(:@errors)).to be_nil
    end

    it "finds no record when ActiveModel is not loaded" do
      record = invalid
      hide_const("ActiveModel")
      expect(described_class.with_errors([record])).to eq([])
    end
  end

  describe ".given_new_errors" do
    it "keeps a record given an error object it did not hold, or not held before", :aggregate_failures do
      untouched = invalid
      validated = invalid
      added = invalid
      before = described_class.error_objects(described_class.with_errors([untouched, validated, added]))
      validated.valid?
      added.errors.add(:base, "Locked")
      fresh = invalid
      found = described_class.with_errors([untouched, validated, added, fresh])
      expect(described_class.given_new_errors(found, before).map(&:first)).to eq([validated, added, fresh])
    end
  end

  describe ".given_new_errors with records that are == to each other" do
    it "tells them apart by identity", :aggregate_failures do
      form_class.class_eval do
        def ==(_other) = true
        alias_method :eql?, :==
        def hash = 1
      end
      found = described_class.with_errors([invalid, invalid])
      expect(found.size).to eq(2)
      expect(described_class.given_new_errors(found, described_class.error_objects(found))).to eq([])
    end
  end

  describe ".messages" do
    it "merges the records' messages by attribute, without duplicates" do
      found = described_class.with_errors([invalid, invalid])
      expect(described_class.messages(found)).to eq("title" => ["Title can't be blank"])
    end

    it "sends a message it cannot build as invalid and warns", :aggregate_failures do
      record = invalid
      record.errors.add(:coupon_code, :invalid)
      record.errors.add(:base, :greater_than)
      logger = instance_double(Logger, warn: nil)
      messages = described_class.messages(described_class.with_errors([record]), logger: logger)
      expect(messages).to eq(
        "title" => ["Title can't be blank"], "coupon_code" => ["Coupon code is invalid"],
        "base" => ["Record errors spec form is invalid"]
      )
      expect(logger).to have_received(:warn).with(/\A\[ruact\] RecordErrorsSpecForm#coupon_code: /)
      expect(logger).to have_received(:warn).with(/\A\[ruact\] RecordErrorsSpecForm#base: /)
    end

    it "keeps the values sent out of the warning" do
      record = invalid(title: "s3cret-value")
      record.errors.add(:title, :greater_than)
      warnings = []
      logger = Object.new
      logger.define_singleton_method(:warn) { |line| warnings << line }
      described_class.messages(described_class.with_errors([record]), logger: logger)
      expect(warnings.join).to include("MissingInterpolationArgument").and(satisfy { |w| !w.include?("s3cret-value") })
    end

    # I18n's own template syntax, as a locale file writes it.
    # rubocop:disable Style/FormatStringToken
    it "writes the fallback in the app's locale, attribute name included" do
      I18n.backend.store_translations(
        :fr, errors: { messages: { invalid: "est invalide" }, format: "%{attribute} %{message}" },
             activemodel: { attributes: { record_errors_spec_form: { coupon_code: "Code promo" } } }
      )
      record = invalid
      record.errors.clear
      record.errors.add(:coupon_code, :invalid)
      available = I18n.available_locales
      I18n.available_locales = available | [:fr]
      found = I18n.with_locale(:fr) { described_class.messages(described_class.with_errors([record])) }
      expect(found).to eq("coupon_code" => ["Code promo est invalide"])
    ensure
      I18n.available_locales = available if available
      I18n.reload!
    end
    # rubocop:enable Style/FormatStringToken

    # I18n's own template syntax, as a locale file writes it.
    # rubocop:disable Style/FormatStringToken
    it "writes English when the locale's fallback needs a value of its own" do
      I18n.backend.store_translations(:en, errors: { messages: { invalid: "must be a valid %{kind}" } })
      record = invalid
      record.errors.clear
      record.errors.add(:coupon_code, :invalid)
      expect(described_class.messages(described_class.with_errors([record])))
        .to eq("coupon_code" => ["Coupon code is invalid"])
    ensure
      I18n.reload!
    end
    # rubocop:enable Style/FormatStringToken

    it "writes English for a fallback with a formatted placeholder too" do
      I18n.backend.store_translations(:en, errors: { messages: { invalid: "must be a valid %<kind>s" } })
      record = invalid
      record.errors.clear
      record.errors.add(:coupon_code, :invalid)
      expect(described_class.messages(described_class.with_errors([record])))
        .to eq("coupon_code" => ["Coupon code is invalid"])
    ensure
      I18n.reload!
    end

    it "sends a base error added as an object as its text, not as the object" do
      failure = Object.new
      def failure.to_s = "The service refused it"
      record = invalid
      record.errors.clear
      record.errors.add(:base, failure)
      expect(described_class.messages(described_class.with_errors([record])))
        .to eq("base" => ["The service refused it"])
    end

    it "falls back for a model that only includes ActiveModel::Validations" do
      model = Class.new { include ActiveModel::Validations }.new
      model.errors.add(:base, :greater_than)
      model.errors.add(:coupon_code, :invalid)
      expect(described_class.messages(described_class.with_errors([model])))
        .to eq("base" => ["Base is invalid"], "coupon_code" => ["Coupon code is invalid"])
    end
  end
end
