# frozen_string_literal: true

# Issue #150 — a failed save reaches the form with no `ruact_errors` call. A
# server function's action that ends without rendering answers the errors of
# the records its instance variables hold, in the shape `ruact_errors` sends:
#
#   def create
#     @post = Post.new(post_params)
#     redirect_to @post if @post.save
#   end
#
#   def update # @post set by a before_action
#     redirect_to @post if @post.update(post_params)
#   end
#
# Pinned here, against a real database (in-memory SQLite) and the routes of a
# booted app:
#
#   - the errors of a record the action assigned, and of a callback's record
#     the action invalidated or validated again, but not of a callback's
#     record whose errors the action did not touch;
#   - never a hidden ivar (`server_function_hidden_ivars`, `_`-prefixed), never
#     an object whose `errors` is not an `ActiveModel::Errors`, and nothing
#     raises on a frozen object, a delegator, a BasicObject or a message that
#     cannot be built;
#   - several records merge by attribute; none with errors → today's answer;
#   - a `ruact_errors` call wins, `ruact_errors(nil)` sends none; an explicit
#     render, head or redirect answers as before;
#   - the invalid record is left out of the JSON (strict or not) unless it
#     declares `ruact_props`; reading leaves a record without errors as it was;
#   - a page reading `ruact_errors` after a plain `render :new` gets them.

require "action_controller/railtie"
require "action_view/railtie"

require "spec_helper"
require "rack/test"
require "delegate"
require "active_model"
require "active_record"

require "ruact/controller"
require "ruact/server"

require_relative "controller_request_spec" unless defined?(ControllerRequestSpecSupport)

