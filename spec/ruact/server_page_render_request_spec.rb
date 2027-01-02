# frozen_string_literal: true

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
# called as a server function (`<Form action={createPost}>`) asks for JSON,
# finds no `new.json` template and answered `500 ActionView::MissingTemplate`.
# Where that render raised, it now answers what the fall-through answer
# sends for errors, with the render's status:
#
#   - `{"errors": {attribute: [full messages]}}` and nothing else, from the
#     same records, with the same exclusions, as the fall-through;
#   - no errors and a failing status: that status, with no `errors` map;
#   - no errors and a success: that status, which `<Form>` and a direct call
#     take as a success.
#
# Everything Rails can render stays Rails': a template for the negotiated
# format, a render with its own `formats:`, another renderer, another
# folder's template, a template that exists in no format, a page or Flight
# request, a GET. Pinned on a controller with
# `Ruact::Server` only and with `Ruact::Controller` too, in both orders.

require "action_controller/railtie"
require "action_view/railtie"

require "spec_helper"
require "rack/test"
require "active_model"
require "active_record"

require "ruact/controller"
require "ruact/server"

require_relative "controller_request_spec" unless defined?(ControllerRequestSpecSupport)

module ServerPageRenderSpecSupport
  UNPROCESSABLE = Rack::Utils::SYMBOL_TO_STATUS_CODE.key(422)

  def self.connect!
    @opened = !ActiveRecord::Base.connected?
    ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: ":memory:") if @opened
    ActiveRecord::Base.connection.create_table(:page_render_posts, force: true) do |t|
      t.string :title
      t.string :body
    end
  end

  def self.disconnect!
    ActiveRecord::Base.connection.drop_table(:page_render_posts, if_exists: true) if ActiveRecord::Base.connected?
    ActiveRecord::Base.remove_connection if @opened
  end

  class Post < ActiveRecord::Base
    self.table_name = "page_render_posts"
    validates :title, presence: true
  end

  # A record the view needs and no JSON may carry: no `ruact_props`.
  class Category
    include ActiveModel::Model

    attr_accessor :name
  end

  # Held in a hidden ivar (`current_user`).
  class Account
    include ActiveModel::Model

    attr_accessor :name

    validates :name, presence: true
  end

  class Signup
    include ActiveModel::Model

    attr_accessor :email

    validates :email, presence: true
  end

  # What every controller below does, whatever it includes.
  module Actions
    extend ActiveSupport::Concern

    included do
      before_action :set_checked_post, only: %i[create_checked create_json_denied create_json_denied_registered]
      before_action :deny, only: :create_denied
      before_action(only: :create_json_denied_registered) { ruact_errors(Signup.new.tap(&:valid?)) }
      before_action :deny_json, only: %i[create_json_denied create_json_denied_registered]
      before_action :set_saved_post, only: :update
      before_action(only: %i[create_typed create_typed_empty]) { self.content_type = "text/html" }
      after_action { response.headers["X-After-Action"] = "ran" }

      rescue_from ActiveRecord::RecordInvalid do |error|
        @post = error.record
        render :new, status: UNPROCESSABLE
      end
    end

    def create
      @categories = [Category.new(name: "News")]
      @current_user = Account.new.tap(&:valid?)
      @post = Post.new(post_params)
      if @post.save
        redirect_to "/page-render/#{controller_name}/#{@post.id}"
      else
        render :new, status: UNPROCESSABLE
      end
    end

    # The scaffold's update: the record a before_action loaded fails to save.
    def update
      if @post.update(post_params)
        redirect_to "/page-render/#{controller_name}/#{@post.id}"
      else
        render :edit, status: UNPROCESSABLE
      end
    end

    def create_bang
      @post = Post.create!(post_params)
      redirect_to "/page-render/#{controller_name}/#{@post.id}"
    end

    def create_string = invalid_then { render "new", status: 422 }
    def create_hash = invalid_then { render action: :new, status: 422 }
    def create_template = invalid_then { render template: "#{controller_path}/new", status: 422 }
    def create_layout = invalid_then { render :new, status: 422, layout: "no_such_layout" }
    def create_rooted_template = invalid_then { render template: "/#{controller_path}/new", status: 422 }
    def create_rooted_string = invalid_then { render "/#{controller_path}/new", status: 422 }
    def create_typed = invalid_then { render :new, status: 422 }
    def create_typed_empty = render(:new, status: 422)
    def create_ok = invalid_then { render :new }
    def create_localized = invalid_then { render :localized, status: 422 }

    def create_variant
      request.variant = :phone
      invalid_then { render :phoned, status: 422 }
    end

    def create_format_json
      invalid_then { respond_to { |format| format.json { render :new, status: 422 } } }
    end

    def create_registered
      invalid_then do
        ruact_errors(Signup.new.tap(&:valid?))
        render :new, status: 422
      end
    end

    def create_registered_post
      invalid_then do
        ruact_errors(@post)
        render :new, status: 422
      end
    end

    def create_registered_nil_failed
      invalid_then do
        ruact_errors(nil)
        render :new, status: 422
      end
    end

    def create_registered_nil_ok
      invalid_then do
        ruact_errors(nil)
        render :new
      end
    end

    def create_unbuildable
      @post = Post.new(title: "Title")
      @post.errors.add(:coupon_code, :invalid)
      render :new, status: 422
    end

    def create_no_errors_failed = render(:new, status: 422)
    def create_no_errors_ok = render(:new)
    def create_created = render(:new, status: :created, location: "/page-render/posts/1")
    def create_checked = render(:new, status: 422)
    def create_denied; end
    def create_json_denied; end
    def create_json_denied_registered; end

    def create_registered_nil_title
      ruact_errors(title: nil)
      render :new, status: 422
    end

    def create_registered_empty_title
      ruact_errors(title: [])
      render :new, status: 422
    end

    def create_no_content = invalid_then { render :new, status: params[:status].to_i }

    def create_no_content_registered
      ruact_errors(nil)
      render :new, status: params[:status].to_i
    end

    def create_status_only = invalid_then { render status: 422 }
    def create_location = invalid_then { render :new, status: 422, location: "/page-render/posts/new" }
    def create_locals = invalid_then { render :new, locals: { hint: "Required" }, status: 422 }

    # Rails' own, as before.
    def create_json_template = invalid_then { render :show, status: 422 }
    def create_render_json = invalid_then { render json: { ok: false }, status: 422 }
    def create_plain = invalid_then { render plain: "nope", status: 422 }
    def create_other_folder = invalid_then { render template: "server_page_render_spec_support/elsewhere/new" }
    def create_missing = invalid_then { render :nowhere, status: 422 }
    # Its only template is a variant the request did not ask for.
    def create_other_variant = invalid_then { render :phoned, status: 422 }
    def create_html_format = invalid_then { render :new, formats: :html, status: 422 }
    def create_js_format = invalid_then { render :new, formats: [:js], status: 422 }
    def create_xml_format = invalid_then { render :new, formats: :xml, status: 422 }
    def create_json_template_layout = invalid_then { render :show, layout: "no_such_layout", status: 422 }
    def create_trailing_slash = invalid_then { render template: "#{controller_path}/new/", status: 422 }
    def create_folder_only = invalid_then { render template: "#{controller_path}/", status: 422 }

    def create_plain_then_page
      render plain: "first"
      invalid_then { render :new, status: 422 }
    end

    # Variants, as Rails picks them: `variants:` wins over the request's
    # variant, which wins over `variant:`.
    def create_variants_over_request
      request.variant = :phone
      invalid_then { render :tabbed, variants: [:tablet], status: 422 }
    end

    def create_variants_json
      request.variant = :phone
      invalid_then { render :paged, variants: [:tablet], status: 422 }
    end

    def create_request_over_variant
      request.variant = :phone
      invalid_then { render :tabbed, variant: :tablet, status: 422 }
    end

    def create_variant_option = invalid_then { render :phoned, variant: :phone, status: 422 }

    def create_scaffold
      invalid_then do
        respond_to do |format|
          format.html { render :new, status: 422 }
          format.json { render json: @post.errors, status: 422 }
        end
      end
    end

    private

    def invalid_then
      @post = Post.new(title: "").tap(&:valid?)
      yield
    end

    def post_params
      params.require(:post).permit(:title, :body)
    end

    def set_saved_post
      @post = Post.create!(title: "Saved")
    end

    def set_checked_post
      @post = Post.new(title: "").tap(&:valid?)
    end

    def deny
      @post = Post.new(title: "").tap(&:valid?)
      render :new, status: :forbidden
    end

    # A callback that negotiates the format, then renders the page.
    def deny_json
      respond_to { |format| format.json { render :new, status: :forbidden } }
    end
  end

  class ServerOnlyPostsController < ActionController::Base
    include Ruact::Server
    include Actions

    ruact_live_validation { Post.new(post_params) }
  end

  class PagePostsController < ActionController::Base
    include Ruact::Controller
    include Ruact::Server
    include Actions

    ruact_live_validation { Post.new(post_params) }
  end

  # The other include order.
  class ServerFirstPostsController < ActionController::Base
    include Ruact::Server
    include Ruact::Controller
    include Actions

    ruact_live_validation { Post.new(post_params) }
  end

  # Issue #157 — an API controller: no views, as before, even where a
  # template with the action's name exists.
  class ApiPostsController < ActionController::API
    include Ruact::Server

    def create_created = render(status: :created)
    def create_with_view = render(status: 422)
  end

  # Its pages are its parent's: no template in its own folder.
  class InheritedPostsController < ServerOnlyPostsController; end

  # A ruact page for index only: `new` is a plain Rails template.
  class IndexPagePostsController < ActionController::Base
    include Ruact::Controller
    include Ruact::Server

    ruact_pages only: %i[index]

    def index; end

    def create
      @post = Post.new(title: "").tap(&:valid?)
      render :new, status: UNPROCESSABLE
    end
  end

  CONTROLLERS = {
    "server_only_posts" => ServerOnlyPostsController,
    "page_posts" => PagePostsController,
    "server_first_posts" => ServerFirstPostsController
  }.freeze

  ACTIONS = Actions.public_instance_methods(false).map(&:to_s).freeze
