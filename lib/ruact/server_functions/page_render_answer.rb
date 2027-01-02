# frozen_string_literal: true

module Ruact
  module ServerFunctions
    # Issue #157 — a function call that renders the page again. The Rails idiom
    # for a failed save,
    #
    #   def create
    #     @post = Post.new(post_params)
    #     if @post.save
    #       redirect_to @post
    #     else
    #       render :new, status: :unprocessable_entity
    #     end
    #   end
    #
    # called as a server function (`<Form action={createPost}>`), asks for
    # JSON: Rails looks for `new.json`, finds none and raises
    # `ActionView::MissingTemplate`. Where that render would raise, and only
    # there, ruact answers in its place what the fall-through answer
    # ({Ruact::Server#default_render}) sends for errors, with the render's
    # status (and `location:`):
    #
    #   - `{"errors": {attribute: [full messages]}}`, nothing else: what
    #     `ruact_errors` registered, otherwise the records the action holds,
    #     with the same exclusions. Never the view's instance variables: they
    #     are view data. Rendered from a callback that negotiated JSON (the
    #     action never ran), only what `ruact_errors` registered.
    #   - no messages (`ruact_errors(title: [])` has none) and a failing
    #     status: that status, an empty body.
    #   - no messages and a success: that status, an empty body, or
    #     `{"errors": {}}` after a `ruact_errors` call (`ruact_errors(nil)`),
    #     as the fall-through sends it.
    #
    # The render is a plain template render of this controller's template
    # (`render :new`, `render "new"`, `render action:`, `render template:
    # "<controller_path>/new"` with or without a leading slash, `render
    # status: 422`; a parent controller's folder counts, as in Rails), which
    # Rails would not find for the format and details of this render, and
    # would find as HTML, on a controller that renders templates. The answer
    # is JSON whatever content type was set before it.
    # Everything else is Rails', as before: a template for the negotiated
    # format (`new.json.jbuilder`, a `format.json` branch), a render that
    # names its own `formats:` (Rails adds them to the request's, and `:html`
    # to a lone `:js`), every other renderer, another folder's template, a
    # template that exists in no format (still `MissingTemplate`), a
    # controller without ActionView (ActionController::API), and every
    # request that is not a function call.
    #
    # `render` is PUBLIC, as Rails has it: Rails excludes its own public methods
    # from `action_methods`, so it is not routable.
    module PageRenderAnswer
      # The options of a plain template render (Ruact::Controller::PageRendering
      # takes the same ones, and `formats:`). Any other key is another renderer,
      # a render with its own formats, or something ruact does not know: the
      # render is Rails'.
      TEMPLATE_RENDER_OPTIONS = %i[action template locals status location layout content_type
                                   variants variant handlers locale assigns].freeze
      private_constant :TEMPLATE_RENDER_OPTIONS

      def render(*args, &block)
        # A second render is Rails' DoubleRenderError, as before.
        return super if block || response_body || !__ruact_function_call?

        page = __ruact_page_without_template(args)
        return super unless page

        __ruact_answer_page_render(*page)
      end

      private

      # `[virtual path of the HTML page, options]` when this render would raise
      # `MissingTemplate` and its template exists as HTML, else nil. Rails' own
      # `_normalize_args` reads the arguments, on a copy: it hands a Hash
      # argument back as itself.
      def __ruact_page_without_template(args)
        # A controller that renders no templates (ActionController::API) is
        # Rails', whatever views exist.
        return unless is_a?(ActionView::Rendering)

        options = _normalize_args(*args.map { |arg| arg.is_a?(Hash) ? arg.dup : arg })
        return unless (options.keys - TEMPLATE_RENDER_OPTIONS).empty?

        name, prefixes = __ruact_render_lookup(options)
        return unless name

        details = __ruact_render_lookup_details(options)
        keys = options[:locals].respond_to?(:keys) ? options[:locals].keys : []
        return if lookup_context.exists?(name, prefixes, false, keys, **details)

        page = lookup_context.find_all(name, prefixes, false, keys, details.merge(formats: [:html])).first
        page && [page.virtual_path, options]
      end

      # The name and prefixes Rails looks the template up with, when it is one
      # of this controller's: `template: "<controller_path>/new"` (a leading
      # slash is the same template to Rails; a trailing one leaves no name, as
      # Rails splits it), or an action (`:new`, `action: :new`, none at all:
      # the current action) looked up in the controller's `_prefixes`, as Rails
      # does.
      def __ruact_render_lookup(options)
        if options.key?(:template)
          directory, _, name = options[:template].to_s.rpartition("/")
          [name, [controller_path]] if directory.delete_prefix("/") == controller_path
        else
          name = (options[:action] || action_name).to_s
          [name, _prefixes] unless name.include?("/")
        end
      end

      # The lookup details of this render, as Rails' render sets them: its own
      # `locale:` / `handlers:`, and its variants (`variants:`, else the
      # request's variant, else `variant:`: Rails' `_process_variant` puts the
      # request's over `variant:`). Left out, the lookup context's own: the
      # negotiated format, the current locale.
      def __ruact_render_lookup_details(options)
        details = options.slice(:locale, :handlers)
        variants = options[:variants] || request.variant.presence || options[:variant]
        details[:variants] = variants if variants
        details.compact.transform_values { |value| Array(value) }
      end

      def __ruact_answer_page_render(page, options)
        visible = __ruact_visible_assigns
        # Rendered from a callback (the action never ran): only what
        # `ruact_errors` registered is the answer's, no record's.
        invalid = defined?(@__ruact_callback_ivars) ? __ruact_records_with_errors(visible) : []
        errors = __ruact_function_call_errors(visible, invalid)
        status = options[:status] ? ActionDispatch::Response.rack_status_code(options[:status]) : response.status

        # A ruact-owned answer: the errors are in it (no opt-out warning), and
        # the development log says which page it stands for.
        @__ruact_function_response_owned = true
        @__ruact_page_render_answered = page
        # `render json:` and `head` keep a content type set before them (a
        # before_action's `self.content_type =`): the answer is JSON.
        self.content_type = Mime[:json]

        if errors&.any? { |_attribute, messages| messages.any? } || (errors && (200..299).cover?(status))
          render json: { "errors" => errors }, status: status, location: options[:location]
        else
          head status, location: options[:location]
        end
      end

      # The development log's shape for this answer (Ruact::Server's response
      # log): the page it stands for, and where the errors came from.
      def __ruact_page_render_shape
        note = "no JSON template for #{@__ruact_page_render_answered}"
        if @__ruact_automatic_errors
          note += ": errors of #{@__ruact_automatic_errors.map { |name| "@#{name}" }.join(', ')}"
        end
        "function-call JSON (#{note})"
      end
    end
  end
end