module ServerAutomaticErrorsSpecSupport
  def self.connect!
    @opened = !ActiveRecord::Base.connected?
    ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: ":memory:") if @opened
    connection = ActiveRecord::Base.connection
    connection.create_table(:auto_posts, force: true) do |t|
      t.string :title
      t.string :body
      t.string :secret
    end
    connection.create_table(:auto_users, force: true) { |t| t.string :name }
  end

  def self.disconnect!
    if ActiveRecord::Base.connected?
      %i[auto_posts auto_users].each { |table| ActiveRecord::Base.connection.drop_table(table, if_exists: true) }
    end
    ActiveRecord::Base.remove_connection if @opened
  end

  class AutoPost < ActiveRecord::Base
    self.table_name = "auto_posts"
    validates :title, length: { minimum: 5 }
    validates :body, presence: true
  end

  # The same table, with the props it may send.
  class PropsPost < ActiveRecord::Base
    include Ruact::Serializable

    self.table_name = "auto_posts"
    validates :title, length: { minimum: 5 }
    ruact_props :id, :title
  end

  class AutoUser < ActiveRecord::Base
    self.table_name = "auto_users"
    validates :name, presence: true
  end

  # A form object, without a database.
  class Signup
    include ActiveModel::Model

    attr_accessor :email

    validates :email, presence: true
  end

  # Serializable, with no props declared: it would send `{}`.
  class NoPropsPost < ActiveRecord::Base
    include Ruact::Serializable

    self.table_name = "auto_posts"
    validates :title, length: { minimum: 5 }
  end

  # Another model with a title, and another message for it.
  class Titled
    include ActiveModel::Model

    attr_accessor :title

    validates :title, presence: true
  end

  # A form whose `errors` is its inner record's.
  class DelegatingForm
    include ActiveModel::Validations

    def initialize(record)
      @record = record
    end

    def errors = @record.errors
  end

  # A model whose `errors` is something else: a Hash of messages.
  class OwnErrors
    include ActiveModel::Validations

    def errors = { "title" => ["not an ActiveModel::Errors"] }
  end

  # What asked a non-model for its `errors`.
  CALLS = [] # rubocop:disable Style/MutableConstant

  # Not a model, with an `errors` ruact must not call.
  class ServiceResult
    def errors
      CALLS << :errors
      ActiveModel::Errors.new(self).tap { |errors| errors.add(:base, "from a service") }
    end
  end

  # A model whose `errors` raises.
  class RaisingErrors
    include ActiveModel::Validations

    def errors = raise("broken")
  end

  module Params
    private

    def post_params
      params.require(:post).permit(:title, :body)
    end
  end

  class AutoPostsController < ActionController::Base
    include Ruact::Server
    include Params

    before_action :set_post, only: %i[update update_reassigned]
    # A callback that leaves its record with errors before the action runs.
    before_action :set_checked_post,
                  only: %i[update_checked update_checked_again update_checked_added update_checked_replaced
                           update_checked_reloaded update_checked_other]

    def create
      @post = AutoPost.new(post_params)
      redirect_to "/auto/posts/#{@post.id}" if @post.save
    end

    def update
      redirect_to "/auto/posts/#{@post.id}" if @post.update(post_params)
    end

    # A record of the same row, not the callback's object: the action's.
    def update_reassigned
      @post = AutoPost.find(params[:id])
      redirect_to "/auto/posts/#{@post.id}" if @post.update(post_params)
    end

    def update_checked
      @note = "checked"
    end

    def update_checked_again
      @post.validate
      nil
    end

    def update_checked_added
      @post.errors.add(:base, "Locked")
      nil
    end

    # Another record the action failed to save, next to the callback's.
    def update_checked_other
      @other = AutoPost.new(title: "Long title", body: "")
      @other.save
    end

    # Another load of the callback's row: `==` to it, not the same object.
    def update_checked_reloaded
      @post = AutoPost.find(params[:id])
      @post.update(body: "")
    end

    def update_checked_replaced
      @post = AutoPost.new(title: "No", body: "").tap(&:valid?)
    end

    # Records ruact never reports.
    def create_hidden
      @current_user = AutoUser.new.tap(&:valid?)
      @_draft = AutoPost.new.tap(&:valid?)
      @note = "hidden"
    end

    def create_not_models
      @own = OwnErrors.new
      @result = ServiceResult.new
      @data = { errors: { title: ["a hash"] } }
      @note = "not models"
    end

    def create_several
      @post = AutoPost.new(title: "No", body: "")
      @copy = AutoPost.new(title: "No", body: "Body")
      @user = AutoUser.new
      @same = @post
      [@post, @copy, @user].each(&:valid?)
    end

    def create_union
      @post = AutoPost.new(title: "No", body: "Body").tap(&:valid?)
      @titled = Titled.new.tap(&:valid?)
    end

    # Messages ActiveModel cannot build: no `coupon_code` reader, no `count`.
    def create_unbuildable
      @post = AutoPost.new(title: "Long title", body: "Body")
      @post.errors.add(:coupon_code, :invalid)
      @post.errors.add(:title, :greater_than)
      @post.errors.add(:body, :blank)
      nil
    end

    def create_no_props
      @post = NoPropsPost.new(title: "No").tap(&:valid?)
    end

    # Never validated: reading must not give it an `@errors`.
    def create_untouched_form
      @signup = Signup.new
    end

    def create_delegating
      @form = DelegatingForm.new(AutoPost.new(title: "No", body: "Body").tap(&:valid?))
    end

    def create_account
      @account = AutoUser.new.tap(&:valid?)
      @note = "account"
    end

    def create_valid
      @post = AutoPost.new(title: "Valid title", body: "Body").tap(&:valid?)
    end

    def empty_action; end

    def create_count
      @count = 1
    end

    def create_registered
      @post = AutoPost.new(title: "No", body: "Body")
      @post.valid?
      other = Signup.new
      other.valid?
      ruact_errors(other)
    end

    def create_registered_nil
      @post = AutoPost.new(title: "No", body: "Body")
      @post.valid?
      ruact_errors(nil)
    end

    def create_rendered
      @post = AutoPost.new(title: "No", body: "Body")
      @post.valid?
      render json: { ok: false }
    end

    def create_headed
      @post = AutoPost.new(title: "No", body: "Body")
      @post.valid?
      head :unprocessable_entity
    end

    def create_redirected
      @post = AutoPost.new(title: "No", body: "Body")
      @post.valid?
      redirect_to "/auto/page/new"
    end

    def create_props
      @post = PropsPost.new(title: "No").tap(&:valid?)
    end

    def create_form_object
      @signup = Signup.new.tap(&:valid?)
    end

    # What no record answer must break on.
    def create_odd
      @frozen = Signup.new.freeze
      @raising = RaisingErrors.new
      @decorated = SimpleDelegator.new(AutoPost.new.tap(&:valid?))
      @post = AutoPost.new(title: "No", body: "Body").tap(&:valid?)
    end

    # The reader inside an action, with nothing registered.
    def create_read
      post = AutoPost.new(title: "No", body: "Body")
      @post = post
      post.valid?
      render json: { read: ruact_errors }
    end

    private

    def set_post
      @post = AutoPost.find(params[:id])
    end

    def set_checked_post
      @post = AutoPost.find(params[:id])
      @post.title = ""
      @post.validate
      nil
    end
  end

  class OddCallbacksController < ActionController::Base
    include Ruact::Server
    include Params

    before_action do
      @probe = BasicObject.new
      @decorated = SimpleDelegator.new(AutoPost.new.tap(&:valid?))
      @frozen = Signup.new.freeze
    end

    def create
      @post = AutoPost.new(post_params)
      @post.save
    end
  end

  class AutoApiPostsController < ActionController::API
    include Ruact::Server
    include Params

    def create
      @post = AutoPost.new(post_params)
      redirect_to "/auto/posts/#{@post.id}" if @post.save
    end
  end

  # A page form: the plain Rails idiom, the view reading `ruact_errors`.
  class AutoPageController < ActionController::Base
    include Ruact::Controller
    include Ruact::Server
    include Params

    def new
      @post = AutoPost.new
    end

    def create
      @current_user = AutoUser.new.tap(&:valid?)
      @post = AutoPost.new(post_params)
      if @post.save
        redirect_to "/auto/posts/#{@post.id}"
      else
        render :new, status: :unprocessable_entity
      end
    end

    def create_registered
      @post = AutoPost.new(post_params)
      @post.valid?
      ruact_errors(nil)
      render :new, status: :unprocessable_entity
    end

    def unbuildable
      @post = AutoPost.new(title: "Long title", body: "Body")
      @post.errors.add(:coupon_code, :invalid)
      render :new, status: :unprocessable_entity
    end

    def create_account
      @account = AutoUser.new.tap(&:valid?)
      @post = AutoPost.new(post_params).tap(&:valid?)
      render :new, status: :unprocessable_entity
    end
  end

  # A page controller without Ruact::Server.
  class AutoPageOnlyController < ActionController::Base
    include Ruact::Controller
    include Params

    def create
      @post = AutoPost.new(post_params)
      render :new, status: :unprocessable_entity unless @post.save
    end
  end
