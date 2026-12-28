# frozen_string_literal: true

require "active_support/concern"
require_relative "server_functions/validation_errors"
require_relative "server_functions/record_errors"

module Ruact
  # Story 13.3 (FR98) — the per-request validation-error collector, shared by
  # {Ruact::Server} (Bucket-2 JSON-body injection + redirect flash stash) and
  # {Ruact::Controller} (page-render `errors` prop + redirect-back flash read).
  #
  # This is the **explicit** half of the Inertia-style `errors` round-trip (no
  # globally reserved prop on every response). A host action registers what to
  # send with a single call after its save attempt:
  #
  #   def create
  #     @post = Post.new(post_params)
  #     if @post.save
  #       redirect_to @post
  #     else
  #       ruact_errors(@post)            # registers {attr => [full messages]}
  #       render :new                    # (Bucket 1) or fall through (Bucket 2)
  #     end
  #   end
  #
  # Because the canonical shape derives from `record.errors` (empty on a valid
  # record), the SAME `ruact_errors(@post)` call yields `{}` on success and the
  # populated map on failure — the "always present, same code path" invariant of
  # AC1, delivered per-action without reserving a global prop name or disturbing
  # the Story 9.2 Bucket-2 `204 No Content` contract for an untouched collector.
  #
  # The reader form (no argument) returns the always-present hash for binding to
  # a form component on the page render:
  #
  #   <PostForm post={@post} errors={ruact_errors} />
  #
  # Issue #150 — without a call, the errors of the records in the instance
  # variables are sent: a function call that ends without rendering answers
  # them (see {Ruact::Server#default_render}), and the reader gives them to a
  # page. Only records (`ActiveModel::Validations`, `errors` an
  # `ActiveModel::Errors`), never one in an ivar starting with `_` or named in
  # `server_function_hidden_ivars`. A call, with any argument, replaces them:
  # what was registered is what is sent.
  module ValidationErrorsCollector
    extend ActiveSupport::Concern

    # Flash key the Bucket-1 redirect-back round-trip stashes the canonical
    # errors under (single-use, session-backed — the exact Inertia semantics).
    RUACT_ERRORS_FLASH_KEY = :ruact_errors

    # `view_assigns` keys (ivar names without the leading `@`) that must NEVER
    # serialize into a Bucket-2 body: the two collector internals (Rails only
    # filters a fixed set of `@_`-named ivars, not every `@__`-prefixed one), and
    # the reserved `errors` output key itself (a stray dev ivar literally named
    # `@errors` is dropped so it can neither clobber the round-trip key nor trip
    # strict serialization — the collector is the source of truth).
    RESERVED_ASSIGN_KEYS = ServerFunctions::RecordErrors::RESERVED_NAMES

    # Sentinel distinguishing the COLLECT call (`ruact_errors(record)`, argument
    # given) from the READ call (`ruact_errors`, no argument). `nil` is a valid
    # collect argument (it normalizes to `{}`), so it cannot be the sentinel.
    NOT_GIVEN = Object.new
    private_constant :NOT_GIVEN

    included do
      # Expose the reader to the view so a template can bind
      # `errors={ruact_errors}` on a component. Guarded for non-controller hosts
      # (which never reach the page-render path).
      helper_method :ruact_errors if respond_to?(:helper_method)
    end

    # Dual-purpose helper.
    #
    #   ruact_errors(@post)  → COLLECT: normalize the record's errors into the
    #     canonical `{attr => [full messages]}` shape, merge it into the
    #     per-request collector, mark the collector touched, and return the
    #     normalized hash (so it can also be used inline).
    #   ruact_errors         → READ: return the always-present collector (`{}` by
    #     default), for binding to a form component on the page render.
    #
    # Merging across multiple records is additive per attribute (later calls
    # union their messages onto earlier ones), so an action validating several
    # records surfaces them under one `errors` object.
    #
    # @overload ruact_errors(record)
    #   @param record [#errors, ActiveModel::Errors, Hash, nil] the failed record
    #   @return [Hash{String=>Array<String>}] the normalized errors for +record+
    # @overload ruact_errors
    #   @return [Hash{String=>Array<String>}] the always-present collector, or,
    #     when nothing was registered, the messages of the records the instance
    #     variables hold (issue #150)
    def ruact_errors(record = NOT_GIVEN)
      return __ruact_errors_to_read if record.equal?(NOT_GIVEN)

      normalized = ServerFunctions::ValidationErrors.normalize(record)
      @__ruact_errors_touched = true
      __ruact_errors.merge!(normalized) do |_attribute, existing, incoming|
        existing | incoming
      end
      normalized
    end

    private

    # The per-request collector. A private ivar (NOT a `view_assigns` ivar) so it
    # never collides with the dev's own assigns during Bucket-2 serialization.
    def __ruact_errors
      @__ruact_errors ||= {}
    end

    # Issue #150 — what the reader gives: what was registered, or, when nothing
    # was, the messages of the records in the instance variables (a page's
    # `errors={ruact_errors}` after a plain `render :new`).
    def __ruact_errors_to_read
      return __ruact_errors if __ruact_errors_touched?

      found = __ruact_action_records_with_errors(__ruact_records_with_errors(__ruact_visible_assigns))
      found.empty? ? __ruact_errors : ServerFunctions::RecordErrors.messages(found, logger: __ruact_errors_logger)
    end

    # Where a message ruact could not build is reported: `Rails.logger`, as
    # ruact's other request warnings.
    def __ruact_errors_logger
      ::Rails.logger if defined?(::Rails) && ::Rails.respond_to?(:logger)
    end

    # The instance variables a view would see, minus the collector's own. Empty
    # on a host without views (not a controller).
    def __ruact_visible_assigns
      return {} unless respond_to?(:view_assigns, true)

      view_assigns.except(*RESERVED_ASSIGN_KEYS)
    end

    # The records among +assigns+ with errors now, each once, minus the
    # instance variables ruact never reports (see
    # {ServerFunctions::RecordErrors.reportable}).
    #
    # @return [Array<Array(Object, ActiveModel::Errors)>]
    def __ruact_records_with_errors(assigns)
      reportable = ServerFunctions::RecordErrors.reportable(
        assigns, hidden: Ruact.config.server_function_hidden_ivars
      )
      ServerFunctions::RecordErrors.with_errors(reportable.values)
    end

    # +found+ minus the records a callback left with errors before a function
    # call's action ran and whose errors the action did not touch (no error
    # object they did not hold then; see {ServerFunctions::ActionAssigns}):
    # those errors are not the action's. Outside a function call there is no
    # such snapshot.
    def __ruact_action_records_with_errors(found)
      before = @__ruact_records_with_errors_before
      return found unless before

      ServerFunctions::RecordErrors.given_new_errors(found, before)
    end

    # Whether `ruact_errors` was called in a writing form this request (or the
    # collector was seeded from a redirect-back flash). Gates the Bucket-2
    # injection so an UNTOUCHED collector preserves the 9.2 `204 No Content`
    # contract — a populated `{}` (opted-in success) is still "touched".
    def __ruact_errors_touched?
      @__ruact_errors_touched == true
    end

    # Stash the canonical errors in `flash` so they survive a Bucket-1
    # redirect-back (the re-render is a fresh GET). No-op when the collector was
    # never touched, or when the host has no usable session/flash (an API-only
    # host without sessions degrades to the Bucket-2 body path rather than
    # crashing — AC4 constraint).
    def __ruact_stash_errors_in_flash
      return unless __ruact_errors_touched?
      return unless respond_to?(:flash)

      flash[RUACT_ERRORS_FLASH_KEY] = __ruact_errors
    rescue StandardError
      nil
    end

    # Seed the collector from a redirect-back flash on the re-rendered GET so the
    # reader exposes the surviving errors as a page-render prop. `flash` is
    # single-use (Rails sweeps it after this request), so the prop does not
    # persist beyond the re-render.
    def __ruact_read_errors_from_flash
      return unless respond_to?(:flash)

      stashed = flash[RUACT_ERRORS_FLASH_KEY]
      return if stashed.nil?

      @__ruact_errors_touched = true
      __ruact_errors.merge!(ServerFunctions::ValidationErrors.normalize(stashed))
    rescue StandardError
      nil
    end
  end
end