end

ServerPageRenderSpecSupport::CONTROLLERS.each_key do |name|
  folder = "server_page_render_spec_support/#{name}"
  page = if name == "server_only_posts"
           %(<p>the form</p>\n)
         else
           %(<DemoButton label={"the-form"} errors={ruact_errors} />\n)
         end
  ControllerRequestSpecSupport.write_view(folder, "new", page)
  ControllerRequestSpecSupport.write_view(folder, "show", %(<p>show</p>\n))
  ControllerRequestSpecSupport.write_view(folder, "edit", page)
  views = ControllerRequestSpecSupport.app_root.join("app/views", folder)
  File.write(views.join("show.json.erb"), %({"json":"show"}))
  File.write(views.join("localized.en.html.erb"), %(<p>localized</p>\n))
  File.write(views.join("phoned.html+phone.erb"), %(<p>phoned</p>\n))
  File.write(views.join("tabbed.json+phone.erb"), %({"json":"phone"}))
  File.write(views.join("tabbed.html+tablet.erb"), %(<p>tabbed</p>\n))
  File.write(views.join("paged.json+tablet.erb"), %({"json":"tablet"}))
  File.write(views.join("paged.html+phone.erb"), %(<p>paged</p>\n))
  File.write(views.join("create_status_only.html.erb"), page)
