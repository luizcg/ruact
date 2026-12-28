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
    # `errors` means something else is left alone. A record that never built
    # its errors (ActiveModel's own `errors`, `@errors` still unset) has none
    # and is not asked, so reading leaves it as it was; an `errors` the class
    # defines itself (delegated, computed) is called. A record whose `errors`
    # raises counts as having none. An app without ActiveModel loaded has no
    # records.
    #
    # Messages are built as `ruact_errors` builds them, except that one that
    # cannot be built (an `errors.add(:coupon_code, :invalid)` on a model
    # without a `coupon_code` reader, a missing I18n interpolation) does not
    # fail the request: it is sent as "<Attribute> is invalid" and a warning
    # names the record's class, the attribute and the exception's class. Not
    # its message, which can quote the values sent (an
    # `I18n::MissingInterpolationArgument` does, a password included).
    #
    # Pure: no request, no `Ruact.config` read. The callers
    # ({Ruact::ValidationErrorsCollector}, {Ruact::Server#default_render})
    # choose which instance variables to look at and where to log.
    module RecordErrors
      # The `view_assigns` keys the collector owns (see
      # {Ruact::ValidationErrorsCollector::RESERVED_ASSIGN_KEYS}).
      RESERVED_NAMES = %w[__ruact_errors __ruact_errors_touched errors].freeze

      # Read on any object without calling its own methods.
      METHOD = ::Kernel.instance_method(:method)
      IVAR_GET = ::Kernel.instance_method(:instance_variable_get)
      private_constant :METHOD, :IVAR_GET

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

        # The error objects each of +records+ holds now, by identity, to tell
        # later whether it was given new ones: a validation, or an
        # `errors.add`, makes new `ActiveModel::Error` objects.
        #
        # @param records [Array<Array(Object, ActiveModel::Errors)>]
        # @return [Hash{Object=>Hash{ActiveModel::Error=>true}}] by identity
        def error_objects(records)
          records.each_with_object({}.compare_by_identity) do |(record, errors), held|
            held[record] = errors.objects.each_with_object({}.compare_by_identity) { |error, set| set[error] = true }
          end
        end

        # +records+ minus those +before+ names that hold no error object they
        # did not hold then: a callback's record whose errors the action did
        # not touch.
        #
        # @param records [Array<Array(Object, ActiveModel::Errors)>]
        # @param before [Hash{Object=>Hash{ActiveModel::Error=>true}}] see {error_objects}
        # @return [Array<Array(Object, ActiveModel::Errors)>]
        def given_new_errors(records, before)
          records.select do |(record, errors)|
            held = before[record]
            held.nil? || errors.objects.any? { |error| !held.key?(error) }
          end
        end

        # The messages of +records+ by attribute, merged as `ruact_errors`
        # merges several calls: the messages of one attribute are joined,
        # without duplicates. A message that cannot be built is sent as
        # "<Attribute> is invalid", with a warning on +logger+.
        #
        # @param records [Array<Array(Object, ActiveModel::Errors)>]
        # @param logger [#warn, nil]
        # @return [Hash{String=>Array<String>}]
        def messages(records, logger: nil)
          records.each_with_object({}) do |(record, errors), merged|
            merged.merge!(messages_of(record, errors, logger)) { |_attribute, existing, incoming| existing | incoming }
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
          return if never_built_errors?(record)

          errors = record.errors
          case errors
          when ::ActiveModel::Errors then errors.empty? ? nil : errors
          end
        rescue StandardError
          nil
        end

        # ActiveModel's `errors` memoizes `@errors`: calling it on a form
        # object that never validated would add `@errors` to the object (and
        # to its JSON outside `strict_serialization`). Unset means none.
        def never_built_errors?(record)
          METHOD.bind_call(record, :errors).owner.equal?(::ActiveModel::Validations) &&
            IVAR_GET.bind_call(record, :@errors).nil?
        end

        # `ValidationErrors.normalize` of one record, a message at a time.
        def messages_of(record, errors, logger)
          errors.group_by_attribute.each_with_object({}) do |(attribute, attribute_errors), acc|
            # `to_s`: a `base` error added as an object would otherwise reach the JSON as one.
            acc[attribute.to_s] = attribute_errors.map { |error| full_message(record, error, logger).to_s }
          end
        end

        def full_message(record, error, logger)
          error.full_message
        rescue StandardError => e
          fallback = fallback_message(error)
          logger&.warn(
            "[ruact] #{record.class.name}##{error.attribute}: the validation message could not be built " \
            "(#{e.class}); sent #{fallback.inspect} instead"
          )
          fallback
        end

        # "<Attribute> is invalid" in the app's locale when it can be, else in
        # English: the save failed, and the form says on which field.
        def fallback_message(error)
          invalid = ::I18n.t(:"errors.messages.invalid", default: "is invalid")
          # A translation that needs a value of its own would show its placeholder.
          invalid = "is invalid" if invalid.match?(/%[{<]/)
          if error.attribute == :base
            "#{error.base.class.model_name.human} #{invalid}"
          else
            ::ActiveModel::Error.full_message(error.attribute, invalid, error.base)
          end
        rescue StandardError
          "#{error.attribute.to_s.tr('._', '  ').strip.capitalize} is invalid"
        end
      end
    end
  end
end
