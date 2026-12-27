# frozen_string_literal: true

# Issue #149 — live validation. A controller declares `ruact_live_validation`
# and `<Form liveValidation>` asks it about the fields the user changed. A
# validation request is marked by the `Ruact-Live-Validation: 1` header AND the
# `_ruact_live_validation[]` body field. Pinned here, against a real database
# (in-memory SQLite) and the routes of a booted app:
#
#   - the action of a Ruact::Server controller never runs for a validation
#     request: declared or not, an action the declaration does not cover, a
#     request carrying only one half of the marker, and a failure inside the
#     validation path (no params method, a raising block, ParameterMissing,
#     the configuration error of an edit with no record);
#   - nothing is written: a has_many id assignment on a saved record, a
#     before_validation that writes and a block that saves are rolled back,
#     inside an app's own transaction too;
#   - before_action callbacks run (a halting one stops the request), and so do
#     after_action callbacks;
#   - input names map to attributes, only the changed fields' messages come
#     back, and `base` never does.

require "action_controller/railtie"
require "action_view/railtie"

require "spec_helper"
require "rack/test"
require "active_model"
require "active_record"

require "ruact/server"

require_relative "controller_request_spec" unless defined?(ControllerRequestSpecSupport)

module ServerLiveValidationSpecSupport
  # What the actions did: an action that runs records itself here.
  RAN = [] # rubocop:disable Style/MutableConstant
  # What the after_action callbacks saw.
  AFTER = [] # rubocop:disable Style/MutableConstant

  # Opens an in-memory database unless one is already connected, and makes
  # the tables; {.disconnect!} undoes only what this opened.
  def self.connect!
    @opened = !ActiveRecord::Base.connected?
    ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: ":memory:") if @opened
    create_tables!
  end

  def self.disconnect!
    drop_tables! if ActiveRecord::Base.connected?
    ActiveRecord::Base.remove_connection if @opened
  end

  def self.create_tables!
    connection = ActiveRecord::Base.connection
    connection.create_table(:live_authors, force: true) { |t| t.string :name }
    connection.create_table(:live_posts, force: true) do |t|
      t.string :title
      t.string :body
      t.integer :live_author_id
    end
    connection.create_table(:live_tags, force: true) { |t| t.string :name }
    connection.create_table(:live_post_tags, force: true) do |t|
      t.integer :live_post_id
      t.integer :live_tag_id
    end
    connection.create_table(:live_audits, force: true) { |t| t.string :note }
  end

  def self.drop_tables!
    connection = ActiveRecord::Base.connection
    %i[live_authors live_posts live_tags live_post_tags live_audits].each do |table|
      connection.drop_table(table, if_exists: true)
    end
  end

  class LiveAudit < ActiveRecord::Base
    self.table_name = "live_audits"
  end

  class LiveAuthor < ActiveRecord::Base
    self.table_name = "live_authors"
  end

  class LiveTag < ActiveRecord::Base
    self.table_name = "live_tags"
  end

  class LivePostTag < ActiveRecord::Base
    self.table_name = "live_post_tags"
    belongs_to :live_post, class_name: "ServerLiveValidationSpecSupport::LivePost"
    belongs_to :live_tag, class_name: "ServerLiveValidationSpecSupport::LiveTag"
  end

  class LivePost < ActiveRecord::Base
    self.table_name = "live_posts"
    belongs_to :live_author, class_name: "ServerLiveValidationSpecSupport::LiveAuthor", optional: false
    has_many :live_post_tags, class_name: "ServerLiveValidationSpecSupport::LivePostTag", dependent: :delete_all
    has_many :live_tags, through: :live_post_tags, class_name: "ServerLiveValidationSpecSupport::LiveTag"

    validates :title, length: { minimum: 5 }, uniqueness: true
    validates :body, presence: true
    validate { errors.add(:base, "is not allowed today") if title == "no base" }
    validate { errors.add(:live_tags, "are too many") if live_tag_ids.size > 2 }
    before_validation { LiveAudit.create!(note: "validated #{title}") if title == "audit me" }
  end

  # An ActiveModel form object: no table at all.
  class Signup
    include ActiveModel::Model
    include ActiveModel::Attributes

    attribute :email, :string
    validates :email, format: { with: /@/ }
  end

  # The convention: LivePost and live_post_params.
  class LivePostsController < ActionController::Base
    include Ruact::Server

    before_action :set_live_post, only: %i[update destroy publish]
    before_action :login_wall, if: -> { request.headers["X-Login"] == "redirect" }
    before_action :refuse, if: -> { request.headers["X-Login"] == "halt" }
    after_action { AFTER << action_name }
    ruact_live_validation

    def create
      RAN << :create
      post = LivePost.new(live_post_params)
      post.save ? head(:created) : ruact_errors(post)
    end

    def update
      RAN << :update
      @live_post.update!(live_post_params)
      head :no_content
    end

    def destroy
      RAN << :destroy
      @live_post.destroy!
      head :no_content
    end

    def publish
      RAN << :publish
      @live_post.update!(title: "Published #{@live_post.title}")
      head :no_content
    end

    private

    def set_live_post
      @live_post = LivePost.find(params[:id])
    end

    def login_wall
      redirect_to "/login"
    end

    def refuse
      head :unauthorized
    end

    def live_post_params
      params.require(:live_post).permit(:title, :body, :live_author_id, live_tag_ids: [])
    end
  end

  # Ruact::Server without the declaration.
  class UndeclaredPostsController < ActionController::Base
    include Ruact::Server

    def create
      RAN << :undeclared_create
      LivePost.create!(title: params.dig(:live_post, :title), body: "b", live_author_id: LiveAuthor.first&.id)
      head :created
    end
  end

  # The block form. `params[:mode]` picks what the block does.
  class BlockPostsController < ActionController::Base
    include Ruact::Server

    ruact_live_validation do
      case params[:mode]
      when "save" then LivePost.create!(live_post_params)
      when "raise" then raise ArgumentError, "the block failed"
      when "nil" then nil
      when "params"
        raise "the marker is still in params" if params.key?(:_ruact_live_validation)

        LivePost.new(live_post_params)
      when "signup" then Signup.new(email: params[:email])
      else LivePost.new(live_post_params)
      end
    end

    def create
      RAN << :block_create
      head :created
    end

    private

    def live_post_params
      params.require(:live_post).permit(:title, :body, :live_author_id)
    end
  end

  # The convention with no record set on an edit, and no params method.
  class BarePostsController < ActionController::Base
    include Ruact::Server

    ruact_live_validation

    def create
      RAN << :bare_create
      head :created
    end

    def update
      RAN << :bare_update
      head :no_content
    end
  end

  # An app that wraps every action in a transaction of its own.
  class WrappedPostsController < ActionController::Base
    include Ruact::Server

    around_action { |_controller, action| ActiveRecord::Base.transaction(&action) }
    before_action { @live_post = LivePost.find(params[:id]) if params[:id] }
    ruact_live_validation { @live_post.tap { |post| post.assign_attributes(live_post_params) } }

    def update
      RAN << :wrapped_update
      head :no_content
    end

    private

    def live_post_params
      params.require(:live_post).permit(live_tag_ids: [])
    end
  end