end

%w[auto_page auto_page_only].each do |page|
  ControllerRequestSpecSupport.write_view(
    "server_automatic_errors_spec_support/#{page}", "new", <<~ERB
      <div>
        <DemoButton label={"auto-page"} errors={ruact_errors} />
      </div>
    ERB
  )
end

if defined?(ControllerRequestSpecSupport) &&
   !ControllerRequestSpecSupport.instance_variable_get(:@__ruact_automatic_errors_routes_appended)
  ControllerRequestSpecSupport.instance_variable_set(:@__ruact_automatic_errors_routes_appended, true)
  ControllerRequestSpecSupport.app_class.routes.append do
    scope module: "server_automatic_errors_spec_support" do
      post  "/auto/posts", to: "auto_posts#create"
      patch "/auto/posts/:id", to: "auto_posts#update"
      %w[update_reassigned update_checked update_checked_again update_checked_added update_checked_replaced
         update_checked_reloaded update_checked_other].each do |action|
        patch "/auto/posts/:id/#{action}", to: "auto_posts##{action}"
      end
      %w[create_hidden create_not_models create_several create_valid empty_action create_count
         create_registered create_registered_nil create_rendered create_headed create_redirected
         create_props create_form_object create_odd create_read create_union create_unbuildable
         create_no_props create_untouched_form create_delegating create_account].each do |action|
        post "/auto/posts/#{action}", to: "auto_posts##{action}"
      end
      post "/auto/odd", to: "odd_callbacks#create"
      post "/auto/api/posts", to: "auto_api_posts#create"
      get  "/auto/page/new", to: "auto_page#new"
      post "/auto/page", to: "auto_page#create"
      post "/auto/page/registered", to: "auto_page#create_registered"
      post "/auto/page/account", to: "auto_page#create_account"
      post "/auto/page/unbuildable", to: "auto_page#unbuildable"
      post "/auto/page_only", to: "auto_page_only#create"
    end
  end
