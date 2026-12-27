# frozen_string_literal: true

require_relative "validation_errors"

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
    # A validation request carries TWO marks, and needs both: the header
    # `Ruact-Live-Validation: 1` and the body field `_ruact_live_validation[]`
    # (the names of the fields the user changed). {#send_action} — the only
    # way to the action, reached after the `before_action` callbacks — never
    # calls the action when either mark is there: both answer the validation;
    # one alone is refused with a 400. So a normal save, which carries neither
    # (a browser form cannot send the header), is never taken for a validation,
    # and a validation whose header is lost on the way still carries the body
    # field, which travels with the very data the action would save: it is
    # refused, never saved.
    #
    # The record is looked up, assigned and validated inside a transaction
    # that is always rolled back, so nothing it writes stays: a `has_many` ids
    # assignment on a saved record, a callback that writes, a block that saves.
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
      #   title                               → title
      #   post[title]                         → title
      #   post[tag_ids][]                     → tag_ids, tags
      #   post[author_id]                     → author_id, author
      #   post[comments_attributes][0][body]  → comments.body
      #
      # `base` is the record as a whole, never a field's.
      #
      # @param name [String] an input's `name`
      # @return [Array<String>]
      def self.attributes_for(name)
        segments = name.to_s.scan(/[^\[\]]+/).grep_v(/\A\d+\z/)
        return [] if segments.empty?

        attribute = segments.last
        nested = segments[0...-1].reverse.find { |segment| segment.end_with?("_attributes") }
        prefix = nested ? "#{nested.delete_suffix('_attributes')}." : ""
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

      def send_action(...)
        marks = __ruact_live_validation_marks
        return super if marks == :none

        # From here on the action is never called.
        return __ruact_refuse_live_validation(marks) unless marks.is_a?(Array)

        __ruact_answer_live_validation(marks)
      end

      # :none when the request carries no mark; the changed field names when it
      # carries both, well formed; a Symbol naming what is wrong otherwise.
      def __ruact_live_validation_marks
        header = request.headers[HEADER]
        names = __ruact_live_validation_names
        return :none if header.nil? && names.nil?
        return :header_only if names.nil?
        return :field_only if header.nil?
        return :header_value unless header == "1"
        return :get if request.get? || request.head?

        list = names.is_a?(String) ? [names] : names
        return :malformed unless list.is_a?(Array) && list.all?(String) && list.size <= MAX_NAMES

        list
      end

      # The body field as the request sent it (the query string counts too, so
      # a mark there is never ignored), nil when absent. A body that cannot be
      # parsed carries no field ruact can read: without the header the request
      # goes on as it would have, with it it is refused.
      def __ruact_live_validation_names
        [request.request_parameters, request.query_parameters].each do |source|
          return source[PARAM] if source.key?(PARAM)
        end
        nil
      rescue ActionController::BadRequest, ActionDispatch::Http::Parameters::ParseError
        nil
      end

      def __ruact_refuse_live_validation(reason)
        render plain: "ruact: not a valid live validation request (#{reason}): it needs the " \
                      "#{HEADER}: 1 header and the #{PARAM}[] field together, on a non-GET request",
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
        errors = __ruact_without_writes do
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

      # Runs the block inside a transaction on the base pool and on every other
      # connected pool of the current role, each rolled back however the block
      # ends. `requires_new` makes it a savepoint inside a transaction the app
      # already opened (an `around_action`), which a plain nested transaction
      # would not roll back. Without Active Record, or with no pool, as is.
      def __ruact_without_writes(&work)
        __ruact_live_validation_pools.reverse.reduce(work) do |inner, pool|
          -> { __ruact_rolled_back_on(pool, &inner) }
        end.call
      end

      def __ruact_rolled_back_on(pool)
        result = nil
        pool.with_connection do |connection|
          connection.transaction(requires_new: true) do
            result = yield
            raise ::ActiveRecord::Rollback
          end
        end
        result
      end

      def __ruact_live_validation_pools
        return [] unless defined?(::ActiveRecord::Base)

        base = begin
          ::ActiveRecord::Base.connection_pool
        rescue ::ActiveRecord::ConnectionNotEstablished
          nil
        end
        others = ::ActiveRecord::Base.connection_handler
                                     .connection_pool_list(::ActiveRecord::Base.current_role)
                                     .select(&:connected?)
        [base, *others].compact.uniq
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
