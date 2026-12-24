# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"
require "rigor/analysis/reachability/plugin_roots"

WIRING_PLUGINS = %w[
  actionpack activerecord alba dry-schema dry-types dry-validation graphql pundit rails-routes typelizer
].freeze
WIRING_PLUGINS.each do |name|
  lib = File.expand_path("../../plugins/rigor-#{name}/lib", __dir__)
  $LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)
  require "rigor-#{name}"
end

# Issue #4117 — each plugin hands its discoverers `Plugin::Base#parse_source`. One example per place a plugin does:
# a whole run over a project whose file holds the shapes Ruby 4.0 accepts, asserting what that file contributes.
# (`rigor-factorybot`'s is in `factorybot_plugin_spec`.)
RSpec.describe "bundled plugins hand their readers the target parser" do
  include Rigor::IntegrationSupport::PluginHelpers

  before { Rigor::Plugin.unregister! }
  after { Rigor::Plugin.unregister! }

  def with_shapes(source) = source + PluginSourceParser::SHAPES

  # macOS spells the temp root through a symlink; the read policy compares the resolved path.
  def in_real_tmpdir
    Dir.mktmpdir { |dir| yield File.realpath(dir) }
  end

  # Runs the analysis and answers the fact the plugin published, which no diagnostic shows.
  def fact(name, files)
    captured = nil
    allow(Rigor::Plugin::Services).to receive(:new).and_wrap_original do |original, **kwargs|
      services = original.call(**kwargs)
      captured = services.fact_store
      services
    end
    in_real_tmpdir { |dir| run_plugin_in_dir(dir: dir, source: "1\n", files: files, paths: ["demo.rb", *files.keys]) }
    captured.read(plugin_id: plugin_class.manifest.id, name: name)
  end

  # The classes the plugin roots for `rigor unused`.
  def roots(files)
    in_real_tmpdir do |dir|
      materialize_files(dir, files)
      Dir.chdir(dir) do
        configuration = Rigor::Configuration.new(
          Rigor::Configuration::DEFAULTS.merge("paths" => [dir], "plugins" => ["rigor-#{plugin_class.manifest.id}"])
        )
        Rigor::Analysis::Reachability::PluginRoots.collect(
          configuration: configuration, plugin_requirer: build_plugin_requirer
        ).roots
      end
    end
  end

  describe "rigor-actionpack" do
    let(:plugin_class) { Rigor::Plugin::Actionpack }

    # Templates are claimed by project-relative path, so the run names `app` as `rigor check app` does.
    def run_app(files)
      in_real_tmpdir do |dir|
        materialize_files(dir, files)
        entry = { "gem" => "rigor-actionpack", "config" => { "view_type_checks" => true } }
        configuration = Rigor::Configuration.new(
          Rigor::Configuration::DEFAULTS.merge("paths" => ["app"], "plugins" => [entry])
        )
        Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil,
                                               plugin_requirer: build_plugin_requirer)
          guarded_run(runner, ["app"])
        end
      end
    end

    def undefined_in(result, path)
      result.diagnostics.select { |d| d.qualified_rule == "call.undefined-method" && d.path.end_with?(path) }
    end

    it "indexes a controller for filter validation" do
      controller = "class UsersController\n  before_action :authenticate!\n  def authenticate!; end\nend\n"
      result = run_app({ "app/controllers/users_controller.rb" => with_shapes(controller) })
      expect(plugin_diagnostics(result).map(&:rule)).to include("filter-call")
    end

    it "seeds a view's instance variables from a controller" do
      controller = "class WidgetsController\n  def show\n    @title = String.new\n  end\nend\n"
      result = run_app({ "app/controllers/widgets_controller.rb" => with_shapes(controller),
                         "app/views/widgets/show.html.erb" => "<%= @title.upcasee %>\n" })
      expect(undefined_in(result, "show.html.erb")).not_to be_empty
    end

    it "types a partial's local from a controller's render" do
      controller = "class WidgetsController\n  def show\n    " \
                   "render partial: \"widgets/card\", locals: { title: String.new }\n  end\nend\n"
      result = run_app({ "app/controllers/widgets_controller.rb" => with_shapes(controller),
                         "app/views/widgets/_card.html.erb" => "<%= title.upcasee %>\n" })
      expect(undefined_in(result, "_card.html.erb")).not_to be_empty
    end
  end

  describe "rigor-activerecord" do
    let(:plugin_class) { Rigor::Plugin::Activerecord }

    # A decorator outside the model paths makes the inflected table name unreliable, so no column is checked.
    def unknown_columns(extra)
      schema = "ActiveRecord::Schema.define do\n  create_table :posts do |t|\n    t.string :name\n  end\nend\n"
      model = "module Blog\n  class Post < ApplicationRecord\n  end\nend\n"
      files = { "db/schema.rb" => schema, "app/models/blog/post.rb" => model }.merge(extra)
      result = in_real_tmpdir { |dir| run_plugin_in_dir(dir: dir, source: "Blog::Post.where(bogus: 1)\n", files: files) }
      plugin_diagnostics(result).select { |d| d.rule == "unknown-column" }
    end

    it "reads a table_name_prefix declared outside the model paths" do
      expect(unknown_columns({})).not_to be_empty
      decorator = "module Blog\n  def self.table_name_prefix\n    \"blog_\"\n  end\nend\n"
      expect(unknown_columns({ "lib/blog.rb" => with_shapes(decorator) })).to be_empty
    end
  end

  describe "rigor-alba" do
    let(:plugin_class) { Rigor::Plugin::Alba }

    it "roots the resource an association infers" do
      files = {
        "app/resources/user_resource.rb" =>
          with_shapes("class UserResource\n  include Alba::Resource\n  many :articles\nend\n"),
        "app/resources/article_resource.rb" => "class ArticleResource\n  include Alba::Resource\nend\n"
      }
      expect(roots(files)).to include("ArticleResource")
    end
  end

  describe "rigor-pundit" do
    let(:plugin_class) { Rigor::Plugin::Pundit }

    it "roots the policy a controller authorizes against" do
      files = {
        "app/policies/post_policy.rb" =>
          "class ApplicationPolicy\nend\nclass PostPolicy < ApplicationPolicy\n  def update? = true\nend\n",
        "app/controllers/posts_controller.rb" =>
          with_shapes("class PostsController\n  def update\n    authorize(Post, :update)\n  end\nend\n")
      }
      expect(roots(files)).to include("PostPolicy")
    end
  end

  describe "rigor-typelizer" do
    let(:plugin_class) { Rigor::Plugin::Typelizer }

    it "roots a serializer that registers itself" do
      serializer = "class UserSerializer\n  include Typelizer::DSL\nend\n"
      expect(roots({ "app/serializers/user_serializer.rb" => with_shapes(serializer) })).to include("UserSerializer")
    end
  end

  describe "rigor-graphql" do
    let(:plugin_class) { Rigor::Plugin::Graphql }

    it "publishes the type table" do
      type = "class UserType < GraphQL::Schema::Object\n  field :name, String, null: false\nend\n"
      expect(fact(:graphql_type_table, { "types.rb" => with_shapes(type) })).to include("UserType")
    end
  end

  describe "rigor-dry-types" do
    let(:plugin_class) { Rigor::Plugin::DryTypes }

    it "publishes the alias table" do
      types = "module Types\n  include Dry.Types()\nend\n"
      expect(fact(:dry_type_aliases, { "types.rb" => with_shapes(types) })).to include("Types::String")
    end
  end

  describe "rigor-dry-schema" do
    let(:plugin_class) { Rigor::Plugin::DrySchema }

    it "publishes the schema table" do
      schema = "UserSchema = Dry::Schema.Params do\n  required(:name).filled(:string)\nend\n"
      expect(fact(:dry_schema_table, { "schemas.rb" => with_shapes(schema) })).to include("UserSchema")
    end
  end

  describe "rigor-dry-validation" do
    let(:plugin_class) { Rigor::Plugin::DryValidation }
    let(:contract) do
      with_shapes("class UserContract < Dry::Validation::Contract\n  params do\n    " \
                  "required(:name).filled(:string)\n  end\nend\n")
    end

    it "publishes the contract list" do
      expect(fact(:dry_validation_contracts, { "contract.rb" => contract })).to include("UserContract")
    end

    it "publishes the params table" do
      Rigor::Plugin.register(Rigor::Plugin::DrySchema)
      allow(Rigor::Plugin).to receive(:registered_for).and_call_original
      allow(Rigor::Plugin).to receive(:registered_for).with("dry-schema").and_return(Rigor::Plugin::DrySchema)
      expect(fact(:dry_validation_params, { "contract.rb" => contract })).to include("UserContract")
    end
  end

  describe "rigor-rails-routes" do
    let(:plugin_class) { Rigor::Plugin::RailsRoutes }

    def run_app(files, call)
      controller = "class GadgetsController\n  def index\n    #{call}\n  end\nend\n"
      files = files.merge("app/controllers/gadgets_controller.rb" => controller)
      result = in_real_tmpdir do |dir|
        run_plugin_in_dir(dir: dir, source: "1\n", files: files, paths: %w[demo.rb app])
      end
      plugin_diagnostics(result)
    end

    it "reads the helpers of a drawn routes partial" do
      diags = run_app({ "config/routes.rb" => "Rails.application.routes.draw do\n  draw :admin\nend\n",
                        "config/routes/admin.rb" => with_shapes("resources :gadgets\n") }, "gadgets_path")
      expect(diags.map(&:message)).to include(a_string_including("GET /gadgets"))
    end

    it "reads the helper methods a project defines" do
      helper = "module UrlHelper\n  def home_path = \"/\"\nend\n"
      diags = run_app({ "config/routes.rb" => "Rails.application.routes.draw do\n  resources :gadgets\nend\n",
                        "app/helpers/url_helper.rb" => with_shapes(helper) }, "home_path")
      expect(diags.select { |d| d.rule == "unknown-helper" }).to be_empty
    end

    it "reads the acronyms the inflections declare" do
      inflections = "ActiveSupport::Inflector.inflections do |inflect|\n  inflect.acronym \"API\"\nend\n"
      files = { "config/routes.rb" =>
                  "Rails.application.routes.draw do\n  namespace :api do\n    resources :users\n  end\nend\n",
                "config/initializers/inflections.rb" => with_shapes(inflections) }
      expect(roots(files)).to include("API::UsersController")
    end
  end
end
