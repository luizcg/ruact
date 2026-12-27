# frozen_string_literal: true

require "spec_helper"
require "ruact/server_functions/live_validation_path"

# Issue #149 — the URL of a live validation request: the function's path plus
# `/__ruact_validate`, which the middleware takes off and marks in the env.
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
    expect(call("/posts/__ruact_validate"))
      .to eq("PATH_INFO" => "/posts", "SCRIPT_NAME" => "", "QUERY_STRING" => "", "ruact.live_validation" => true)
  end

  it "keeps an :id, a format suffix, the relative URL root or mount prefix, and the query string" do
    expect(call("/posts/5/__ruact_validate", script_name: "/app", query: "a=1"))
      .to include("PATH_INFO" => "/posts/5", "SCRIPT_NAME" => "/app", "QUERY_STRING" => "a=1",
                  "ruact.live_validation" => true)
    expect(call("/posts.json/__ruact_validate")).to include("PATH_INFO" => "/posts.json")
  end

  it "makes the root path's validation URL the root path" do
    expect(call("/__ruact_validate")).to include("PATH_INFO" => "/", "ruact.live_validation" => true)
  end

  it "leaves any other path as it is, unmarked" do
    %w[/posts /posts/__ruact_validate/ /posts/__ruact_validate.json /__ruact_validate/posts /posts/x__ruact_validate]
      .each do |path|
        expect(call(path)).to eq("PATH_INFO" => path, "SCRIPT_NAME" => "", "QUERY_STRING" => "")
      end
    expect(call("/posts", query: "next=/__ruact_validate")).not_to have_key("ruact.live_validation")
  end
end
