# frozen_string_literal: true

# Issue #149 — live validation. A controller declares `ruact_live_validation`
# and `<Form liveValidation>` asks it about the fields the user changed. A
# validation request goes to the function's path plus `/__ruact/validate`
# (which the Railtie's middleware takes off and marks in the Rack env), with
# the `Ruact-Live-Validation: 1` header and the `_ruact_live_validation[]`
# body field. Pinned here, against a real database (in-memory SQLite) and the
# routes of a booted app:
#
#   - the action of a Ruact::Server controller never runs for a validation
#     request: declared or not, an action the declaration does not cover, a
#     request carrying only part of the marker (the header or the field
#     without the URL, in the body or the query string), and a failure inside
#     the validation path (no params method, a raising block,
#     ParameterMissing, the configuration error of an edit with no record);
#   - nothing is written: a has_many id assignment on a saved record, a
#     before_validation that writes (to a second database not connected yet
#     too) and a block that saves are rolled back, inside an app's own
#     transaction too;
#   - before_action callbacks run (a halting one stops the request), and so do
#     after_action callbacks; `ruact_validation_request?` lets them skip it;
#   - input names map to attributes, only the changed fields' messages come
#     back, and `base` and the rows of a collection never do.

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
  # A second database, shared in memory: a handle of its own keeps it alive,
  # so its pool can be established and left unconnected, as in a process that
  # has not queried it yet.
  SECONDARY = "file:ruact_live_validation_secondary?mode=memory&cache=shared"

  def self.connect!
    @opened = !ActiveRecord::Base.connected?
    ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: ":memory:") if @opened
    create_tables!
    connect_secondary!
  end

  def self.disconnect!
    drop_tables! if ActiveRecord::Base.connected?
    ActiveRecord::Base.remove_connection if @opened
    SecondaryRecord.remove_connection
    @secondary&.close
    @secondary = nil
  end

  def self.connect_secondary!
    flags = SQLite3::Constants::Open::READWRITE | SQLite3::Constants::Open::CREATE | SQLite3::Constants::Open::URI
    @secondary = SQLite3::Database.new(SECONDARY, flags: flags)
    @secondary.execute("CREATE TABLE IF NOT EXISTS live_secondary_audits (id INTEGER PRIMARY KEY, note TEXT)")
    @secondary.execute("DELETE FROM live_secondary_audits")
    SecondaryRecord.establish_connection(adapter: "sqlite3", database: SECONDARY)
  end

  # The rows of the second database, read through the handle, not the pool.
  def self.secondary_audits
    @secondary.get_first_value("SELECT COUNT(*) FROM live_secondary_audits")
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
    connection.create_table(:live_validation_notes, force: true) { |t| t.string :text }
    connection.create_table(:live_comments, force: true) do |t|
      t.integer :live_post_id
      t.string :body
    end
  end

  def self.drop_tables!
    connection = ActiveRecord::Base.connection
    %i[live_authors live_posts live_tags live_post_tags live_audits live_validation_notes live_comments].each do |table|
      connection.drop_table(table, if_exists: true)
    end
  end

  class LiveAudit < ActiveRecord::Base
    self.table_name = "live_audits"
  end

  class SecondaryRecord < ActiveRecord::Base
    self.abstract_class = true
  end

  class SecondaryAudit < SecondaryRecord
    self.table_name = "live_secondary_audits"
  end

  # A database that cannot be opened: a directory, not a file.
  class UnreachableRecord < ActiveRecord::Base
    self.abstract_class = true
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

  class LiveComment < ActiveRecord::Base
    self.table_name = "live_comments"
    belongs_to :live_post, class_name: "ServerLiveValidationSpecSupport::LivePost", optional: true
    validates :body, presence: true
  end

  class LivePost < ActiveRecord::Base
    self.table_name = "live_posts"
    has_many :live_comments, class_name: "ServerLiveValidationSpecSupport::LiveComment", dependent: :delete_all
    accepts_nested_attributes_for :live_comments
    belongs_to :live_author, class_name: "ServerLiveValidationSpecSupport::LiveAuthor", optional: false
    has_many :live_post_tags, class_name: "ServerLiveValidationSpecSupport::LivePostTag", dependent: :delete_all
    has_many :live_tags, through: :live_post_tags, class_name: "ServerLiveValidationSpecSupport::LiveTag"

    validates :title, length: { minimum: 5 }, uniqueness: true
    validates :body, presence: true
    validate { errors.add(:base, "is not allowed today") if title == "no base" }
    validate { errors.add(:live_tags, "are too many") if live_tag_ids.size > 2 }
    before_validation { LiveAudit.create!(note: "validated #{title}") if title == "audit me" }
    before_validation { SecondaryAudit.create!(note: "validated #{title}") if title == "audit elsewhere" }
  end

  # An ActiveModel form object: no table at all.
  class Signup
    include ActiveModel::Model
    include ActiveModel::Attributes

    attribute :email, :string
    validates :email, format: { with: /@/ }
  end

  # What `ruact_validation_request?` answered in each callback.
  SEEN = [] # rubocop:disable Style/MutableConstant

  # The convention: LivePost and live_post_params.
  class LivePostsController < ActionController::Base
    include Ruact::Server

    before_action :set_live_post, only: %i[update destroy publish]
    before_action :login_wall, if: -> { request.headers["X-Login"] == "redirect" }
    before_action :refuse, if: -> { request.headers["X-Login"] == "halt" }
    before_action { SEEN << [:before, ruact_validation_request?] }
    after_action { AFTER << action_name }
    after_action { SEEN << [:after, ruact_validation_request?] }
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
      params.require(:live_post)
            .permit(:title, :body, :live_author_id, live_tag_ids: [], live_comments_attributes: [:body])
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

  # A guard that raises when the action authorized nothing (Pundit's
  # `verify_authorized`), skipped for a validation.
  class AuthorizedPostsController < ActionController::Base
    include Ruact::Server

    after_action :verify_authorized, unless: :ruact_validation_request?
    ruact_live_validation { LivePost.new(params.require(:live_post).permit(:title)) }

    def create
      RAN << :authorized_create
      @authorized = true
      head :created
    end

    def destroy
      RAN << :authorized_destroy
      @authorized = true
      head :no_content
    end

    private

    def verify_authorized
      raise "#{self.class.name}##{action_name} authorized nothing" unless @authorized
    end
  end

  # The same guard, not told about validations.
  class UnguardedPostsController < AuthorizedPostsController
    skip_after_action :verify_authorized
    after_action :verify_authorized
  end

  # Validations do not spend the create budget.
  class LimitedPostsController < ActionController::Base
    include Ruact::Server

    STORE = ActiveSupport::Cache::MemoryStore.new
    rate_limit to: 1, within: 1.minute, only: :create, store: STORE, with: -> { head :too_many_requests },
               unless: :ruact_validation_request?
    ruact_live_validation { LivePost.new(params.require(:live_post).permit(:title)) }

    def create
      RAN << :limited_create
      head :created
    end
  end

  # The convention on create, with the record a callback built: validated as
  # the callback left it, never replaced by a new one.
  module Preset
    class LivePostsController < ActionController::Base
      include Ruact::Server

      before_action { @live_post = LivePost.new(body: "Set by the callback") }
      ruact_live_validation

      def create
        RAN << :preset_create
        head :created
      end

      private

      def live_post_params
        params.require(:live_post).permit(:title, :body)
      end
    end
  end

  # The convention with a model and a params method that exist, and no
  # callback that sets the record: an edit finds nothing on its own.
  class LiveValidationNotesController < ActionController::Base
    include Ruact::Server

    ruact_live_validation

    def update
      RAN << :note_update
      head :no_content
    end

    private

    def live_validation_note_params
      params.require(:live_validation_note).permit(:text)
    end
  end

  # A namespaced controller whose model is top-level, as Rails' params
  # wrapper finds it: Admin::LiveValidationNote does not exist.
  module Admin
    class LiveValidationNotesController < ActionController::Base
      include Ruact::Server

      ruact_live_validation

      def create
        RAN << :admin_note_create
        head :created
      end

      private

      def live_validation_note_params
        params.require(:live_validation_note).permit(:text)
      end
    end
  end

  # A controller with forgery protection on.
  class ProtectedPostsController < ActionController::Base
    include Ruact::Server

    protect_from_forgery with: :exception
    ruact_live_validation { LivePost.new(params.require(:live_post).permit(:title)) }

    def new
      render plain: form_authenticity_token
    end

    def create
      RAN << :protected_create
      head :created
    end
  end

  # The same guard on a controller that did not declare live validation.
  class GuardedUndeclaredPostsController < ActionController::Base
    include Ruact::Server

    before_action { SEEN << [:before, ruact_validation_request?] }
    after_action :verify_authorized, unless: :ruact_validation_request?

    def create
      RAN << :guarded_undeclared_create
      @authorized = true
      head :created
    end

    private

    def verify_authorized
      raise "#{self.class.name}##{action_name} authorized nothing" unless @authorized
    end
  end

  # A controller without Ruact::Server.
  class PlainPostsController < ActionController::Base
    before_action { RAN << :plain_before }

    def create
      RAN << :plain_create
      head :created
    end
  end

  # An API controller without Ruact::Server.
  class PlainApiPostsController < ActionController::API
    before_action { RAN << :plain_api_before }

    def create
      RAN << :plain_api_create
      head :created
    end
  end
