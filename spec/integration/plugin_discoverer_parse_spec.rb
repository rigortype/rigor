# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

PARSE_SITE_PLUGINS = %w[
  actionpack activerecord alba dry-schema dry-types dry-validation factorybot graphql pundit rails-routes typelizer
].freeze
PARSE_SITE_PLUGINS.each do |name|
  lib = File.expand_path("../../plugins/rigor-#{name}/lib", __dir__)
  $LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)
  require "rigor-#{name}"
end

# Issue #4117 — the bundled discoverers and scanners read project files through `Plugin::Base#parse_source`, so a
# file holding only an error Ruby 4.0 does not raise still contributes its facts. Each row is one reader: the files
# it reads, the one `extra` is appended to, and whether the fact it takes from that file is there.
RSpec.describe "bundled plugin readers and the shapes Ruby 4.0 accepts" do
  erb = ->(ruby) { ruby.empty? ? "" : "<% #{ruby.lines.map(&:strip).join('; ')} %>\n" }

  plugins = Rigor::Plugin
  boundary = ->(klass) { PluginSourceParser.plugin(klass).io_boundary }

  controller = <<~RUBY
    class WidgetsController
      def show
        @widget = Widget.new
        render partial: "widgets/card", locals: { title: "x" }
      end
    end
  RUBY
  template = %(<%= render "widgets/card", title: "x" %>\n)

  view_assigns = lambda do |parser|
    plugins::Actionpack::ViewAssigns::Builder.new(
      io_boundary: boundary.call(plugins::Actionpack), search_paths: ["app/controllers"], parser: parser
    ).build
  end
  render_locals = lambda do |parser|
    plugins::Actionpack::RenderLocals::Builder.new(
      io_boundary: boundary.call(plugins::Actionpack), controller_search_paths: ["app/controllers"],
      view_search_paths: ["app/views"], view_assigns: plugins::Actionpack::ViewAssigns.empty, parser: parser
    ).build
  end
  path_scan = lambda do |scanner, klass, file, parser|
    scanner.scan(paths: [file], io_boundary: boundary.call(klass), parser: parser)
  end
  routes = lambda do |parser, file_reader: nil|
    contents = File.read("config/routes.rb")
    plugins::RailsRoutes::RoutesParser.parse(contents, file_reader: file_reader, parser: parser)
  end

  sites = [
    {
      name: "actionpack's controller index", plugin: plugins::Actionpack,
      files: { "app/controllers/widgets_controller.rb" => controller },
      under_test: "app/controllers/widgets_controller.rb",
      read: lambda do |parser|
        !plugins::Actionpack::ControllerDiscoverer.new(
          io_boundary: boundary.call(plugins::Actionpack), search_paths: ["app/controllers"], parser: parser
        ).discover.find("WidgetsController").nil?
      end
    },
    {
      name: "actionpack's view assigns", plugin: plugins::Actionpack,
      files: { "app/controllers/widgets_controller.rb" => controller },
      under_test: "app/controllers/widgets_controller.rb",
      read: ->(parser) { !view_assigns.call(parser).seeds_for("widgets/show.html").empty? }
    },
    {
      name: "actionpack's render locals from a controller", plugin: plugins::Actionpack,
      files: { "app/controllers/widgets_controller.rb" => controller },
      under_test: "app/controllers/widgets_controller.rb",
      read: ->(parser) { render_locals.call(parser).seeds_for("widgets/_card.html").key?("title") }
    },
    {
      name: "actionpack's render locals from a template", plugin: plugins::Actionpack,
      files: { "app/views/widgets/show.html.erb" => template },
      under_test: "app/views/widgets/show.html.erb", wrap: erb,
      read: ->(parser) { render_locals.call(parser).seeds_for("widgets/_card.html").key?("title") }
    },
    {
      name: "activerecord's decorators outside the model paths", plugin: plugins::Activerecord,
      files: { "app/models/blog/post.rb" => "module Blog\n  class Post < ApplicationRecord\n  end\nend\n",
               "lib/blog.rb" => "module Blog\n  def self.table_name_prefix\n    \"blog_\"\n  end\nend\n" },
      under_test: "lib/blog.rb",
      read: lambda do |parser|
        rows = plugins::Activerecord::ModelDiscoverer.new(
          io_boundary: boundary.call(plugins::Activerecord), search_paths: ["app/models"],
          base_classes: ["ApplicationRecord"], parser: parser
        ).discover
        rows.first.fetch(:table_name_prefix) == { computed: true }
      end
    },
    {
      name: "alba's resource index", plugin: plugins::Alba,
      files: { "app/resources/user_resource.rb" => "class UserResource\n  include Alba::Resource\nend\n" },
      under_test: "app/resources/user_resource.rb",
      read: lambda do |parser|
        !plugins::Alba::ResourceDiscoverer.new(
          io_boundary: boundary.call(plugins::Alba), search_paths: ["app/resources"], parser: parser
        ).discover.empty?
      end
    },
    {
      name: "pundit's authorization scan", plugin: plugins::Pundit,
      files: { "app/controllers/posts_controller.rb" =>
                 "class PostsController\n  def a = authorize(Post, :show)\nend\n" },
      under_test: "app/controllers/posts_controller.rb",
      read: lambda do |parser|
        plugins::Pundit::AuthorizationScan.new(
          io_boundary: boundary.call(plugins::Pundit), search_paths: ["app/controllers"], parser: parser
        ).policy_names == ["PostPolicy"]
      end
    },
    {
      name: "typelizer's serializer index", plugin: plugins::Typelizer,
      files: { "app/serializers/user_serializer.rb" => "class UserSerializer\n  include Typelizer::DSL\nend\n" },
      under_test: "app/serializers/user_serializer.rb",
      read: lambda do |parser|
        !plugins::Typelizer::SerializerDiscoverer.new(
          io_boundary: boundary.call(plugins::Typelizer), dirs: ["app/serializers"], parser: parser
        ).discover.empty?
      end
    },
    {
      name: "factorybot's factory index", plugin: plugins::Factorybot,
      files: { "spec/factories/users.rb" => "FactoryBot.define do\n  factory :user do\n  end\nend\n" },
      under_test: "spec/factories/users.rb",
      read: lambda do |parser|
        !plugins::Factorybot::FactoryDiscoverer.new(
          io_boundary: boundary.call(plugins::Factorybot), search_paths: ["spec/factories"], parser: parser
        ).discover.find("user").nil?
      end
    },
    {
      name: "dry-schema's schema table", plugin: plugins::DrySchema,
      files: { "lib/schemas.rb" => "UserSchema = Dry::Schema.Params do\n  required(:name).filled(:string)\nend\n" },
      under_test: "lib/schemas.rb",
      read: lambda do |parser|
        !path_scan.call(plugins::DrySchema::SchemaScanner, plugins::DrySchema, "lib/schemas.rb", parser).empty?
      end
    },
    {
      name: "dry-types' alias table", plugin: plugins::DryTypes,
      files: { "lib/types.rb" => "module Types\n  include Dry.Types()\nend\n" },
      under_test: "lib/types.rb",
      read: lambda do |parser|
        !path_scan.call(plugins::DryTypes::AliasScanner, plugins::DryTypes, "lib/types.rb", parser).empty?
      end
    },
    {
      name: "dry-validation's contract list", plugin: plugins::DryValidation,
      files: { "lib/contract.rb" => "class UserContract < Dry::Validation::Contract\nend\n" },
      under_test: "lib/contract.rb",
      read: lambda do |parser|
        plugin = plugins::DryValidation
        !path_scan.call(plugin::ContractScanner, plugin, "lib/contract.rb", parser).empty?
      end
    },
    {
      name: "dry-validation's params table", plugin: plugins::DryValidation,
      files: { "lib/contract.rb" =>
                 "class UserContract < Dry::Validation::Contract\n  " \
                 "params do\n    required(:name).filled(:string)\n  end\nend\n" },
      under_test: "lib/contract.rb",
      read: lambda do |parser|
        plugins.register(plugins::DrySchema)
        !plugins::DryValidation::ContractScanner.scan_schema_blocks(
          paths: ["lib/contract.rb"], io_boundary: boundary.call(plugins::DryValidation), parser: parser
        ).empty?
      end
    },
    {
      name: "graphql's type table", plugin: plugins::Graphql,
      files: { "app/graphql/user_type.rb" =>
                 "class UserType < GraphQL::Schema::Object\n  field :name, String, null: false\nend\n" },
      under_test: "app/graphql/user_type.rb",
      read: lambda do |parser|
        plugin = plugins::Graphql
        !path_scan.call(plugin::TypeScanner, plugin, "app/graphql/user_type.rb", parser).fetch(:types).empty?
      end
    },
    {
      name: "rails-routes' routes file", plugin: plugins::RailsRoutes,
      files: { "config/routes.rb" => "Rails.application.routes.draw do\n  resources :users\nend\n" },
      under_test: "config/routes.rb",
      read: ->(parser) { routes.call(parser).known?("users_path") }
    },
    {
      name: "rails-routes' drawn partial", plugin: plugins::RailsRoutes,
      files: { "config/routes.rb" => "Rails.application.routes.draw do\n  draw :admin\nend\n",
               "config/routes/admin.rb" => "resources :users\n" },
      under_test: "config/routes/admin.rb",
      read: lambda do |parser|
        file_reader = ->(name) { File.read("config/routes/#{name}") }
        routes.call(parser, file_reader: file_reader).known?("users_path")
      end
    },
    {
      name: "rails-routes' helper names", plugin: plugins::RailsRoutes,
      files: { "app/helpers/url_helper.rb" => "module UrlHelper\n  def home_path = \"/\"\nend\n" },
      under_test: "app/helpers/url_helper.rb",
      read: lambda do |parser|
        files = { "app/helpers/url_helper.rb" => File.read("app/helpers/url_helper.rb") }
        plugins::RailsRoutes::HelperDiscoverer.discover(files, parser: parser).include?("home_path")
      end
    },
    {
      name: "rails-routes' acronyms", plugin: plugins::RailsRoutes,
      files: { "config/initializers/inflections.rb" =>
                 "ActiveSupport::Inflector.inflections do |inflect|\n  inflect.acronym \"API\"\nend\n" },
      under_test: "config/initializers/inflections.rb",
      read: lambda do |parser|
        contents = File.read("config/initializers/inflections.rb")
        plugins::RailsRoutes::Acronyms.discover(contents, parser: parser) == ["API"]
      end
    }
  ]

  around { |example| Dir.mktmpdir("rigor-4117-") { |dir| Dir.chdir(dir) { example.run } } }

  after { Rigor::Plugin.unregister! }

  def write(site, extra)
    wrap = site.fetch(:wrap, ->(ruby) { ruby })
    site.fetch(:files).each do |name, source|
      FileUtils.mkdir_p(File.dirname(name))
      File.write(name, name == site.fetch(:under_test) ? source + wrap.call(extra) : source)
    end
  end

  def read(site, target_ruby: "4.0")
    site.fetch(:read).call(PluginSourceParser.for(site.fetch(:plugin), target_ruby: target_ruby))
  end

  sites.each do |site|
    describe site.fetch(:name) do
      it "reads a file holding only errors Ruby 4.0 does not raise" do
        write(site, PluginSourceParser::SHAPES)
        expect(read(site)).to be(true)
      end

      it "still skips a file with a syntax error" do
        write(site, "def broken(\n")
        expect(read(site)).to be(false)
      end

      it "skips a file the configured target_ruby rejects" do
        skip "prism 1.x never reports the shapes" if Prism::VERSION.start_with?("1.")

        write(site, PluginSourceParser::SHAPES)
        expect(read(site, target_ruby: "4.1")).to be(false)
      end
    end
  end

  describe "actionpack's compile of a template the index never read" do
    def units(source, target_ruby: "4.0")
      plugin = PluginSourceParser.plugin(Rigor::Plugin::Actionpack, target_ruby: target_ruby)
      plugin.init(plugin.services)
      plugin.template_units_for_file(path: "app/views/widgets/show.html.erb", source: source)
    end

    it "compiles a template holding only errors Ruby 4.0 does not raise" do
      expect(units("<% def self.remember; CACHE ||= 1; rescue => LAST_ERROR; end %>\n").size).to eq(1)
    end

    it "declines a template whose Ruby is a syntax error" do
      expect(units("<% def broken( %>\n")).to eq([])
    end

    it "skips a template the configured target_ruby rejects" do
      skip "prism 1.x never reports the shapes" if Prism::VERSION.start_with?("1.")

      source = "<% def self.remember; CACHE ||= 1; rescue => LAST_ERROR; end %>\n"
      expect(units(source, target_ruby: "4.1")).to eq([])
    end
  end
end
