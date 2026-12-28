# frozen_string_literal: true

require_relative "record_errors"

module Ruact
  module ServerFunctions
    # What a server function's JSON is made of (decision, 2026-10-03): the
    # ivars the ACTION assigned, not everything a view would see.
    #
    # Two filters. Callbacks run before `send_action`, so what they put on the
    # controller (a `set_post`, a `set_current_user`) is recorded there and
    # left out of the JSON unless the action assigns it again. And some ivars
    # are filled DURING the action without the action naming them — Devise's
    # `current_user` memoizes `@current_user` on first call, Pundit's
    # `authorize` sets `@pundit` — so names in
    # `Ruact.config.server_function_hidden_ivars`, and every name starting
    # with `_`, are never returned. Without these, a function call carried the
    # signed-in user, and under `strict_serialization` (production's default)
    # a user model without `ruact_props` made every call a 500. A page
    # render's view still sees every ivar; only the function-call JSON
    # narrows.
    #
    # Issue #150 — and the validation errors it carries when the action did
    # not call `ruact_errors`: those of the records the ivars hold, the
    # callbacks' too (`set_post`, then a failed `@post.update`), except a
    # callback's record whose errors the action did not touch. A record with
    # errors and no `ruact_props` is left out of the JSON.
    module ActionAssigns
      # The snapshot's own name, kept out of what it filters.
      CALLBACK_IVARS_KEY = "__ruact_callback_ivars"

      private

      def send_action(...)
        if __ruact_function_call?
          @__ruact_callback_ivars = instance_variables.to_h do |name|
            [name.to_s.delete_prefix("@"), instance_variable_get(name)]
          end
          @__ruact_records_with_errors_before = __ruact_records_with_errors_before
        end
        super
      end

      # Issue #150 — the error objects of the callbacks' records that already
      # have errors when the action starts, by record. Those errors are not
      # the action's: a record here is reported only when it holds an error
      # object it did not hold then (the action validated it again, or added
      # one). A record a callback set without errors and the action then
      # invalidated (`set_post`, then `@post.update(...)` failing) is not here.
      #
      # @return [Hash{Object=>Hash{ActiveModel::Error=>true}}] by identity
      def __ruact_records_with_errors_before
        reportable = RecordErrors.reportable(@__ruact_callback_ivars,
                                             hidden: Ruact.config.server_function_hidden_ivars)
        # By identity: two loads of one row are `==`.
        RecordErrors.error_objects(RecordErrors.with_errors(reportable.values))
      end

      # +assigns+ minus what callbacks set and the action left holding the
      # same object. Only a DIFFERENT object makes it the action's: setting
      # the same value again (`@ok = false` after a callback did, a memoized
      # helper returning what the callback already stored) leaves it out.
      # Security first — a callback's `@current_user_id = 5` must not ride
      # every response — at the price of a key that is absent when callback
      # and action happen to agree.
      def __ruact_action_assigns(assigns)
        before = @__ruact_callback_ivars || {}
        hidden = Ruact.config.server_function_hidden_ivars
        assigns.reject do |name, value|
          name == CALLBACK_IVARS_KEY || name.start_with?("_") || hidden.include?(name) ||
            (before.key?(name) && before[name].equal?(value))
        end
      end

      # Issue #150 — the `errors` of a function call's JSON, or nil for none:
      # what `ruact_errors` registered, with any argument (`ruact_errors(nil)`
      # sends `{}`); without a call, the messages of the records the ivars hold
      # with errors (+invalid+), minus a callback's whose errors the action did
      # not touch. The names they came from are kept for the dev log.
      def __ruact_function_call_errors(visible, invalid)
        return __ruact_errors if __ruact_errors_touched?

        found = __ruact_action_records_with_errors(invalid)
        return if found.empty?

        reportable = RecordErrors.reportable(visible, hidden: Ruact.config.server_function_hidden_ivars)
        @__ruact_automatic_errors = reportable.filter_map do |name, value|
          name if found.any? { |(record, _errors)| record.equal?(value) }
        end
        RecordErrors.messages(found, logger: __ruact_errors_logger)
      end

      # Issue #150 — +assigns+ minus the records with errors that declare no
      # `ruact_props`: a failed save's `@post` sends its messages, not its
      # columns, and does not fail under `strict_serialization`. A
      # {Ruact::Serializable} record that declares `ruact_props` keeps them.
      # In every environment.
      def __ruact_without_invalid_records(assigns, invalid)
        return assigns if invalid.empty?

        invalid_records = invalid.each_with_object({}.compare_by_identity) { |(record, _), set| set[record] = true }
        assigns.reject do |_name, value|
          next false unless invalid_records.key?(value)

          # A Serializable class that declares no props sends `{}`: none.
          case value
          when Ruact::Serializable then value.class.ruact_props_list.empty?
          else true
          end
        end
      end
    end
  end
end
