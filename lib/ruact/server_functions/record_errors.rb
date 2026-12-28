# frozen_string_literal: true

require_relative "validation_errors"

module Ruact
  module ServerFunctions
    # Issue #150 — the validation errors of the records an action left in its
    # instance variables, for an action that does not call `ruact_errors`:
    #
    #   def create
    #     @post = Post.new(post_params)
    #     redirect_to @post if @post.save
    #   end
    #
    # A record is an object that includes `ActiveModel::Validations` (an
    # Active Record model, an `ActiveModel::Model` form object) and whose
    # `errors` is an `ActiveModel::Errors`. Nothing else is asked anything:
    # the test is `case value when ActiveModel::Validations`, which calls no
    # method on the value, so a `BasicObject`, a delegator or an object whose
    # `errors` means something else is left alone. `errors` is read once per
    # record, and a record that cannot answer it (a frozen form object that
    # never validated, an `errors` that raises) counts as having none. An app
    # without ActiveModel loaded has no records.
    #
    # Pure: no request, no `Ruact.config` read. The callers
    # ({Ruact::ValidationErrorsCollector}, {Ruact::Server#default_render})
    # choose which instance variables to look at.
    module RecordErrors
      # The `view_assigns` keys the collector owns (see
      # {Ruact::ValidationErrorsCollector::RESERVED_ASSIGN_KEYS}).
      RESERVED_NAMES = %w[__ruact_errors __ruact_errors_touched errors].freeze

      class << self
        # The instance variables ruact may look at: not one starting with `_`
        # (an app's or a library's own, ruact's included), not one in
        # +hidden+ (`server_function_hidden_ivars`: `current_user`…), not
        # `@errors`.
        #
        # @param assigns [Hash{String=>Object}] `view_assigns`
        # @param hidden [Array<String>] names never reported
        # @return [Hash{String=>Object}]
        def reportable(assigns, hidden:)
          assigns.reject do |name, _value|
            name.start_with?("_") || hidden.include?(name) || RESERVED_NAMES.include?(name)
          end
        end

        # The records among +values+ that have errors now, each once (the
        # same record under two names is one), in the order first seen.
        #
        # @param values [Enumerable<Object>]
        # @return [Array<Array(Object, ActiveModel::Errors)>] record and errors
        def with_errors(values)
          seen = {}.compare_by_identity
          values.each_with_object([]) do |value, found|
            next unless record?(value)
            next if seen.key?(value)

            seen[value] = true
            errors = errors_of(value)
            found << [value, errors] if errors
          end
        end

        # The messages of +records+ by attribute, merged as `ruact_errors`
        # merges several calls: the messages of one attribute are joined,
        # without duplicates.
        #
        # @param records [Array<Array(Object, ActiveModel::Errors)>]
        # @return [Hash{String=>Array<String>}]
        def messages(records)
          records.each_with_object({}) do |(_record, errors), merged|
            merged.merge!(ValidationErrors.normalize(errors)) { |_attribute, existing, incoming| existing | incoming }
          end
        end

        private

        # Whether +value+ is a model: `case`/`when` asks the module, not the
        # value, so it holds for a BasicObject too.
        def record?(value)
          return false unless defined?(::ActiveModel::Validations) && defined?(::ActiveModel::Errors)
          # Not loaded yet: no object includes it, and asking would load it.
          return false if ::ActiveModel.autoload?(:Validations)

          case value
          when ::ActiveModel::Validations then true
          else false
          end
        end

        # The record's `ActiveModel::Errors` when it holds any, else nil.
        def errors_of(record)
          errors = record.errors
          case errors
          when ::ActiveModel::Errors then errors.empty? ? nil : errors
          end
        rescue StandardError
          nil
        end
      end
    end
  end
end