end

# A model of the app's own, top-level.
class LiveValidationNote < ActiveRecord::Base # rubocop:disable Style/OneClassPerFile
  self.table_name = "live_validation_notes"
  validates :text, length: { minimum: 3 }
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
      post   "/live/authorized",        to: "authorized_posts#create"
      delete "/live/authorized/:id",    to: "authorized_posts#destroy"
      post   "/live/guarded_undeclared", to: "guarded_undeclared_posts#create"
      post   "/live/unguarded",         to: "unguarded_posts#create"
      post   "/live/limited",           to: "limited_posts#create"
      post   "/live/preset",            to: "preset/live_posts#create"
      patch  "/live/notes/:id",         to: "live_validation_notes#update"
      post   "/live/admin/notes",       to: "admin/live_validation_notes#create"
      get    "/live/protected/new",     to: "protected_posts#new"
      post   "/live/protected",         to: "protected_posts#create"
      post   "/live/plain",             to: "plain_posts#create"
      post   "/live/plain_api",         to: "plain_api_posts#create"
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
    support::SEEN.clear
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
      post "/live/posts/__ruact/validate",
           { live_post: { title: "Hi", body: "" }, _ruact_live_validation: ["live_post[title]"] }, live
      expect(last_response.status).to eq(200)
      expect(body).to eq(
        "errors" => { "title" => ["Title is too short (minimum is 5 characters)"] },
        "validated" => ["title"]
      )
      expect(support::RAN).to be_empty
      expect(rows).to eq(before)
    end

    it "answers no messages for it once it is valid" do
      post "/live/posts/__ruact/validate",
           { live_post: { title: "Long enough" }, _ruact_live_validation: ["live_post[title]"] }, live
      expect(body).to eq("errors" => {}, "validated" => ["title"])
    end

    it "leaves out the messages of a field the user did not change (the blank body)" do
      post "/live/posts/__ruact/validate",
           { live_post: { title: "Hi", body: "" }, _ruact_live_validation: ["live_post[title]"] }, live
      expect(body["errors"]).not_to have_key("body")
    end

    it "answers for every changed field it names" do
      post "/live/posts/__ruact/validate",
           { live_post: { title: "Hi", body: "" }, _ruact_live_validation: ["live_post[title]", "live_post[body]"] },
           live
      expect(body["errors"].keys).to contain_exactly("title", "body")
      expect(body["validated"]).to eq(%w[title body])
    end

    it "accepts a single name sent as a plain field" do
      post "/live/posts/__ruact/validate",
           { live_post: { title: "Hi" }, _ruact_live_validation: "live_post[title]" }, live
      expect(body["validated"]).to eq(["title"])
    end
  end

  describe "input names" do
    it "maps a plain name to its attribute" do
      post "/live/block/__ruact/validate",
           { title: "x", live_post: { title: "Hi" }, _ruact_live_validation: ["title"] }, live
      expect(body["errors"].keys).to eq(["title"])
    end

    it "shows the association's messages for its id field" do
      post "/live/posts/__ruact/validate",
           { live_post: { title: "Hello", live_author_id: "" }, _ruact_live_validation: ["live_post[live_author_id]"] },
           live
      expect(body["validated"]).to eq(%w[live_author_id live_author])
      expect(body["errors"]).to eq("live_author" => ["Live author must exist"])
    end

    it "shows the association's messages for an ids field" do
      post "/live/posts/__ruact/validate",
           { live_post: { title: "Hello", live_tag_ids: tags.map(&:id) },
             _ruact_live_validation: ["live_post[live_tag_ids][]"] },
           live
      expect(body["validated"]).to eq(%w[live_tag_ids live_tags])
      expect(body["errors"]).to eq("live_tags" => ["Live tags are too many"])
    end

    it "never answers base messages" do
      post "/live/posts/__ruact/validate",
           { live_post: { title: "no base" }, _ruact_live_validation: ["live_post[title]", "base"] },
           live
      expect(body["errors"]).not_to have_key("base")
      expect(body["validated"]).not_to include("base")
    end
  end

  describe "an edit" do
    it "assigns the params to the record set_post set, and leaves the join rows as they were" do
      saved
      before = rows
      patch "/live/posts/#{saved.id}/__ruact/validate",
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
      patch "/live/posts/#{saved.id}/__ruact/validate",
            { live_post: { title: "Saved title" }, _ruact_live_validation: ["live_post[title]"] }, live
      expect(body).to eq("errors" => {}, "validated" => ["title"])
    end

    it "rejects another record's value for a uniqueness validation" do
      saved
      post "/live/posts/__ruact/validate",
           { live_post: { title: "Saved title" }, _ruact_live_validation: ["live_post[title]"] }, live
      expect(body["errors"]).to eq("title" => ["Title has already been taken"])
    end

    it "rolls back the join rows inside an app's own transaction too" do
      saved
      before = rows
      patch "/live/wrapped/#{saved.id}/__ruact/validate",
            { live_post: { live_tag_ids: [tags[1].id] }, _ruact_live_validation: ["live_post[live_tag_ids][]"] }, live
      expect(body).to eq("errors" => {}, "validated" => %w[live_tag_ids live_tags])
      expect(rows).to eq(before)
      expect(support::RAN).to be_empty
    end

    it "raises a configuration error when no callback set the record, and finds none by id" do
      saved
      allow(support::LivePost).to receive(:find).and_call_original
      expect do
        patch "/live/bare/#{saved.id}/__ruact/validate",
              { live_post: { title: "Hi" }, _ruact_live_validation: ["live_post[title]"] },
              live
      end.to raise_error(Ruact::ConfigurationError, /no @bare_post.*before_action.*block/m)
      expect(support::LivePost).not_to have_received(:find)
      expect(support::RAN).to be_empty
    end
  end

  describe "nothing is written" do
    it "rolls back a before_validation that writes" do
      post "/live/posts/__ruact/validate",
           { live_post: { title: "audit me" }, _ruact_live_validation: ["live_post[title]"] }, live
      expect(last_response.status).to eq(200)
      expect(support::LiveAudit.count).to eq(0)
    end

    it "rolls back a block that saves, and validates what it returned" do
      post "/live/block/__ruact/validate",
           { mode: "save", live_post: { title: "Saved by the block", body: "b", live_author_id: author.id },
             _ruact_live_validation: ["live_post[title]"] },
           live
      expect(body).to eq("errors" => {}, "validated" => ["title"])
      expect(support::LivePost.count).to eq(0)
      expect(support::RAN).to be_empty
    end

    it "validates a record that is not Active Record" do
      post "/live/block/__ruact/validate", { mode: "signup", email: "nope", _ruact_live_validation: ["email"] }, live
      expect(body).to eq("errors" => { "email" => ["Email is invalid"] }, "validated" => ["email"])
    end

    it "validates without a transaction when Active Record has no connection" do
      handler = ActiveRecord::Base.connection_handler
      allow(handler).to receive(:connection_pool_list).and_return([])
      allow(ActiveRecord::Base).to receive(:connection_pool).and_raise(ActiveRecord::ConnectionNotEstablished)
      post "/live/block/__ruact/validate", { mode: "signup", email: "a@b", _ruact_live_validation: ["email"] }, live
      expect(body).to eq("errors" => {}, "validated" => ["email"])
      # The tables are dropped through the real connection afterwards.
      allow(handler).to receive(:connection_pool_list).and_call_original
      allow(ActiveRecord::Base).to receive(:connection_pool).and_call_original
    end

    it "takes the marker out of params before the block reads them" do
      post "/live/block/__ruact/validate",
           { mode: "params", live_post: { title: "Hello" }, _ruact_live_validation: ["live_post[title]"] }, live
      expect(last_response.status).to eq(200)
      expect(body["validated"]).to eq(["title"])
    end
  end

  describe "the action never runs" do
    it "answers 204 from a controller that did not declare live validation" do
      author
      before = rows
      post "/live/undeclared/__ruact/validate",
           { live_post: { title: "Hello" }, _ruact_live_validation: ["live_post[title]"] }, live
      expect(last_response.status).to eq(204)
      expect(support::RAN).to be_empty
      expect(rows).to eq(before)
    end

    it "answers 204 for an action the declaration does not cover (destroy, publish)" do
      saved
      before = rows
      delete "/live/posts/#{saved.id}/__ruact/validate", { _ruact_live_validation: ["live_post[title]"] }, live
      expect(last_response.status).to eq(204)
      post "/live/posts/#{saved.id}/publish/__ruact/validate", { _ruact_live_validation: ["live_post[title]"] }, live
      expect(last_response.status).to eq(204)
      expect(support::RAN).to be_empty
      expect(rows).to eq(before)
    end

    it "answers 400 to the validation URL without the field, or without the header" do
      author
      before = rows
      fields = { live_post: { title: "Hello world", body: "b", live_author_id: author.id } }
      post "/live/posts/__ruact/validate", fields, live
      refused = [last_response.status, last_response.body[/\(\w+\)/]]
      post "/live/posts/__ruact/validate", fields.merge(_ruact_live_validation: ["live_post[title]"]), json
      expect(refused + [last_response.status, last_response.body[/\(\w+\)/]])
        .to eq([400, "(field_missing)", 400, "(header_missing)"])
      expect(support::RAN).to be_empty
      expect(rows).to eq(before)
    end

    it "answers 400 to the validation URL with neither the header nor the field, and runs nothing" do
      author
      before = rows
      post "/live/posts/__ruact/validate",
           { live_post: { title: "Hello world", body: "b", live_author_id: author.id } }, json
      expect([last_response.status, last_response.body[/\(\w+\)/]]).to eq([400, "(header_missing)"])
      expect(support::RAN).to be_empty
      expect(support::AFTER).to eq(["create"])
      expect(support::SEEN).to eq([[:before, true], [:after, true]])
      expect(rows).to eq(before)
    end

    it "answers 400 to the header and the field on the function's own path: only the URL makes a validation" do
      author
      before = rows
      post "/live/posts",
           { live_post: { title: "Hello world", body: "b", live_author_id: author.id },
             _ruact_live_validation: ["live_post[title]"] },
           live
      expect(last_response.status).to eq(400)
      expect(last_response.body).to include("not_the_validation_url")
      expect(support::RAN).to be_empty
      expect(rows).to eq(before)
    end

    it "answers 400 to the header alone or the body field alone, so neither ever saves" do
      author
      before = rows
      fields = { live_post: { title: "Hello world", body: "b", live_author_id: author.id } }
      post "/live/posts", fields, live
      expect(last_response.status).to eq(400)
      post "/live/posts", fields.merge(_ruact_live_validation: ["live_post[title]"]), json
      expect(last_response.status).to eq(400)
      post "/live/undeclared", { live_post: { title: "Hello world" }, _ruact_live_validation: ["x"] }, {}
      expect(last_response.status).to eq(400)
      expect(support::RAN).to be_empty
      expect(rows).to eq(before)
    end

    it "never runs the action for a mark only in the query string" do
      author
      before = rows
      fields = { live_post: { title: "Hello world", body: "b", live_author_id: author.id } }
      post "/live/posts?_ruact_live_validation[]=live_post%5Btitle%5D", fields, json
      expect(last_response.status).to eq(400)
      post "/live/posts?_ruact_live_validation", fields, json
      expect(last_response.status).to eq(400)
      expect(support::RAN).to be_empty
      expect(rows).to eq(before)
    end

    it "never runs the action for the field with a null value" do
      author
      before = rows
      fields = { live_post: { title: "Hello world", body: "b", live_author_id: author.id } }
      post "/live/posts", fields.merge(_ruact_live_validation: nil).to_json,
           json.merge("CONTENT_TYPE" => "application/json")
      expect(last_response.status).to eq(400)
      post "/live/posts/__ruact/validate", fields.merge(_ruact_live_validation: nil).to_json,
           live.merge("CONTENT_TYPE" => "application/json")
      expect(last_response.status).to eq(400)
      expect(last_response.body).to include("malformed")
      expect(support::RAN).to be_empty
      expect(rows).to eq(before)
    end

    it "is not a validation when the suffix is only in the query string" do
      post "/live/posts?next=/__ruact/validate",
           { live_post: { title: "Hello world", body: "b", live_author_id: author.id } }, json
      expect(last_response.status).to eq(201)
      expect(support::RAN).to eq([:create])
    end

    it "answers 400 to the marker on a GET" do
      saved
      get "/live/posts/#{saved.id}/publish/__ruact/validate", { _ruact_live_validation: ["live_post[title]"] }, live
      expect(last_response.status).to eq(400)
      expect(support::RAN).to be_empty
    end

    it "answers 400 to a header value other than 1 and to a malformed list" do
      post "/live/posts/__ruact/validate", { _ruact_live_validation: ["live_post[title]"] },
           json.merge("HTTP_RUACT_LIVE_VALIDATION" => "0")
      expect(last_response.status).to eq(400)
      post "/live/posts/__ruact/validate", { _ruact_live_validation: { "a" => "b" } }, live
      expect(last_response.status).to eq(400)
      post "/live/posts/__ruact/validate", { _ruact_live_validation: Array.new(1001) { |i| "f#{i}" } }, live
      expect(last_response.status).to eq(400)
      expect(support::RAN).to be_empty
    end

    it "leaves a request with a body it cannot parse as it was, unless it is a validation" do
      post "/live/block", "{not json", json.merge("CONTENT_TYPE" => "application/json")
      expect(last_response.status).to eq(201)
      expect(support::RAN).to eq([:block_create])
      support::RAN.clear
      post "/live/block/__ruact/validate", "{not json", live.merge("CONTENT_TYPE" => "application/json")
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
        post "/live/bare/__ruact/validate",
             { bare_post: { title: "Hi" }, _ruact_live_validation: ["bare_post[title]"] }, live
      end.to raise_error(Ruact::ConfigurationError, /bare_post_params/)
      expect(support::RAN).to be_empty
    end

    it "does not fall through to the action when the block raises" do
      post "/live/block/__ruact/validate", { mode: "raise", _ruact_live_validation: ["title"] }, live
      expect(last_response.status).to eq(500)
      expect(body["_ruact_server_action_error"]).to be(true)
      expect(support::RAN).to be_empty
    end

    it "does not fall through to the action when the block returns no record" do
      expect do
        post "/live/block/__ruact/validate", { mode: "nil", _ruact_live_validation: ["title"] }, live
      end.to raise_error(Ruact::ConfigurationError, /returned nil/)
      expect(support::RAN).to be_empty
    end

    it "does not fall through to the action on ParameterMissing" do
      post "/live/posts/__ruact/validate", { title: "Hi", _ruact_live_validation: ["title"] }, live
      expect(last_response.status).to be >= 400
      expect(support::RAN).to be_empty
      expect(support::LivePost.count).to eq(0)
    end
  end

  describe "callbacks" do
    it "runs the before_action and after_action callbacks" do
      saved
      patch "/live/posts/#{saved.id}/__ruact/validate",
            { live_post: { title: "Hi" }, _ruact_live_validation: ["live_post[title]"] },
            live
      expect(last_response.status).to eq(200)
      expect(support::AFTER).to eq(["update"])
    end

    it "stops at a before_action that redirects, with no record written" do
      before = rows
      post "/live/posts/__ruact/validate",
           { live_post: { title: "Hello world" }, _ruact_live_validation: ["live_post[title]"] },
           live.merge("HTTP_X_LOGIN" => "redirect")
      expect(body).to eq("$redirect" => "/login")
      expect(support::RAN).to be_empty
      expect(rows).to eq(before)
    end

    it "stops at a before_action that halts" do
      post "/live/posts/__ruact/validate",
           { live_post: { title: "Hello world" }, _ruact_live_validation: ["live_post[title]"] },
           live.merge("HTTP_X_LOGIN" => "halt")
      expect(last_response.status).to eq(401)
      expect(support::RAN).to be_empty
    end
  end

  describe "the validation URL" do
    def title = { live_post: { title: "Hi" }, _ruact_live_validation: ["live_post[title]"] }

    it "is the function's path plus /__ruact/validate, under a relative URL root or a mount prefix too" do
      post "/live/posts/__ruact/validate", title, live.merge("SCRIPT_NAME" => "/app")
      expect(last_response.status).to eq(200)
      expect(body["validated"]).to eq(["title"])
      saved
      patch "/live/posts/#{saved.id}/__ruact/validate", title, live.merge("SCRIPT_NAME" => "/mounted/blog")
      expect(last_response.status).to eq(200)
      expect(support::AFTER).to eq(%w[create update])
      expect(support::RAN).to be_empty
    end

    it "is read at the end of the middleware stack, right before the navigation boundary" do
      stack = app.middleware.middlewares.map(&:klass)
      path = stack.index(Ruact::ServerFunctions::LiveValidationPath::Middleware)
      expect(stack[path + 1]).to eq(Ruact::NavigationBoundary::Middleware)
      expect(path).to be > stack.index(Rails::Rack::Logger)
      expect(path).to be > stack.index(Rack::MethodOverride) if stack.include?(Rack::MethodOverride)
    end

    it "is classified by the navigation boundary as the function's own path is" do
      router = live.merge("HTTP_RUACT_REQUEST" => "1")
      post "/live/posts", title.except(:_ruact_live_validation), router
      own = [last_response.status, last_response.headers["ruact-boundary"]]
      post "/live/posts/__ruact/validate", title, router
      expect([last_response.status, last_response.headers["ruact-boundary"]]).to eq(own)
      expect(support::RAN).to be_empty if own.last == "native"
    end

    it "keeps a format suffix of the function's path" do
      post "/live/posts.json/__ruact/validate", title, live
      expect(last_response.status).to eq(200)
      expect(body["validated"]).to eq(["title"])
      expect(support::RAN).to be_empty
    end

    it "shows in the request log as the browser sent it" do
      io = StringIO.new
      Rails.logger = ActiveSupport::Logger.new(io)
      post "/live/posts/__ruact/validate", title, live
      expect(io.string).to include('Started POST "/live/posts/__ruact/validate"')
    end

    it "answers 404 when it leads to a controller without Ruact::Server, before any of its callbacks" do
      before = rows
      post "/live/plain/__ruact/validate", title, live
      expect(last_response.status).to eq(404)
      expect(support::RAN).to be_empty
      expect(rows).to eq(before)
      post "/live/plain/__ruact/validate", {}, json
      expect([last_response.status, support::RAN]).to eq([404, []])
      post "/live/plain", {}, json
      expect(support::RAN).to eq(%i[plain_before plain_create])
    end

    it "answers 404 from an ActionController::API controller without Ruact::Server too" do
      post "/live/plain_api/__ruact/validate", title, live
      expect(last_response.status).to eq(404)
      expect(support::RAN).to be_empty
      post "/live/plain_api", {}, json
      expect(last_response.status).to eq(201)
      expect(support::RAN).to eq(%i[plain_api_before plain_api_create])
    end

    it "is checked against the CSRF token, as a save is" do
      controller = support::ProtectedPostsController
      previous = controller.allow_forgery_protection
      controller.allow_forgery_protection = true
      get "/live/protected/new"
      token = last_response.body
      post "/live/protected/__ruact/validate", title, live.merge("HTTP_X_CSRF_TOKEN" => token)
      expect(last_response.status).to eq(200)
      expect(body["errors"]).to eq("title" => ["Title is too short (minimum is 5 characters)"])
      post "/live/protected/__ruact/validate", title, live
      expect(last_response.status).to eq(403)
      expect(body.fetch("error_class")).to eq("ActionController::InvalidAuthenticityToken")
      expect(support::RAN).to be_empty
    ensure
      controller.allow_forgery_protection = previous
    end
  end

  describe "ruact_validation_request?" do
    def title = { live_post: { title: "Hello world" }, _ruact_live_validation: ["live_post[title]"] }

    it "is true in the before_action and after_action callbacks of a validation, false for a save" do
      post "/live/posts/__ruact/validate", title, live
      expect(support::SEEN).to eq([[:before, true], [:after, true]])
      support::SEEN.clear
      post "/live/posts", { live_post: { title: "Hello world", body: "b", live_author_id: author.id } }, json
      expect(support::SEEN).to eq([[:before, false], [:after, false]])
    end

    it "is true for a request ruact refuses, which runs no action either" do
      post "/live/posts", title, live
      expect(last_response.status).to eq(400)
      expect(support::SEEN).to eq([[:before, true], [:after, true]])
      support::SEEN.clear
      post "/live/posts", title, json
      expect([last_response.status, support::SEEN]).to eq([400, [[:before, true], [:after, true]]])
    end

    it "is true for a refused request that has the field but no header" do
      post "/live/posts/__ruact/validate", title, json
      expect(last_response.status).to eq(400)
      expect(last_response.body).to include("(header_missing)")
      expect(support::SEEN).to eq([[:before, true], [:after, true]])
      expect(support::RAN).to be_empty
    end

    it "is true on a controller that did not declare live validation: its guard skips the 204" do
      before = rows
      post "/live/guarded_undeclared/__ruact/validate", title, live
      expect([last_response.status, support::SEEN, support::RAN]).to eq([204, [[:before, true]], []])
      expect(rows).to eq(before)
      post "/live/guarded_undeclared", title.except(:_ruact_live_validation), json
      expect(last_response.status).to eq(201)
      expect(support::RAN).to eq([:guarded_undeclared_create])
    end

    it "is true for an action the declaration does not cover: its guard skips the 204" do
      saved
      before = rows
      delete "/live/authorized/#{saved.id}/__ruact/validate", title, live
      expect(last_response.status).to eq(204)
      expect(support::RAN).to be_empty
      expect(rows).to eq(before)
    end

    it "lets an after_action guard that raises (Pundit's verify_authorized) skip a validation" do
      post "/live/authorized/__ruact/validate", title, live
      expect(last_response.status).to eq(200)
      expect(body).to eq("errors" => {}, "validated" => ["title"])
      post "/live/authorized", title.except(:_ruact_live_validation), json
      expect(last_response.status).to eq(201)
      expect(support::RAN).to eq([:authorized_create])
    end

    it "is needed: the same guard without it fails every validation" do
      # The guard raises after the validation answered; what reaches the
      # request is an error either way, never the answer.
      expect do
        post "/live/unguarded/__ruact/validate", title, live
      end.to raise_error(StandardError)
      expect(support::RAN).to be_empty
    end

    it "keeps validations out of a rate_limit on create" do
      support::LimitedPostsController::STORE.clear
      3.times do
        post "/live/limited/__ruact/validate", title, live
        expect(last_response.status).to eq(200)
      end
      post "/live/limited", title.except(:_ruact_live_validation), json
      expect(last_response.status).to eq(201)
      post "/live/limited", title.except(:_ruact_live_validation), json
      expect(last_response.status).to eq(429)
      expect(support::RAN).to eq([:limited_create])
    end
  end

  describe "other databases" do
    def title = { live_post: { title: "audit elsewhere" }, _ruact_live_validation: ["live_post[title]"] }

    it "rolls back a write to a second database the process has not connected to yet" do
      expect(support::SecondaryRecord.connection_pool.connected?).to be(false)
      post "/live/posts/__ruact/validate", title, live
      expect(last_response.status).to eq(200)
      expect(support.secondary_audits).to eq(0)
    end

    it "is not failed by a database that cannot be reached and that the validation never queries" do
      Dir.mktmpdir do |directory|
        support::UnreachableRecord.establish_connection(adapter: "sqlite3", database: directory)
        expect { support::UnreachableRecord.connection.execute("SELECT 1") }.to raise_error(StandardError)
        support::UnreachableRecord.connection_pool.disconnect!
        post "/live/posts/__ruact/validate",
             { live_post: { title: "Hi" }, _ruact_live_validation: ["live_post[title]"] },
             live
        expect(last_response.status).to eq(200)
        expect(body["validated"]).to eq(["title"])
      ensure
        support::UnreachableRecord.remove_connection
      end
    end
  end

  describe "the record by convention" do
    it "finds no record on an edit, with the conventional model and params method there (neither find nor find_by)" do
      note = LiveValidationNote.create!(text: "Saved")
      allow(LiveValidationNote).to receive(:find).and_call_original
      allow(LiveValidationNote).to receive(:find_by).and_call_original
      expect do
        patch "/live/notes/#{note.id}/__ruact/validate",
              { live_validation_note: { text: "x" }, _ruact_live_validation: ["live_validation_note[text]"] }, live
      end.to raise_error(Ruact::ConfigurationError, /no @live_validation_note/)
      expect(LiveValidationNote).not_to have_received(:find)
      expect(LiveValidationNote).not_to have_received(:find_by)
      expect(support::RAN).to be_empty
    end

    it "validates the record a before_action built on create, not a new one over it" do
      post "/live/preset/__ruact/validate",
           { live_post: { title: "Hello world" }, _ruact_live_validation: ["live_post[title]", "live_post[body]"] },
           live
      expect(last_response.status).to eq(200)
      expect(body).to eq("errors" => {}, "validated" => %w[title body])
      expect(support::RAN).to be_empty
    end

    it "falls back from a namespaced controller to a top-level model" do
      post "/live/admin/notes/__ruact/validate",
           { live_validation_note: { text: "x" }, _ruact_live_validation: ["live_validation_note[text]"] }, live
      expect(last_response.status).to eq(200)
      expect(body).to eq("errors" => { "text" => ["Text is too short (minimum is 3 characters)"] },
                         "validated" => ["text"])
      expect(LiveValidationNote.count).to eq(0)
      expect(support::RAN).to be_empty
    end
  end

  describe "a field of a collection" do
    it "gets no live messages in array-style rows: a blank row does not mark the filled one" do
      author
      before = rows
      post "/live/posts/__ruact/validate",
           "live_post[title]=Hello+world&live_post[body]=b&live_post[live_author_id]=#{author.id}" \
           "&live_post[live_comments_attributes][][body]=Filled" \
           "&live_post[live_comments_attributes][][body]=" \
           "&_ruact_live_validation[]=live_post%5Blive_comments_attributes%5D%5B%5D%5Bbody%5D",
           live.merge("CONTENT_TYPE" => "application/x-www-form-urlencoded")
      expect(last_response.status).to eq(200)
      expect(body).to eq("errors" => {}, "validated" => [])
      expect(support::RAN).to be_empty
      expect(rows).to eq(before)
      expect(support::LiveComment.count).to eq(0)
    end

    it "still answers an array value of the record itself (tag_ids[])" do
      post "/live/posts/__ruact/validate",
           { live_post: { title: "Hello world", live_tag_ids: tags.map(&:id) },
             _ruact_live_validation: ["live_post[live_tag_ids][]"] },
           live
      expect(last_response.status).to eq(200)
      expect(body).to eq("errors" => { "live_tags" => ["Live tags are too many"] },
                         "validated" => %w[live_tag_ids live_tags])
    end

    it "gets no live messages: its rows share one key" do
      post "/live/posts/__ruact/validate",
           { live_post: { title: "Hi" },
             _ruact_live_validation: ["live_post[live_post_tags_attributes][1][live_tag_id]"] },
           live
      expect(last_response.status).to eq(200)
      expect(body).to eq("errors" => {}, "validated" => [])
    end
  end

  describe "the declaration" do
    it "is not available outside Ruact::Server" do
      expect(ActionController::Base).not_to respond_to(:ruact_live_validation)
    end
  end
end
