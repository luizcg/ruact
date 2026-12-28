# frozen_string_literal: true

require "json"
require "socket"
require "uri"
require_relative "redirect_path"
require_relative "view_helper"
require_relative "validation_errors_collector"
require_relative "controller/document_rendering"
require_relative "controller/delivery"
require_relative "controller/streaming"
require_relative "controller/pages"
require_relative "controller/page_rendering"
require_relative "controller/format_negotiation"

module Ruact
  # Include in the controllers whose pages render through ruact (island mode,
  # the install default — Story 17.0g), or in ApplicationController to render
  # the whole app through it (`rails generate ruact:install --app`).
  #
  #   class ProductsController < ApplicationController
  #     include Ruact::Controller
  #   end
  #
  # After that, any action whose view is a .html.erb file (narrowed with
  # `ruact_pages only:` / `except:`, see Ruact::Controller::Pages) will
  # automatically:
  # - Respond to text/x-component requests with a raw Flight payload
  # - Respond to text/html requests with an HTML shell + inline Flight payload
  module Controller
    extend ActiveSupport::Concern

    include Ruact::ValidationErrorsCollector
    # Story 14.2 (FR104) — the JS asset markup (entry `<script>` tags +
    # `__FLIGHT_DATA`) lives in one place: `Ruact::ViewHelper#ruact_js_assets`.
    # The controller mixes the helper in so `ruact_html_shell` delegates to that
    # single implementation (controller↔helper parity — no duplicated tag logic),
    # and so the shared `vite_dev_running?` / `vite_manifest_entry` helpers are
    # reachable here without duplication.
    include Ruact::ViewHelper
    # How a rendered page is written — a Flight body, all at once or row by
    # row, or an HTML document whose `<head>` the app's layout owns. See
    # Ruact::Controller::Delivery and Ruact::Controller::DocumentRendering.
    include Ruact::Controller::Delivery
    # Which actions send their page as it renders — `ruact_streaming`, or a
    # controller that includes `ActionController::Live` (Story 19-1). See
    # Ruact::Controller::Streaming.
    include Ruact::Controller::Streaming
    # Which actions are ruact pages — the whole controller, or the ones it
    # declares with `ruact_pages` (Story 17.0g). See Ruact::Controller::Pages.
    include Ruact::Controller::Pages
    # An explicit `render` of a ruact page goes through ruact (Story 17.0i).
    # See Ruact::Controller::PageRendering.
    include Ruact::Controller::PageRendering
    # A router request negotiates `format.html`, so `respond_to` answers it
    # (Story 17-0j). See Ruact::Controller::FormatNegotiation.
    include Ruact::Controller::FormatNegotiation

    # Story 17.0f — "is this action a ruact PAGE?", answered at CLASS level so the
    # navigation boundary (Ruact::NavigationBoundary) can ask it before any action
    # runs, and so it and `default_render` read ONE definition rather than two
    # that could drift (the 2026-09-16 spike's classifier kept its own copy).
    class_methods do
      # The template `default_render` looks for — the literal
      # `Rails.root/app/views/<controller_path>/<action>.html.erb`, not the view
      # path lookup, which is what keeps an engine's own templates (Devise's)
      # out. `controller_path`, not the class name with "_controller" cut out
      # of it: `RemoteControllersController` used to look in
      # `remotes_controller/`.
      #
      # @param action [String, Symbol]
      # @return [Pathname]
      def ruact_template_path(action)
        Rails.root.join("app", "views", controller_path, "#{action}.html.erb")
      end

      # A GET to `action` renders through ruact: it is a page, and it either
      # has its template or was declared by name (it renders another one).
      #
      # @param action [String, Symbol]
      # @return [Boolean]
      def ruact_page?(action)
        ruact_page_action?(action) && (ruact_declared_page?(action) || File.exist?(ruact_template_path(action)))
      end
    end

    private

    # The ruact helpers are public VIEW helpers, but on a controller a public
    # instance method is exposed as a routable action. Demote the mixed-in
    # helper methods so they are never callable as actions (the asset helpers
    # are only ever invoked internally by `ruact_html_shell`; the others only
    # by templates).
    private :ruact_js_assets, :ruact_head_assets, :__ruact_component__, :__ruact_component_open__,
            :__ruact_suspense__, :__ruact_nonce_attr

    # Resolves the manifest for this render. In PRODUCTION this is the boot-time
    # cached +Ruact.manifest+ (set by Railtie#config.to_prepare) — no per-request
    # I/O. In DEVELOPMENT it fetches the live manifest from the Vite dev server
    # (falling back to the on-disk file, then a clear error), killing the
    # boot-race where Rails read the missing file before Vite wrote it and every
    # first request 500'd on +nil.reference_for+. Called once per render; the
    # returned manifest is held by RenderPipeline for the whole render (not
    # re-fetched per component). See {Ruact::ManifestResolver}.
    def ruact_manifest
      ManifestResolver.resolve
    end

    # Story 19-3 — {BuildSkew.note} for the manifest this render resolved: the
    # message when its build is another ruact's (logged once per version),
    # else nil.
    def __ruact_build_skew(manifest)
      return unless manifest.respond_to?(:build_version)

      BuildSkew.note(manifest.build_version, logger: logger)
    end

    # Only activate RSC rendering when the matching .html.erb template exists AND
    # the client will accept an HTML response (AC FR26; Story 10.0).
    # `request.format.html?` is false for a `*/*` wildcard (curl/bots/
    # health-checks), so checking it alone routed those requests through `super`,
    # which compiled+rendered the `.html.erb` outside a `ruact_render` flow and
    # 500'd with "__ruact_component__ called outside a ruact_render flow".
    # Checking HTML acceptability instead serves `*/*` the same HTML shell a
    # browser gets. Concrete non-HTML formats (application/json, application/xml)
    # carry no html/wildcard accept → still bypass to `super` so respond_to
    # blocks and explicit render calls work without interference.
    def default_render
      if ruact_template_exists? && (ruact_request? || ruact_html_acceptable?)
        ruact_render
      else
        super
      end
    end

    # True when the client will accept an HTML response: an absent Accept (Rails
    # defaults to HTML) or any acceptable type that is HTML or the `*/*` wildcard.
    # `Mime::ALL.html?` is false, so the explicit `== Mime::ALL` check is required
    # to recognize the wildcard (`*/*`) alongside concrete `text/html`. A nil
    # entry (from an empty/unparseable Accept token) is treated as "accept
    # anything" so a blank Accept degrades to HTML rather than raising.
    #
    # This is a MEMBERSHIP test, not a priority/quality negotiation: a mixed
    # `application/json, text/html` (HTML listed alongside a concrete API format)
    # activates the HTML shell, because `default_render` is only ever reached on
    # an action that did NOT explicitly render — there is no JSON representation
    # to prefer, and the client did say it accepts HTML. A purely concrete
    # non-HTML Accept (`application/json`, `application/json, application/xml`)
    # has no html/wildcard member and still bypasses to `super` (AC4).
    # `Mime::Type.parse` discards `q` values, so an exotic `text/html;q=0` is
    # treated as acceptable rather than as an explicit rejection — out of scope
    # for the implicit-render contract (see story 10.0 deferred note).
    def ruact_html_acceptable?
      accepts = request.accepts
      accepts.blank? || accepts.any? { |type| type.nil? || type == Mime::ALL || type.html? }
    end

    # Render the RSC view for the current action using ActionView's full pipeline.
    # ActionView handles layouts, partials, and helpers — the ErbPreprocessorHook
    # ensures all PascalCase tags are transformed before template compilation.
    #
    # Called automatically when no explicit render is performed and a matching
    # .html.erb template exists. Can also be called explicitly with options.
    #
    # +template+: logical template name (e.g. "posts/custom"), or nil to use
    #             the current action's default template.
    # +locals+:   hash of local variables to pass to the template.
    # +status+:   the response status, as `render` takes it (Story 17.0i) —
    #             `:unprocessable_entity`, `422`… — in the HTML document and the
    #             Flight payload alike. Omitted, the response keeps the status it
    #             has (200).
    def ruact_render(template: nil, locals: {}, status: nil)
      __ruact_render(template: template, locals: locals, status: status)
    end

    # `ruact_render`, plus the lookup details an explicit `render` carries
    # (`variants:`, `locale:`, `formats:`, `handlers:` — Story 17.0i review R3):
    # the page renders with the variant or locale Rails would have used.
    def __ruact_render(template: nil, locals: {}, status: nil, details: {})
      # Story 13.3 (FR98, AC4) — seed the collector from a redirect-back flash
      # before the view evaluates, so `errors={ruact_errors}` surfaces surviving
      # errors (no-op on a plain render — `ruact_errors` then returns the
      # errors of the records assigned for the view, issue #150, or `{}`).
      __ruact_read_errors_from_flash
      # Resolved the way `render status:` resolves it (Rack::Utils.status_code),
      # and set BEFORE anything is written: the streamed Flight response sends
      # its headers on the first row.
      self.status = status if status

      manifest = ruact_manifest
      # Story 19-3 — in development, the page says loudly when its JavaScript
      # was built by another ruact (`ruact_js_assets` reads this). The manifest
      # this render resolved anyway: no other request to the Vite dev server.
      @ruact_build_skew = __ruact_build_skew(manifest) if Rails.env.development?
      pipeline = RenderPipeline.new(manifest,
                                    controller_path: controller_path, logger: logger,
                                    development: Flight::Renderer.development_default)
      # Story 19-1 — in an action that streams, the first load and a
      # navigation alike, each `<Suspense>`'s content renders after the shell
      # is sent: the view keeps its blocks instead of running them. Only when
      # the response really is Live's: on HTTP/1.0 (nginx's default to its
      # upstream) Live gives an ordinary response, which the server sends as
      # soon as anything is written — the page then renders whole, in place.
      declared = self.class.ruact_streaming?(action_name)
      streaming = declared && response.is_a?(ActionController::Live::Response)
      Streaming.note_unstreamed(self) if declared && !streaming

      # Allocate a per-render context and expose it to the view via a normal
      # (non-`@_`-prefixed) instance variable on the controller. Rails 8's
      # `render_to_string` allocates a fresh `ActionView::Base` distinct from
      # `controller.view_context`; setting the ivar on `view_context` does not
      # reach that view. By contrast, controller ivars *not* matching
      # `AbstractController::Base::DEFAULT_PROTECTED_INSTANCE_VARIABLES`
      # (i.e. anything not prefixed with `@_`) are copied to the view via
      # `_assigns_for_view_context`, so the view evaluated inside
      # `render_to_string` receives `@ruact_render_context` populated.
      # ViewHelper#__ruact_component__ reads it during ERB evaluation. The
      # controller instance is per-request (Rails allocates a new one per
      # action), so this is per-request safe under multi-threaded servers
      # (NFR8). See Story 7.9 / Bug 7.8-B.
      with_render_context(deferring: streaming) do |render_context|
        opts = template ? { template: template } : { action: action_name }
        html = render_to_string(opts.merge(details).merge(layout: false, locals: locals))
        emit_ruact_response(pipeline, html, render_context, streaming: streaming)
      end
    end

    # Allocates a fresh `Ruact::RenderContext`, exposes it as the
    # `@ruact_render_context` ivar for the duration of the block, then
    # restores the controller's prior ivar state. When the ivar wasn't
    # defined before this call, `remove_instance_variable` puts the
    # controller back in its original state — restoring it as a defined
    # `nil` would leak a phantom assignment into `view_assigns`
    # (`{"ruact_render_context" => nil}`) on any subsequent error/rescue
    # render in the same request.
    def with_render_context(deferring: false)
      had_previous = instance_variable_defined?(:@ruact_render_context)
      previous     = @ruact_render_context if had_previous
      render_context = RenderContext.new(deferring: deferring)
      @ruact_render_context = render_context
      begin
        yield render_context
      ensure
        if had_previous
          @ruact_render_context = previous
        else
          remove_instance_variable(:@ruact_render_context)
        end
      end
    end

    # Overrides Rails redirect_to for RSC requests: emits a Flight redirect row
    # (`0:` followed by a JSON object with `redirectUrl` and `redirectType: "push"`)
    # instead of a 302 response.
    # This allows the client-side router to handle the navigation without an extra
    # HTTP round-trip.  Non-RSC requests and external-origin redirects fall through
    # to the standard Rails implementation.
    def redirect_to(options = {}, response_options = {})
      return super unless ruact_request?

      url = url_for(options)

      begin
        uri = ::URI.parse(url)
        # External origin: fall back to standard 302 so the browser follows it normally.
        # Compare host, port, and scheme to avoid treating same-host-different-port as same-origin.
        if uri.host
          return super if uri.host != request.host
          return super if uri.port && uri.port != request.port
          return super if uri.scheme && uri.scheme != request.scheme
        end

        redirect_url  = uri.path.nil? || uri.path.empty? ? "/" : uri.path
        redirect_url += "?#{uri.query}"    if uri.query
        redirect_url += "##{uri.fragment}" if uri.fragment
        # Same-origin `https://app//evil.com` must not shrink to `//evil.com`.
        redirect_url = url if Ruact::RedirectPath.protocol_relative?(redirect_url)
      rescue ::URI::InvalidURIError
        return super
      end

      # Story 13.3 (FR98, AC4) — the Inertia "redirect back with errors" path:
      # stash any `ruact_errors`-registered errors in flash so they survive this
      # Flight redirect and re-render as an `errors` prop (no-op when untouched).
      # Only here: the next request is the router's Flight GET, which renders
      # no layout. A plain 302 (a form outside `ruact_pages`, Story 17.0g) is
      # followed by a full page whose layout may print every flash entry — that
      # action is plain Rails and re-renders its errors the Rails way.
      __ruact_stash_errors_in_flash

      # Story 15.5 (FR109) — mark the Flight-redirect sub-shape for the dev log.
      @__ruact_negotiated_page = :flight_redirect

      __ruact_render_flight_redirect(redirect_url)
    end

    def ruact_request?
      RequestKind.flight?(request)
    end

    # Rails keeps `redirect_to` PUBLIC, and this module's body is private from
    # `private` above: the `responders` gem (Devise's `respond_with`) calls
    # `controller.redirect_to` with an explicit receiver (Story 17.0i). Public
    # is not routable here — Rails excludes its own public methods from
    # `action_methods`.
    public :redirect_to

    # Implicit rendering needs the action's OWN template: an action declared a
    # page without one renders itself (`ruact_render(template: …)`).
    def ruact_template_exists?
      self.class.ruact_page_action?(action_name) && File.exist?(default_template_path)
    end

    def default_template_path
      self.class.ruact_template_path(action_name)
    end
  end
end