end

RSpec.describe "Issue #150: validation errors without a ruact_errors call", :automatic_errors do
  include Rack::Test::Methods

  let(:support) { ServerAutomaticErrorsSpecSupport }
  let(:app) { ControllerRequestSpecSupport.app_class.instance }
  let(:json) { { "HTTP_ACCEPT" => "application/json" } }
  let(:flight) { { "HTTP_ACCEPT" => "text/x-component" } }
  let(:saved) { support::AutoPost.create!(title: "Saved title", body: "Body", secret: "s3cret") }
  let(:title_message) { "Title is too short (minimum is 5 characters)" }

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

  describe "a record the action assigned" do
    it "answers its errors by attribute, as ruact_errors would, and saves nothing", :aggregate_failures do
      post "/auto/posts", { post: { title: "Hi", body: "" } }, json
      expect(last_response.status).to eq(200)
      expect(body).to eq("errors" => { "title" => [title_message], "body" => ["Body can't be blank"] })
      expect(support::AutoPost.count).to eq(0)
    end

    it "redirects as before when the save succeeds" do
      post "/auto/posts", { post: { title: "Long title", body: "Body" } }, json
      expect(body).to eq("$redirect" => "/auto/posts/#{support::AutoPost.last.id}")
    end

    it "answers an ActiveModel form object's errors" do
      post "/auto/posts/create_form_object", {}, json
      expect(body).to eq("errors" => { "email" => ["Email can't be blank"] })
    end

    it "answers them from an ActionController::API controller" do
      post "/auto/api/posts", { post: { title: "Hi", body: "Body" } }, json
      expect(body).to eq("errors" => { "title" => [title_message] })
    end
  end

  describe "a record a before_action set" do
    it "answers the errors the action gave it, without its columns", :aggregate_failures do
      patch "/auto/posts/#{saved.id}", { post: { title: "Hi" } }, json
      expect(last_response.status).to eq(200)
      expect(body).to eq("errors" => { "title" => [title_message] })
      expect(saved.reload.title).to eq("Saved title")
    end

    it "redirects when the update succeeds" do
      patch "/auto/posts/#{saved.id}", { post: { title: "New title" } }, json
      expect(body).to eq("$redirect" => "/auto/posts/#{saved.id}")
    end

    it "answers the errors of another load of the same row the action assigned" do
      patch "/auto/posts/#{saved.id}/update_reassigned", { post: { title: "Hi" } }, json
      expect(body).to eq("errors" => { "title" => [title_message] })
    end
  end

  describe "a callback's record that already had errors" do
    it "does not send them when the action leaves it alone" do
      patch "/auto/posts/#{saved.id}/update_checked", {}, json
      expect(body).to eq("note" => "checked")
    end

    it "sends them when the action validates it again, so a failed update keeps the input",
       :aggregate_failures do
      patch "/auto/posts/#{saved.id}/update_checked_again", {}, json
      expect(last_response.status).to eq(200)
      expect(body).to eq("errors" => { "title" => [title_message] })
    end

    it "sends them all when the action adds one" do
      patch "/auto/posts/#{saved.id}/update_checked_added", {}, json
      expect(body).to eq("errors" => { "title" => [title_message], "base" => ["Locked"] })
    end

    it "sends only the messages of the record the action failed to save next to it" do
      patch "/auto/posts/#{saved.id}/update_checked_other", {}, json
      expect(body).to eq("errors" => { "body" => ["Body can't be blank"] })
    end

    it "sends the errors of another load of the row the action assigned in its place" do
      patch "/auto/posts/#{saved.id}/update_checked_reloaded", {}, json
      expect(body).to eq("errors" => { "body" => ["Body can't be blank"] })
    end

    it "sends the errors of a new record the action assigned in its place" do
      patch "/auto/posts/#{saved.id}/update_checked_replaced", {}, json
      expect(body).to eq("errors" => { "title" => [title_message], "body" => ["Body can't be blank"] })
    end
  end

  describe "what is never reported" do
    it "leaves out a hidden ivar's record and a _-prefixed one" do
      post "/auto/posts/create_hidden", {}, json
      expect(body).to eq("note" => "hidden")
    end

    it "leaves out an object whose errors is not an ActiveModel::Errors, without calling a non-model's",
       :aggregate_failures do
      support::CALLS.clear
      post "/auto/posts/create_not_models", {}, json
      expect(body).not_to have_key("errors")
      expect(support::CALLS).to be_empty
    end

    it "does not raise on a frozen form object, an errors that raises or a delegator", :aggregate_failures do
      post "/auto/posts/create_odd", {}, json
      expect(last_response.status).to eq(200)
      expect(body.fetch("errors")).to eq("title" => [title_message])
      expect(body).not_to have_key("post")
    end

    it "leaves out a record held by a name added to server_function_hidden_ivars" do
      Ruact.configure { |c| c.server_function_hidden_ivars += ["account"] }
      post "/auto/posts/create_account", {}, json
      expect(body).to eq("note" => "account")
    end

    it "does not raise on a callback's BasicObject, delegator or frozen object" do
      post "/auto/odd", { post: { title: "Hi", body: "Body" } }, json
      expect(body).to eq("errors" => { "title" => [title_message] })
    end
  end

  describe "a message that cannot be built" do
    before { allow(Rails.logger).to receive(:warn) }

    it "sends the save as failed, the field as invalid, and warns", :aggregate_failures do
      post "/auto/posts/create_unbuildable", {}, json
      expect(last_response.status).to eq(200)
      expect(body).to eq(
        "errors" => { "coupon_code" => ["Coupon code is invalid"], "title" => ["Title is invalid"],
                      "body" => ["Body can't be blank"] }
      )
      expect(Rails.logger).to have_received(:warn)
        .with(/\A\[ruact\] ServerAutomaticErrorsSpecSupport::AutoPost#coupon_code: .*NoMethodError/)
      expect(Rails.logger).to have_received(:warn)
        .with(/\A\[ruact\] ServerAutomaticErrorsSpecSupport::AutoPost#title: .*MissingInterpolationArgument/)
    end
  end

  describe "a message that cannot be built, on a page" do
    before { allow(Rails.logger).to receive(:warn) }

    it "renders the fallback and warns", :aggregate_failures do
      post "/auto/page/unbuildable", {}, "HTTP_ACCEPT" => "text/x-component"
      expect(last_response.body).to include("Coupon code is invalid")
      expect(Rails.logger).to have_received(:warn).with(/\A\[ruact\] .*#coupon_code: /)
    end
  end

  describe "a record ruact reads" do
    it "is left as it was when it has no errors" do
      post "/auto/posts/create_untouched_form", {}, json
      expect(body).to eq("signup" => {})
    end

    it "is asked when its errors is its own method" do
      post "/auto/posts/create_delegating", {}, json
      expect(body).to eq("errors" => { "title" => [title_message] })
    end
  end

  describe "several records" do
    it "joins the messages two records have on one attribute" do
      post "/auto/posts/create_union", {}, json
      expect(body).to eq("errors" => { "title" => [title_message, "Title can't be blank"] })
    end

    it "merges their messages by attribute, each record once", :aggregate_failures do
      post "/auto/posts/create_several", {}, json
      expect(body.keys).to eq(["errors"])
      expect(body["errors"]).to eq(
        "title" => [title_message], "body" => ["Body can't be blank"], "name" => ["Name can't be blank"]
      )
    end
  end

  describe "no record with errors" do
    it "answers 204 for an empty action" do
      post "/auto/posts/empty_action", {}, json
      expect(last_response.status).to eq(204)
    end

    it "answers the ivars, with no errors key" do
      post "/auto/posts/create_count", {}, json
      expect(body).to eq("count" => 1)
    end

    it "serializes a valid record as before" do
      post "/auto/posts/create_valid", {}, json
      expect(body).to eq("post" => { "id" => nil, "title" => "Valid title", "body" => "Body", "secret" => nil })
    end
  end

  describe "a ruact_errors call" do
    it "sends only what was registered" do
      post "/auto/posts/create_registered", {}, json
      expect(body).to eq("errors" => { "email" => ["Email can't be blank"] })
    end

    it "sends none for ruact_errors(nil)" do
      post "/auto/posts/create_registered_nil", {}, json
      expect(body).to eq("errors" => {})
    end
  end

  describe "an explicit answer" do
    it "renders what the action rendered" do
      post "/auto/posts/create_rendered", {}, json
      expect(body).to eq("ok" => false)
    end

    it "heads as the action headed", :aggregate_failures do
      post "/auto/posts/create_headed", {}, json
      expect(last_response.status).to eq(422)
      expect(last_response.body).to be_empty
    end

    it "redirects without carrying the record's errors", :aggregate_failures do
      post "/auto/posts/create_redirected", {}, json
      expect(body).to eq("$redirect" => "/auto/page/new")

      get "/auto/page/new", {}, flight
      expect(last_response.body).not_to include(title_message)
    end
  end

  describe "the invalid record in the JSON" do
    it "is left out under strict_serialization, which would fail on it", :aggregate_failures do
      strict!
      post "/auto/posts", { post: { title: "Hi", body: "Body" } }, json
      expect(last_response.status).to eq(200)
      expect(body).to eq("errors" => { "title" => [title_message] })
    end

    it "is left out when ruact_errors registered something else" do
      strict!
      post "/auto/posts/create_registered", {}, json
      expect(body).to eq("errors" => { "email" => ["Email can't be blank"] })
    end

    it "keeps its ruact_props when it declares them" do
      post "/auto/posts/create_props", {}, json
      expect(body).to eq("post" => { "id" => nil, "title" => "No" }, "errors" => { "title" => [title_message] })
    end

    it "is left out when it is Serializable and declares no props" do
      post "/auto/posts/create_no_props", {}, json
      expect(body).to eq("errors" => { "title" => [title_message] })
    end
  end

  describe "a page form" do
    it "gives the view the errors of the records assigned for it", :aggregate_failures do
      post "/auto/page", { post: { title: "Hi", body: "Body" } }, flight
      expect(last_response.status).to eq(422)
      expect(last_response.body).to include(title_message)
      expect(last_response.body).not_to include("Name can't be blank")
    end

    it "leaves out a record held by a name added to server_function_hidden_ivars", :aggregate_failures do
      Ruact.configure { |c| c.server_function_hidden_ivars += ["account"] }
      post "/auto/page/account", { post: { title: "Hi", body: "Body" } }, flight
      expect(last_response.body).to include(title_message)
      expect(last_response.body).not_to include("Name can't be blank")
    end

    it "gives the view the errors on a controller with Ruact::Controller only", :aggregate_failures do
      post "/auto/page_only", { post: { title: "Hi", body: "Body" } }, flight
      expect(last_response.status).to eq(422)
      expect(last_response.body).to include(title_message)
    end

    it "gives the view what was registered when the action called ruact_errors" do
      post "/auto/page/registered", { post: { title: "Hi", body: "Body" } }, flight
      expect(last_response.body).not_to include(title_message)
    end

    it "gives a first visit none" do
      get "/auto/page/new", {}, flight
      expect(last_response.body).to include('"errors":{}')
    end

    it "reads the records' errors inside a function call too" do
      post "/auto/posts/create_read", {}, json
      expect(body).to eq("read" => { "title" => [title_message] })
    end
  end

  describe "the development log" do
    before { allow(Rails.logger).to receive(:info) }

    it "names the ivars the errors came from" do
      allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("development"))
      post "/auto/posts/create_several", {}, json
      expect(Rails.logger).to have_received(:info).with(
        "[ruact] ServerAutomaticErrorsSpecSupport::AutoPostsController#create_several — " \
        "Accept: application/json + POST → function-call JSON (errors of @post, @copy, @user, @same)"
      )
    end
  end
end
