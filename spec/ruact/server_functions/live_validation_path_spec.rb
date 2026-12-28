# frozen_string_literal: true

require "spec_helper"
require "ruact/server_functions/live_validation_path"

# Issue #149 — the URL of a live validation request: the function's path plus
# `/__ruact/validate`, which the middleware takes off and marks in the env.
RSpec.describe Ruact::ServerFunctions::LiveValidationPath, :live_validation do
  let(:seen) { [] }
  let(:middleware) do
    described_class::Middleware.new(lambda do |env|
      seen << env.slice("PATH_INFO", "SCRIPT_NAME", "QUERY_STRING", described_class::ENV_KEY)
      [204, {}, []]
    end)
  end

  def call(path_info, script_name: "", query: "")
    middleware.call("PATH_INFO" => path_info, "SCRIPT_NAME" => script_name, "QUERY_STRING" => query)
    seen.last
  end

  it "the middleware takes the suffix off and marks the request" do
    expect(call("/posts/__ruact/validate"))
      .to eq("PATH_INFO" => "/posts", "SCRIPT_NAME" => "", "QUERY_STRING" => "", "ruact.live_validation" => true)
  end

  it "keeps an :id, a format suffix, the relative URL root or mount prefix, and the query string" do
    expect(call("/posts/5/__ruact/validate", script_name: "/app", query: "a=1"))
      .to include("PATH_INFO" => "/posts/5", "SCRIPT_NAME" => "/app", "QUERY_STRING" => "a=1",
                  "ruact.live_validation" => true)
    expect(call("/posts.json/__ruact/validate")).to include("PATH_INFO" => "/posts.json")
  end

  it "makes the root path's validation URL the root path" do
    expect(call("/__ruact/validate")).to include("PATH_INFO" => "/", "ruact.live_validation" => true)
  end

  it "leaves any other path as it is, unmarked" do
    %w[/posts /posts/__ruact/validate/ /posts/__ruact/validate.json /__ruact/validate/posts /posts/x__ruact/validate
       /posts/__ruact_validate /posts/validate]
      .each do |path|
        expect(call(path)).to eq("PATH_INFO" => path, "SCRIPT_NAME" => "", "QUERY_STRING" => "")
      end
    expect(call("/posts", query: "next=/__ruact/validate")).not_to have_key("ruact.live_validation")
  end

  # An older server has no middleware to take the suffix off: the router sees
  # the validation URL as it is. Two segments, so a route with one optional
  # trailing segment (`post "/posts(/:category)"`) cannot take the suffix for
  # its value and run the action as a save.
  describe "on a server without the middleware (an older ruact)" do
    require "action_dispatch"

    let(:ran) { [] }
    let(:routes) do
      ran = self.ran
      endpoint = lambda do |env|
        ran << env["action_dispatch.request.path_parameters"]
        [201, {}, []]
      end
      ActionDispatch::Routing::RouteSet.new.tap do |set|
        set.draw do
          post "/posts(/:category)", to: endpoint
          patch "/posts/:id(/:slug)", to: endpoint
        end
      end
    end

    def request(method, path)
      routes.call(Rack::MockRequest.env_for(path, method: method)).first
    end

    it "routes no validation URL to a route with one optional trailing segment, and runs nothing" do
      expect(request("POST", "/posts/__ruact/validate")).to eq(404)
      expect(request("PATCH", "/posts/5/__ruact/validate")).to eq(404)
      expect(ran).to be_empty
    end

    it "is still routed by a route that takes two optional trailing segments (not covered)" do
      two = ActionDispatch::Routing::RouteSet.new.tap do |set|
        set.draw { post "/posts(/:a(/:b))", to: ->(_env) { [201, {}, []] } }
      end
      expect(two.call(Rack::MockRequest.env_for("/posts/__ruact/validate", method: "POST")).first).to eq(201)
    end

    it "would have routed a one-segment suffix there, as the optional segment's value" do
      expect(request("POST", "/posts/__ruact_validate")).to eq(201)
      expect(ran.last).to include(category: "__ruact_validate")
      expect(request("PATCH", "/posts/5/__ruact_validate")).to eq(201)
      expect(ran.last).to include(id: "5", slug: "__ruact_validate")
    end
  end
end