end
ControllerRequestSpecSupport.write_view("server_page_render_spec_support/elsewhere", "new", %(<p>elsewhere</p>\n))
ControllerRequestSpecSupport.write_view("server_page_render_spec_support/api_posts", "create_with_view",
                                        %(<p>api</p>\n))
ControllerRequestSpecSupport.write_view("server_page_render_spec_support/index_page_posts", "new",
                                        %(<p>plain form</p>\n))

if defined?(ControllerRequestSpecSupport) &&
   !ControllerRequestSpecSupport.instance_variable_get(:@__ruact_page_render_routes_appended)
  ControllerRequestSpecSupport.instance_variable_set(:@__ruact_page_render_routes_appended, true)
  ControllerRequestSpecSupport.app_class.routes.append do
    scope module: "server_page_render_spec_support" do
      ServerPageRenderSpecSupport::CONTROLLERS.each_key do |name|
        get "/page-render/#{name}/create_string", to: "#{name}#create_string"
        ServerPageRenderSpecSupport::ACTIONS.each do |action|
          post "/page-render/#{name}/#{action}", to: "#{name}##{action}"
        end
        post "/page-render/#{name}", to: "#{name}#create"
        patch "/page-render/#{name}/update", to: "#{name}#update"
      end
      post "/page-render/api_posts/create_created", to: "api_posts#create_created"
      post "/page-render/api_posts/create_with_view", to: "api_posts#create_with_view"
      post "/page-render/inherited_posts", to: "inherited_posts#create"
      post "/page-render/index_page_posts", to: "index_page_posts#create"
    end
  end
