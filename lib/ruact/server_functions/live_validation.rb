# frozen_string_literal: true

require_relative "validation_errors"
require_relative "live_validation_path"
require_relative "live_validation_rollback"

module Ruact
  module ServerFunctions
    # Issue #149 — live validation: `<Form liveValidation>` asks the model about
    # the fields the user changed, through the route of the server function
    # itself, and the action does not run.
    #
    #   class PostsController < ApplicationController
    #     include Ruact::Server
    #     before_action :set_post, only: :update
    #     ruact_live_validation                 # Post and post_params by convention
    #     # ruact_live_validation { current_user.posts.build(post_params) }
    #   end
    #
    # A validation request goes to the function's path plus
    # `/__ruact/validate`, which {LiveValidationPath::Middleware} takes off
    # and marks in the Rack env: that mark, which no header or parameter can
    # set, is what makes it a validation. An older ruact routes that URL
    # nowhere and answers 404, so a page built with this one never saves
    # through a validation during a rolling deploy.
    #
    # It also carries the header `Ruact-Live-Validation: 1` and the body field
    # `_ruact_live_validation[]` (the names of the fields the user changed).
    # {#send_action} — the only way to the action, reached after the
    # `before_action` callbacks — never calls the action when the request
    # carries any of the three: all three answer the validation; any other mix
    # is refused with a 400. A normal save carries none (a browser form cannot
    # send the header, nor reach the suffixed URL as a save).
    #
    # What ruact or the block builds and validates runs inside a transaction
    # that is always rolled back, on every database of the current role, so
    # nothing it writes stays: a `has_many` ids assignment on a saved record, a
    # callback of the model that writes, a block that saves. The controller's
    # own `before_action` and `after_action` callbacks run outside it, as for
    # any request: what they write stays. {#ruact_validation_request?} lets
    # one skip a validation (`after_action :verify_authorized, unless:
    # :ruact_validation_request?`).
    module LiveValidation
      # The header a validation request carries, and its only value.
      HEADER = "Ruact-Live-Validation"
      # The body field a validation request carries: the changed field names.
      PARAM = "_ruact_live_validation"
      # The actions the declaration covers.
      ACTIONS = %w[create update].freeze
      # More names than a form has fields is not a form's request.
      MAX_NAMES = 1000

      # The attributes whose messages an input name shows, as Rails keys them:
      #
      #   title                                             → title
      #   post[title]                                       → title
      #   post[tag_ids][]                                   → tag_ids, tags
      #   post[author_id]                                   → author_id, author
      #   post[author_attributes][name]                     → author.name
      #   post[author_attributes][address_attributes][city] → author.address.city
      #   post[comments_attributes][0][body]                → (none)
      #   post[comments_attributes][][body]                 → (none)
      #
      # A field of a collection (an index, empty brackets before the last
      # segment, or any key under `*_attributes` that is not one itself) gets
      # none: Rails keys every row's messages the same (`comments.body`), so a
      # row the user did not touch would mark the one they filled. Its
      # messages show after a submit. Empty brackets at the end are an array
      # value (`tag_ids[]`), not a row. `base` is the record as a whole, never
      # a field's.
      #
      # @param name [String] an input's `name`
      # @return [Array<String>]
      def self.attributes_for(name)
        # `[]` stands for empty brackets, so a row with no index is seen.
        segments = name.to_s.scan(/[^\[\]]+|\[\]/)
        segments.pop while segments.last == "[]"
        return [] if segments.empty?
        return [] if segments.any? { |segment| segment == "[]" || segment.match?(/\A\d+\z/) }

        attribute = segments.last
        nested = []
        segments[0...-1].each do |segment|
          if segment.end_with?("_attributes")
            nested << segment.delete_suffix("_attributes")
          elsif nested.any?
            return [] # a row's key: a collection
          end
        end
        prefix = nested.map { |association| "#{association}." }.join
        keys = [attribute]
        if attribute.end_with?("_ids")
          keys << attribute.delete_suffix("_ids").pluralize
        elsif attribute.end_with?("_id")
          keys << attribute.delete_suffix("_id")
        end
        keys.map { |key| "#{prefix}#{key}" }.reject { |key| key == "base" || key.empty? }
      end

      # @param names [Array<String>]
      # @return [Array<String>] the attributes of all the names, in order, once
      def self.attributes_of(names)
        names.flat_map { |name| attributes_for(name) }.uniq
      end

      private

      # True when ruact answers this request in place of the action: a live
      # validation, or a request it refuses for carrying only part of one. The
      # action never runs then. For the controller's own callbacks, which call
      # it as any private method of the controller:
      #
      #   after_action :verify_authorized, unless: :ruact_validation_request?
      #   rate_limit to: 10, within: 3.minutes, only: :create, unless: :ruact_validation_request?
      #
      # Private, as a public method of a controller is routable as an action.
      #
      # @return [Boolean]
      def ruact_validation_request?
        __ruact_live_validation_marks != :none
      end

      def send_action(...)
        marks = __ruact_live_validation_marks
        return super if marks == :none

        # From here on the action is never called.
        return __ruact_refuse_live_validation(marks) unless marks.is_a?(Array)

        __ruact_answer_live_validation(marks)
      end

      # :none when the request carries no mark; the changed field names when it
      # carries all three, well formed; a Symbol naming what is wrong otherwise.
      def __ruact_live_validation_marks
        return @__ruact_live_validation_marks if defined?(@__ruact_live_validation_marks)

        @__ruact_live_validation_marks = __ruact_read_live_validation_marks
      end

      def __ruact_read_live_validation_marks
        routed = LiveValidationPath.marked?(request.env)
        header = request.headers[HEADER]
        present, names = __ruact_live_validation_names
        return :none unless routed || header || present
        return :not_the_validation_url unless routed
        return :header_missing if header.nil?
        return :header_value unless header == "1"
        return :field_missing unless present
        return :get if request.get? || request.head?

        list = names.is_a?(String) ? [names] : names
        return :malformed unless list.is_a?(Array) && list.all?(String) && list.size <= MAX_NAMES

        list
      end

      # `[present, value]` of the body field as the request sent it (the query
      # string counts too, so a mark there is never ignored; a key with no
      # value is present). A body that cannot be parsed carries no field ruact
      # can read: an unmarked request goes on as it would have, a marked one is
      # refused.
      def __ruact_live_validation_names
        [request.request_parameters, request.query_parameters].each do |source|
          return [true, source[PARAM]] if source.key?(PARAM)
        end
        [false, nil]
      rescue ActionController::BadRequest, ActionDispatch::Http::Parameters::ParseError
        [false, nil]
      end

      def __ruact_refuse_live_validation(reason)
        render plain: "ruact: not a valid live validation request (#{reason}): it goes to the " \
                      "function's path plus #{LiveValidationPath::SUFFIX}, with the #{HEADER}: 1 header " \
                      "and the #{PARAM}[] field, on a non-GET request",
               status: :bad_request
      end

      def __ruact_answer_live_validation(names)
        declaration = self.class.__ruact_live_validation
        unless declaration && ACTIONS.include?(action_name)
          __ruact_log_live_validation_unanswered(declaration)
          return head(:no_content)
        end

        # The block and the params method read `params` as a save would.
        params.delete(PARAM)
        attributes = LiveValidation.attributes_of(names)
        errors = LiveValidationRollback.call do
          record = __ruact_live_validation_record(declaration)
          record.valid?
          ValidationErrors.normalize(record.errors)
        end
        @__ruact_live_validation_answered = true
        render json: { "errors" => errors.slice(*attributes), "validated" => attributes }
      end

      # The block's record, or by convention (`PostsController`): the `@post` a
      # callback set, with `post_params` assigned, or on `create` a new `Post`.
      # An edit with neither raises: ruact never finds a record by id itself,
      # which would pass over the authorization a `set_post` or a block holds.
      def __ruact_live_validation_record(declaration)
        record = declaration == true ? __ruact_live_validation_by_convention : instance_exec(&declaration)
        unless record.respond_to?(:valid?) && record.respond_to?(:errors)
          raise Ruact::ConfigurationError,
                "ruact_live_validation in #{self.class.name}: the block returned #{record.inspect}, " \
                "not a record to validate. Return the record, with the params assigned."
        end
        record
      end

      def __ruact_live_validation_by_convention
        name = controller_name.singularize
        record = instance_variable_get("@#{name}")
        if record.nil? && action_name != "create"
          raise Ruact::ConfigurationError,
                "ruact_live_validation in #{self.class.name}##{action_name}: no @#{name} was set by a " \
                "callback. ruact does not find a record by id on its own: set it in a before_action " \
                "(`before_action :set_#{name}, only: :#{action_name}`) or pass a block that returns it."
        end

        attributes = __ruact_live_validation_params(name)
        return __ruact_live_validation_model.new(attributes) if record.nil?

        record.assign_attributes(attributes)
        record
      end

      def __ruact_live_validation_params(name)
        method = :"#{name}_params"
        unless respond_to?(method, true)
          raise Ruact::ConfigurationError,
                "ruact_live_validation in #{self.class.name}: no #{method} method to read the fields " \
                "with. Define it, or pass a block that returns the record."
        end
        send(method)
      end

      # The model as Rails' params wrapper finds it: `admin/posts` →
      # `Admin::Post`, then `Post`.
      def __ruact_live_validation_model
        parts = controller_path.classify.split("::")
        until parts.empty?
          model = parts.join("::").safe_constantize
          return model if model.is_a?(Class)

          parts.shift
        end
        raise Ruact::ConfigurationError,
              "ruact_live_validation in #{self.class.name}: no model #{controller_path.classify} to " \
              "build the record from. Pass a block that returns it."
      end

      def __ruact_log_live_validation_unanswered(declaration)
        return unless defined?(Rails) && Rails.respond_to?(:env) && Rails.env.respond_to?(:development?) &&
                      Rails.env.development?

        why = declaration ? "it covers create and update only" : "it does not declare ruact_live_validation"
        Rails.logger&.info(
          "[ruact] #{self.class.name}##{action_name} got a live validation request and answered 204 " \
          "without running the action: #{why}."
        )
      end
    end
  end
end
