# frozen_string_literal: true

require "spec_helper"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require "fileutils"

# Issue #142 — the server-functions module of an app that BOOTS through the
# Railtie, after boot and after a route change in development.
#
# A subprocess, because what broke is the order of Rails' own boot: 7.x draws
# the routes after `after_initialize`, so a stubbed application proves nothing.
# The CI matrix runs this file on each Rails it names.
SNAPSHOT_BOOT_SCRIPT = <<~RUBY
  BOOT_ROOT = ARGV.fetch(0)
  ENV["RAILS_ENV"] = "development"

  require "rails"
  require "action_controller/railtie"
  require "ruact"
  require "json"
  require "logger"

  class BootApp < Rails::Application
    config.root = BOOT_ROOT
    config.eager_load = false
    config.enable_reloading = true
    config.logger = Logger.new(IO::NULL)
    config.active_support.deprecation = :silence
    config.secret_key_base = "x" * 64
  end

  BootApp.initialize!

  snapshot = File.join(BOOT_ROOT, "tmp/cache/ruact/server-functions.json")
  names = -> { JSON.parse(File.read(snapshot)).fetch("functions").map { |f| f["js_identifier"] } }
  after_boot = names.call

  routes = File.join(BOOT_ROOT, "config/routes.rb")
  File.write(routes, File.read(routes).sub("only: :create", "only: %i[create destroy]"))
  File.utime(Time.now + 2, Time.now + 2, routes)
  Rails.application.reloader.reload!

  puts JSON.generate("after_boot" => after_boot, "after_reload" => names.call)
RUBY

RSpec.describe "the server-functions module of a booted app (issue #142)" do
  let(:app_root) { Dir.mktmpdir("ruact_snapshot_boot") }

  after { FileUtils.rm_rf(app_root) }

  def write(relative, body)
    path = File.join(app_root, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, body)
  end

  before do
    write("app/controllers/posts_controller.rb", <<~RUBY)
      class PostsController < ActionController::Base
        include Ruact::Server

        def create; end
        def destroy; end
      end
    RUBY
    write("config/routes.rb", "Rails.application.routes.draw do\n  resources :posts, only: :create\nend\n")
    write("script.rb", SNAPSHOT_BOOT_SCRIPT)
  end

  it "exports the app's functions after boot, and after a route change" do
    gem_lib = File.expand_path("../../../lib", __dir__)
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", gem_lib, "-rbundler/setup",
                                      File.join(app_root, "script.rb"), app_root)
    raise "boot failed (exit #{status.exitstatus}):\n#{err}\n#{out}" unless status.success?

    result = JSON.parse(out.lines.last)

    expect(result).to eq("after_boot" => ["createPost"], "after_reload" => %w[createPost destroyPost])
  end
end