end

if defined?(ControllerRequestSpecSupport) &&
   !ControllerRequestSpecSupport.instance_variable_get(:@__ruact_live_validation_routes_appended)
  ControllerRequestSpecSupport.instance_variable_set(:@__ruact_live_validation_routes_appended, true)
  ControllerRequestSpecSupport.app_class.routes.append do
    scope module: "server_live_validation_spec_support" do
      post   "/live/posts",             to: "live_posts#create"
      patch  "/live/posts/:id",         to: "live_posts#update"
      delete "/live/posts/:id",         to: "live_posts#destroy"
      post   "/live/posts/:id/publish", to: "live_posts#publish"
      get    "/live/posts/:id/publish", to: "live_posts#publish"
      post   "/live/undeclared",        to: "undeclared_posts#create"
      post   "/live/block",             to: "block_posts#create"
      post   "/live/bare",              to: "bare_posts#create"
      patch  "/live/bare/:id",          to: "bare_posts#update"
      patch  "/live/wrapped/:id",       to: "wrapped_posts#update"
    end
  end
end

RSpec.describe "Issue #149: live validation on Ruact::Server", :live_validation do
  include Rack::Test::Methods

  let(:support) { ServerLiveValidationSpecSupport }
  let(:app) { ControllerRequestSpecSupport.app_class.instance }
  let(:json) { { "HTTP_ACCEPT" => "application/json" } }
  let(:live) { json.merge("HTTP_RUACT_LIVE_VALIDATION" => "1") }
  let(:author) { support::LiveAuthor.create!(name: "Ann") }
  let(:tags) { %w[one two three].map { |name| support::LiveTag.create!(name: name) } }
  let(:saved) do
    support::LivePost.create!(title: "Saved title", body: "Body", live_author: author,
                              live_tag_ids: [tags[0].id])
  end

  before do
    Rails.logger = Logger.new(IO::NULL)
    ControllerRequestSpecSupport.boot!
    support.connect!
    support::RAN.clear
    support::AFTER.clear
  end

  after { support.disconnect! }

  def body
    JSON.parse(last_response.body)
  end

  def rows
    {
      posts: support::LivePost.count,
      joins: support::LivePostTag.count,
      audits: support::LiveAudit.count,
      tags: support::LivePostTag.order(:id).pluck(:live_post_id, :live_tag_id),
      titles: support::LivePost.order(:id).pluck(:title)
    }
  end

  describe "a field the user changed" do
    it "answers its messages and runs no action" do
      before = rows
      post "/live/posts", { live_post: { title: "Hi", body: "" }, _ruact_live_validation: ["live_post[title]"] }, live
      expect(last_response.status).to eq(200)
      expect(body).to eq(
        "errors" => { "title" => ["Title is too short (minimum is 5 characters)"] },
        "validated" => ["title"]
      )
      expect(support::RAN).to be_empty
      expect(rows).to eq(before)
    end

    it "answers no messages for it once it is valid" do
      post "/live/posts", { live_post: { title: "Long enough" }, _ruact_live_validation: ["live_post[title]"] }, live
      expect(body).to eq("errors" => {}, "validated" => ["title"])
    end

    it "leaves out the messages of a field the user did not change (the blank body)" do
      post "/live/posts", { live_post: { title: "Hi", body: "" }, _ruact_live_validation: ["live_post[title]"] }, live
      expect(body["errors"]).not_to have_key("body")
    end

    it "answers for every changed field it names" do
      post "/live/posts",
           { live_post: { title: "Hi", body: "" }, _ruact_live_validation: ["live_post[title]", "live_post[body]"] },
           live
      expect(body["errors"].keys).to contain_exactly("title", "body")
      expect(body["validated"]).to eq(%w[title body])
    end

    it "accepts a single name sent as a plain field" do
      post "/live/posts", { live_post: { title: "Hi" }, _ruact_live_validation: "live_post[title]" }, live
      expect(body["validated"]).to eq(["title"])
    end
  end

  describe "input names" do
    it "maps a plain name to its attribute" do
      post "/live/block", { title: "x", live_post: { title: "Hi" }, _ruact_live_validation: ["title"] }, live
      expect(body["errors"].keys).to eq(["title"])
    end

    it "shows the association's messages for its id field" do
      post "/live/posts",
           { live_post: { title: "Hello", live_author_id: "" }, _ruact_live_validation: ["live_post[live_author_id]"] },
           live
      expect(body["validated"]).to eq(%w[live_author_id live_author])
      expect(body["errors"]).to eq("live_author" => ["Live author must exist"])
    end

    it "shows the association's messages for an ids field" do
      post "/live/posts",
           { live_post: { title: "Hello", live_tag_ids: tags.map(&:id) },
             _ruact_live_validation: ["live_post[live_tag_ids][]"] },
           live
      expect(body["validated"]).to eq(%w[live_tag_ids live_tags])
      expect(body["errors"]).to eq("live_tags" => ["Live tags are too many"])
    end

    it "never answers base messages" do
      post "/live/posts", { live_post: { title: "no base" }, _ruact_live_validation: ["live_post[title]", "base"] },
           live
      expect(body["errors"]).not_to have_key("base")
      expect(body["validated"]).not_to include("base")
    end
  end

  describe "an edit" do
    it "assigns the params to the record set_post set, and leaves the join rows as they were" do
      saved
      before = rows
      patch "/live/posts/#{saved.id}",
            { live_post: { live_tag_ids: tags.map(&:id) }, _ruact_live_validation: ["live_post[live_tag_ids][]"] },
            live
      expect(last_response.status).to eq(200)
      expect(body["errors"]).to eq("live_tags" => ["Live tags are too many"])
      expect(rows).to eq(before)
      expect(saved.reload.live_tag_ids).to eq([tags[0].id])
      expect(support::RAN).to be_empty
    end

    it "accepts the record's own value for a uniqueness validation" do
      saved
      patch "/live/posts/#{saved.id}",
            { live_post: { title: "Saved title" }, _ruact_live_validation: ["live_post[title]"] }, live
      expect(body).to eq("errors" => {}, "validated" => ["title"])
    end

    it "rejects another record's value for a uniqueness validation" do
      saved
      post "/live/posts", { live_post: { title: "Saved title" }, _ruact_live_validation: ["live_post[title]"] }, live
      expect(body["errors"]).to eq("title" => ["Title has already been taken"])
    end

    it "rolls back the join rows inside an app's own transaction too" do
      saved
      before = rows
      patch "/live/wrapped/#{saved.id}",
            { live_post: { live_tag_ids: [tags[1].id] }, _ruact_live_validation: ["live_post[live_tag_ids][]"] }, live
      expect(body).to eq("errors" => {}, "validated" => %w[live_tag_ids live_tags])
      expect(rows).to eq(before)
      expect(support::RAN).to be_empty
    end

    it "raises a configuration error when no callback set the record, and finds none by id" do
      saved
      allow(support::LivePost).to receive(:find).and_call_original
      expect do
        patch "/live/bare/#{saved.id}", { live_post: { title: "Hi" }, _ruact_live_validation: ["live_post[title]"] },
              live
      end.to raise_error(Ruact::ConfigurationError, /no @bare_post.*before_action.*block/m)
      expect(support::LivePost).not_to have_received(:find)
      expect(support::RAN).to be_empty
    end
  end

  describe "nothing is written" do
    it "rolls back a before_validation that writes" do
      post "/live/posts", { live_post: { title: "audit me" }, _ruact_live_validation: ["live_post[title]"] }, live
      expect(last_response.status).to eq(200)
      expect(support::LiveAudit.count).to eq(0)
    end

    it "rolls back a block that saves, and validates what it returned" do
      post "/live/block",
           { mode: "save", live_post: { title: "Saved by the block", body: "b", live_author_id: author.id },
             _ruact_live_validation: ["live_post[title]"] },
           live
      expect(body).to eq("errors" => {}, "validated" => ["title"])
      expect(support::LivePost.count).to eq(0)
      expect(support::RAN).to be_empty
    end

    it "validates a record that is not Active Record" do
      post "/live/block", { mode: "signup", email: "nope", _ruact_live_validation: ["email"] }, live
      expect(body).to eq("errors" => { "email" => ["Email is invalid"] }, "validated" => ["email"])
    end

    it "validates without a transaction when Active Record has no connection" do
      handler = ActiveRecord::Base.connection_handler
      allow(handler).to receive(:connection_pool_list).and_return([])
      allow(ActiveRecord::Base).to receive(:connection_pool).and_raise(ActiveRecord::ConnectionNotEstablished)
      post "/live/block", { mode: "signup", email: "a@b", _ruact_live_validation: ["email"] }, live
      expect(body).to eq("errors" => {}, "validated" => ["email"])
      # The tables are dropped through the real connection afterwards.
      allow(handler).to receive(:connection_pool_list).and_call_original
      allow(ActiveRecord::Base).to receive(:connection_pool).and_call_original
    end

    it "takes the marker out of params before the block reads them" do
      post "/live/block",
           { mode: "params", live_post: { title: "Hello" }, _ruact_live_validation: ["live_post[title]"] }, live
      expect(last_response.status).to eq(200)
      expect(body["validated"]).to eq(["title"])
    end
  end

  describe "the action never runs" do
    it "answers 204 from a controller that did not declare live validation" do
      author
      before = rows
      post "/live/undeclared", { live_post: { title: "Hello" }, _ruact_live_validation: ["live_post[title]"] }, live
      expect(last_response.status).to eq(204)
      expect(support::RAN).to be_empty
      expect(rows).to eq(before)
    end

    it "answers 204 for an action the declaration does not cover (destroy, publish)" do
      saved
      before = rows
      delete "/live/posts/#{saved.id}", { _ruact_live_validation: ["live_post[title]"] }, live
      expect(last_response.status).to eq(204)
      post "/live/posts/#{saved.id}/publish", { _ruact_live_validation: ["live_post[title]"] }, live
      expect(last_response.status).to eq(204)
      expect(support::RAN).to be_empty
      expect(rows).to eq(before)
    end

    it "answers 400 to the header alone" do
      author
      before = rows
      post "/live/posts", { live_post: { title: "Hello world", body: "b", live_author_id: author.id } }, live
      expect(last_response.status).to eq(400)
      expect(support::RAN).to be_empty
      expect(rows).to eq(before)
    end

    it "answers 400 to the body field alone, so a lost header never saves" do
      author
      before = rows
      post "/live/posts",
           { live_post: { title: "Hello world", body: "b", live_author_id: author.id },
             _ruact_live_validation: ["live_post[title]"] },
           json
      expect(last_response.status).to eq(400)
      post "/live/undeclared", { live_post: { title: "Hello world" }, _ruact_live_validation: ["x"] }, {}
      expect(last_response.status).to eq(400)
      expect(support::RAN).to be_empty
      expect(rows).to eq(before)
    end

    it "answers 400 to the marker on a GET" do
      saved
      get "/live/posts/#{saved.id}/publish", { _ruact_live_validation: ["live_post[title]"] }, live
      expect(last_response.status).to eq(400)
      expect(support::RAN).to be_empty
    end

    it "answers 400 to a header value other than 1 and to a malformed list" do
      post "/live/posts", { _ruact_live_validation: ["live_post[title]"] },
           json.merge("HTTP_RUACT_LIVE_VALIDATION" => "0")
      expect(last_response.status).to eq(400)
      post "/live/posts", { _ruact_live_validation: { "a" => "b" } }, live
      expect(last_response.status).to eq(400)
      post "/live/posts", { _ruact_live_validation: Array.new(1001) { |i| "f#{i}" } }, live
      expect(last_response.status).to eq(400)
      expect(support::RAN).to be_empty
    end

    it "leaves a request with a body it cannot parse as it was, unless it carries the header" do
      post "/live/block", "{not json", json.merge("CONTENT_TYPE" => "application/json")
      expect(last_response.status).to eq(201)
      expect(support::RAN).to eq([:block_create])
      support::RAN.clear
      post "/live/block", "{not json", live.merge("CONTENT_TYPE" => "application/json")
      expect(last_response.status).to eq(400)
      expect(support::RAN).to be_empty
    end

    it "saves as always when the request carries no marker" do
      post "/live/posts", { live_post: { title: "Hello world", body: "b", live_author_id: author.id } }, json
      expect(last_response.status).to eq(201)
      expect(support::RAN).to eq([:create])
      expect(support::LivePost.count).to eq(1)
    end

    it "does not fall through to the action when the params method is missing" do
      expect do
        post "/live/bare", { bare_post: { title: "Hi" }, _ruact_live_validation: ["bare_post[title]"] }, live
      end.to raise_error(Ruact::ConfigurationError, /bare_post_params/)
      expect(support::RAN).to be_empty
    end

    it "does not fall through to the action when the block raises" do
      post "/live/block", { mode: "raise", _ruact_live_validation: ["title"] }, live
      expect(last_response.status).to eq(500)
      expect(body["_ruact_server_action_error"]).to be(true)
      expect(support::RAN).to be_empty
    end

    it "does not fall through to the action when the block returns no record" do
      expect do
        post "/live/block", { mode: "nil", _ruact_live_validation: ["title"] }, live
      end.to raise_error(Ruact::ConfigurationError, /returned nil/)
      expect(support::RAN).to be_empty
    end

    it "does not fall through to the action on ParameterMissing" do
      post "/live/posts", { title: "Hi", _ruact_live_validation: ["title"] }, live
      expect(last_response.status).to be >= 400
      expect(support::RAN).to be_empty
      expect(support::LivePost.count).to eq(0)
    end
  end

  describe "callbacks" do
    it "runs the before_action and after_action callbacks" do
      saved
      patch "/live/posts/#{saved.id}", { live_post: { title: "Hi" }, _ruact_live_validation: ["live_post[title]"] },
            live
      expect(last_response.status).to eq(200)
      expect(support::AFTER).to eq(["update"])
    end

    it "stops at a before_action that redirects, with no record written" do
      before = rows
      post "/live/posts", { live_post: { title: "Hello world" }, _ruact_live_validation: ["live_post[title]"] },
           live.merge("HTTP_X_LOGIN" => "redirect")
      expect(body).to eq("$redirect" => "/login")
      expect(support::RAN).to be_empty
      expect(rows).to eq(before)
    end

    it "stops at a before_action that halts" do
      post "/live/posts", { live_post: { title: "Hello world" }, _ruact_live_validation: ["live_post[title]"] },
           live.merge("HTTP_X_LOGIN" => "halt")
      expect(last_response.status).to eq(401)
      expect(support::RAN).to be_empty
    end
  end

  describe "the declaration" do
    it "is not available outside Ruact::Server" do
      expect(ActionController::Base).not_to respond_to(:ruact_live_validation)
    end
  end
end