end

RSpec.describe "Issue #157: a function call that renders the page again" do
  include Rack::Test::Methods

  let(:support) { ServerPageRenderSpecSupport }
  let(:app) { ControllerRequestSpecSupport.app_class.instance }
  let(:json) { { "HTTP_ACCEPT" => "application/json" } }
  let(:blank) { { "title" => ["Title can't be blank"] } }

  before do
    Rails.logger = Logger.new(IO::NULL)
    ControllerRequestSpecSupport.boot!
    Rails.root = ControllerRequestSpecSupport.app_root
    support.connect!
  end

  after { support.disconnect! }

  def body
    JSON.parse(last_response.body)
  end

  def strict!
    Ruact.instance_variable_set(:@config, nil)
    Ruact.instance_variable_set(:@configured_at_least_once, false)
    Ruact.configure { |c| c.strict_serialization = true }
  end

  ServerPageRenderSpecSupport::CONTROLLERS.each_key do |name|
    context "with #{name}" do
      let(:base) { "/page-render/#{name}" }

      def call(action, params = {})
        post "#{base}/#{action}", params, json
      end

      describe "a render of the page with validation errors" do
        it "answers the errors with the render's status, and writes nothing", :aggregate_failures do
          post base, { post: { title: "", body: "Typed" } }, json
          expect(last_response.status).to eq(422)
          expect(last_response.media_type).to eq("application/json")
          expect(body).to eq("errors" => blank)
          expect(support::Post.count).to eq(0)
        end

        it "carries nothing else, under strict_serialization too", :aggregate_failures do
          strict!
          post base, { post: { title: "", body: "Typed" } }, json
          expect(last_response.status).to eq(422)
          expect(body.keys).to eq(["errors"])
        end

        it "answers them for every way of naming the page", :aggregate_failures do
          %w[create_string create_hash create_template create_rooted_template create_rooted_string create_layout
             create_format_json].each do |action|
            call(action)
            expect([action, last_response.status, body]).to eq([action, 422, { "errors" => blank }])
          end
        end

        it "answers them for a page that exists as a locale or variant template", :aggregate_failures do
          %w[create_localized create_variant].each do |action|
            call(action)
            expect([action, last_response.status, body]).to eq([action, 422, { "errors" => blank }])
          end
        end

        it "answers them for the page of an update whose save failed", :aggregate_failures do
          patch "#{base}/update", { post: { title: "" } }, json
          expect([last_response.status, body]).to eq([422, { "errors" => blank }])
          expect(support::Post.pluck(:title)).to eq(["Saved"])
        end

        it "answers them as JSON when the content type was set before", :aggregate_failures do
          call(:create_typed)
          expect([last_response.status, last_response.media_type, body])
            .to eq([422, "application/json", { "errors" => blank }])
          call(:create_typed_empty)
          expect([last_response.status, last_response.media_type, last_response.body])
            .to eq([422, "application/json", ""])
        end

        it "picks the variant as Rails does", :aggregate_failures do
          %w[create_variants_over_request create_variant_option].each do |action|
            call(action)
            expect([action, last_response.status, body]).to eq([action, 422, { "errors" => blank }])
          end
        end

        it "answers them for a render of a status alone, a location and locals", :aggregate_failures do
          call(:create_status_only)
          expect([last_response.status, body]).to eq([422, { "errors" => blank }])
          call(:create_location)
          expect([last_response.status, last_response.headers["Location"], body])
            .to eq([422, "/page-render/posts/new", { "errors" => blank }])
          call(:create_locals)
          expect([last_response.status, body]).to eq([422, { "errors" => blank }])
        end

        it "keeps a success status" do
          call(:create_ok)
          expect([last_response.status, body]).to eq([200, { "errors" => blank }])
        end

        it "answers them from a rescue_from that renders the page" do
          post "#{base}/create_bang", { post: { title: "" } }, json
          expect([last_response.status, body]).to eq([422, { "errors" => blank }])
        end

        it "runs the after_action callbacks" do
          call(:create_string)
          expect(last_response.headers["X-After-Action"]).to eq("ran")
        end
      end

      describe "which errors" do
        it "sends only what ruact_errors registered" do
          call(:create_registered)
          expect(body).to eq("errors" => { "email" => ["Email can't be blank"] })
        end

        it "sends the fallback for a message that cannot be built" do
          allow(Rails.logger).to receive(:warn)
          call(:create_unbuildable)
          expect(body).to eq("errors" => { "coupon_code" => ["Coupon code is invalid"] })
        end

        # The action never ran: only what the app registered is its answer.
        it "sends none of a callback's records from a callback that negotiated JSON", :aggregate_failures do
          call(:create_json_denied)
          expect([last_response.status, last_response.body]).to eq([403, ""])
          call(:create_json_denied_registered)
          expect([last_response.status, body]).to eq([403, { "errors" => { "email" => ["Email can't be blank"] } }])
        end

        it "leaves out a callback's record whose errors the action did not touch", :aggregate_failures do
          call(:create_checked)
          expect(last_response.status).to eq(422)
          expect(last_response.body).to be_empty
        end
      end

      describe "no validation errors" do
        it "keeps a failing status with no errors map", :aggregate_failures do
          call(:create_no_errors_failed)
          expect(last_response.status).to eq(422)
          expect(last_response.body).to be_empty
        end

        it "keeps a failing status after ruact_errors(nil)", :aggregate_failures do
          call(:create_registered_nil_failed)
          expect(last_response.status).to eq(422)
          expect(last_response.body).to be_empty
        end

        it "keeps a failing status with no errors map after ruact_errors with no message", :aggregate_failures do
          %w[create_registered_nil_title create_registered_empty_title].each do |action|
            call(action)
            expect([action, last_response.status, last_response.body]).to eq([action, 422, ""])
          end
        end

        it "sends no body and no content type with a status that forbids a body", :aggregate_failures do
          %w[create_no_content create_no_content_registered].product([204, 205, 304]).each do |action, status|
            call(action, status: status)
            expect([action, last_response.status, last_response.body, last_response.headers["Content-Type"]])
              .to eq([action, status, "", nil])
          end
        end

        it "answers a success as a success", :aggregate_failures do
          call(:create_no_errors_ok)
          expect(last_response.status).to eq(200)
          expect(last_response.body).to be_empty
        end

        it "sends the empty map ruact_errors(nil) registered on a success" do
          call(:create_registered_nil_ok)
          expect([last_response.status, body]).to eq([200, { "errors" => {} }])
        end

        it "keeps the status and location of the render", :aggregate_failures do
          call(:create_created)
          expect(last_response.status).to eq(201)
          expect(last_response.headers["Location"]).to eq("/page-render/posts/1")
          expect(last_response.body).to be_empty
        end
      end

      describe "what Rails renders, as before" do
        it "renders a template of the negotiated format" do
          call(:create_json_template)
          expect([last_response.status, last_response.body]).to eq([422, %({"json":"show"})])
        end

        it "renders every other renderer", :aggregate_failures do
          call(:create_render_json)
          expect([last_response.status, body]).to eq([422, { "ok" => false }])
          call(:create_plain)
          expect([last_response.status, last_response.body]).to eq([422, "nope"])
        end

        it "renders a template of the variant Rails picks", :aggregate_failures do
          call(:create_variants_json)
          expect([last_response.status, last_response.body]).to eq([422, %({"json":"tablet"})])
          call(:create_request_over_variant)
          expect([last_response.status, last_response.body]).to eq([422, %({"json":"phone"})])
        end

        # Rails adds :html to a lone `formats: [:js]`: it renders the HTML
        # template, which on a ruact page raises as any page Rails renders.
        # Rails appends it to the render's own array, which its lookup cache
        # also keeps as a key, so a later such render in the same process can
        # miss the template: the cache is cleared for a first render.
        it "leaves a render with formats: to Rails", :aggregate_failures do
          call(:create_html_format)
          expect([last_response.status, last_response.media_type]).to eq([422, "text/html"])
          ActionView::LookupContext::DetailsKey.clear
          call(:create_js_format)
          if name == "server_only_posts"
            expect([last_response.status, last_response.media_type, last_response.body])
              .to eq([422, "text/html", "<p>the form</p>\n"])
          else
            expect(last_response.status).to eq(500)
            expect(body.fetch("message")).to include("is being rendered by Rails, outside ruact")
          end
          call(:create_xml_format)
          expect([last_response.status, body.fetch("error_class")]).to eq([500, "ActionView::MissingTemplate"])
        end

        it "still fails on a template name with a trailing slash", :aggregate_failures do
          %w[create_trailing_slash create_folder_only].each do |action|
            call(action)
            expect([action, last_response.status, body.fetch("error_class")])
              .to eq([action, 500, "ActionView::MissingTemplate"])
          end
        end

        it "still raises DoubleRenderError on a render after another" do
          expect { call(:create_plain_then_page) }.to raise_error(AbstractController::DoubleRenderError)
        end

        it "still fails on a layout that does not exist" do
          call(:create_json_template_layout)
          expect([last_response.status, body.fetch("error_class")]).to eq([500, "ActionView::MissingTemplate"])
        end

        it "renders the respond_to format.json branch" do
          call(:create_scaffold)
          expect([last_response.status, body]).to eq([422, { "title" => ["can't be blank"] }])
        end

        it "still fails on another folder's template and one that exists in no format for the request",
           :aggregate_failures do
          %w[create_other_folder create_missing create_other_variant].each do |action|
            call(action)
            expect(last_response.status).to eq(500)
            expect(body.fetch("error_class")).to eq("ActionView::MissingTemplate")
          end
        end

        # Rails negotiates the format after the before_action callbacks: there,
        # the render finds the HTML template, and never raised.
        it "leaves a before_action's render of the page to Rails, as before", :aggregate_failures do
          call(:create_denied)
          expect(last_response.status).to eq(403)
          expect(last_response.media_type).to eq("text/html")
        end

        it "redirects a successful save", :aggregate_failures do
          post base, { post: { title: "Title" } }, json
          expect(body).to eq("$redirect" => "/page-render/#{name}/#{support::Post.last.id}")
        end

        it "answers a live validation request as before", :aggregate_failures do
          post "#{base}/__ruact/validate",
               { post: { title: "" }, _ruact_live_validation: ["post[title]"] },
               json.merge("HTTP_RUACT_LIVE_VALIDATION" => "1")
          expect(last_response.status).to eq(200)
          expect(body).to eq("errors" => blank, "validated" => ["title"])
          expect(support::Post.count).to eq(0)
        end
      end
    end
  end

  describe "a page or Flight request, on a ruact page" do
    it "renders the page through ruact", :aggregate_failures do
      post "/page-render/page_posts", { post: { title: "" } }, "HTTP_ACCEPT" => "text/x-component"
      expect(last_response.status).to eq(422)
      expect(last_response.body).to include("Title can't be blank")

      post "/page-render/server_first_posts", { post: { title: "" } }, "HTTP_ACCEPT" => "text/html"
      expect(last_response.status).to eq(422)
      expect(last_response.body).to include("the-form")
    end
  end

  describe "a page request, on a Ruact::Server controller" do
    it "renders the HTML template", :aggregate_failures do
      post "/page-render/server_only_posts", { post: { title: "" } }, "HTTP_ACCEPT" => "text/html"
      expect(last_response.status).to eq(422)
      expect(last_response.body).to include("the form")
    end
  end

  describe "a GET asking for JSON" do
    it "still raises MissingTemplate" do
      expect { get "/page-render/server_only_posts/create_string", {}, json }
        .to raise_error(ActionView::MissingTemplate)
    end
  end

  describe "an API controller" do
    it "answers a render of a status alone as before", :aggregate_failures do
      post "/page-render/api_posts/create_created", {}, json
      expect([last_response.status, last_response.body]).to eq([201, " "])
    end

    it "answers a render of a status alone as before where an HTML template has the action's name",
       :aggregate_failures do
      post "/page-render/api_posts/create_with_view", {}, json
      expect([last_response.status, last_response.body]).to eq([422, " "])
    end
  end

  describe "a controller whose page is its parent's" do
    it "answers the errors", :aggregate_failures do
      post "/page-render/inherited_posts", { post: { title: "" } }, json
      expect([last_response.status, body]).to eq([422, { "errors" => blank }])
    end
  end

  describe "a controller with ruact_pages for another action" do
    it "answers the errors to a function call, and Rails' HTML to a page request", :aggregate_failures do
      post "/page-render/index_page_posts", {}, json
      expect([last_response.status, body]).to eq([422, { "errors" => blank }])
      post "/page-render/index_page_posts", {}, "HTTP_ACCEPT" => "text/html"
      expect([last_response.status, last_response.media_type, last_response.body])
        .to eq([422, "text/html", "<p>plain form</p>\n"])
    end
  end

  describe "the development log" do
    it "names the template of an answer after ruact_errors, and does not warn", :aggregate_failures do
      allow(Rails.logger).to receive(:info)
      allow(Rails.logger).to receive(:warn)
      allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("development"))
      post "/page-render/server_only_posts/create_registered_post", {}, json
      expect([last_response.status, body]).to eq([422, { "errors" => blank }])
      expect(Rails.logger).not_to have_received(:warn)
      expect(Rails.logger).to have_received(:info).with(
        "[ruact] ServerPageRenderSpecSupport::ServerOnlyPostsController#create_registered_post — " \
        "Accept: application/json + POST " \
        "→ function-call JSON (no JSON template for server_page_render_spec_support/server_only_posts/new)"
      )
    end

    it "names the render the errors answered" do
      allow(Rails.logger).to receive(:info)
      allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("development"))
      post "/page-render/server_only_posts", { post: { title: "" } }, json
      expect(Rails.logger).to have_received(:info).with(
        "[ruact] ServerPageRenderSpecSupport::ServerOnlyPostsController#create — Accept: application/json + POST " \
        "→ function-call JSON (no JSON template for server_page_render_spec_support/server_only_posts/new: " \
        "errors of @post)"
      )
    end
  end
end
