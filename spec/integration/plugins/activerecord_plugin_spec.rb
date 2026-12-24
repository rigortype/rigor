# frozen_string_literal: true

# Integration spec for `plugins/rigor-activerecord/`. Reference coverage for the most architecturally complete
# v0.1.0 plugin example — combines `rigor-routes`-style IoBoundary + cache producer (twice — schema and model
# index), `rigor-lisp-eval`-style Prism DSL interpretation (the schema parser), and `rigor-statesman`-style
# two-pass discover-then-validate.

require "spec_helper"
require "fileutils"
require "tmpdir"
require "rigor/analysis/incremental_session"

# `ACTIVERECORD_PLUGIN_LIB` is also defined by `factorybot_plugin_spec.rb` (which consumes the activerecord
# plugin's `:model_index` facts). Guard against the double definition so running both specs in the same
# process does not warn `already initialized constant`.
unless defined?(ACTIVERECORD_PLUGIN_LIB)
  ACTIVERECORD_PLUGIN_LIB = File.expand_path("../../../plugins/rigor-activerecord/lib", __dir__)
end
$LOAD_PATH.unshift(ACTIVERECORD_PLUGIN_LIB) unless $LOAD_PATH.include?(ACTIVERECORD_PLUGIN_LIB)
require "rigor-activerecord"

DEFAULT_SCHEMA = <<~SCHEMA
  ActiveRecord::Schema[8.0].define(version: 2026_05_07_000000) do
    create_table "users", force: :cascade do |t|
      t.string  "name", null: false
      t.string  "email", null: false
      t.boolean "admin"
      t.timestamps
    end

    create_table "posts", force: :cascade do |t|
      t.string "title"
      t.text   "body"
      t.references "user", foreign_key: true
      t.timestamps
    end
  end
SCHEMA

DEFAULT_MODELS = {
  "app/models/application_record.rb" => <<~RUBY,
    class ApplicationRecord
    end
  RUBY
  "app/models/user.rb" => <<~RUBY,
    class User < ApplicationRecord
    end
  RUBY
  "app/models/post.rb" => <<~RUBY
    class Post < ApplicationRecord
    end
  RUBY
}.freeze

# `User has_many :posts`, `Post belongs_to :user`: the association examples' models.
ASSOCIATION_MODELS = {
  "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
  "app/models/user.rb" => "class User < ApplicationRecord\n  has_many :posts\nend\n",
  "app/models/post.rb" => "class Post < ApplicationRecord\n  belongs_to :user\nend\n"
}.freeze

USER_RBS_FOR_NARROWING = <<~RBS
  class User
    attr_accessor name: String
    attr_accessor email: String
  end
RBS

RSpec.describe "plugins/rigor-activerecord" do
  before { Rigor::Plugin.unregister! }
  after { Rigor::Plugin.unregister! }

  let(:plugin_class) { Rigor::Plugin::Activerecord }

  # `schema: nil` materialises NO `db/schema.rb`, which is how the reduced-mode examples build a project
  # that ships models but no committed schema (the DB-agnostic Rails pattern).
  def run_ar(source, schema: DEFAULT_SCHEMA, models: DEFAULT_MODELS, plugin_config: nil)
    files = models.dup
    files["db/schema.rb"] = schema if schema
    plugin_entry = plugin_config ? { "gem" => "rigor-activerecord", "config" => plugin_config } : nil
    run_plugin(source: source, plugin_entry: plugin_entry, files: files)
  end

  # Materialises the project files, runs the analyser directly, and returns `[result, model_index]` so the
  # AR-extension specs can assert against BOTH the diagnostic stream and the structured per-model state (enums
  # / scopes / validations / callbacks). The `model_index` accessor isn't surfaced through `run_plugin` because
  # the other plugin examples don't need it.
  def run_ar_with_index(source, models:, schema:)
    files = { "demo.rb" => source }.merge(models)
    files["db/schema.rb"] = schema if schema
    Dir.mktmpdir do |dir|
      materialize_files(dir, files)
      Dir.chdir(dir) do
        configuration = Rigor::Configuration.new(
          "paths" => ["demo.rb"],
          "plugins" => ["rigor-activerecord"]
        )
        runner = Rigor::Analysis::Runner.new(
          configuration: configuration, cache_store: nil,
          collect_stats: false,
          plugin_requirer: build_plugin_requirer
        )
        result = guarded_run(runner)
        plugin = runner.plugin_registry.find("activerecord")
        [result, plugin&.send(:model_index)]
      end
    end
  end

  def run_warm(dir, cache_root)
    Rigor::Plugin.unregister!
    store = Rigor::Cache::Store.new(root: cache_root)
    result = Dir.chdir(dir) do
      runner = Rigor::Analysis::Runner.new(
        configuration: Rigor::Configuration.new("paths" => ["demo.rb"], "plugins" => ["rigor-activerecord"]),
        cache_store: store, collect_stats: false, plugin_requirer: build_plugin_requirer
      )
      guarded_run(runner)
    end
    counters = store.stats.fetch(:by_producer)
                    .fetch(Rigor::Analysis::RunCacheKey::RUN_DIAGNOSTICS_PRODUCER_ID) { { hits: 0, misses: 0 } }
    [result, counters.slice(:hits, :misses)]
  end

  def unknown_column(result)
    result.diagnostics.find { |d| d.rule == "unknown-column" }
  end

  # The association models, optionally with an RBS signature for `Post`: where the model is RBS-known, a call
  # the plugin declines falls through to `singleton(Post)` / `Post` and can draw `call.undefined-method`.
  def find_diagnostics(source, post_sig: false)
    files = ASSOCIATION_MODELS.merge("db/schema.rb" => DEFAULT_SCHEMA)
    files["sig/post.rbs"] = "class Post\n  attr_accessor title: String\nend\n" if post_sig
    run_plugin(source: source, files: files, signature_paths: post_sig ? ["sig"] : nil).diagnostics
  end

  describe "recognised AR finder calls" do
    it "annotates `Model.find(id)` with the resolved table" do
      diags = plugin_diagnostics(run_ar("User.find(1)\n"))
      info = diags.find { |d| d.rule == "model-call" }
      expect(info.severity).to eq(:info)
      expect(info.message).to eq("`User.find` returns User (table: `users`)")
      expect(info.qualified_rule).to eq("plugin.activerecord.model-call")
    end

    it "annotates `Model.find_by(col: v)` with the matched column" do
      diags = plugin_diagnostics(run_ar("User.find_by(email: 'a')\n"))
      expect(diags.first.message).to eq("`User.find_by` (:email) on table `users`")
    end

    it "annotates `Model.where(col: v)` with the matched column" do
      diags = plugin_diagnostics(run_ar("User.where(admin: true)\n"))
      expect(diags.first.message).to eq("`User.where` (:admin) on table `users`")
    end

    it "recognises `t.references` columns as `<name>_id`" do
      diags = plugin_diagnostics(run_ar("Post.where(user_id: 1)\n"))
      expect(diags.first.message).to eq("`Post.where` (:user_id) on table `posts`")
    end

    it "uses the Inflector to derive `User → users` / `Post → posts`" do
      diags = plugin_diagnostics(run_ar("Post.find(42)\n"))
      expect(diags.first.message).to include("table: `posts`")
    end
  end

  describe "migration files are excluded from column validation" do
    # Rails migration files (`db/migrate/<timestamp>_*.rb`) and post-migration files reference the EVOLVING
    # schema at the time the migration ran. The current `db/schema.rb` may not have the columns those files
    # mention (the migration's purpose was often to add/remove them). Validating these files against the
    # current schema is a category error — the AR plugin must stay silent on them.

    let(:migration_source) { "Account.where(suspended: true)\n" }

    it "stays silent on `db/migrate/<timestamp>_*.rb` even when columns don't exist" do
      Dir.mktmpdir do |dir|
        plugin_class = Rigor::Plugin::Activerecord
        materialize_files(dir, "db/schema.rb" => DEFAULT_SCHEMA)
        FileUtils.mkdir_p(File.join(dir, "db", "migrate"))
        migration_path = File.join(dir, "db", "migrate", "20240101000001_test_migration.rb")
        File.write(migration_path, migration_source)
        Dir.chdir(dir) do
          configuration = Rigor::Configuration.new(
            "paths" => [migration_path],
            "plugins" => ["rigor-activerecord"]
          )
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: nil,
            plugin_requirer: lambda { |name|
              Rigor::Plugin.register(plugin_class) if File.basename(name, ".rb") == "rigor-activerecord"
              true
            }
          )
          result = guarded_run(runner)
          ar_diags = result.diagnostics.select { |d| d.source_family == "plugin.activerecord" }
          # Only the schema-loading info / load-error diagnostics may pass through; no per-file column errors.
          expect(ar_diags.select { |d| d.rule == "unknown-column" }).to be_empty
        end
      end
    end

    it "stays silent on `db/post_migrate/` files too" do
      Dir.mktmpdir do |dir|
        plugin_class = Rigor::Plugin::Activerecord
        materialize_files(dir, "db/schema.rb" => DEFAULT_SCHEMA)
        FileUtils.mkdir_p(File.join(dir, "db", "post_migrate"))
        path = File.join(dir, "db", "post_migrate", "20240102000001_cleanup.rb")
        File.write(path, migration_source)
        Dir.chdir(dir) do
          configuration = Rigor::Configuration.new(
            "paths" => [path],
            "plugins" => ["rigor-activerecord"]
          )
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: nil,
            plugin_requirer: lambda { |name|
              Rigor::Plugin.register(plugin_class) if File.basename(name, ".rb") == "rigor-activerecord"
              true
            }
          )
          ar_diags = guarded_run(runner).diagnostics.select { |d| d.source_family == "plugin.activerecord" }
          expect(ar_diags.select { |d| d.rule == "unknown-column" }).to be_empty
        end
      end
    end

    it "still fires unknown-column on a regular app/ file (precision floor)" do
      # `:emial` typo on User — pattern from the surrounding `unknown-column diagnostics` block, known to fire.
      diags = plugin_diagnostics(run_ar("User.where(emial: 'a')\n"))
      err = diags.find { |d| d.rule == "unknown-column" }
      expect(err).not_to be_nil
    end
  end

  describe "unknown-column diagnostics" do
    it "errors on a typo with a Levenshtein-suggested name" do
      diags = plugin_diagnostics(run_ar("User.where(emial: 'a')\n"))
      err = diags.find { |d| d.rule == "unknown-column" }
      expect(err.severity).to eq(:error)
      expect(err.message).to include("unknown column `emial`")
      expect(err.message).to include("did you mean `:email`?")
    end

    it "errors without a hint when no column is close enough" do
      diags = plugin_diagnostics(run_ar("User.where(foo_bar_baz_quux: 1)\n"))
      err = diags.find { |d| d.rule == "unknown-column" }
      expect(err.message).not_to include("did you mean")
    end

    it "fires once per unknown key in a multi-key call" do
      diags = plugin_diagnostics(run_ar("Post.where(title: 'x', invented: true)\n"))
      errors = diags.select { |d| d.rule == "unknown-column" }
      expect(errors.size).to eq(1)
      expect(errors.first.message).to include("`invented`")
    end

    it "does not fire on a nested / joined-table condition (`where(assoc: { ... })`)" do
      # `where(posts: { title: 'x' })` is a join condition — `posts` names a joined table, not a column on
      # `User` — so it must not read as an unknown column. Rails resolves the nested hash through the join.
      diags = plugin_diagnostics(run_ar("User.where(posts: { title: 'x' })\n"))
      expect(diags.find { |d| d.rule == "unknown-column" }).to be_nil
    end

    it "still fires unknown-column when the value is a non-hash literal" do
      # An Array value is an IN query on a real column, not a nested condition — a typo'd key still fires.
      diags = plugin_diagnostics(run_ar("User.where(rols: ['a', 'b'])\n"))
      expect(diags.find { |d| d.rule == "unknown-column" }).not_to be_nil
    end

    context "when create_table names its primary key with primary_key:" do
      let(:schema) do
        <<~SCHEMA
          ActiveRecord::Schema[8.1].define(version: 1) do
            create_table "settings", primary_key: "name", id: { type: :string, limit: 64 }, force: :cascade do |t|
              t.text "value"
            end
          end
        SCHEMA
      end
      let(:models) do
        {
          "app/models/setting.rb" => <<~RUBY
            class Setting < ActiveRecord::Base
              alias_attribute :key_name, :name
            end
          RUBY
        }
      end

      def unknown_columns(source)
        plugin_diagnostics(run_ar(source, schema: schema, models: models)).select { |d| d.rule == "unknown-column" }
      end

      it "does not fire on the primary key column" do
        expect(unknown_columns(%(Setting.find_by(name: "a")\n))).to be_empty
      end

      it "does not fire on an alias_attribute that targets the primary key" do
        expect(unknown_columns(%(Setting.where(key_name: "a")\n))).to be_empty
      end

      it "still fires on a typo" do
        expect(unknown_columns(%(Setting.find_by(nme: "a")\n)).map(&:message))
          .to contain_exactly(a_string_including("unknown column `nme`"))
      end

      it "types the primary key reader from the id: option" do
        result = run_ar(%(Setting.find("a").name.no_such_method\n), schema: schema, models: models)
        expect(result.diagnostics.map(&:message))
          .to include(a_string_including("undefined method `no_such_method' for String"))
      end

      it "types the id reader from the primary key's type" do
        result = run_ar("Rigor.dump_type(Setting.find(\"a\").id)\n", schema: schema, models: models)
        dumped = result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message)
        expect(dumped).to include(a_string_including("dump_type: String"))
      end

      it "does not report undefined-method on a String method called on id" do
        result = run_ar(%(Setting.find("a").id.upcase\n), schema: schema, models: models)
        expect(result.diagnostics.map(&:message).grep(/undefined method/)).to be_empty
      end
    end
  end

  describe "type-overridden columns (serialize / mount_uploader / custom attribute)" do
    # A `serialize` / `mount_uploader` / custom-`attribute` column is a rich object at runtime, not its SQL
    # scalar. Its `ruby_type` is remapped to `"Object"` so instance-side narrowing declines — else
    # `note.position.diff_refs` (position stored `text`, deserialized to a Position) false-positives. The
    # column stays queryable, so `where(col: ...)` still validates existence.
    let(:override_schema) do
      <<~SCHEMA
        ActiveRecord::Schema.define do
          create_table :users do |t|
            t.string :name
            t.string :email
            t.text   :prefs
            t.string :avatar
          end
        end
      SCHEMA
    end
    let(:override_models) do
      {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/user.rb" => <<~RUBY,
          class User < ApplicationRecord
            serialize :prefs
            mount_uploader :avatar, AvatarUploader
          end
        RUBY
        # A concern declares a serialize inside `included do` — the global-set collection must see it even
        # though the discoverer does not follow `include`.
        "app/models/concerns/positionable.rb" => <<~RUBY
          module Positionable
            extend ActiveSupport::Concern
            included do
              serialize :name, SomeCoder
            end
          end
        RUBY
      }
    end

    it "remaps serialize / mount_uploader / concern-serialized columns to Object, keeps scalars" do
      _result, index = run_ar_with_index("User.find(1)\n", models: override_models, schema: override_schema)
      user = index.find("User")
      expect(user.column("prefs").ruby_type).to eq("Object")  # serialize
      expect(user.column("avatar").ruby_type).to eq("Object") # mount_uploader
      expect(user.column("name").ruby_type).to eq("Object")   # concern `included do serialize :name`
    end

    it "keeps a normal column's schema type when nothing overrides it" do
      models = {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/user.rb" => "class User < ApplicationRecord\nend\n"
      }
      _result, index = run_ar_with_index("User.find(1)\n", models: models, schema: override_schema)
      expect(index.find("User").column("name").ruby_type).to eq("String")
    end

    # ADR-82 WD4 — the plugin recognises the reader (the schema declares the column) and knows it cannot
    # type it, which is exactly the `framework_dsl_boundary` cause: a macro-generated attribute whose value
    # crosses a DSL boundary and stays dynamic. Answering `Dynamic[top]` rather than declining is what makes
    # the engine attribute it; declining left the site in the generic catch-all and the whole
    # `enable_plugin` tractability category reading as empty on real apps.
    it "answers Dynamic[top] for a macro-typed column so the site is attributed to the DSL boundary" do
      _result, index = run_ar_with_index("User.find(1)\n", models: override_models, schema: override_schema)
      runner_plugin = Rigor::Plugin::Activerecord.allocate
      runner_plugin.instance_variable_set(:@model_index, index)

      call_node = Prism.parse("user.prefs").value.statements.body.first
      double_scope = Object.new
      double_scope.define_singleton_method(:type_of) { |_node| Rigor::Type::Combinator.nominal_of("User") }
      double_scope.define_singleton_method(:environment) { nil }
      type = runner_plugin.dynamic_return_type(
        call_node: call_node, scope: double_scope,
        receiver_type: Rigor::Type::Combinator.untyped
      )

      expect(type).to eq(Rigor::Type::Combinator.untyped)
    end

    # The control: answering the untypable column must not coarsen the columns the plugin CAN type.
    it "still narrows a plain scalar column to its nominal type" do
      _result, index = run_ar_with_index("User.find(1)\n", models: override_models, schema: override_schema)
      runner_plugin = Rigor::Plugin::Activerecord.allocate
      runner_plugin.instance_variable_set(:@model_index, index)

      call_node = Prism.parse("user.email").value.statements.body.first
      double_scope = Object.new
      double_scope.define_singleton_method(:type_of) { |_node| Rigor::Type::Combinator.nominal_of("User") }
      double_scope.define_singleton_method(:environment) { nil }
      type = runner_plugin.dynamic_return_type(
        call_node: call_node, scope: double_scope,
        receiver_type: Rigor::Type::Combinator.untyped
      )

      expect(type).to eq(Rigor::Type::Combinator.nominal_of("String"))
    end

    # Provenance-only: the site's TYPE is what dispatch would have widened to anyway, so the diagnostic
    # stream over a project that reads a macro-typed column must not move.
    it "leaves the diagnostic stream unchanged on a project that reads a macro-typed column" do
      source = "user = User.find(1)\nuser.prefs.fetch(:theme)\nuser.email.downcase\n"
      diags = run_ar(source, models: override_models, schema: override_schema).diagnostics

      expect(diags.map(&:rule)).not_to include("call.undefined-method")
      expect(diags.map(&:rule)).not_to include("call.possible-nil-receiver")
    end

    it "still validates existence of a type-overridden column (`where(col:)`)" do
      # Overriding the value type must not remove the column — a real key passes, a typo still fires.
      diags = plugin_diagnostics(run_ar("User.where(prefs: 1)\n", models: override_models, schema: override_schema))
      expect(diags.find { |d| d.rule == "unknown-column" }).to be_nil
    end
  end

  describe "wrong-arity diagnostics" do
    it "errors when `find` is called with no arguments" do
      diags = plugin_diagnostics(run_ar("User.find\n"))
      err = diags.find { |d| d.rule == "wrong-arity" }
      expect(err.severity).to eq(:error)
      expect(err.message).to eq("`User.find` expects at least 1 argument, got 0")
    end
  end

  describe "non-model receivers" do
    it "stays silent when the receiver is not a known model" do
      diags = plugin_diagnostics(run_ar("Random.where(foo: 1)\n"))
      expect(diags).to be_empty
    end

    it "stays silent when the receiver is a local variable" do
      diags = plugin_diagnostics(run_ar("user = User.new; user.where(foo: 1)\n"))
      expect(diags).to be_empty
    end
  end

  describe "explicit `self.table_name` override" do
    let(:user_with_override) do
      DEFAULT_MODELS.merge("app/models/user.rb" => <<~RUBY)
        class User < ApplicationRecord
          self.table_name = "people"
        end
      RUBY
    end

    let(:schema_with_people_table) do
      <<~SCHEMA
        ActiveRecord::Schema[8.0].define(version: 1) do
          create_table "people", force: :cascade do |t|
            t.string "given_name"
            t.string "surname"
          end
        end
      SCHEMA
    end

    it "resolves the override, not the inflected name" do
      diags = plugin_diagnostics(
        run_ar("User.where(given_name: 'A')\n", models: user_with_override, schema: schema_with_people_table)
      )
      expect(diags.first.message).to eq("`User.where` (:given_name) on table `people`")
    end
  end

  describe "configurable model_base_classes" do
    let(:custom_base_models) do
      {
        "app/models/db_record.rb" => "class DbRecord\nend\n",
        "app/models/widget.rb" => "class Widget < DbRecord\nend\n"
      }
    end

    it "discovers models whose superclass matches the configured list" do
      schema = <<~SCHEMA
        ActiveRecord::Schema[8.0].define(version: 1) do
          create_table "widgets", force: :cascade do |t|
            t.string "label"
          end
        end
      SCHEMA

      diags = plugin_diagnostics(
        run_ar("Widget.where(label: 'x')\n",
               schema: schema,
               models: custom_base_models,
               plugin_config: { "model_base_classes" => ["DbRecord"] })
      )
      expect(diags.first.message).to eq("`Widget.where` (:label) on table `widgets`")
    end
  end

  describe "graceful failure modes" do
    it "discloses a missing `db/schema.rb` at :info rather than crashing" do
      # No `files:` argument — no schema.rb gets written. Shipping raw migrations only and gitignoring
      # `db/schema.rb` is a supported Rails layout, not a misconfiguration, and the plugin still types
      # models from source in that mode — so the disclosure is graded `:info` (what the plugin recognised),
      # not `:warning` (the plugin could not run). The two grades that DO stay `:warning` — an unreadable
      # and an unparseable schema — are pinned below.
      result = run_plugin(source: "User.find(1)\n")
      notice = result.diagnostics.find { |d| d.rule == "load-error" }
      expect(notice.severity).to eq(:info)
      expect(notice.message).to include("db/schema.rb")
      expect(notice.message).to include("not found")
      expect(notice.message).to include("column checks")
    end

    it "keeps an unreadable schema at :warning (the actionable half of the grade split)" do
      # The schema path EXISTS and the user meant it to be read, so failing to read it is a real problem
      # even though reduced mode still applies. Without this sibling the `:info` regrade above would read as
      # "every schema-load disclosure is informational". `db/schema.rb` as a directory is the deterministic
      # way to make the read raise something other than ENOENT (`Errno::EISDIR` from `File.binread`).
      Dir.mktmpdir do |dir|
        materialize_files(dir, DEFAULT_MODELS)
        FileUtils.mkdir_p(File.join(dir, "db", "schema.rb"))
        File.write(File.join(dir, "demo.rb"), "User.find(1)\n")
        Dir.chdir(dir) do
          configuration = Rigor::Configuration.new(
            "paths" => ["demo.rb"], "plugins" => ["rigor-activerecord"]
          )
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: nil, collect_stats: false,
            plugin_requirer: build_plugin_requirer
          )
          result = guarded_run(runner)
          notice = result.diagnostics.find { |d| d.rule == "load-error" }
          expect(notice).not_to be_nil
          expect(notice.severity).to eq(:warning)
        end
      end
    end

    it "emits the load-error disclosure at most once across many analyzed files" do
      # Solidus monorepo / Redmine (migrations-only) scale: hundreds of files, but `db/schema.rb` absence is a
      # single project-global root cause. Pre-fix the plugin emitted `load-error` per file (346× on Redmine).
      result = run_plugin(
        source: "User.find(1)\n",
        files: { "extra1.rb" => "stuff\n", "extra2.rb" => "more\n", "extra3.rb" => "again\n" }
      )
      load_errors = result.diagnostics.select { |d| d.rule == "load-error" }
      expect(load_errors.size).to eq(1)
    end

    it "attempts the missing-schema read only once across many AR call sites" do
      # Regression: `schema_table_or_nil` is invoked per AR call site via `model_index`; before memoizing the
      # *failure* it re-read the missing schema and appended a fresh interpolated error string to
      # `@load_errors` on every call, growing it without bound (measured: 4.2 M retained strings / ~1.5 GB on
      # Redmine). The internal error list must stay at one entry no matter how many call sites run.
      source = (1..40).map { |i| "User.where(id: #{i})\n" }.join
      Dir.mktmpdir do |dir|
        materialize_files(dir, { "demo.rb" => source }) # no db/schema.rb
        Dir.chdir(dir) do
          configuration = Rigor::Configuration.new(
            "paths" => ["demo.rb"], "plugins" => ["rigor-activerecord"]
          )
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: nil, collect_stats: false,
            plugin_requirer: build_plugin_requirer
          )
          guarded_run(runner)
          plugin = runner.plugin_registry.find("activerecord")
          expect(plugin.instance_variable_get(:@load_errors).size).to eq(1)
        end
      end
    end
  end

  describe "reduced mode — no committed schema (#569)" do
    # A project that ships raw migrations and gitignores `db/schema.rb` (Redmine) used to get NOTHING from
    # this plugin: `model_index` short-circuited on the missing schema, so even `Project.find` — a call the
    # plugin fully models — stayed opaque. The schema gates the COLUMN surface only; table names, finders,
    # scopes and associations are all derived from project SOURCE. Reduced mode keeps those and lets the
    # column surface decline exactly as an unrecognised column already does.
    #
    # Every example below is paired with a schema-PRESENT sibling on the same fixture, so "the reduced mode
    # answers X" is always read against "the full mode answers Y".

    let(:reduced_models) do
      {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/user.rb" => <<~RUBY,
          class User < ApplicationRecord
            has_many :posts
            scope :admins, -> { where(admin: true) }
          end
        RUBY
        "app/models/post.rb" => <<~RUBY
          class Post < ApplicationRecord
            belongs_to :user
          end
        RUBY
      }
    end

    let(:reduced_schema) do
      <<~SCHEMA
        ActiveRecord::Schema[8.0].define(version: 2026_09_01_000000) do
          create_table "users", force: :cascade do |t|
            t.string  "name"
            t.boolean "admin"
          end

          create_table "posts", force: :cascade do |t|
            t.string "title"
            t.references "user", foreign_key: true
          end
        end
      SCHEMA
    end

    # The inferred type at a `Rigor.dump_type(...)` call, as the engine's own `dump-type` rule renders it.
    # This is the only channel that can tell `Dynamic` (what reduced mode used to produce everywhere) apart
    # from a real contributed type; a `call.undefined-method` probe would conflate `String` with `Constant`.
    def dumped_types(source, schema:)
      result = run_ar(source, schema: schema, models: reduced_models)
      result.diagnostics
            .select { |d| d.qualified_rule == "dump.type" }
            .map { |d| d.message.sub("dump_type: ", "") }
    end

    describe "must fire — the source-derived surface stays live without a schema" do
      it "types `Model.find(id)` as the model in both modes" do
        source = "Rigor.dump_type(User.find(1))\n"
        expect(dumped_types(source, schema: nil)).to eq(["User"])
        expect(dumped_types(source, schema: reduced_schema)).to eq(["User"])
      end

      it "types a declared `scope` call as the same relation in both modes" do
        source = "Rigor.dump_type(User.admins)\n"
        reduced = dumped_types(source, schema: nil)
        expect(reduced).to eq(dumped_types(source, schema: reduced_schema))
        expect(reduced.first).to include("User")
        expect(reduced.first).not_to include("untyped")
      end

      it "types a `has_many` association read as the same relation in both modes" do
        source = <<~RUBY
          user = User.find(1)
          Rigor.dump_type(user.posts)
        RUBY
        reduced = dumped_types(source, schema: nil)
        expect(reduced).to eq(dumped_types(source, schema: reduced_schema))
        expect(reduced.first).to include("Post")
      end

      it "types a `belongs_to` association read as the target model in both modes" do
        source = <<~RUBY
          post = Post.find(1)
          Rigor.dump_type(post.user)
        RUBY
        expect(dumped_types(source, schema: nil)).to eq(["User"])
        expect(dumped_types(source, schema: reduced_schema)).to eq(["User"])
      end

      it "still recognises the AR call itself (model-call info survives the missing schema)" do
        diags = plugin_diagnostics(run_ar("User.find(1)\n", schema: nil, models: reduced_models))
        info = diags.find { |d| d.rule == "model-call" }
        expect(info).not_to be_nil
        expect(info.message).to include("returns User (table: `users`)")
      end
    end

    describe "must decline — the column surface stands down exactly as an unknown column does" do
      it "leaves a column reader untyped without a schema, and types it with one" do
        source = <<~RUBY
          user = User.find(1)
          Rigor.dump_type(user.name)
        RUBY
        # `Dynamic[top]` means the plugin contributed nothing and the call fell back to the analyzer's own
        # dispatch — precisely what a column the schema does not declare already produces.
        expect(dumped_types(source, schema: nil)).to eq(["Dynamic[top]"])
        expect(dumped_types(source, schema: reduced_schema)).to eq(["String"])
      end

      it "does not fire unknown-column without a schema, and does fire with one" do
        typo = "User.where(emial: 'a')\n"
        reduced = plugin_diagnostics(run_ar(typo, schema: nil, models: reduced_models))
        full = plugin_diagnostics(run_ar(typo, schema: reduced_schema, models: reduced_models))
        expect(reduced.find { |d| d.rule == "unknown-column" }).to be_nil
        expect(full.find { |d| d.rule == "unknown-column" }).not_to be_nil
      end
    end

    describe "the index itself" do
      it "reports columns_known? false without a schema and true with one" do
        _result, reduced = run_ar_with_index("x = 1\n", models: reduced_models, schema: nil)
        _result, full = run_ar_with_index("x = 1\n", models: reduced_models, schema: reduced_schema)
        expect(reduced.columns_known?).to be(false)
        expect(full.columns_known?).to be(true)
      end

      it "keeps every source-derived field and empties only the columns" do
        _result, index = run_ar_with_index("x = 1\n", models: reduced_models, schema: nil)
        user = index.find("User")
        expect(user.table_name).to eq("users")
        expect(user.scopes).to eq(["admins"])
        expect(user.association_names).to eq(["posts"])
        expect(user.column_names).to be_empty
      end
    end

    describe "ADR-9 fact publication stays withheld in reduced mode" do
      # Every consumer reads `columns:` as authoritative: rigor-actionpack fires `unknown-permit-key` on a
      # `permit(:title)` key that is not in it, rigor-shoulda-matchers fires `unknown-column` on a
      # `have_db_column(:title)` matcher. Publishing the reduced index's EMPTY column set would turn this
      # precision win into a false positive on every strong-parameter key in the project, so the fact stays
      # unpublished — exactly where those consumers already are on a schema-less target.
      it "withholds the fact without a schema and publishes it with one" do
        expect(published_model_index(schema: nil)).to be_nil
        expect(published_model_index(schema: reduced_schema)).to include("User")
      end

      def published_model_index(schema:)
        published = :unset
        consumer = Class.new(Rigor::Plugin::Base) do
          manifest(
            id: "reduced-consumer", version: "0.1.0",
            consumes: [{ plugin_id: "activerecord", name: :model_index, optional: true }]
          )
        end
        consumer.define_method(:prepare) do |services|
          published = services.fact_store.read(plugin_id: "activerecord", name: :model_index)
        end
        stub_const("FakeReducedConsumerPlugin", consumer)
        run_with_consumer(consumer, schema: schema)
        published == :unset ? nil : published
      end

      def run_with_consumer(consumer, schema:)
        Rigor::Plugin.unregister!
        files = reduced_models.merge("demo.rb" => "x = 1\n")
        files["db/schema.rb"] = schema if schema
        Dir.mktmpdir do |dir|
          materialize_files(dir, files)
          Dir.chdir(dir) do
            configuration = Rigor::Configuration.new(
              Rigor::Configuration::DEFAULTS.merge(
                "paths" => ["demo.rb"],
                "plugins" => %w[rigor-activerecord rigor-reduced-consumer]
              )
            )
            runner = Rigor::Analysis::Runner.new(
              configuration: configuration, cache_store: nil, collect_stats: false,
              plugin_requirer: lambda { |name|
                case File.basename(name, ".rb")
                when "rigor-activerecord" then Rigor::Plugin.register(Rigor::Plugin::Activerecord)
                when "rigor-reduced-consumer" then Rigor::Plugin.register(consumer)
                end
                true
              }
            )
            guarded_run(runner)
          end
        end
      end
    end
  end

  describe "class-side `table_name` / `quoted_table_name` (#569 follow-on)" do
    # `Model.table_name` was the single largest opaque call family on a schema-less project (517
    # named-receiver sites on Redmine). The index already resolves the name, so the call can be typed —
    # but only PINNED to that exact string where the source SAYS the name. `Entry#table_name_exact?` is
    # declared-only: a String-literal `self.table_name =` on the class or an STI ancestor, with no computed
    # override anywhere in the chain. An inflected name is never pinned, and the schema is not admitted as
    # corroboration for one (see the `users` example below).

    let(:tn_models) do
      {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        # Inflected to `users`, which the schema below DOES declare — and still must not pin.
        "app/models/user.rb" => "class User < ApplicationRecord\nend\n",
        # Declared, and deliberately DISAGREEING with the inflection (`legacy_people`), so an assertion on
        # "people" cannot pass by accident.
        "app/models/legacy_person.rb" => <<~RUBY,
          class LegacyPerson < ApplicationRecord
            self.table_name = "people"
          end
        RUBY
        # STI child of a declared-name root: shares the root's table.
        "app/models/employee.rb" => "class Employee < LegacyPerson\nend\n",
        # The three computed-override spellings. Each sits UNDER a declared literal — an ancestor's in the
        # first two, its own in the third — so the chain walk does find a literal and the examples below
        # fail without the computed guard rather than passing for the trivial reason.
        "app/models/tenant_base.rb" => <<~RUBY,
          class TenantBase < ApplicationRecord
            self.table_name = "tenants"
          end
        RUBY
        "app/models/tenant.rb" => <<~'RUBY',
          class Tenant < TenantBase
            self.table_name = "#{Current.tenant}_tenants"
          end
        RUBY
        "app/models/shard_base.rb" => <<~RUBY,
          class ShardBase < ApplicationRecord
            self.table_name = "shards"
          end
        RUBY
        "app/models/shard.rb" => <<~'RUBY',
          class Shard < ShardBase
            def self.table_name
              "shard_#{Current.id}"
            end
          end
        RUBY
        "app/models/ledger.rb" => <<~'RUBY'
          class Ledger < ApplicationRecord
            self.table_name = "ledgers_v1"

            class << self
              def table_name
                "ledgers_#{Current.era}"
              end
            end
          end
        RUBY
      }
    end

    let(:tn_schema) do
      <<~SCHEMA
        ActiveRecord::Schema[8.0].define(version: 2026_09_01_000001) do
          create_table "users", force: :cascade do |t|
            t.string "name"
          end

          create_table "people", force: :cascade do |t|
            t.string "given_name"
          end

          create_table "tenants", force: :cascade do |t|
            t.string "label"
          end

          create_table "shards", force: :cascade do |t|
            t.string "label"
          end

          create_table "ledgers", force: :cascade do |t|
            t.string "label"
          end
        end
      SCHEMA
    end

    def tn_types(source, schema:)
      run_ar(source, schema: schema, models: tn_models)
        .diagnostics
        .select { |d| d.qualified_rule == "dump.type" }
        .map { |d| d.message.sub("dump_type: ", "") }
    end

    describe "must fire — the name is pinned where it is exactly known" do
      it "pins a source-declared `self.table_name` in BOTH modes" do
        source = "Rigor.dump_type(LegacyPerson.table_name)\n"
        expect(tn_types(source, schema: nil)).to eq(['"people"'])
        expect(tn_types(source, schema: tn_schema)).to eq(['"people"'])
      end

      it "pins an STI child to its root's declared table" do
        expect(tn_types("Rigor.dump_type(Employee.table_name)\n", schema: nil)).to eq(['"people"'])
      end
    end

    describe "must not pin — anything short of a source declaration widens instead of guessing" do
      it "answers String for an inflected name in BOTH modes, schema table or not" do
        # The opacity is still closed (`Dynamic[top]` is what this call produced before), but the exact
        # string is unknown, and a `users` table in the schema is NOT evidence that it is `User`'s: under an
        # `ApplicationRecord` with `self.table_name_prefix = "app_"`, `User` really reads `app_users` while
        # a `users` table declared by some other model would "corroborate" the inflection — and the pin
        # would fold `User.table_name == "app_users"` always-falsey on working code. Prefix / suffix /
        # namespace derivation is not reachably airtight, so no inflected name is ever pinned.
        source = "Rigor.dump_type(User.table_name)\n"
        expect(tn_types(source, schema: nil)).to eq(["String"])
        expect(tn_types(source, schema: tn_schema)).to eq(["String"])
      end

      it "never pins `quoted_table_name` — the quoting is adapter-dependent" do
        source = "Rigor.dump_type(LegacyPerson.quoted_table_name)\n"
        expect(tn_types(source, schema: nil)).to eq(["String"])
        expect(tn_types(source, schema: tn_schema)).to eq(["String"])
      end

      it "contributes nothing on a receiver that is not a discovered model" do
        expect(tn_types("Rigor.dump_type(Widget.table_name)\n", schema: tn_schema)).to eq(["Dynamic[top]"])
      end

      # The three computed-override spellings, each over a chain that DOES carry a declared literal — so
      # without the `table_name_computed` guard the chain walk finds that literal and pins it, and each
      # example fails. `LegacyPerson` above is the must-still-pin sibling: a literal with nothing computing
      # over it still pins.
      it "refuses when a non-literal `self.table_name =` overrides an ancestor's declaration" do
        # `Tenant`'s chain declares `"tenants"` on `TenantBase`, but `Tenant` assigns a computed name, so
        # `"tenants"` is not what the app reads. Pinning it would fold `Tenant.table_name == "acme_tenants"`
        # always-falsey.
        expect(tn_types("Rigor.dump_type(Tenant.table_name)\n", schema: tn_schema)).to eq(["String"])
      end

      it "refuses when a `def self.table_name` overrides an ancestor's declaration" do
        expect(tn_types("Rigor.dump_type(Shard.table_name)\n", schema: tn_schema)).to eq(["String"])
      end

      it "refuses the `class << self; def table_name` spelling over the class's own declaration" do
        expect(tn_types("Rigor.dump_type(Ledger.table_name)\n", schema: tn_schema)).to eq(["String"])
      end
    end
  end

  describe "a chained scope whose name collides with Kernel (ADR-26 signature half)" do
    # Found by the #569 corpus run on Redmine: `Issue.visible.open` is a declared scope taking `*args`, but
    # once `.visible` types to `ActiveRecord::Relation[Issue]` the chained `open` resolves through the
    # Relation's ancestry to `Kernel#open` and gets checked against `(String, ...)` — three
    # `call.wrong-arity` ERRORS on correct code, plus `call.argument-type-mismatch` on `open(false)`. The
    # collision set is every Object/Kernel name (`open`, `select`, `test`, `format`, `p`, `system`, …), so
    # this is a class of wrong-signature errors, not a strict reading of a real one.
    #
    # `ActiveRecord::Relation` is already an ADR-26 `open_receivers:` class, which exempted it from
    # `call.undefined-method`; `ReceiverPredicates.unauthoritative_inherited_signature?` now extends that to the two
    # rules that read a resolved SIGNATURE — but only for a name the open class INHERITED. A method the
    # Relation itself declares keeps its arity check, which is the must-still-fire sibling below.

    let(:collision_models) do
      {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/issue.rb" => <<~RUBY
          class Issue < ApplicationRecord
            scope :visible, -> { where(closed: false) }
            scope :open, ->(*args) { where(closed: false) }
            scope :assigned_to, ->(user) { where(user: user) }
          end
        RUBY
      }
    end

    def collision_diagnostics(source)
      run_ar(source, schema: nil, models: collision_models).diagnostics
    end

    it "does not fire wrong-arity on a chained scope named after a Kernel method" do
      diags = collision_diagnostics("Issue.visible.open\n")
      expect(diags.select { |d| d.rule == "call.wrong-arity" }).to be_empty
    end

    it "does not fire argument-type-mismatch on that same call with an argument" do
      diags = collision_diagnostics("Issue.visible.open(false)\n")
      expect(diags.select { |d| d.rule == "call.argument-type-mismatch" }).to be_empty
    end

    it "still types the chained scope as the relation (the suppression loses no precision)" do
      diags = collision_diagnostics("Rigor.dump_type(Issue.visible.open)\n")
      dumped = diags.select { |d| d.qualified_rule == "dump.type" }.map(&:message)
      expect(dumped).to eq(["dump_type: ActiveRecord::Relation[Issue]"])
    end

    it "STILL fires wrong-arity for a method the Relation itself declares" do
      # `limit` is in the plugin's own bundled `sig/active_record/relation.rbs`, so its signature IS
      # authoritative for a Relation receiver. Without this sibling the examples above would be satisfied by
      # simply switching the rule off for `ActiveRecord::Relation`.
      diags = collision_diagnostics("Issue.visible.limit\n")
      arity = diags.select { |d| d.rule == "call.wrong-arity" }
      expect(arity.size).to eq(1)
      expect(arity.first.message).to include("`limit'")
      expect(arity.first.message).to include("ActiveRecord::Relation")
    end

    it "leaves the rule intact on an ordinary closed receiver" do
      # Guards against the guard being read as "arity checking is off whenever a plugin is loaded".
      diags = collision_diagnostics("[1].rotate(1, 2)\n")
      expect(diags.select { |d| d.rule == "call.wrong-arity" }.size).to eq(1)
    end
  end

  describe "an association proxy's overrides (a declaration holds for every run-time class)" do
    # `user.posts` types as `ActiveRecord::Relation[Post]` but returns a `CollectionProxy`, and a call on it is
    # checked against the parameter list the bundled `relation.rbs` declares. That list has to accept every
    # argument a proxy override accepts (`docs/internal-spec/plugin.md`, the `signature_paths` manifest row):
    # the proxy's `delete_all(dependent = nil)` used to draw `call.wrong-arity (given 1, expected 0)`.

    let(:association_models) { ASSOCIATION_MODELS }

    # Every example reads `user.posts` off the same local, so the siblings that must still type and fire
    # also prove the no-fire example's receiver reached the Relation signature.
    def association_diagnostics(body)
      run_ar("user = User.find(1)\n#{body}", models: association_models).diagnostics
    end

    def wrong_arity(body)
      association_diagnostics(body).select { |d| d.rule == "call.wrong-arity" }
    end

    it "does not fire wrong-arity on a proxy call Rails accepts" do
      body = <<~RUBY
        post = Post.find(1)
        user.posts.delete_all
        user.posts.delete_all(:delete_all)
        user.posts.delete_all(:nullify)
        user.posts.last(2)
        user.posts.take(2)
        user.posts.find(1, 2)
        user.posts.size
        user.posts.include?(post)
        user.posts.reload
        user.posts.reset
        user.posts.build(title: "x")
        user.posts.create(title: "x")
        user.posts.create!(title: "x")
        user.posts.destroy_all
      RUBY
      expect(wrong_arity(body)).to be_empty
    end

    it "keeps the declared return type when the proxy's argument is passed" do
      diags = association_diagnostics("Rigor.dump_type(user.posts.delete_all(:nullify))\n")
      dumped = diags.select { |d| d.qualified_rule == "dump.type" }.map(&:message)
      expect(dumped).to eq(["dump_type: Integer"])
    end

    it "STILL fires wrong-arity past the proxy's own arity" do
      # Without this sibling, the examples above would pass if arity checking were switched off for the Relation.
      arity = wrong_arity("user.posts.delete_all(:nullify, 1)\n")
      expect(arity.size).to eq(1)
      expect(arity.first.message).to include("`delete_all'", "expected 0..1")
    end

    it "accepts the proxy's argument on the relations that do not override delete_all" do
      # The accepted trade: both calls raise ArgumentError at run time, but they share the proxy's type, so the
      # widened signature admits them. Flip this if an association reader ever gets a type of its own.
      body = <<~RUBY
        user.posts.where(title: "x").delete_all(:nullify)
        Post.where(title: "x").delete_all(:nullify)
      RUBY
      expect(wrong_arity(body)).to be_empty
    end
  end

  describe "the Relation signature's `find` by arity, and `arel`'s argument" do
    # `find(1, 2)` returns an Array, and the bundled signature typed it as the element. Where the model has
    # an RBS signature, an Array method on the result drew `call.undefined-method`. The class-side
    # `Post.find(1, 2)`, which the plugin types itself, answered the same way. A single argument keeps the
    # element type on purpose: see the comment on `find` in `relation.rbs`.

    def dumped(source)
      find_diagnostics(source).select { |d| d.qualified_rule == "dump.type" }.map(&:message)
    end

    def rule_hits(source, rule, post_sig: false)
      find_diagnostics(source, post_sig: post_sig).select { |d| d.rule == rule }
    end

    it "types two or more ids as an Array of the element, on either side of the model" do
      source = <<~RUBY
        user = User.find(1)
        Rigor.dump_type(user.posts.find(1, 2))
        Rigor.dump_type(user.posts.find(1, 2, 3))
        Rigor.dump_type(Post.where(title: "x").find(1, 2))
        Rigor.dump_type(Post.find(1, 2))
        class Post
          def self.pair(a, b) = Rigor.dump_type(find(a, b))
        end
      RUBY
      expect(dumped(source)).to eq(["dump_type: Array[Post]"] * 5)
    end

    it "keeps one id, an untyped id and a lone splat as the element" do
      # `find(id)` is the pin that matters. An overload keyed on an Array argument would also be selected for
      # this untyped `id`, and the joined return would lose `Post`.
      source = <<~RUBY
        class Lookup
          def self.run(id, ids)
            user = User.find(1)
            Rigor.dump_type(user.posts.find(1))
            Rigor.dump_type(user.posts.find(id))
            Rigor.dump_type(user.posts.find(*ids))
            Rigor.dump_type(Post.find(id))
            Rigor.dump_type(Post.find(*ids))
          end
        end
      RUBY
      expect(dumped(source)).to eq(["dump_type: Post"] * 5)
    end

    # #1801 lets the engine read a splat as any number of arguments; the relation side keeps the bundled `find`'s
    # policy of counting it, and a `**` hash, as one argument, as the class side does.
    it "counts a splat as one argument on the relation side" do
      source = <<~RUBY
        class Lookup
          def self.run(id, ids, args, opts)
            user = User.find(1)
            Rigor.dump_type(user.posts.find(id, *ids))
            Rigor.dump_type(user.posts.find(*args, **opts))
            Rigor.dump_type(user.posts.where(title: "x").find(*ids))
            Rigor.dump_type(Post.where(title: "x").find(id, *ids))
          end
        end
      RUBY
      expect(dumped(source)).to eq(["dump_type: Array[Post]", "dump_type: Array[Post]", "dump_type: Post",
                                    "dump_type: Array[Post]"])
    end

    it "leaves a model's own two-argument `self.find` to the model" do
      # The Array reading describes Rails' `find`. This `find(owner, id)` returns one record.
      source = <<~RUBY
        class Post
          def self.find(owner, id) = where(user: owner).find_by!(id: id)
        end
        Rigor.dump_type(Post.find(User.find(1), 1))
      RUBY
      expect(dumped(source)).to eq(["dump_type: Post"])
    end

    it "makes no Array note for a model's own two-argument `self.find`, and keeps the one-id note" do
      # One id still types as the model under an override, so its note stays.
      source = <<~RUBY
        class Post
          def self.find(owner, id) = where(user: owner).find_by!(id: id)
        end
        Post.find(User.find(1), 1)
        Post.find
        Post.find(1)
      RUBY
      diags = find_diagnostics(source)
      expect(diags.select { |d| d.rule == "wrong-arity" }).to be_empty
      expect(diags.select { |d| d.rule == "model-call" }.map { |d| [d.line, d.message] })
        .to eq([[4, "`User.find` returns User (table: `users`)"], [6, "`Post.find` returns Post (table: `posts`)"]])
    end

    it "names the Array in the class-side `find`'s model-call note" do
      notes = rule_hits("Post.find(1, 2)\nPost.find(1)\n", "model-call").map(&:message)
      expect(notes).to eq(["`Post.find` returns Array[Post] (table: `posts`)",
                           "`Post.find` returns Post (table: `posts`)"])
    end

    it "does not report an Array method on the result of several ids" do
      source = <<~RUBY
        user = User.find(1)
        user.posts.find(1, 2).each { |post| post.title }
        user.posts.find(1, 2, 3).map(&:title)
        Post.find(1, 2).each { |post| post.title }
      RUBY
      expect(rule_hits(source, "call.undefined-method", post_sig: true)).to be_empty
    end

    it "STILL reports an Array method on the result of one id" do
      # Without this sibling, the example above would pass if the model's signature were never loaded.
      source = <<~RUBY
        User.find(1).posts.find(1).each { |post| post.title }
        Post.find(1).each { |post| post.title }
      RUBY
      hits = rule_hits(source, "call.undefined-method", post_sig: true)
      expect(hits.map(&:message)).to eq(["undefined method `each' for Post"] * 2)
    end

    it "accepts `arel`'s optional argument, and no more" do
      source = <<~RUBY
        user = User.find(1)
        user.posts.arel(nil)
        Post.where(title: "x").arel(nil)
        Post.all.arel(nil, 1)
      RUBY
      arity = rule_hits(source, "call.wrong-arity")
      expect(arity.map(&:line)).to eq([4])
      expect(arity.first.message).to include("`arel'", "expected 0..1")
    end
  end

  describe "the block form of `select` (#1408)" do
    # With a block, `select` is `Enumerable#select` over the loaded records and returns an Array; without one it
    # is the query builder. The bundled signature typed every form as the relation.

    def dumped(source)
      find_diagnostics(source).select { |d| d.qualified_rule == "dump.type" }.map(&:message)
    end

    it "types the block form as an Array of the element, on either side of the model" do
      source = <<~RUBY
        user = User.find(1)
        Rigor.dump_type(Post.where(title: "x").select { |post| post.title == "x" })
        Rigor.dump_type(Post.all.select(&:title))
        Rigor.dump_type(user.posts.select { |post| post.title == "x" })
        Rigor.dump_type(Post.select { |post| post.title == "x" })
        Rigor.dump_type(Post.select(&:title))
        class Post
          def self.titled = Rigor.dump_type(select { |post| post.title == "x" })
        end
      RUBY
      expect(dumped(source)).to eq(["dump_type: Array[Post]"] * 6)
    end

    it "keeps the builder form as the relation" do
      source = <<~RUBY
        user = User.find(1)
        Rigor.dump_type(Post.where(title: "x").select(:title))
        Rigor.dump_type(user.posts.select(:title, :body))
        Rigor.dump_type(Post.select(:title))
        class Post
          def self.titles = Rigor.dump_type(select(:title))
        end
      RUBY
      expect(dumped(source)).to eq(["dump_type: ActiveRecord::Relation[Post]"] * 4)
    end

    it "yields the element to a relation's block" do
      source = "Post.all.select { |post| Rigor.dump_type(post) }\n"
      expect(dumped(source)).to eq(["dump_type: Post"])
    end

    it "types fields next to a block as the Array" do
      # activerecord 8.1.3.1 raises `ArgumentError` here and Rails 4 returned the Array, so the Array holds on both.
      source = <<~RUBY
        Rigor.dump_type(Post.all.select(:title) { |post| post.title == "x" })
        Rigor.dump_type(Post.select(:title) { |post| post.title == "x" })
      RUBY
      expect(dumped(source)).to eq(["dump_type: Array[Post]"] * 2)
    end

    it "leaves the block forms to a model's own `self.select`" do
      # As with `find`, the veto covers the forms the plugin answers as Enumerable's; the builder form stays the
      # relation, as `find`'s one-id form stays the model.
      source = <<~RUBY
        class Post
          def self.select(*) = :own
        end
        Rigor.dump_type(Post.select(:title) { |post| post.title == "x" })
        Rigor.dump_type(Post.select { |post| post.title == "x" })
      RUBY
      expect(dumped(source)).to eq(["dump_type: :own"] * 2)
    end

    it "draws no ivar-write mismatch between a block `select` and `to_a`" do
      # The redmine `WorkflowsController#find_roles` shape.
      source = <<~RUBY
        class RolesFinder
          def run(ids)
            if ids.empty?
              @roles = Post.where(title: "x").select(&:title)
            else
              @roles = Post.where(id: ids).to_a
            end
          end
        end
      RUBY
      expect(find_diagnostics(source).select { |d| d.rule == "def.ivar-write-mismatch" }).to be_empty
    end
  end

  describe "the block form of `find`" do
    # With a block, `Model.find` and `Relation#find` are `Enumerable#find` over the loaded records: no id, and
    # the element or `nil` back. The class-side form drew `wrong-arity`, and, where the model has an RBS
    # signature, `call.undefined-method` too: the plugin declined it and `singleton(Post)` declares no `find`.

    def dumped(source)
      find_diagnostics(source).select { |d| d.qualified_rule == "dump.type" }.map(&:message)
    end

    def rule_hits(source, rule, post_sig: true)
      find_diagnostics(source, post_sig: post_sig).select { |d| d.rule == rule }
    end

    it "reports neither `wrong-arity` nor an undefined `find` on the block form" do
      source = <<~RUBY
        Post.find { |post| post.title == "x" }
        Post.find(&:title)
      RUBY
      expect(rule_hits(source, "wrong-arity")).to be_empty
      expect(rule_hits(source, "call.undefined-method")).to be_empty
    end

    it "STILL reports `Post.find` with no arguments and no block" do
      # The same harness and signature as the example above, so that one cannot pass by never running the check.
      hits = rule_hits("Post.find\n", "wrong-arity")
      expect(hits.map(&:message)).to eq(["`Post.find` expects at least 1 argument, got 0"])
    end

    it "types the block form as the element or nil, on either side of the model" do
      source = <<~RUBY
        user = User.find(1)
        Rigor.dump_type(Post.find { |post| post.title == "x" })
        Rigor.dump_type(Post.find(&:title))
        Rigor.dump_type(Post.where(title: "x").find { |post| post.title == "x" })
        Rigor.dump_type(user.posts.find { |post| post.title == "x" })
        class Post
          def self.titled = Rigor.dump_type(find { |post| post.title == "x" })
        end
      RUBY
      expect(dumped(source)).to eq(["dump_type: Post?"] * 5)
    end

    it "yields the element to a relation's block" do
      source = "Post.all.find { |post| Rigor.dump_type(post) }\n"
      expect(dumped(source)).to eq(["dump_type: Post"])
    end

    it "does not claim a type for the `ifnone` argument's form" do
      source = <<~RUBY
        Rigor.dump_type(Post.find(-> { 0 }) { |post| post.title == "x" })
        Rigor.dump_type(Post.all.find(-> { 0 }) { |post| post.title == "x" })
      RUBY
      expect(dumped(source)).to eq(["dump_type: Dynamic[top]"] * 2)
    end

    it "leaves a model's own `self.find` to the model" do
      source = <<~RUBY
        class Post
          def self.find(*) = :own
        end
        Rigor.dump_type(Post.find { |post| post.title == "x" })
      RUBY
      expect(dumped(source)).to eq(["dump_type: :own"])
    end

    it "makes no nil-arm note for a model's own `self.find`" do
      source = <<~RUBY
        class Post
          def self.find(*) = :own
        end
        Post.find { |post| post.title == "x" }
        Post.find(1)
      RUBY
      notes = rule_hits(source, "model-call")
      expect(notes.map { |d| [d.line, d.message] }).to eq([[5, "`Post.find` returns Post (table: `posts`)"]])
    end

    it "names the nil arm in the model-call note, and makes none for the `ifnone` form" do
      source = <<~RUBY
        Post.find { |post| post.title == "x" }
        Post.find(-> { 0 }) { |post| post.title == "x" }
      RUBY
      notes = rule_hits(source, "model-call")
      expect(notes.map { |d| [d.line, d.message] }).to eq([[1, "`Post.find` returns Post | nil (table: `posts`)"]])
    end
  end

  describe "structure.sql fallback (schema_format = :sql)" do
    # GitLab-class apps commit a PostgreSQL `db/structure.sql` and no `db/schema.rb`, which used to leave
    # the plugin inert. The producer now falls back to parsing the DDL through StructureSqlParser.
    let(:structure_sql) { <<~SQL }
      CREATE TABLE users (
          id bigint NOT NULL,
          name character varying NOT NULL,
          email character varying NOT NULL,
          admin boolean DEFAULT false,
          role character varying DEFAULT '--- 0
      '::character varying NOT NULL,
          tag_ids bigint[],
          created_at timestamp without time zone,
          CONSTRAINT check_email CHECK ((email IS NOT NULL))
      );

      CREATE TABLE posts (
          id bigint NOT NULL,
          title character varying,
          body text,
          user_id bigint
      );

      CREATE TABLE gitlab_partitions_dynamic.users_part (
          id bigint NOT NULL,
          shadow character varying
      );
    SQL

    def run_structure(source, structure:, models: DEFAULT_MODELS)
      run_plugin(source: source, files: { "db/structure.sql" => structure }.merge(models))
    end

    it "recognises a `Model.where(col:)` call against structure.sql columns" do
      diags = plugin_diagnostics(run_structure("User.where(admin: true)\n", structure: structure_sql))
      expect(diags.find { |d| d.rule == "load-error" }).to be_nil
      expect(diags.map(&:message).join).to include("`User.where` (:admin) on table `users`")
    end

    it "fires unknown-column for a typo against structure.sql columns" do
      diags = plugin_diagnostics(run_structure("User.where(amdin: true)\n", structure: structure_sql))
      unknown = diags.find { |d| d.rule == "unknown-column" }
      expect(unknown).not_to be_nil
      expect(unknown.message).to include("amdin")
      expect(unknown.message).to include("did you mean `:admin`?")
    end

    it "parses a multi-line quoted default without inventing a bogus column" do
      # The `role` column's DEFAULT is a multi-line YAML string; the continuation line must not read as a
      # `'::character` column, and `role` itself must be a valid, recognised column.
      diags = plugin_diagnostics(run_structure("User.where(role: 'x')\n", structure: structure_sql))
      expect(diags.find { |d| d.rule == "unknown-column" }).to be_nil
    end

    it "skips partition tables in non-public schemas (no phantom `shadow` column masking)" do
      # `gitlab_partitions_dynamic.users_part` is a partition, not the base `users` table — its `shadow`
      # column must not leak onto any queryable model.
      diags = plugin_diagnostics(run_structure("User.where(shadow: 1)\n", structure: structure_sql))
      expect(diags.find { |d| d.rule == "unknown-column" }).not_to be_nil
    end

    it "prefers db/schema.rb when both files are present" do
      # schema.rb defines `admin`; a conflicting structure.sql must not be consulted when schema.rb loads.
      diags = plugin_diagnostics(
        run_plugin(
          source: "User.where(admin: true)\n",
          files: { "db/schema.rb" => DEFAULT_SCHEMA, "db/structure.sql" => "CREATE TABLE users (\n  id bigint\n);\n" }
            .merge(DEFAULT_MODELS)
        )
      )
      expect(diags.find { |d| d.rule == "load-error" }).to be_nil
      expect(diags.map(&:message).join).to include("`User.where` (:admin)")
    end
  end

  describe "a nullable column's reader is optimistically nil-free (#3322)" do
    # The reporter's repro: a column without `null: false` can hold NULL, but its reader types as the plain class
    # so `user.email.downcase` stays silent. With ActiveSupport's `present?: () -> true` loaded, that omission used
    # to fold the ordinary nil check to `true` and report `flow.always-truthy-condition`.
    let(:schema) { <<~SCHEMA }
      ActiveRecord::Schema[8.1].define(version: 1) do
        create_table "users", force: :cascade do |t|
          t.bigint "external_id", unsigned: true
          t.datetime "completed_at"
          t.datetime "verified_at", null: false
        end
      end
    SCHEMA
    let(:present_rbs) do
      "class Numeric\n  def present?: () -> true\n  def blank?: () -> false\nend\n" \
        "class Time\n  def present?: () -> true\n  def blank?: () -> false\nend\n" \
        "class NilClass\n  def present?: () -> false\n  def blank?: () -> true\nend\n"
    end
    let(:reader_source) { <<~RUBY }
      class Reader
        def completed(id) = User.find(id).completed_at
        def verified(id) = User.find(id).verified_at
        def guarded(id)
          user = User.find(id)
          return user.completed_at if user.completed_at

          Time.at(0)
        end

        def bound(id)
          at = User.find(id).completed_at
          at
        end

        def bound_ivar(id)
          @at = User.find(id).completed_at
          @at
        end

        def mixed_join(c, id)
          if c
            x = User.find(id).completed_at
          else
            x = table[:a]
          end
          x
        end

        def mixed_ivar_join(c, id)
          if c
            @x = User.find(id).completed_at
          else
            @x = table[:a]
          end
          @x
        end

        def mixed_or(id)
          x = User.find(id).completed_at || table[:a]
          x
        end

        def mixed_loop(id)
          x = User.find(id).completed_at
          %i[a b].each { |key| x = table[key] }
          x
        end

        def mixed_ivar_loop(id)
          @y = User.find(id).completed_at
          %i[a b].each { |key| @y = table[key] }
          @y
        end
      end
    RUBY

    def truthy_lines(source)
      files = { "db/schema.rb" => schema, "sig/present.rbs" => present_rbs }.merge(DEFAULT_MODELS)
      run_plugin(source: source, plugin_entry: nil, files: files, signature_paths: ["sig"])
        .diagnostics.select { |d| d.path.end_with?("demo.rb") && d.qualified_rule.start_with?("flow.always-") }
        .map(&:line)
    end

    it "does not fold a presence or nil check on a nullable column" do
      source = <<~RUBY
        user = User.find(1)
        p(:a) if user.completed_at.present?
        p(:b) if user.external_id.present?
        p(:c) if user.completed_at
        p(:d) unless user.completed_at.nil?
        p(:e) if user.completed_at.blank?
        at = user.completed_at
        p(:f) if at.present?
      RUBY
      expect(truthy_lines(source)).to eq([])
    end

    it "still folds a presence check on a `null: false` column (the control that the rule is live)" do
      expect(truthy_lines("p(:a) if User.find(1).verified_at.present?\n")).to eq([1])
    end

    # `{ method_name => proposed RBS or skip reason }` for `reader_source`, with `table` declared a Hash read.
    def reader_signatures
      Dir.mktmpdir do |dir|
        materialize_files(dir, { "db/schema.rb" => schema, "app/services/reader.rb" => reader_source,
                                 "sig/reader.rbs" => "class Reader\n  def table: () -> Hash[Symbol, Integer]\nend\n" }
                                 .merge(DEFAULT_MODELS))
        Rigor::Plugin.unregister!
        Rigor::Plugin.register(plugin_class)
        Dir.chdir(dir) do
          File.write(".rigor.yml", "paths:\n  - app\nsignature_paths:\n  - sig\nplugins:\n  - gem: " \
                                   "rigor-activerecord\n    id: #{plugin_class.manifest.id}\n")
          Rigor::SigGen::Generator.new(configuration: Rigor::Configuration.load(".rigor.yml"),
                                       paths: ["app/services/reader.rb"]).run
                                  .to_h { |candidate| [candidate.method_name, candidate.rbs || candidate.skip_reason] }
        end
      end
    end

    # The plugin's mark is not a lookup's: sig-gen keeps the reader's nil-free type in a contract it writes, so an
    # adopted signature does not report possible-nil-receiver on every caller.
    it "has sig-gen propose the reader's nil-free type, checked or not, nullable or not" do
      expect(reader_signatures).to include(completed: "def completed: (untyped) -> Time",
                                           verified: "def verified: (untyped) -> Time",
                                           guarded: "def guarded: (untyped) -> Time",
                                           bound: "def bound: (untyped) -> Time",
                                           bound_ivar: "def bound_ivar: (untyped) -> Time")
    end

    # A lookup's cause outranks the plugin's where the two combine, so the lookup's nil survives (#2197).
    it "has sig-gen keep a lookup's nil where a binding mixes it with a column read" do
      expect(reader_signatures).to include(
        mixed_join: "def mixed_join: (untyped, untyped) -> (Integer | Time | nil)",
        mixed_ivar_join: "def mixed_ivar_join: (untyped, untyped) -> (Integer | Time | nil)",
        mixed_or: "def mixed_or: (untyped) -> (Integer | Time | nil)",
        mixed_loop: "def mixed_loop: (untyped) -> (Integer | Time | nil)",
        mixed_ivar_loop: "def mixed_ivar_loop: (untyped) -> (Integer | Time | nil)"
      )
    end

    it "keeps the nullable reader's nil-free type, so a call on it reports nothing" do
      source = <<~RUBY
        Rigor.dump_type(User.find(1).completed_at)
        User.find(1).completed_at.year
      RUBY
      diagnostics = run_ar(source, schema: schema).diagnostics.select { |d| d.path.end_with?("demo.rb") }
      expect(diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message)).to eq(["dump_type: Time"])
      expect(diagnostics.map(&:qualified_rule)).not_to include("call.possible-nil-receiver")
    end
  end

  describe "a decimal column's reader follows its scale (#2964)" do
    # The reporter's repro: a scale-0 decimal reads as an Integer and a scale-2 decimal as a BigDecimal, so the
    # Integer and BigDecimal calls on them are correct and must report nothing. A column with no scale stays untyped.
    let(:schema) { <<~SCHEMA }
      ActiveRecord::Schema[8.1].define(version: 1) do
        create_table "prices" do |t|
          t.decimal "whole", precision: 20, scale: 0
          t.decimal "fractional", precision: 10, scale: 2
          t.decimal "amount", precision: 10
        end
      end
    SCHEMA
    let(:models) do
      {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/price.rb" => "class Price < ApplicationRecord\nend\n"
      }
    end

    def price_diagnostics(source)
      run_ar(source, schema: schema, models: models).diagnostics
    end

    it "reads the scale-0 reader as an Integer and the scale-2 reader as a BigDecimal" do
      source = <<~RUBY
        Rigor.dump_type(Price.find(1).whole)
        Rigor.dump_type(Price.find(1).fractional)
        Rigor.dump_type(Price.find(1).amount)
      RUBY
      dumped = price_diagnostics(source).select { |d| d.qualified_rule == "dump.type" }.map(&:message)
      expect(dumped).to eq(["dump_type: Integer", "dump_type: BigDecimal", "dump_type: Dynamic[top]"])
    end

    it "reports no call.undefined-method on correct Integer and BigDecimal calls" do
      source = <<~RUBY
        Price.find(1).whole.even?
        Price.find(1).fractional.exponent
      RUBY
      expect(price_diagnostics(source).select { |d| d.rule == "call.undefined-method" }).to be_empty
    end
  end

  describe "dynamic_return / #dynamic_return_type return-type contribution (v0.1.2)" do
    # The plugin's `Model.find(id)` rule contributes `Nominal[Model]` so chained call sites resolve through the
    # analyzer's normal dispatch — without the contribution the RBS-level untyped return would let any chained
    # method name through silently. The `call.undefined-method` rule only fires when the receiver class is
    # known to RBS, so the tests below ship an RBS sig for User (top-level `USER_RBS_FOR_NARROWING`) declaring
    # its columns.
    def run_ar_with_user_sig(source, schema: DEFAULT_SCHEMA, models: DEFAULT_MODELS)
      files = { "db/schema.rb" => schema, "sig/user.rbs" => USER_RBS_FOR_NARROWING }.merge(models)
      run_plugin(
        source: source,
        plugin_entry: nil,
        files: files,
        signature_paths: ["sig"]
      )
    end

    it "narrows `Model.find(id)` to Nominal[Model] so non-Model calls surface" do
      result = run_ar_with_user_sig(<<~RUBY)
        user = User.find(1)
        user.bit_length
      RUBY
      undefined = result.diagnostics.find do |d|
        d.path.end_with?("demo.rb") && d.rule == "call.undefined-method" && d.message.include?("bit_length")
      end
      expect(undefined).not_to be_nil
      expect(undefined.message).to include("User")
    end

    it "narrows `Model.where` to a relation whose `.find` extracts the element" do
      # `where` → `ActiveRecord::Relation[User]`; `.find` → `User`, so a bad method on the extracted element
      # surfaces on `User`. (`bit_length` is NOT flagged on the relation itself — `ActiveRecord::Relation` is
      # an ADR-26 open receiver.)
      result = run_ar_with_user_sig(<<~RUBY)
        user = User.where(admin: true).find(1)
        user.bit_length
      RUBY
      undefined = result.diagnostics.find do |d|
        d.path.end_with?("demo.rb") && d.rule == "call.undefined-method" && d.message.include?("bit_length")
      end
      expect(undefined).not_to be_nil
      expect(undefined.message).to include("User")
    end

    it "does not contribute on non-model receivers" do
      result = run_ar_with_user_sig(<<~RUBY)
        x = Object.find(1)
        x.upcase
      RUBY
      # Object.find isn't a model — no contribution; the call falls through to the analyzer's normal dispatch.
      method_undefined = result.diagnostics.select do |d|
        d.path.end_with?("demo.rb") && d.rule == "call.undefined-method" && d.message.include?("upcase")
      end
      expect(method_undefined).to be_empty
    end
  end

  describe "associations (has_many / belongs_to / has_one) — v0.1.5" do
    # rigor-activerecord now records `has_many` / `belongs_to` / `has_one` declarations in the ModelIndex (and
    # contributes `Nominal[Target] | nil` for the singular cases via `dynamic_return`). The integration spec
    # asserts via the model-index lookup that the right rows landed; the singular return-type contribution is
    # covered via direct unit specs on the plugin classes (`spec/examples/activerecord/` — not bundled here).

    # rubocop:disable Lint/ConstantDefinitionInBlock, RSpec/LeakyConstantDeclaration
    POST_USER_MODELS = {
      "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
      "app/models/user.rb" => <<~RUBY,
        class User < ApplicationRecord
          has_many :posts
          has_one :profile
        end
      RUBY
      "app/models/post.rb" => <<~RUBY,
        class Post < ApplicationRecord
          belongs_to :user
        end
      RUBY
      "app/models/profile.rb" => <<~RUBY
        class Profile < ApplicationRecord
          belongs_to :user
        end
      RUBY
    }.freeze

    POST_USER_PROFILE_SCHEMA = <<~SCHEMA
      ActiveRecord::Schema[8.0].define(version: 2026_05_15_000000) do
        create_table "users", force: :cascade do |t|
          t.string "name"
        end

        create_table "posts", force: :cascade do |t|
          t.string  "title"
          t.references "user", foreign_key: true
        end

        create_table "profiles", force: :cascade do |t|
          t.string "bio"
          t.references "user", foreign_key: true
        end
      end
    SCHEMA
    # rubocop:enable Lint/ConstantDefinitionInBlock, RSpec/LeakyConstantDeclaration

    def model_index_after_run(models:, schema: POST_USER_PROFILE_SCHEMA)
      files = { "db/schema.rb" => schema }.merge(models)
      Dir.mktmpdir do |dir|
        materialize_files(dir, files)
        materialize_files(dir, { "demo.rb" => "x = 1\n" })
        Dir.chdir(dir) do
          configuration = Rigor::Configuration.new(
            "paths" => ["demo.rb"],
            "plugins" => ["rigor-activerecord"]
          )
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: nil,
            collect_stats: false,
            plugin_requirer: build_plugin_requirer
          )
          guarded_run(runner)
          runner.plugin_registry.find("activerecord").send(:model_index)
        end
      end
    end

    it "records `belongs_to :user` on Post as a singular association targeting User" do
      index = model_index_after_run(models: POST_USER_MODELS)
      post_entry = index.find("Post")

      expect(post_entry.associations).to contain_exactly(
        a_hash_including(name: "user", kind: :singular, target: "User", nullable: false)
      )
    end

    it "records `has_one :profile` on User as a singular association targeting Profile" do
      index = model_index_after_run(models: POST_USER_MODELS)
      user_entry = index.find("User")
      profile_association = user_entry.associations.find { |a| a[:name] == "profile" }

      expect(profile_association).to include(name: "profile", kind: :singular, target: "Profile",
                                             nullable: true)
    end

    it "records `has_many :posts` on User as a collection association" do
      index = model_index_after_run(models: POST_USER_MODELS)
      user_entry = index.find("User")
      posts_association = user_entry.associations.find { |a| a[:name] == "posts" }

      expect(posts_association).to include(name: "posts", kind: :collection, target: "Post")
    end

    it "respects an explicit `class_name:` option on belongs_to" do
      models = {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/post.rb" => <<~RUBY,
          class Post < ApplicationRecord
            belongs_to :author, class_name: "User"
          end
        RUBY
        "app/models/user.rb" => "class User < ApplicationRecord\nend\n"
      }
      index = model_index_after_run(models: models)
      post_entry = index.find("Post")
      author_association = post_entry.associations.find { |a| a[:name] == "author" }

      expect(author_association).to include(name: "author", kind: :singular, target: "User")
    end

    it "publishes a non-nullable `Nominal[Target]` for a required belongs_to" do
      # `belongs_to` is required (non-`nil`) by default since Rails 5, so `post.user` narrows to
      # `Nominal[User]` with no nil arm. Spec the return type directly on the plugin instance — Rigor's
      # diagnostic rule contract for chained calls is independent of the plugin's return-type publication.
      index = model_index_after_run(models: POST_USER_MODELS)
      runner_plugin = Rigor::Plugin::Activerecord.allocate
      runner_plugin.instance_variable_set(:@model_index, index)

      call_node = Prism.parse("post.user").value.statements.body.first
      double_scope = Object.new
      double_scope.define_singleton_method(:type_of) do |_node|
        Rigor::Type::Combinator.nominal_of("Post")
      end
      double_scope.define_singleton_method(:environment) { nil }
      type = runner_plugin.dynamic_return_type(
        call_node: call_node, scope: double_scope,
        receiver_type: Rigor::Type::Combinator.untyped
      )

      expect(type).to eq(Rigor::Type::Combinator.nominal_of("User"))
    end

    it "publishes a nullable `Nominal[Target] | nil` for has_one" do
      # `has_one` genuinely returns `nil` when no associated record exists, so `user.profile` keeps the nil arm.
      index = model_index_after_run(models: POST_USER_MODELS)
      runner_plugin = Rigor::Plugin::Activerecord.allocate
      runner_plugin.instance_variable_set(:@model_index, index)

      call_node = Prism.parse("user.profile").value.statements.body.first
      double_scope = Object.new
      double_scope.define_singleton_method(:type_of) do |_node|
        Rigor::Type::Combinator.nominal_of("User")
      end
      double_scope.define_singleton_method(:environment) { nil }
      type = runner_plugin.dynamic_return_type(
        call_node: call_node, scope: double_scope,
        receiver_type: Rigor::Type::Combinator.untyped
      )

      expect(type).to eq(
        Rigor::Type::Combinator.union(
          Rigor::Type::Combinator.nominal_of("Profile"),
          Rigor::Type::Combinator.constant_of(nil)
        )
      )
    end

    it "publishes a nullable type for `belongs_to ..., optional: true`" do # rubocop:disable RSpec/ExampleLength
      models = {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/post.rb" => <<~RUBY,
          class Post < ApplicationRecord
            belongs_to :user, optional: true
          end
        RUBY
        "app/models/user.rb" => "class User < ApplicationRecord\nend\n"
      }
      index = model_index_after_run(models: models)
      runner_plugin = Rigor::Plugin::Activerecord.allocate
      runner_plugin.instance_variable_set(:@model_index, index)

      call_node = Prism.parse("post.user").value.statements.body.first
      double_scope = Object.new
      double_scope.define_singleton_method(:type_of) do |_node|
        Rigor::Type::Combinator.nominal_of("Post")
      end
      double_scope.define_singleton_method(:environment) { nil }
      type = runner_plugin.dynamic_return_type(
        call_node: call_node, scope: double_scope,
        receiver_type: Rigor::Type::Combinator.untyped
      )

      expect(type).to eq(
        Rigor::Type::Combinator.union(
          Rigor::Type::Combinator.nominal_of("User"),
          Rigor::Type::Combinator.constant_of(nil)
        )
      )
    end

    it "contributes `ActiveRecord::Relation[Target]` on a has_many call" do
      index = model_index_after_run(models: POST_USER_MODELS)
      runner_plugin = Rigor::Plugin::Activerecord.allocate
      runner_plugin.instance_variable_set(:@model_index, index)

      call_node = Prism.parse("user.posts").value.statements.body.first
      double_scope = Object.new
      double_scope.define_singleton_method(:type_of) do |_node|
        Rigor::Type::Combinator.nominal_of("User")
      end
      double_scope.define_singleton_method(:environment) { nil }
      type = runner_plugin.dynamic_return_type(
        call_node: call_node, scope: double_scope,
        receiver_type: Rigor::Type::Combinator.untyped
      )

      expect(type).to eq(
        Rigor::Type::Combinator.nominal_of(
          "ActiveRecord::Relation",
          type_args: [Rigor::Type::Combinator.nominal_of("Post")]
        )
      )
    end

    it "accepts a singular association name as a `find_by` / `where` key alias" do
      # Mastodon-derived regression: `AccountPin.find_by(account: x)` passes the belongs_to association name
      # `:account` instead of the FK column `:account_id`. ActiveRecord accepts both; the plugin should match.
      # Pre-fix this was 100+ FPs on Mastodon's API controllers.
      result = run_plugin(
        source: "Post.find_by(user: x); Post.where(user: y)\n",
        files: {
          "db/schema.rb" => POST_USER_PROFILE_SCHEMA,
          **POST_USER_MODELS
        }
      )
      diags = plugin_diagnostics(result)
      expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
    end

    it "still flags an unknown key that is neither column nor singular association" do
      result = run_plugin(
        source: "Post.find_by(posts: x)\n",
        files: {
          "db/schema.rb" => POST_USER_PROFILE_SCHEMA,
          **POST_USER_MODELS
        }
      )
      diags = plugin_diagnostics(result)
      # `posts` would be a has_many (collection) association on a hypothetical reverse relationship; it's not
      # declared here at all, so the plugin should still error.
      expect(diags.find { |d| d.rule == "unknown-column" && d.message.include?("`posts`") }).not_to be_nil
    end
  end

  describe "enums — v0.1.5" do
    # rubocop:disable Lint/ConstantDefinitionInBlock, RSpec/LeakyConstantDeclaration
    ENUM_SCHEMA = <<~SCHEMA
      ActiveRecord::Schema[8.0].define do
        create_table "posts", force: :cascade do |t|
          t.string "title"
          t.integer "status", default: 0
        end
      end
    SCHEMA

    ENUM_MODELS_HASH_FORM = {
      "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
      "app/models/post.rb" => <<~RUBY
        class Post < ApplicationRecord
          enum status: { active: 0, archived: 1 }
        end
      RUBY
    }.freeze

    ENUM_MODELS_RAILS7_FORM = {
      "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
      "app/models/post.rb" => <<~RUBY
        class Post < ApplicationRecord
          enum :status, [:active, :archived]
        end
      RUBY
    }.freeze
    # rubocop:enable Lint/ConstantDefinitionInBlock, RSpec/LeakyConstantDeclaration

    it "records the enum values from the Rails ≤6 hash form" do
      _result, index = run_ar_with_index("x = 1\n", models: ENUM_MODELS_HASH_FORM, schema: ENUM_SCHEMA)
      expect(index.find("Post").enums).to eq("status" => %w[active archived])
    end

    it "records the enum values from the Rails 7+ positional form" do
      _result, index = run_ar_with_index("x = 1\n", models: ENUM_MODELS_RAILS7_FORM, schema: ENUM_SCHEMA)
      expect(index.find("Post").enums).to eq("status" => %w[active archived])
    end

    it "flags `Model.where(status: :unknown)` when the value is not a declared enum value" do
      result, _index = run_ar_with_index("Post.where(status: :draft)\n",
                                         models: ENUM_MODELS_HASH_FORM, schema: ENUM_SCHEMA)
      diag = result.diagnostics.find { |d| d.rule == "unknown-enum-value" }
      expect(diag).not_to be_nil
      expect(diag.message).to include(":draft")
      expect(diag.message).to include("active")
      expect(diag.message).to include("archived")
    end

    it "stays silent on `Model.where(status: known_value)` when the value matches a declared enum" do
      result, _index = run_ar_with_index("Post.where(status: :active)\n",
                                         models: ENUM_MODELS_HASH_FORM, schema: ENUM_SCHEMA)
      diag = result.diagnostics.find { |d| d.rule == "unknown-enum-value" }
      expect(diag).to be_nil
    end

    it "declines (no diagnostic) when the enum value is a non-Symbol expression" do
      result, _index = run_ar_with_index("Post.where(status: user_supplied_status)\n",
                                         models: ENUM_MODELS_HASH_FORM, schema: ENUM_SCHEMA)
      diag = result.diagnostics.find { |d| d.rule == "unknown-enum-value" }
      expect(diag).to be_nil
    end
  end

  describe "scopes — v0.1.5" do
    # rubocop:disable Lint/ConstantDefinitionInBlock, RSpec/LeakyConstantDeclaration
    SCOPE_MODELS = {
      "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
      "app/models/post.rb" => <<~RUBY
        class Post < ApplicationRecord
          scope :published, -> { where(published: true) }
          scope :recent, -> { order(created_at: :desc) }
        end
      RUBY
    }.freeze

    SCOPE_SCHEMA = <<~SCHEMA
      ActiveRecord::Schema[8.0].define do
        create_table "posts", force: :cascade do |t|
          t.string "title"
          t.boolean "published"
        end
      end
    SCHEMA
    # rubocop:enable Lint/ConstantDefinitionInBlock, RSpec/LeakyConstantDeclaration

    it "records the declared scope names on the model entry" do
      _result, index = run_ar_with_index("x = 1\n", models: SCOPE_MODELS, schema: SCOPE_SCHEMA)
      entry = index.find("Post")

      expect(entry.scopes).to contain_exactly("published", "recent")
      expect(entry.scope?("published")).to be(true)
      expect(entry.scope?("nonexistent")).to be(false)
    end

    it "types an implicit-self `select(...)` inside a scope lambda as Relation[Model]" do
      # The lambda body's `self_type` is `Singleton[Post]`, so `select(:title).group(:title)` opens a relation
      # via the AR plugin instead of falling through to `Kernel#select`'s IO-multiplexer return (`Array[String]`).
      source = <<~RUBY
        Post.published.merge(Post.where(title: 'x'))
      RUBY
      result = run_ar(source, models: SCOPE_MODELS, schema: SCOPE_SCHEMA)
      undefined = result.diagnostics.select do |d|
        d.path.end_with?("demo.rb") && d.rule == "call.undefined-method"
      end
      expect(undefined).to be_empty
    end

    it "contributes Relation[Model] for an implicit-self class-side call" do
      _result, index = run_ar_with_index("x = 1\n", models: SCOPE_MODELS, schema: SCOPE_SCHEMA)
      plugin = Rigor::Plugin::Activerecord.allocate
      plugin.instance_variable_set(:@model_index, index)
      call_node = Prism.parse("select(:title).group(:title)").value.statements.body.first.receiver
      scope = Object.new
      scope.define_singleton_method(:self_type) { Rigor::Type::Combinator.singleton_of("Post") }
      scope.define_singleton_method(:environment) { nil }
      type = plugin.dynamic_return_type(
        call_node: call_node, scope: scope,
        receiver_type: Rigor::Type::Combinator.untyped
      )
      expect(type).to eq(
        Rigor::Type::Combinator.nominal_of(
          "ActiveRecord::Relation",
          type_args: [Rigor::Type::Combinator.nominal_of("Post")]
        )
      )
    end

    it "declines an implicit-self call when the surrounding self_type is not a known model" do
      _result, index = run_ar_with_index("x = 1\n", models: SCOPE_MODELS, schema: SCOPE_SCHEMA)
      plugin = Rigor::Plugin::Activerecord.allocate
      plugin.instance_variable_set(:@model_index, index)
      call_node = Prism.parse("select(:title)").value.statements.body.first
      scope = Object.new
      scope.define_singleton_method(:self_type) { Rigor::Type::Combinator.singleton_of("RandomClass") }
      scope.define_singleton_method(:environment) { nil }
      expect(
        plugin.dynamic_return_type(
          call_node: call_node, scope: scope,
          receiver_type: Rigor::Type::Combinator.untyped
        )
      ).to be_nil
    end
  end

  # #534 item 5 — a `scope` declared in a concern's `included do … end` block belongs to every model that
  # includes the concern. The fixture mirrors mastodon's shape: `scope :without_suspended` lives in
  # `app/models/concerns/account/suspensions.rb`, and `Account` includes `Account::Suspensions`.
  #
  # Every example is paired with the model that does NOT include the concern, because the whole risk of this
  # rule is attribution by name: `Status` declares no scope, includes nothing, and must answer exactly as it
  # did before — including for `without_suspended`, which an unrelated concern (`Status::Hidden`, included by
  # nobody) also declares.
  describe "concern-declared scopes (#534)" do
    let(:concern_schema) do
      <<~SCHEMA
        ActiveRecord::Schema[8.0].define do
          create_table "accounts", force: :cascade do |t|
            t.string   "username"
            t.datetime "suspended_at"
          end

          create_table "statuses", force: :cascade do |t|
            t.string "text"
          end
        end
      SCHEMA
    end

    let(:concern_models) do
      {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/account.rb" => <<~RUBY,
          class Account < ApplicationRecord
            include Account::Suspensions
          end
        RUBY
        "app/models/concerns/account/suspensions.rb" => <<~RUBY,
          module Account::Suspensions
            extend ActiveSupport::Concern

            included do
              scope :without_suspended, -> { where(suspended_at: nil) }
            end
          end
        RUBY
        "app/models/status.rb" => <<~RUBY,
          class Status < ApplicationRecord
          end
        RUBY
        "app/models/concerns/status/hidden.rb" => <<~RUBY
          module Status::Hidden
            extend ActiveSupport::Concern

            included do
              scope :without_suspended, -> { where(text: nil) }
            end
          end
        RUBY
      }
    end

    def concern_undefined_methods(source)
      result = run_ar(source, models: concern_models, schema: concern_schema)
      result.diagnostics.select do |d|
        d.path.end_with?("demo.rb") && d.rule == "call.undefined-method"
      end
    end

    def concern_dumped_types(source)
      result = run_ar(source, models: concern_models, schema: concern_schema)
      result.diagnostics.select { |d| d.qualified_rule == "dump.type" }
            .map { |d| d.message.sub("dump_type: ", "") }
    end

    it "records the concern's scope on the including model, and on no other model" do
      _result, index = run_ar_with_index("x = 1\n", models: concern_models, schema: concern_schema)

      expect(index.find("Account").scopes).to contain_exactly("without_suspended")
      expect(index.find("Account").scope?("without_suspended")).to be(true)
      expect(index.find("Status").scopes).to be_empty
      expect(index.find("Status").scope?("without_suspended")).to be(false)
    end

    it "types the concern scope as the including model's relation" do
      expect(concern_dumped_types("Rigor.dump_type(Account.without_suspended)\n"))
        .to eq(["ActiveRecord::Relation[Account]"])
      expect(concern_undefined_methods("Account.without_suspended\n")).to be_empty
    end

    it "does not attribute the same-named scope of a concern the model does not include" do
      # Unchanged from before the rule: the model's singleton is an open receiver, so an unrecognised
      # class-side call is `Dynamic[top]` and silent — not a relation.
      expect(concern_dumped_types("Rigor.dump_type(Status.without_suspended)\n")).to eq(["Dynamic[top]"])
      expect(concern_undefined_methods("Status.without_suspended\n")).to be_empty
    end

    it "still reports an undeclared scope on the including model" do
      expect(concern_dumped_types("Rigor.dump_type(Account.no_such_scope)\n")).to eq(["Dynamic[top]"])
      expect(concern_undefined_methods("Account.no_such_scope\n")).to be_empty
    end

    it "follows a concern that includes another concern" do
      models = concern_models.merge(
        "app/models/concerns/account/suspensions.rb" => <<~RUBY,
          module Account::Suspensions
            extend ActiveSupport::Concern
            include Account::Deletions

            included do
              scope :without_suspended, -> { where(suspended_at: nil) }
            end
          end
        RUBY
        "app/models/concerns/account/deletions.rb" => <<~RUBY
          module Account::Deletions
            extend ActiveSupport::Concern

            included do
              scope :without_deleted, -> { where(suspended_at: nil) }
            end
          end
        RUBY
      )
      _result, index = run_ar_with_index("x = 1\n", models: models, schema: concern_schema)

      expect(index.find("Account").scopes).to contain_exactly("without_suspended", "without_deleted")
      expect(index.find("Status").scopes).to be_empty
    end

    it "reaches every model through a concern included once in the base class" do
      # The idiom that carries a concern to the whole app. The base class is NOT a discovered model, so it
      # has no `sti_parent` and `ModelIndex.sti_chain` stops before it — the discoverer walks the superclass
      # chain itself for this.
      models = concern_models.merge(
        "app/models/application_record.rb" => <<~RUBY,
          class ApplicationRecord
            include BaseConcern
          end
        RUBY
        "app/models/concerns/base_concern.rb" => <<~RUBY
          module BaseConcern
            extend ActiveSupport::Concern

            included do
              scope :base_scoped, -> { where(id: nil) }
            end
          end
        RUBY
      )
      result, index = run_ar_with_index("Rigor.dump_type(Account.base_scoped)\n",
                                        models: models, schema: concern_schema)
      dumped = result.diagnostics.select { |d| d.qualified_rule == "dump.type" }
                     .map { |d| d.message.sub("dump_type: ", "") }

      expect(index.find("Account").scopes).to contain_exactly("without_suspended", "base_scoped")
      expect(index.find("Status").scopes).to contain_exactly("base_scoped")
      expect(dumped).to eq(["ActiveRecord::Relation[Account]"])
    end
  end

  # #1049 — three macro families that define real, routinely-called model methods, folded into the entry and
  # the published fact: `delegate`, associations declared in an included concern's `included do`, and the
  # Paperclip / Active Storage attachment macros (plus an `enum`'s per-value predicates, which the issue's
  # table counts with the concern family).
  #
  # The fixture mirrors mastodon's `Account`. Every example is paired with `Status`, which includes nothing
  # and must answer exactly as it did before, because the risk of the whole rule is attribution by NAME:
  # `Status::Hidden` declares the same `delegate`, the same association and the same attachment macro and is
  # included by nobody.
  describe "delegate / concern associations / attachment macros (#1049)" do
    let(:macro_schema) do
      <<~SCHEMA
        ActiveRecord::Schema[8.0].define do
          create_table "accounts", force: :cascade do |t|
            t.string  "username"
            t.integer "visibility"
          end

          create_table "statuses", force: :cascade do |t|
            t.string "text"
          end

          create_table "account_stats", force: :cascade do |t|
            t.integer "followers_count"
          end
        end
      SCHEMA
    end

    let(:macro_models) do
      {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/account.rb" => <<~RUBY,
          class Account < ApplicationRecord
            include Account::Counters
            include Account::Avatar

            delegate :email, :can?, to: :user, prefix: true, allow_nil: true
            delegate :chosen_languages, to: :user
            has_one_attached :banner
            has_many_attached :docs
            enum :visibility, { public: 0, limited: 4 }, suffix: :visibility
          end
        RUBY
        "app/models/concerns/account/counters.rb" => <<~RUBY,
          module Account::Counters
            extend ActiveSupport::Concern

            included do
              has_one :account_stat, inverse_of: :account
              belongs_to :moved_to_account, class_name: 'Account', optional: true
            end

            delegate :followers_count, to: :account_stat
          end
        RUBY
        "app/models/concerns/account/avatar.rb" => <<~RUBY,
          module Account::Avatar
            extend ActiveSupport::Concern

            included do
              has_attached_file :avatar, styles: { original: {} }
            end
          end
        RUBY
        "app/models/account_stat.rb" => "class AccountStat < ApplicationRecord\nend\n",
        "app/models/status.rb" => <<~RUBY,
          class Status < ApplicationRecord
          end
        RUBY
        "app/models/concerns/status/hidden.rb" => <<~RUBY
          module Status::Hidden
            extend ActiveSupport::Concern

            included do
              has_one :account_stat
              has_attached_file :avatar
            end

            delegate :followers_count, to: :account_stat
          end
        RUBY
      }
    end

    def macro_index
      _result, index = run_ar_with_index("x = 1\n", models: macro_models, schema: macro_schema)
      index
    end

    it "records a model-body delegate, with and without a prefix" do
      entry = macro_index.find("Account")

      expect(entry.macro_methods).to include("user_email", "user_can?", "chosen_languages")
      expect(entry.macro_method?("user_can?")).to be(true)
      # `prefix: true` prepends the `to:` target's own spelling; the unprefixed call keeps the bare name.
      expect(entry.macro_method?("email")).to be(false)
      expect(entry.macro_method?("user_chosen_languages")).to be(false)
    end

    it "records a delegate written at an included concern's module top level" do
      # `Module#delegate` there defines an instance method on the module, which the including class
      # inherits — mastodon's `Account::Counters` shape.
      expect(macro_index.find("Account").macro_method?("followers_count")).to be(true)
    end

    it "records the associations an included concern declares in its `included do`" do
      entry = macro_index.find("Account")

      expect(entry.association_names).to include("account_stat", "moved_to_account")
      expect(entry.association("account_stat")[:kind]).to eq(:singular)
      expect(entry.association("moved_to_account")[:target]).to eq("Account")
    end

    it "records the Paperclip and Active Storage attachment readers" do
      entry = macro_index.find("Account")

      expect(entry.macro_methods).to include("avatar", "avatar=", "avatar?")
      expect(entry.macro_methods).to include("banner", "banner_attachment", "banner_blob")
      expect(entry.macro_methods).to include("docs", "docs_attachments", "docs_blobs")
      # Paperclip's `avatar_file_name` quartet is column-backed, and inventing it here would claim it on a
      # model whose table lacks those columns.
      expect(entry.macro_method?("avatar_file_name")).to be(false)
    end

    it "records an enum's per-value predicates, honouring `suffix:`" do
      expect(macro_index.find("Account").macro_methods)
        .to include("public_visibility?", "limited_visibility?")
    end

    it "does not attribute a same-named macro from a concern the model does not include" do
      entry = macro_index.find("Status")

      expect(entry.macro_methods).to be_empty
      expect(entry.association_names).to be_empty
      expect(entry.macro_method?("followers_count")).to be(false)
      expect(entry.macro_method?("avatar")).to be(false)
    end

    it "leaves a genuinely undefined method reported exactly as before" do
      result = run_ar("Account.new.no_such_method\n", models: macro_models, schema: macro_schema)
      index = macro_index

      expect(index.find("Account").macro_method?("no_such_method")).to be(false)
      # The model's instance surface is open, so the call is silent here today; the point of the example is
      # that the fold did not invent a member for it either.
      expect(result.diagnostics.map(&:rule)).not_to include("unknown-column")
    end

    it "publishes the macro methods on the :model_index fact" do
      index = macro_index
      published = index.entries.transform_values(&:macro_methods)

      expect(published.fetch("Account")).to include("user_can?", "avatar", "banner_blob")
      expect(published.fetch("Status")).to be_empty
    end

    it "records no predicate for an enum declared `instance_methods: false`" do
      # Rails 7.1+ defines NO `<value>?` / `<value>!` for such an enum, so folding one would claim a method
      # the application does not have — the one way this family could answer a fail-closed consumer wrongly
      # rather than merely incompletely.
      models = macro_models.merge(
        "app/models/account.rb" => <<~RUBY
          class Account < ApplicationRecord
            enum :visibility, { public: 0, limited: 4 }, suffix: :visibility, instance_methods: false
          end
        RUBY
      )
      _result, index = run_ar_with_index("x = 1\n", models: models, schema: macro_schema)

      expect(index.find("Account").macro_methods).to be_empty
    end

    it "records an enum's predicates from a concern's `included do` without folding its column" do
      # The stated split: a NAME can only make a consumer of the fact quieter, while `enums:` drives
      # `Analyzer#validate_enum_value`, which fires.
      models = macro_models.merge(
        "app/models/account.rb" => <<~RUBY,
          class Account < ApplicationRecord
            include Account::Visibility
          end
        RUBY
        "app/models/concerns/account/visibility.rb" => <<~RUBY
          module Account::Visibility
            extend ActiveSupport::Concern

            included do
              enum :visibility, { public: 0, limited: 4 }, suffix: :visibility
            end
          end
        RUBY
      )
      _result, index = run_ar_with_index("x = 1\n", models: models, schema: macro_schema)
      entry = index.find("Account")

      expect(entry.macro_methods).to contain_exactly("public_visibility?", "limited_visibility?")
      expect(entry.enums).to be_empty
      expect(entry.enum?("visibility")).to be(false)
    end

    it "reads `prefix: nil` and a String `to:` the way ActiveSupport does" do
      models = macro_models.merge(
        "app/models/account.rb" => <<~RUBY
          class Account < ApplicationRecord
            delegate :chosen_languages, to: :user, prefix: nil
            delegate :email, to: 'user', prefix: true
          end
        RUBY
      )
      _result, index = run_ar_with_index("x = 1\n", models: models, schema: macro_schema)

      # `prefix: nil` is ActiveSupport's own default and means no prefix, not an unreadable option.
      expect(index.find("Account").macro_methods).to contain_exactly("chosen_languages", "user_email")
    end

    it "declines a `prefix: true` whose target is an instance variable" do
      # Rails strips the `@` when it builds the name, so reading the target as written would invent
      # `@user_email`.
      models = macro_models.merge(
        "app/models/account.rb" => <<~RUBY
          class Account < ApplicationRecord
            delegate :email, to: :@user, prefix: true
          end
        RUBY
      )
      _result, index = run_ar_with_index("x = 1\n", models: models, schema: macro_schema)

      expect(index.find("Account").macro_methods).to be_empty
    end

    it "declines a delegate whose prefix cannot be read off the source" do
      models = macro_models.merge(
        "app/models/account.rb" => <<~RUBY
          class Account < ApplicationRecord
            delegate :email, to: association_target, prefix: true
          end
        RUBY
      )
      _result, index = run_ar_with_index("x = 1\n", models: models, schema: macro_schema)

      expect(index.find("Account").macro_methods).to be_empty
    end
  end

  describe "validations + callbacks — v0.1.5" do
    # rubocop:disable Lint/ConstantDefinitionInBlock, RSpec/LeakyConstantDeclaration
    VAL_CB_SCHEMA = <<~SCHEMA
      ActiveRecord::Schema[8.0].define do
        create_table "posts", force: :cascade do |t|
          t.string "title"
          t.text   "body"
        end
      end
    SCHEMA

    VAL_CB_MODELS = {
      "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
      "app/models/post.rb" => <<~RUBY
        class Post < ApplicationRecord
          validates :title, presence: true
          validates_length_of :body, maximum: 1000

          before_save :normalize_title
          after_create :send_notification

          def normalize_title
            self.title = title.to_s.strip
          end
        end
      RUBY
    }.freeze
    # rubocop:enable Lint/ConstantDefinitionInBlock, RSpec/LeakyConstantDeclaration

    it "records the validated attributes" do
      _result, index = run_ar_with_index("x = 1\n", models: VAL_CB_MODELS, schema: VAL_CB_SCHEMA)
      entry = index.find("Post")

      expect(entry.validated_attributes).to contain_exactly("title", "body")
      expect(entry.validation?("title")).to be(true)
      expect(entry.validation?("missing")).to be(false)
    end

    it "records the callback target method names" do
      _result, index = run_ar_with_index("x = 1\n", models: VAL_CB_MODELS, schema: VAL_CB_SCHEMA)
      entry = index.find("Post")

      expect(entry.callback_targets).to contain_exactly("normalize_title", "send_notification")
    end
  end

  describe "ADR-9 :model_index publication" do
    # Loads rigor-activerecord (the producer) alongside a synthetic consumer plugin that reads the published
    # :model_index in its `prepare(services)` hook and emits a diagnostic naming the column set it sees. This
    # is the same shape rigor-actionpack Phase 1 / rigor-factorybot Phase 1 (c) will use; the test pins the
    # publication contract.
    let(:consumer_plugin) do
      klass = Class.new(Rigor::Plugin::Base) do
        manifest(
          id: "model-consumer", version: "0.1.0",
          consumes: [{ plugin_id: "activerecord", name: :model_index, optional: true }]
        )

        def prepare(services)
          @published = services.fact_store.read(plugin_id: "activerecord", name: :model_index)
        end

        def diagnostics_for_file(path:, scope:, root:) # rubocop:disable Lint/UnusedMethodArgument
          return [] if @published.nil?

          summary = @published.map { |klass_name, h| "#{klass_name}=#{h[:columns].join(',')}" }.join("|")
          [Rigor::Analysis::Diagnostic.new(
            path: path, line: 1, column: 1,
            message: "model_index seen: #{summary}",
            severity: :info, rule: "saw-model-index"
          )]
        end
      end
      stub_const("FakeModelConsumerPlugin", klass)
      klass
    end

    def run_two_plugins(source, schema:, models:)
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "db"))
        FileUtils.mkdir_p(File.join(dir, "app", "models"))
        File.write(File.join(dir, "db", "schema.rb"), schema)
        models.each do |relative, contents|
          full = File.join(dir, relative)
          FileUtils.mkdir_p(File.dirname(full))
          File.write(full, contents)
        end
        File.write(File.join(dir, "demo.rb"), source)
        configuration = Rigor::Configuration.new(
          Rigor::Configuration::DEFAULTS.merge(
            "paths" => [File.join(dir, "demo.rb")],
            "plugins" => %w[rigor-activerecord rigor-model-consumer]
          )
        )
        Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: nil,
            plugin_requirer: lambda { |name|
              # #194 slice 2 — a bundled plugin now arrives as its engine-anchored absolute path; basename
              # recovers the gem name (a bare name, e.g. the non-bundled `rigor-model-consumer`, passes
              # through unchanged).
              case File.basename(name, ".rb")
              when "rigor-activerecord" then Rigor::Plugin.register(Rigor::Plugin::Activerecord)
              when "rigor-model-consumer" then Rigor::Plugin.register(consumer_plugin)
              end
              true
            }
          )
          yield guarded_run(runner)
        end
      end
    end

    it "publishes the model index for downstream consumers via services.fact_store" do
      run_two_plugins(
        "x = 1\n",
        schema: DEFAULT_SCHEMA,
        models: DEFAULT_MODELS
      ) do |result|
        info = result.diagnostics.find { |d| d.rule == "saw-model-index" }
        expect(info).not_to be_nil
        expect(info.message).to include("User=")
        # Default schema declares User columns (id, name, email).
        expect(info.message).to include("name")
        expect(info.message).to include("email")
      end
    end
  end

  describe "polymorphic `t.references` — `_type` column" do
    let(:poly_schema) do
      <<~SCHEMA
        ActiveRecord::Schema[8.0].define do
          create_table "comments", force: :cascade do |t|
            t.text "body"
            t.references "commentable", polymorphic: true
          end
        end
      SCHEMA
    end

    let(:poly_models) do
      {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/comment.rb" => "class Comment < ApplicationRecord\nend\n"
      }
    end

    it "adds `<name>_type` alongside `<name>_id` for a polymorphic reference" do
      diags = plugin_diagnostics(
        run_ar("Comment.where(commentable_type: 'Post', commentable_id: 1)\n",
               schema: poly_schema, models: poly_models)
      )
      expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
    end

    it "adds only `<name>_id` for a non-polymorphic reference" do
      # DEFAULT_SCHEMA's `posts` table has a plain `t.references "user"` — no `user_type` column exists.
      diags = plugin_diagnostics(run_ar("Post.where(user_type: 'x')\n"))
      expect(diags.find { |d| d.rule == "unknown-column" && d.message.include?("user_type") }).not_to be_nil
    end
  end

  describe "exotic / generic column types are not dropped" do
    let(:exotic_schema) do
      <<~SCHEMA
        ActiveRecord::Schema[8.0].define do
          create_table "accounts", force: :cascade do |t|
            t.citext "email"
            t.uuid   "public_token"
            t.inet   "last_ip"
            t.column "preferences", :jsonb
            t.index  ["email"], unique: true
          end
        end
      SCHEMA
    end

    let(:exotic_models) do
      {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/account.rb" => "class Account < ApplicationRecord\nend\n"
      }
    end

    it "recognises citext / uuid / inet / generic-column declarations as columns" do
      diags = plugin_diagnostics(
        run_ar("Account.where(email: 'a', public_token: 't', last_ip: '127.0.0.1', preferences: {})\n",
               schema: exotic_schema, models: exotic_models)
      )
      expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
    end

    it "does not treat a structural `t.index` declaration as a column" do
      diags = plugin_diagnostics(
        run_ar("Account.where(nonexistent: 1)\n", schema: exotic_schema, models: exotic_models)
      )
      expect(diags.find { |d| d.rule == "unknown-column" }).not_to be_nil
    end
  end

  describe "alias_attribute query keys" do
    let(:alias_models) do
      {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/user.rb" => <<~RUBY,
          class User < ApplicationRecord
            alias_attribute :email_address, :email
          end
        RUBY
        "app/models/post.rb" => "class Post < ApplicationRecord\nend\n"
      }
    end

    it "accepts an aliased attribute as a `where` / `find_by` key" do
      diags = plugin_diagnostics(
        run_ar("User.where(email_address: 'a'); User.find_by(email_address: 'b')\n", models: alias_models)
      )
      expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
    end

    it "records the alias on the model entry" do
      _result, index = run_ar_with_index("x = 1\n", models: alias_models, schema: DEFAULT_SCHEMA)
      entry = index.find("User")

      expect(entry.alias?("email_address")).to be(true)
      expect(entry.resolve_alias("email_address")).to eq("email")
    end

    it "still flags a genuine typo that is not an alias" do
      diags = plugin_diagnostics(run_ar("User.where(emial: 'a')\n", models: alias_models))
      expect(diags.find { |d| d.rule == "unknown-column" }).not_to be_nil
    end
  end

  describe "association coverage — HABTM / polymorphic / composed_of / delegated_type" do
    def dynamic_return_type_for_call(index:, source:, receiver_class:)
      plugin = Rigor::Plugin::Activerecord.allocate
      plugin.instance_variable_set(:@model_index, index)
      call_node = Prism.parse(source).value.statements.body.first
      scope = Object.new
      scope.define_singleton_method(:type_of) do |_node|
        Rigor::Type::Combinator.nominal_of(receiver_class)
      end
      scope.define_singleton_method(:environment) { nil }
      plugin.dynamic_return_type(
        call_node: call_node, scope: scope,
        receiver_type: Rigor::Type::Combinator.untyped
      )
    end

    it "records `has_and_belongs_to_many` as a collection association" do
      models = {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/post.rb" => <<~RUBY
          class Post < ApplicationRecord
            has_and_belongs_to_many :tags
          end
        RUBY
      }
      _result, index = run_ar_with_index("x = 1\n", models: models, schema: DEFAULT_SCHEMA)
      tags = index.find("Post").associations.find { |a| a[:name] == "tags" }

      expect(tags).to include(name: "tags", kind: :collection, target: "Tag")
    end

    context "with a polymorphic `belongs_to`" do
      let(:poly_models) do
        {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/comment.rb" => <<~RUBY
            class Comment < ApplicationRecord
              belongs_to :commentable, polymorphic: true
            end
          RUBY
        }
      end

      let(:poly_schema) do
        <<~SCHEMA
          ActiveRecord::Schema[8.0].define do
            create_table "comments", force: :cascade do |t|
              t.text "body"
              t.references "commentable", polymorphic: true
            end
          end
        SCHEMA
      end

      it "records it as a singular association with a nil target" do
        _result, index = run_ar_with_index("x = 1\n", models: poly_models, schema: poly_schema)
        assoc = index.find("Comment").associations.find { |a| a[:name] == "commentable" }

        expect(assoc).to include(name: "commentable", kind: :singular, target: nil, polymorphic: true)
      end

      it "accepts the polymorphic association name as a query key" do
        diags = plugin_diagnostics(
          run_ar("Comment.where(commentable: x)\n", schema: poly_schema, models: poly_models)
        )
        expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
      end

      it "declines to contribute a (wrong) Nominal type for the polymorphic accessor" do
        _result, index = run_ar_with_index("x = 1\n", models: poly_models, schema: poly_schema)
        type = dynamic_return_type_for_call(
          index: index, source: "comment.commentable", receiver_class: "Comment"
        )
        expect(type).to be_nil
      end
    end

    context "with a `composed_of` aggregation" do
      let(:composed_models) do
        {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/account.rb" => <<~RUBY
            class Account < ApplicationRecord
              composed_of :balance, class_name: "Money"
            end
          RUBY
        }
      end

      let(:composed_schema) do
        <<~SCHEMA
          ActiveRecord::Schema[8.0].define do
            create_table "accounts", force: :cascade do |t|
              t.integer "balance_amount"
              t.string  "balance_currency"
            end
          end
        SCHEMA
      end

      it "records it as a singular association targeting its value class" do
        _result, index = run_ar_with_index("x = 1\n", models: composed_models, schema: composed_schema)
        assoc = index.find("Account").associations.find { |a| a[:name] == "balance" }

        expect(assoc).to include(name: "balance", kind: :singular, target: "Money", nullable: false)
      end

      it "accepts the aggregation name as a query key" do
        diags = plugin_diagnostics(
          run_ar("Account.where(balance: m)\n", schema: composed_schema, models: composed_models)
        )
        expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
      end

      it "contributes `Nominal[ValueClass]` for the aggregation accessor" do
        _result, index = run_ar_with_index("x = 1\n", models: composed_models, schema: composed_schema)
        type = dynamic_return_type_for_call(
          index: index, source: "account.balance", receiver_class: "Account"
        )
        expect(type).to eq(Rigor::Type::Combinator.nominal_of("Money"))
      end
    end

    it "records `delegated_type` as a polymorphic singular association" do
      models = {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/entry.rb" => <<~RUBY
          class Entry < ApplicationRecord
            delegated_type :entryable, types: %w[Message Comment]
          end
        RUBY
      }
      schema = <<~SCHEMA
        ActiveRecord::Schema[8.0].define do
          create_table "entries", force: :cascade do |t|
            t.references "entryable", polymorphic: true
          end
        end
      SCHEMA
      _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
      assoc = index.find("Entry").associations.find { |a| a[:name] == "entryable" }

      expect(assoc).to include(name: "entryable", kind: :singular, target: nil, polymorphic: true)
    end
  end

  describe "single-table inheritance (STI)" do
    let(:sti_models) do
      {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/user.rb" => <<~RUBY,
          class User < ApplicationRecord
            belongs_to :company
            alias_attribute :email_address, :email
          end
        RUBY
        "app/models/admin.rb" => "class Admin < User\nend\n",
        "app/models/super_admin.rb" => "class SuperAdmin < Admin\nend\n",
        "app/models/plain_object.rb" => "class PlainObject\nend\n",
        "app/models/post.rb" => "class Post < ApplicationRecord\nend\n"
      }
    end

    it "discovers an STI subclass and resolves its table to the root model's" do
      _result, index = run_ar_with_index("x = 1\n", models: sti_models, schema: DEFAULT_SCHEMA)

      expect(index.model?("Admin")).to be(true)
      expect(index.find("Admin").table_name).to eq("users")
    end

    it "discovers a multi-level STI subclass" do
      _result, index = run_ar_with_index("x = 1\n", models: sti_models, schema: DEFAULT_SCHEMA)

      expect(index.find("SuperAdmin").table_name).to eq("users")
    end

    it "does not treat a plain non-AR class as a model" do
      _result, index = run_ar_with_index("x = 1\n", models: sti_models, schema: DEFAULT_SCHEMA)

      expect(index.model?("PlainObject")).to be(false)
    end

    it "validates a column query on the STI subclass against the inherited table" do
      diags = plugin_diagnostics(run_ar("Admin.where(email: 'a')\n", models: sti_models))
      expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
    end

    it "still flags a genuine typo on the STI subclass" do
      diags = plugin_diagnostics(run_ar("Admin.where(emial: 'a')\n", models: sti_models))
      expect(diags.find { |d| d.rule == "unknown-column" }).not_to be_nil
    end

    it "inherits the parent model's associations on the STI subclass" do
      # `belongs_to :company` is declared on User; the child must accept `:company` as a query key or it is a
      # false positive.
      diags = plugin_diagnostics(run_ar("Admin.find_by(company: x)\n", models: sti_models))
      expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
    end

    it "inherits the parent model's alias_attribute mappings" do
      diags = plugin_diagnostics(run_ar("Admin.where(email_address: 'a')\n", models: sti_models))
      expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
    end

    it "narrows `STISubclass.find(id)` to the subclass type" do
      result = run_plugin(
        source: "admin = Admin.find(1)\nadmin.bit_length\n",
        files: {
          "db/schema.rb" => DEFAULT_SCHEMA,
          "sig/user.rbs" => "class Admin\n  attr_accessor email: String\nend\n",
          **sti_models
        },
        signature_paths: ["sig"]
      )
      undefined = result.diagnostics.find do |d|
        d.path.end_with?("demo.rb") && d.rule == "call.undefined-method" && d.message.include?("bit_length")
      end
      expect(undefined).not_to be_nil
      expect(undefined.message).to include("Admin")
    end
  end

  describe "bang / create-or-find finder variants" do
    it "validates column keys on `find_by!`" do
      diags = plugin_diagnostics(run_ar("User.find_by!(emial: 'a')\n"))
      expect(diags.find { |d| d.rule == "unknown-column" }).not_to be_nil
    end

    it "validates column keys on `create_or_find_by`" do
      diags = plugin_diagnostics(run_ar("User.create_or_find_by(emial: 'a')\n"))
      expect(diags.find { |d| d.rule == "unknown-column" }).not_to be_nil
    end

    it "stays silent on a valid key for `find_or_create_by!`" do
      diags = plugin_diagnostics(run_ar("User.find_or_create_by!(email: 'a')\n"))
      expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
    end

    it "narrows `find_by!` to a non-nullable model type" do
      result = run_plugin(
        source: "u = User.find_by!(email: 'a')\nu.bit_length\n",
        files: {
          "db/schema.rb" => DEFAULT_SCHEMA,
          "sig/user.rbs" => USER_RBS_FOR_NARROWING,
          **DEFAULT_MODELS
        },
        signature_paths: ["sig"]
      )
      undefined = result.diagnostics.find do |d|
        d.path.end_with?("demo.rb") && d.rule == "call.undefined-method" && d.message.include?("bit_length")
      end
      expect(undefined).not_to be_nil
    end
  end

  describe "instance column accessors" do
    def column_contribution(index:, source:, receiver_class:)
      plugin = Rigor::Plugin::Activerecord.allocate
      plugin.instance_variable_set(:@model_index, index)
      call_node = Prism.parse(source).value.statements.body.first
      scope = Object.new
      scope.define_singleton_method(:type_of) do |_node|
        Rigor::Type::Combinator.nominal_of(receiver_class)
      end
      scope.define_singleton_method(:environment) { nil }
      plugin.dynamic_return_type(
        call_node: call_node, scope: scope,
        receiver_type: Rigor::Type::Combinator.untyped
      )
    end

    let(:bool_union) do
      Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.constant_of(true),
        Rigor::Type::Combinator.constant_of(false)
      )
    end

    it "contributes the column value type for a string accessor" do
      _result, index = run_ar_with_index("x = 1\n", models: DEFAULT_MODELS, schema: DEFAULT_SCHEMA)
      type = column_contribution(index: index, source: "user.name", receiver_class: "User")

      expect(type).to eq(Rigor::Type::Combinator.nominal_of("String"))
    end

    it "contributes Integer for the implicit `id` column" do
      _result, index = run_ar_with_index("x = 1\n", models: DEFAULT_MODELS, schema: DEFAULT_SCHEMA)
      type = column_contribution(index: index, source: "user.id", receiver_class: "User")

      expect(type).to eq(Rigor::Type::Combinator.nominal_of("Integer"))
    end

    it "contributes `bool` for a boolean column accessor" do
      _result, index = run_ar_with_index("x = 1\n", models: DEFAULT_MODELS, schema: DEFAULT_SCHEMA)
      type = column_contribution(index: index, source: "user.admin", receiver_class: "User")

      expect(type).to eq(bool_union)
    end

    it "contributes `bool` for the generated `<column>?` predicate" do
      _result, index = run_ar_with_index("x = 1\n", models: DEFAULT_MODELS, schema: DEFAULT_SCHEMA)
      type = column_contribution(index: index, source: "user.name?", receiver_class: "User")

      expect(type).to eq(bool_union)
    end

    # ADR-82 WD4 — was a decline. The plugin still contributes NO narrower type than dispatch would
    # produce, but it now says so explicitly: `Dynamic[top]` is the plugin ANSWERING, which is what makes
    # the engine attribute the site to `framework_dsl_boundary`.
    it "answers Dynamic[top] for a json / jsonb (`Object`-typed) column" do
      models = {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/account.rb" => "class Account < ApplicationRecord\nend\n"
      }
      schema = <<~SCHEMA
        ActiveRecord::Schema[8.0].define do
          create_table "accounts", force: :cascade do |t|
            t.jsonb "preferences"
          end
        end
      SCHEMA
      _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
      type = column_contribution(index: index, source: "account.preferences", receiver_class: "Account")

      expect(type).to eq(Rigor::Type::Combinator.untyped)
    end

    it "declines for a method that is neither a column nor an association" do
      _result, index = run_ar_with_index("x = 1\n", models: DEFAULT_MODELS, schema: DEFAULT_SCHEMA)
      type = column_contribution(index: index, source: "user.totally_unknown", receiver_class: "User")

      expect(type).to be_nil
    end

    it "types an accessor end-to-end so a chained typo on the column surfaces" do
      result = run_ar("u = User.find(1)\nu.name.bit_length\n")
      undefined = result.diagnostics.find do |d|
        d.path.end_with?("demo.rb") && d.rule == "call.undefined-method" && d.message.include?("bit_length")
      end
      expect(undefined).not_to be_nil
      expect(undefined.message).to include("String")
    end

    it "stays silent on a valid method of the column's value type" do
      result = run_ar("u = User.find(1)\nu.name.upcase\n")
      undefined = result.diagnostics.select do |d|
        d.path.end_with?("demo.rb") && d.rule == "call.undefined-method" && d.message.include?("upcase")
      end
      expect(undefined).to be_empty
    end

    describe "Postgres array columns (`t.<type> ..., array: true`)" do
      let(:array_schema) do
        <<~SCHEMA
          ActiveRecord::Schema[8.0].define do
            create_table "reports", force: :cascade do |t|
              t.bigint "status_ids", default: [], null: false, array: true
              t.string "tag_names", array: true
              t.column "preferences", :string, array: true
            end
          end
        SCHEMA
      end

      let(:array_models) do
        {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/report.rb" => "class Report < ApplicationRecord\nend\n"
        }
      end

      it "wraps a `t.bigint ..., array: true` accessor in Array[Integer]" do
        _result, index = run_ar_with_index("x = 1\n", models: array_models, schema: array_schema)
        type = column_contribution(index: index, source: "report.status_ids", receiver_class: "Report")
        expect(type).to eq(
          Rigor::Type::Combinator.nominal_of("Array", type_args: [Rigor::Type::Combinator.nominal_of("Integer")])
        )
      end

      it "wraps a `t.string ..., array: true` accessor in Array[String]" do
        _result, index = run_ar_with_index("x = 1\n", models: array_models, schema: array_schema)
        type = column_contribution(index: index, source: "report.tag_names", receiver_class: "Report")
        expect(type).to eq(
          Rigor::Type::Combinator.nominal_of("Array", type_args: [Rigor::Type::Combinator.nominal_of("String")])
        )
      end

      it "wraps a `t.column ..., array: true` accessor in Array[<inner>]" do
        _result, index = run_ar_with_index("x = 1\n", models: array_models, schema: array_schema)
        type = column_contribution(index: index, source: "report.preferences", receiver_class: "Report")
        expect(type).to eq(
          Rigor::Type::Combinator.nominal_of("Array", type_args: [Rigor::Type::Combinator.nominal_of("String")])
        )
      end

      it "lets an array-column accessor chain through Array#uniq without false-firing call.undefined-method" do
        source = <<~RUBY
          r = Report.find(1)
          (r.status_ids + [1, 2]).uniq
        RUBY
        result = run_ar(source, models: array_models, schema: array_schema)
        undefined = result.diagnostics.select do |d|
          d.path.end_with?("demo.rb") && d.rule == "call.undefined-method" && d.message.include?("uniq")
        end
        expect(undefined).to be_empty
      end
    end

    describe "enum-backed column readers (#1089)" do
      # An enum-backed column reads as its KEY (`"active"`), not its SQL storage type (`0`): Rails returns
      # the configured key as a String from the reader regardless of the column's type. The fixture carries
      # BOTH an integer-backed (`status` on `t.integer`) and a string-backed (`visibility` on `t.string`)
      # enum. The writer / `where(status:)` side is out of scope from the issue and untouched here.
      # rubocop:disable Lint/ConstantDefinitionInBlock, RSpec/LeakyConstantDeclaration
      ENUM_READER_SCHEMA = <<~SCHEMA
        ActiveRecord::Schema[8.0].define do
          create_table "posts", force: :cascade do |t|
            t.integer "status", default: 0
            t.string "visibility", default: "public"
          end
        end
      SCHEMA

      ENUM_READER_MODELS = {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/post.rb" => <<~RUBY
          class Post < ApplicationRecord
            enum status: { active: 0, archived: 1 }
            enum :visibility, [:public, :unlisted, :private]
          end
        RUBY
      }.freeze
      # rubocop:enable Lint/ConstantDefinitionInBlock, RSpec/LeakyConstantDeclaration

      it "narrows a written-receiver read to the enum key union, not the storage type" do
        _result, index = run_ar_with_index("x = 1\n", models: ENUM_READER_MODELS, schema: ENUM_READER_SCHEMA)

        status = column_contribution(index: index, source: "post.status", receiver_class: "Post")
        expect(status).to eq(
          Rigor::Type::Combinator.union(
            Rigor::Type::Combinator.constant_of("active"),
            Rigor::Type::Combinator.constant_of("archived")
          )
        )

        visibility = column_contribution(index: index, source: "post.visibility", receiver_class: "Post")
        expect(visibility).to eq(
          Rigor::Type::Combinator.union(
            Rigor::Type::Combinator.constant_of("public"),
            Rigor::Type::Combinator.constant_of("unlisted"),
            Rigor::Type::Combinator.constant_of("private")
          )
        )
      end

      it "draws no diagnostic on `user.status.upcase` for either enum backend" do
        result = run_ar(
          "post = Post.find(1)\npost.status.upcase\npost.visibility.upcase\n",
          schema: ENUM_READER_SCHEMA, models: ENUM_READER_MODELS
        )
        fired = result.diagnostics.select do |d|
          d.path.end_with?("demo.rb") && %w[call.undefined-method call.possible-nil-receiver].include?(d.rule)
        end
        expect(fired).to be_empty
      end

      it "types `user.status + 1` as String, not Integer (the storage narrowing must not survive)" do
        # The issue's other half: with the old storage-type narrowing, `user.status + 1` typed Integer and
        # passed `check` silently while failing at runtime. Post-fix the key union dispatches `+` to
        # `String#+`, so the expression types String — the reader no longer claims `Integer`.
        #
        # `call.argument-type-mismatch` is deliberately NIL-ONLY across the engine (coerce-safety;
        # spec/rigor/analysis/check_rules/nil_argument_mismatch_spec.rb — a non-nil receiver may be valid
        # via coerce, so the rule is restricted to nil arguments), so `user.status + 1` itself cannot fire
        # a check diagnostic on any String-family receiver — nor did `Integer + 1` before the fix (same
        # nil-only rule). #1089's observable contract is the TYPE: the written-receiver read is a String
        # key, never the storage Integer.
        result = run_ar(
          "post = Post.find(1)\nRigor.dump_type(post.status + 1)\n",
          schema: ENUM_READER_SCHEMA, models: ENUM_READER_MODELS
        )
        dumped = result.diagnostics
                       .select { |d| d.qualified_rule == "dump.type" }
                       .map { |d| d.message.sub("dump_type: ", "") }
        expect(dumped).to eq(["String"])
      end

      it "keeps the `column?` predicate at bool for an enum column" do
        _result, index = run_ar_with_index("x = 1\n", models: ENUM_READER_MODELS, schema: ENUM_READER_SCHEMA)
        type = column_contribution(index: index, source: "post.status?", receiver_class: "Post")
        expect(type).to eq(bool_union)
      end

      it "keeps the implicit-self enum reader at Dynamic[top] (#963's measured lane)" do
        # The bare, receiver-less read inside the model's own `def` must stay the #963 answer — `untyped`
        # (`Dynamic[top]`) — even though the written-receiver read now narrows to the key union. The 57
        # measured mastodon false positives came from narrowing THAT spelling (`.compact` on a guard fold,
        # always-truthy predicates), not from the reader's existence.
        _result, index = run_ar_with_index("x = 1\n", models: ENUM_READER_MODELS, schema: ENUM_READER_SCHEMA)
        plugin = Rigor::Plugin::Activerecord.allocate
        plugin.instance_variable_set(:@model_index, index)

        call_node = Prism.parse("status").value.statements.body.first
        # A real scope with no `status` definer: #2968's open-side read walks the model's chain, which a stub that
        # answers only `discovered_method_through_ancestors?` cannot.
        root = Prism.parse("class Post\nend\n").value
        scope = Rigor::Inference::ScopeIndexer.index(root, default_scope: Rigor::Scope.empty)[root]
                                              .with_self_type(Rigor::Type::Combinator.nominal_of("Post"))
        type = plugin.dynamic_return_type(
          call_node: call_node, scope: scope,
          receiver_type: Rigor::Type::Combinator.untyped
        )

        expect(type).to eq(Rigor::Type::Combinator.untyped)
      end
    end
  end

  describe "declarations inside a `with_options` block" do
    let(:with_options_models) do
      {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/report.rb" => <<~RUBY,
          class Report < ApplicationRecord
            with_options class_name: "Account" do
              belongs_to :target_account
              belongs_to :assigned_account, optional: true
            end
          end
        RUBY
        "app/models/account.rb" => "class Account < ApplicationRecord\nend\n"
      }
    end

    let(:reports_schema) do
      <<~SCHEMA
        ActiveRecord::Schema[8.0].define do
          create_table "reports", force: :cascade do |t|
            t.bigint "target_account_id"
            t.bigint "assigned_account_id"
          end

          create_table "accounts", force: :cascade do |t|
            t.string "username"
          end
        end
      SCHEMA
    end

    it "discovers a `belongs_to` nested inside `with_options`" do
      _result, index = run_ar_with_index("x = 1\n", models: with_options_models, schema: reports_schema)
      report = index.find("Report")

      expect(report.association?("target_account")).to be(true)
      expect(report.association?("assigned_account")).to be(true)
    end

    it "accepts the nested association name as a query key" do
      # Mastodon-derived regression: `Report` declares its account belongs_to associations inside a
      # `with_options class_name: 'Account'` block. Before the `with_options` descent every
      # `Report.where(target_account: ...)` surfaced as a false `unknown-column`.
      diags = plugin_diagnostics(
        run_ar("Report.where(target_account: a)\n", models: with_options_models, schema: reports_schema)
      )
      expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
    end
  end

  describe "ActiveRecord::Relation typing (ADR-26)" do
    def relation_type(model)
      Rigor::Type::Combinator.nominal_of(
        "ActiveRecord::Relation",
        type_args: [Rigor::Type::Combinator.nominal_of(model)]
      )
    end

    def relation_contribution(index:, source:, receiver_class:)
      plugin = Rigor::Plugin::Activerecord.allocate
      plugin.instance_variable_set(:@model_index, index)
      call_node = Prism.parse(source).value.statements.body.first
      scope = Object.new
      scope.define_singleton_method(:type_of) do |_node|
        Rigor::Type::Combinator.nominal_of(receiver_class)
      end
      scope.define_singleton_method(:environment) { nil }
      plugin.dynamic_return_type(
        call_node: call_node, scope: scope,
        receiver_type: Rigor::Type::Combinator.untyped
      )
    end

    let(:scope_models) do
      {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/post.rb" => <<~RUBY
          class Post < ApplicationRecord
            scope :published, -> { where(published: true) }
            has_and_belongs_to_many :tags
          end
        RUBY
      }
    end

    let(:scope_schema) do
      <<~SCHEMA
        ActiveRecord::Schema[8.0].define do
          create_table "posts", force: :cascade do |t|
            t.boolean "published"
          end
        end
      SCHEMA
    end

    it "declares the bundled relation RBS and the open receiver in the manifest" do
      expect(plugin_class.manifest.signature_paths).to eq(["sig"])
      # The list grew in #534 item 7 with the framework namespaces `sig/active_record/framework.rbs` names;
      # `Relation` stays first because it is the one entry that is open for a DIFFERENT reason (it delegates
      # user-defined scopes), and `rails_framework_constants_plugin_spec.rb` covers the rest.
      expect(plugin_class.manifest.open_receivers.first).to eq("ActiveRecord::Relation")
      expect(plugin_class.manifest.open_receivers)
        .to include("ActiveRecord::RecordNotFound", "ActiveRecord::StatementInvalid", "Arel")
    end

    it "contributes `ActiveRecord::Relation[Model]` for `Model.where`" do
      _result, index = run_ar_with_index("x = 1\n", models: DEFAULT_MODELS, schema: DEFAULT_SCHEMA)
      type = relation_contribution(index: index, source: "User.where(admin: true)", receiver_class: "User")

      expect(type).to eq(relation_type("User"))
    end

    it "contributes a relation for a user-declared `scope`" do
      _result, index = run_ar_with_index("x = 1\n", models: scope_models, schema: scope_schema)
      type = relation_contribution(index: index, source: "Post.published", receiver_class: "Post")

      expect(type).to eq(relation_type("Post"))
    end

    it "contributes a relation for a `has_and_belongs_to_many` accessor" do
      _result, index = run_ar_with_index("x = 1\n", models: scope_models, schema: scope_schema)
      type = relation_contribution(index: index, source: "post.tags", receiver_class: "Post")

      expect(type).to eq(relation_type("Tag"))
    end

    it "re-contributes the relation type for a scope invoked ON a relation" do
      # `Post.where(...).published` — the receiver of `.published` is `ActiveRecord::Relation[Post]`; the
      # scope keeps the element type through the chain.
      _result, index = run_ar_with_index("x = 1\n", models: scope_models, schema: scope_schema)
      plugin = Rigor::Plugin::Activerecord.allocate
      plugin.instance_variable_set(:@model_index, index)
      call_node = Prism.parse("rel.published").value.statements.body.first
      post_relation = relation_type("Post")
      scope = Object.new
      scope.define_singleton_method(:type_of) { |_node| post_relation }
      scope.define_singleton_method(:environment) { nil }
      type = plugin.dynamic_return_type(
        call_node: call_node, scope: scope,
        receiver_type: Rigor::Type::Combinator.untyped
      )

      expect(type).to eq(relation_type("Post"))
    end

    it "keeps a chained relation query method type-checking cleanly" do
      # `where` opens the relation; every chained query method resolves through the bundled
      # `ActiveRecord::Relation` RBS, so the whole chain stays `Relation[User]`.
      result = run_ar(<<~RUBY)
        users = User.where(admin: true).order(:name).limit(10)
        users.first
      RUBY
      method_undefined = result.diagnostics.select do |d|
        d.path.end_with?("demo.rb") && d.rule == "call.undefined-method"
      end
      expect(method_undefined).to be_empty
    end

    it "does not flag an unknown scope called on a typed relation (ADR-26 open receiver)" do
      # `Post.where(...).some_undeclared_scope` — the relation is typed, but `ActiveRecord::Relation` is an
      # open receiver, so an unenumerable scope call must NOT surface as `call.undefined-method`.
      result = run_ar(
        "Post.where(published: true).some_undeclared_scope\n",
        models: scope_models, schema: scope_schema
      )
      undefined = result.diagnostics.select do |d|
        d.path.end_with?("demo.rb") && d.rule == "call.undefined-method"
      end
      expect(undefined).to be_empty
    end

    it "resolves the block element type through the relation end-to-end" do
      # `where` → Relation[User] → Enumerable[User]#each yields User → the column accessor types `u.name` as
      # String → `bit_length` is undefined on String.
      result = run_ar("User.where(admin: true).each { |u| u.name.bit_length }\n")
      undefined = result.diagnostics.find do |d|
        d.path.end_with?("demo.rb") && d.rule == "call.undefined-method" && d.message.include?("bit_length")
      end
      expect(undefined).not_to be_nil
      expect(undefined.message).to include("String")
    end
  end

  # #577 / ADR-45 WD1 — the run-result cache recorded only SUCCESSFUL reads, so a run that probed for
  # `db/schema.rb`, found nothing, and cached its reduced-mode result had no dependency edge for the schema's
  # later appearance: a warm run kept serving the reduced index and its now-false "not found" disclosure until
  # `--no-cache`. Every example drives the real Runner against a real on-disk Store, with a FRESH Store per run
  # so a hit has to come off disk — what the next `rigor check` process faces — and never bypasses the cache.
  describe "warm-run cache across the appearance of `db/schema.rb` (#577)" do
    # A typo'd column: `unknown-column` fires only while the column surface is live, i.e. only with a schema,
    # so it is the diagnostic that tells a genuine re-analysis from a replayed reduced-mode result.
    let(:typo_source) { "User.where(emial: 'a')\n" }
    let(:warm_models) do
      {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/user.rb" => "class User < ApplicationRecord\nend\n"
      }
    end

    def schema_disclosure(result)
      result.diagnostics.find { |d| d.rule == "load-error" }
    end

    def with_project
      Dir.mktmpdir do |dir|
        Dir.mktmpdir do |cache_root|
          materialize_files(dir, warm_models.merge("demo.rb" => typo_source))
          yield dir, cache_root
        end
      end
    end

    it "re-analyzes the warm run once `db/schema.rb` is ADDED: the column check fires and the disclosure retracts" do
      with_project do |dir, cache_root|
        cold, = run_warm(dir, cache_root)
        expect(unknown_column(cold)).to be_nil
        expect(schema_disclosure(cold)&.message).to include("not found")

        materialize_files(dir, "db/schema.rb" => DEFAULT_SCHEMA)
        warm, counters = run_warm(dir, cache_root)
        expect(counters).to eq(hits: 0, misses: 1)
        expect(unknown_column(warm)).not_to be_nil
        expect(schema_disclosure(warm)).to be_nil
      end
    end

    it "serves the warm run from cache when nothing changed (an absence row does not thrash)" do
      with_project do |dir, cache_root|
        cold, cold_counters = run_warm(dir, cache_root)
        expect(cold_counters).to eq(hits: 0, misses: 1)

        warm, counters = run_warm(dir, cache_root)
        expect(counters).to eq(hits: 1, misses: 0)
        expect(warm.diagnostics.map { |d| [d.rule, d.line, d.message] })
          .to eq(cold.diagnostics.map { |d| [d.rule, d.line, d.message] })
      end
    end

    it "re-analyzes the warm run once `db/schema.rb` is REMOVED (the recorded read already covers this direction)" do
      with_project do |dir, cache_root|
        materialize_files(dir, "db/schema.rb" => DEFAULT_SCHEMA)
        cold, = run_warm(dir, cache_root)
        expect(unknown_column(cold)).not_to be_nil

        File.unlink(File.join(dir, "db", "schema.rb"))
        warm, counters = run_warm(dir, cache_root)
        expect(counters).to eq(hits: 0, misses: 1)
        expect(unknown_column(warm)).to be_nil
        expect(schema_disclosure(warm)&.message).to include("not found")
      end
    end
  end

  # Issue #1558 — the chained-producer staleness in the plugin that exposed it. A model-only edit recomputes
  # `:model_index` while `:schema_table` is served from its entry, and the index composes the schema's
  # columns, so its entry must record `db/schema.rb` although that run never read it. It recorded no such
  # row, and a column added to the schema afterwards stayed unknown in every cached mode — the ADR-45 run
  # slot, `--workers 1` and `--incremental` — until `--no-cache`. Each mode runs in its own project and
  # cache, with a fresh Store per run so a hit comes off disk.
  describe "a schema edit after a model-only edit (#1558)" do
    let(:nick_schema) do
      DEFAULT_SCHEMA.sub('t.string  "email", null: false', %(t.string  "email", null: false\n    t.string  "nick"))
    end

    def check(dir, store, mode)
      Rigor::Plugin.unregister!
      configuration = Rigor::Configuration.new("paths" => ["demo.rb"], "plugins" => ["rigor-activerecord"])
      Dir.chdir(dir) do
        next incremental_check(configuration, store) if mode == :incremental

        runner = Rigor::Analysis::Runner.new(
          configuration: configuration, cache_store: store, collect_stats: false,
          plugin_requirer: build_plugin_requirer, workers: mode == :pooled ? 1 : 0
        )
        guarded_run(runner).diagnostics
      end
    end

    def incremental_check(configuration, store)
      session = Rigor::Analysis::IncrementalSession.new(
        configuration: configuration, cache_store: store, plugin_requirer: build_plugin_requirer
      )
      fingerprint = Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: configuration,
                                                                  roots: configuration.paths)
      diagnostics, = guarded_run_incremental(
        session, snapshot: Rigor::Cache::IncrementalSnapshot.new(root: store.root), fingerprint: fingerprint
      )
      diagnostics
    end

    def schema_table_hits(store)
      store.stats.fetch(:by_producer).fetch("plugin.activerecord.schema_table", {}).fetch(:hits, 0)
    end

    def rows(diagnostics)
      diagnostics.map { |d| [d.path, d.line, d.rule, d.message] }.sort
    end

    it "clears unknown-column for the added column in every cached mode", :aggregate_failures do
      %i[plain pooled incremental].each do |mode|
        Dir.mktmpdir do |dir|
          cache_root = File.join(dir, ".rigor", "cache")
          materialize_files(dir, DEFAULT_MODELS.merge("db/schema.rb" => DEFAULT_SCHEMA,
                                                      "demo.rb" => "User.where(nick: 'a')\n"))
          primed = check(dir, Rigor::Cache::Store.new(root: cache_root), mode)
          expect(primed.map(&:rule)).to include("unknown-column")

          materialize_files(dir, "app/models/user.rb" => "class User < ApplicationRecord\n  # edited\nend\n")
          edit_store = Rigor::Cache::Store.new(root: cache_root)
          check(dir, edit_store, mode)
          # The edit run served `:schema_table` (a pooled run's producers run in its workers, out of sight).
          expect(schema_table_hits(edit_store)).to be_positive unless mode == :pooled

          materialize_files(dir, "db/schema.rb" => nick_schema)
          final = check(dir, Rigor::Cache::Store.new(root: cache_root), mode)
          cold = check(dir, nil, :plain)
          expect(cold.map(&:rule)).not_to include("unknown-column")
          expect(rows(final)).to eq(rows(cold)), "#{mode} diverged from --no-cache"
        end
      end
    end
  end

  # #583 — a model declared with a rooted constant path (`class ::User`) used to enter the index keyed
  # `"::User"`, the spelling the discoverer's nil-parent `constant_path_name` branch renders. The plugin's
  # own lookups tolerated it through a `find(name) || find("::#{name}")` retry, but the published
  # `:model_index` fact carried the rooted key too, and none of the three Hash consumers (rigor-actionpack,
  # rigor-factorybot, rigor-shoulda-matchers) retries — a uniform silent false negative. The key is now the
  # de-rooted constant path at the producer, and `ModelIndex#find` normalises a rooted QUERY instead, so
  # no caller carries the retry.
  describe "rooted class declarations (#583)" do
    let(:rooted_models) do
      {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/user.rb" => "class ::User < ApplicationRecord\nend\n",
        "app/models/post.rb" => "class Post < ::ApplicationRecord\nend\n",
        "app/models/admin.rb" => "class Admin < User\nend\n"
      }
    end

    def rooted_index(models = rooted_models)
      _result, index = run_ar_with_index("x = 1\n", models: models, schema: DEFAULT_SCHEMA)
      index
    end

    it "keys a `class ::User` model by its de-rooted name" do
      index = rooted_index
      expect(index.class_names).to include("User")
      expect(index.class_names).not_to include("::User")
      expect(index.find("User").class_name).to eq("User")
      expect(index.find("User").table_name).to eq("users")
    end

    it "resolves a rooted query and a plain one to the same entry" do
      index = rooted_index
      expect(index.find("::User")).to be(index.find("User"))
      expect(index.model?("::User")).to be(true)
      expect(index.model?("::Nope")).to be(false)
    end

    it "recognises `< ::ApplicationRecord` as the configured base class" do
      expect(rooted_index.model?("Post")).to be(true)
    end

    it "discovers an STI child of a rooted-declared parent" do
      expect(rooted_index.find("Admin").table_name).to eq("users")
    end

    it "keys a rooted declaration nested in a module by the top-level name" do
      # `class ::User` inside `module Admin` defines the top-level `::User`, not `Admin::User` — and never
      # the `"Admin::::User"` the joined lexical path used to spell.
      models = {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/admin/user.rb" => "module Admin\n  class ::User < ApplicationRecord\n  end\nend\n"
      }
      expect(rooted_index(models).class_names).to eq(["User"])
    end

    it "publishes the de-rooted key in the :model_index fact" do
      expect(published_fact_keys(rooted_models)).to contain_exactly("User", "Post", "Admin")
    end

    it "fires unknown-column on a `class ::User` model from a plain and a rooted receiver (must-fire)" do
      diags = plugin_diagnostics(run_ar("User.where(emial: 'a')\n::User.where(emial: 'a')\n", models: rooted_models))
      expect(diags.count { |d| d.rule == "unknown-column" }).to eq(2)
    end

    it "fires unknown-column from a rooted receiver on a plainly declared model (must-fire)" do
      diags = plugin_diagnostics(run_ar("::User.where(emial: 'a')\n"))
      expect(diags.count { |d| d.rule == "unknown-column" }).to eq(1)
    end

    it "stays silent on a known column of a `class ::User` model (must-not-fire)" do
      diags = plugin_diagnostics(run_ar("User.where(email: 'a')\n::User.where(email: 'a')\n", models: rooted_models))
      expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
      expect(diags.count { |d| d.rule == "model-call" }).to eq(2)
    end

    it "names the model without the root marker" do
      diags = plugin_diagnostics(run_ar("::User.find(1)\n", models: rooted_models))
      expect(diags.first.message).to eq("`User.find` returns User (table: `users`)")
    end

    # The fact as a consumer reads it: the Hash's keys, captured from a synthetic consumer's `prepare`.
    def published_fact_keys(models)
      published = nil
      consumer = Class.new(Rigor::Plugin::Base) do
        manifest(
          id: "rooted-consumer", version: "0.1.0",
          consumes: [{ plugin_id: "activerecord", name: :model_index, optional: true }]
        )
      end
      consumer.define_method(:prepare) do |services|
        published = services.fact_store.read(plugin_id: "activerecord", name: :model_index)
      end
      stub_const("FakeRootedConsumerPlugin", consumer)
      run_with_rooted_consumer(consumer, models)
      published&.keys
    end

    def run_with_rooted_consumer(consumer, models)
      Rigor::Plugin.unregister!
      files = models.merge("demo.rb" => "x = 1\n", "db/schema.rb" => DEFAULT_SCHEMA)
      Dir.mktmpdir do |dir|
        materialize_files(dir, files)
        configuration = Rigor::Configuration.new(
          Rigor::Configuration::DEFAULTS.merge(
            "paths" => [File.join(dir, "demo.rb")],
            "plugins" => %w[rigor-activerecord rigor-rooted-consumer]
          )
        )
        Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: nil,
            plugin_requirer: lambda { |name|
              case File.basename(name, ".rb")
              when "rigor-activerecord" then Rigor::Plugin.register(Rigor::Plugin::Activerecord)
              when "rigor-rooted-consumer" then Rigor::Plugin.register(consumer)
              end
              true
            }
          )
          guarded_run(runner)
        end
      end
    end
  end

  # A model is routinely declared in more than one file — `app/models/user.rb` holds the real
  # `class User < ApplicationRecord`, and a second file reopens it to add a method. Every such
  # declaration used to become its own row, and {ModelIndex.build} keeps the LAST one per class name, so
  # the reopen's empty DSL surface replaced the real declaration's associations / scopes / aliases
  # whenever it sorted later in the glob — and `where(<a declared alias>: …)` then fired a
  # glob-order-dependent `unknown-column` on correct code. De-rooting the key (#583) widened that
  # pre-existing plain-reopen clobber to the rooted spellings, which used to key separately; the
  # discoverer now UNIONs same-name rows, matching Ruby's own additive reopen semantics.
  describe "reopened and redeclared models" do
    # `user_extension.rb` sorts AFTER `user.rb` in `Dir.glob` — the losing order before the merge.
    def reopened_models(reopen_body, file: "app/models/user_extension.rb", superclass: "")
      {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/post.rb" => "class Post < ApplicationRecord\nend\n",
        "app/models/user.rb" => <<~RUBY,
          class User < ApplicationRecord
            has_many :posts
            alias_attribute :login, :email
          end
        RUBY
        file => "class ::User#{superclass}\n#{reopen_body}end\n"
      }
    end

    let(:rooted_reopen) { reopened_models("  def hello = 1\n") }
    # `aaa_ext.rb` sorts BEFORE `user.rb` — the order that already worked, and must keep working.
    let(:rooted_reopen_first) { reopened_models("  def hello = 1\n", file: "app/models/aaa_ext.rb") }
    let(:rooted_redeclare) { reopened_models("  def hello = 1\n", superclass: " < ApplicationRecord") }
    let(:plain_reopen) do
      reopened_models("  def hello = 1\n").merge(
        "app/models/user_extension.rb" => "class User\n  def hello = 1\nend\n"
      )
    end

    def unknown_columns(models, source)
      plugin_diagnostics(run_ar(source, models: models)).select { |d| d.rule == "unknown-column" }
    end

    def dumped(source, models)
      run_ar(source, models: models).diagnostics
                                    .select { |d| d.qualified_rule == "dump.type" }
                                    .map(&:message)
    end

    describe "must not fire — a reopen never blanks the real declaration's DSL surface" do
      it "keeps an `alias_attribute` when a rooted reopen sorts after the model file" do
        expect(unknown_columns(rooted_reopen, "User.where(login: 'x')\n")).to be_empty
      end

      it "keeps an `alias_attribute` when a rooted reopen sorts before the model file" do
        expect(unknown_columns(rooted_reopen_first, "User.where(login: 'x')\n")).to be_empty
      end

      it "keeps an `alias_attribute` across a `class ::User < ApplicationRecord` redeclaration" do
        expect(unknown_columns(rooted_redeclare, "User.where(login: 'x')\n")).to be_empty
      end

      it "keeps an `alias_attribute` across a plain `class User` reopen" do
        expect(unknown_columns(plain_reopen, "User.where(login: 'x')\n")).to be_empty
      end

      it "keeps a `has_many` declared alongside the alias" do
        source = "user = User.find(1)\nRigor.dump_type(user.posts)\n"
        expect(dumped(source, rooted_reopen)).to eq(["dump_type: ActiveRecord::Relation[Post]"])
      end
    end

    describe "must fire — merging widens the accepted set, it does not silence the rule" do
      it "still reports a genuinely unknown column on the reopened model" do
        diags = unknown_columns(rooted_reopen, "User.where(emial: 'x')\n")
        expect(diags.length).to eq(1)
        expect(diags.first.message).to include("unknown column `emial` on table `users`")
      end

      it "still reports a genuinely unknown column when the reopen sorts first" do
        expect(unknown_columns(rooted_reopen_first, "User.where(emial: 'x')\n").length).to eq(1)
      end
    end

    describe "must merge — what the reopen itself declares is kept too" do
      let(:reopen_with_scope) { reopened_models("  scope :recent, -> { order(id: :desc) }\n") }
      let(:reopen_with_scope_first) do
        reopened_models("  scope :recent, -> { order(id: :desc) }\n", file: "app/models/aaa_ext.rb")
      end

      def merged_entry(models)
        _result, index = run_ar_with_index("x = 1\n", models: models, schema: DEFAULT_SCHEMA)
        index.find("User")
      end

      it "carries both declarations' surface on the single entry" do
        entry = merged_entry(reopen_with_scope)
        expect(entry.scopes).to eq(["recent"])
        expect(entry.association_names).to eq(["posts"])
        expect(entry.resolve_alias("login")).to eq("email")
      end

      it "carries both declarations' surface when the reopen sorts first" do
        entry = merged_entry(reopen_with_scope_first)
        expect(entry.scopes).to eq(["recent"])
        expect(entry.resolve_alias("login")).to eq("email")
      end

      it "keys the merged entry once, under the de-rooted name" do
        _result, index = run_ar_with_index("x = 1\n", models: reopen_with_scope, schema: DEFAULT_SCHEMA)
        expect(index.class_names).to contain_exactly("User", "Post")
      end

      it "types a scope the reopen added as the model's relation, in either file order" do
        source = "Rigor.dump_type(User.recent)\n"
        expect(dumped(source, reopen_with_scope)).to eq(["dump_type: ActiveRecord::Relation[User]"])
        expect(dumped(source, reopen_with_scope_first)).to eq(["dump_type: ActiveRecord::Relation[User]"])
      end

      # The discrimination sibling for the example above: with no `scope :recent` anywhere, the same call
      # types `Dynamic[top]`, so the assertion is reading the merge and not a default.
      it "leaves an undeclared scope untyped" do
        expect(dumped("Rigor.dump_type(User.recent)\n", rooted_reopen)).to eq(["dump_type: Dynamic[top]"])
      end
    end

    # `self.table_name =` is an assignment: the later declaration wins as it does at load time. When two
    # declarations disagree the glob order is not a load order, so the resolved name is marked computed and
    # nothing is pinned — a pinned wrong literal would fold `User.table_name == "people"` on correct code.
    describe "must not pin — conflicting `self.table_name` literals across a reopen" do
      let(:two_table_schema) do
        <<~SCHEMA
          ActiveRecord::Schema[8.0].define(version: 2026_05_07_000000) do
            create_table "members", force: :cascade do |t|
              t.string "email", null: false
              t.string "handle"
            end

            create_table "people", force: :cascade do |t|
              t.string "email", null: false
              t.string "nickname"
            end
          end
        SCHEMA
      end
      let(:conflicting) do
        reopened_models("  self.table_name = \"people\"\n").merge(
          "app/models/user.rb" => "class User < ApplicationRecord\n  self.table_name = \"members\"\nend\n"
        )
      end
      let(:agreeing) do
        reopened_models("  self.table_name = \"members\"\n").merge(
          "app/models/user.rb" => "class User < ApplicationRecord\n  self.table_name = \"members\"\nend\n"
        )
      end

      def table_name_dump(models)
        run_ar("Rigor.dump_type(User.table_name)\n", models: models, schema: two_table_schema)
          .diagnostics.select { |d| d.qualified_rule == "dump.type" }.map { |d| d.message.sub("dump_type: ", "") }
      end

      it "checks columns against the later assignment" do
        diags = plugin_diagnostics(run_ar("User.where(nickname: 'x')\n", models: conflicting, schema: two_table_schema))
        expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
      end

      it "drops the value pin when the two literals disagree" do
        expect(table_name_dump(conflicting)).to eq(["String"])
      end

      # The must-still-pin sibling: the same literal on both declarations is one declaration, and pins.
      it "keeps the pin when both declarations spell the same literal" do
        expect(table_name_dump(agreeing)).to eq(['"members"'])
      end
    end
  end

  # The configured base-class names are matched against the superclass a declaration renders, and those
  # are de-rooted (#583). The configured side is de-rooted with them, so `["::ApplicationRecord"]` still
  # names the same class it did before — a rooted config entry that matched nothing would be a silent,
  # configuration-dependent false negative over every model in the project.
  describe "a rooted `model_base_classes` entry" do
    let(:custom_base_models) do
      {
        "app/models/db_record.rb" => "class DbRecord\nend\n",
        "app/models/user.rb" => "class User < DbRecord\nend\n",
        "app/models/post.rb" => "class Post < ::DbRecord\nend\n"
      }
    end

    def rooted_base_diagnostics(source)
      plugin_diagnostics(
        run_ar(source, models: custom_base_models,
                       plugin_config: { "model_base_classes" => ["::DbRecord"] })
      )
    end

    it "matches a plainly declared superclass (must fire)" do
      diags = rooted_base_diagnostics("User.where(emial: 'x')\n")
      expect(diags.count { |d| d.rule == "unknown-column" }).to eq(1)
    end

    it "matches a rooted superclass (must fire)" do
      diags = rooted_base_diagnostics("Post.where(titel: 'x')\n")
      expect(diags.count { |d| d.rule == "unknown-column" }).to eq(1)
    end

    it "stays silent on a real column of a model discovered that way (must not fire)" do
      diags = rooted_base_diagnostics("User.where(email: 'x')\n")
      expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
      expect(diags.count { |d| d.rule == "model-call" }).to eq(1)
    end
  end

  # #623 — `inflected_table_name` used to feed the FULL constant path to `Inflector.tableize`, which
  # flattens a namespace with `_` (`Blog::Post` → `"blog_posts"`). Rails does something else entirely:
  # `undecorated_table_name` demodulizes FIRST — the namespace is dropped, not flattened — and only a
  # `table_name_prefix` / `table_name_suffix` the ENCLOSING MODULE actually declares gets prepended /
  # appended. The bug was silent, not loud: a namespaced model's guessed table almost never exists in the
  # schema, so `entry.column_names.empty?` (`Analyzer#validate_column_hash_call`) stood the column / alias
  # / association checks down entirely rather than raising — every namespaced model's query-key
  # assertions passed regardless of whether the key was real.
  #
  # The organizing principle, re-affirmed by the review that caught the first pass's own bug: when the
  # table cannot be determined RELIABLY, the fix stands the column/alias/association checks down — it
  # never falls back to a bare guessed name. Master's flattened guess was ALSO wrong, but by accident it
  # sometimes matched a real (prefixed) table and sometimes matched nothing; a demodulized-only guess is
  # the value most likely to hit an UNRELATED real table in a namespaced app (`Admin::User` / `users`,
  # `Billing::Account` / `accounts`), so "reliable enough to look up" has to mean more than "we produced
  # some String" — see `ModelIndex.inflected_table_name_unreliable?`.
  describe "namespaced models — demodulize before tableizing (#623)" do
    context "with no table_name_prefix declared" do
      let(:models) do
        {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/post.rb" => "class Post < ApplicationRecord\nend\n",
          "app/models/blog/post.rb" => <<~RUBY,
            module Blog
              class Post < ApplicationRecord
                alias_attribute :headline, :title
              end
            end
          RUBY
          "app/models/blog/featured_post.rb" => "class Blog::FeaturedPost < Blog::Post\nend\n"
        }
      end

      let(:schema) do
        <<~SCHEMA
          ActiveRecord::Schema[8.0].define do
            create_table "posts", force: :cascade do |t|
              t.string "title"
            end
          end
        SCHEMA
      end

      it "demodulizes instead of flattening the namespace into the table name" do
        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("Blog::Post").table_name).to eq("posts")
      end

      it "resolves a namespaced STI child to the same demodulized root table" do
        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("Blog::FeaturedPost").table_name).to eq("posts")
      end

      it "accepts an alias_attribute query key once the real table is matched (must not fire)" do
        diags = plugin_diagnostics(run_ar("Blog::Post.where(headline: 'x')\n", schema: schema, models: models))
        expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
      end

      # The discrimination sibling for the example above: with the pre-#623 flattened guess
      # (`"blog_posts"`), this table lookup misses, `column_names` comes back empty, and the check stands
      # down for EVERY key — so this assertion (unlike the one above) actually fails on the old behaviour.
      it "still flags a genuine typo once the real table is matched (must fire)" do
        diags = plugin_diagnostics(run_ar("Blog::Post.where(headlnie: 'x')\n", schema: schema, models: models))
        expect(diags.find { |d| d.rule == "unknown-column" }).not_to be_nil
      end
    end

    context "with a literal `def self.table_name_prefix` on the enclosing module" do
      let(:models) do
        {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/vault.rb" => <<~RUBY,
            module Vault
              def self.table_name_prefix = "vt_"
            end
          RUBY
          "app/models/vault/post.rb" => <<~RUBY
            module Vault
              class Post < ApplicationRecord
              end
            end
          RUBY
        }
      end

      # Two tables that could each plausibly "confirm" the wrong guess: the demodulized name alone
      # (`posts`) and the correctly prefixed one (`vt_posts`) — each with a column only IT carries, so a
      # column check proves WHICH table actually got matched, not just that some table did.
      let(:schema) do
        <<~SCHEMA
          ActiveRecord::Schema[8.0].define do
            create_table "posts", force: :cascade do |t|
              t.string "decoy"
            end

            create_table "vt_posts", force: :cascade do |t|
              t.string "headline"
            end
          end
        SCHEMA
      end

      it "prepends the declared prefix" do
        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("Vault::Post").table_name).to eq("vt_posts")
      end

      it "matches the prefixed table's own column (must not fire)" do
        diags = plugin_diagnostics(run_ar("Vault::Post.where(headline: 'x')\n", schema: schema, models: models))
        expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
      end

      it "does not corroborate against the unrelated same-named table (must fire)" do
        diags = plugin_diagnostics(run_ar("Vault::Post.where(decoy: 'x')\n", schema: schema, models: models))
        expect(diags.find { |d| d.rule == "unknown-column" }).not_to be_nil
      end
    end

    it "folds a `mattr_accessor ..., default:` the same as a `def self.…`" do
      models = {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/catalog.rb" => <<~RUBY,
          module Catalog
            mattr_accessor :table_name_prefix, default: "cat_"
          end
        RUBY
        "app/models/catalog/post.rb" => <<~RUBY
          module Catalog
            class Post < ApplicationRecord
            end
          end
        RUBY
      }
      _result, index = run_ar_with_index("x = 1\n", models: models, schema: DEFAULT_SCHEMA)
      expect(index.find("Catalog::Post").table_name).to eq("cat_posts")
    end

    it "folds the `class << self; def table_name_prefix = literal` spelling too" do
      models = {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/singleton_prefix.rb" => <<~RUBY,
          module SingletonPrefix
            class << self
              def table_name_prefix = "sp_"
            end
          end
        RUBY
        "app/models/singleton_prefix/post.rb" => <<~RUBY
          module SingletonPrefix
            class Post < ApplicationRecord
            end
          end
        RUBY
      }
      _result, index = run_ar_with_index("x = 1\n", models: models, schema: DEFAULT_SCHEMA)
      expect(index.find("SingletonPrefix::Post").table_name).to eq("sp_posts")
    end

    # BLOCKER (#623 review): a decorator this discoverer sees but cannot fold to a literal used to fall
    # back to a bare demodulized guess — informational-looking, but confidently WRONG, since the real
    # runtime table almost certainly carries a prefix this walker just could not read. That guess got
    # looked up in the schema like any other, so a real-but-unrelated `posts` table "corroborated" it and
    # the column checks ran against the WRONG table's columns — firing on correct code, missing real typos.
    context "with a table_name_prefix the enclosing module declares but cannot fold" do
      let(:models) do
        {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/tenant_scoped.rb" => <<~RUBY,
            module TenantScoped
              def self.table_name_prefix
                Current.tenant_prefix
              end
            end
          RUBY
          "app/models/tenant_scoped/post.rb" => <<~RUBY
            module TenantScoped
              class Post < ApplicationRecord
              end
            end
          RUBY
        }
      end

      # The real runtime table is `<tenant_prefix>posts`, never bare `posts` — this "posts" table is a
      # decoy a wrong guess could corroborate against, with a column (`decoy`) the real table would not
      # have (and lacking `headline`, a column the real table might).
      let(:schema) do
        <<~SCHEMA
          ActiveRecord::Schema[8.0].define do
            create_table "posts", force: :cascade do |t|
              t.string "decoy"
            end
          end
        SCHEMA
      end

      it "keeps the demodulized name as the informational display value" do
        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("TenantScoped::Post").table_name).to eq("posts")
      end

      it "stands the column set down instead of matching the decoy table" do
        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("TenantScoped::Post").column_names).to be_empty
      end

      it "does not fire on the decoy table's own real column (stood down, not confirmed)" do
        diags = plugin_diagnostics(
          run_ar("TenantScoped::Post.where(decoy: 'x')\n", schema: schema, models: models)
        )
        expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
      end

      it "does not fire on an arbitrary key either — the check is off, not satisfied" do
        diags = plugin_diagnostics(
          run_ar("TenantScoped::Post.where(nonexistent_anywhere: 'x')\n", schema: schema, models: models)
        )
        expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
      end
    end

    # Regression #1 (#623 review): Rails' `full_table_name_prefix` walks `module_parents` — lexical
    # nesting — and does not care whether the namespace container was written `module Blog` or
    # `class Blog`; only modules were being scanned for a declared decorator.
    it "recognises a decorator declared on a class namespace, not only a module" do
      models = {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/blog.rb" => <<~RUBY,
          class Blog
            def self.table_name_prefix = "blg_"
          end
        RUBY
        "app/models/blog/post.rb" => "class Blog::Post < ApplicationRecord\nend\n"
      }
      _result, index = run_ar_with_index("x = 1\n", models: models, schema: DEFAULT_SCHEMA)
      expect(index.find("Blog::Post").table_name).to eq("blg_posts")
    end

    # Regression #2 (#623 review): `compute_table_name` special-cases a model nested inside another MODEL
    # class — it splices the parent's own (singularized) table name into the middle of the child's,
    # entirely apart from `table_name_prefix` — a mechanism this discoverer does not attempt. The bare
    # demodulized guess (`comments`) would match a real, unrelated `comments` table below.
    context "with a model nested inside another model class" do
      let(:models) do
        {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/post.rb" => <<~RUBY
            class Post < ApplicationRecord
              class Comment < ApplicationRecord
              end
            end
          RUBY
        }
      end

      let(:schema) do
        <<~SCHEMA
          ActiveRecord::Schema[8.0].define do
            create_table "posts", force: :cascade do |t|
              t.string "title"
            end

            create_table "comments", force: :cascade do |t|
              t.string "decoy"
            end
          end
        SCHEMA
      end

      it "stands the nested model's column set down rather than guessing the bare name" do
        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        entry = index.find("Post::Comment")
        expect(entry.table_name).to eq("comments")
        expect(entry.column_names).to be_empty
      end

      it "does not fire on the unrelated comments table's real column" do
        diags = plugin_diagnostics(run_ar("Post::Comment.where(decoy: 'x')\n", schema: schema, models: models))
        expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
      end

      it "leaves the OUTER model's own resolution unaffected" do
        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        entry = index.find("Post")
        expect(entry.table_name).to eq("posts")
        expect(entry.column_names).not_to be_empty
      end
    end

    # Regression #3 (#623 review): `mattr_writer` (verified against ActiveSupport's own
    # `attribute_accessors.rb`) defines only the SETTER, never a reader — `respond_to?(:table_name_prefix)`
    # is `false` for a module that declares only `mattr_writer`, so Rails' ancestor search skips right past
    # it, exactly as if nothing had been declared at all.
    context "with table_name_prefix declared only via mattr_writer" do
      let(:models) do
        {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/mattr_only.rb" => <<~RUBY,
            module MattrOnly
              mattr_writer :table_name_prefix, default: "mo_"
            end
          RUBY
          "app/models/mattr_only/post.rb" => <<~RUBY
            module MattrOnly
              class Post < ApplicationRecord
              end
            end
          RUBY
        }
      end

      it "does not apply the write-only default — the model reads the plain schema table" do
        diags = plugin_diagnostics(
          run_ar("MattrOnly::Post.where(title: 'x')\n", schema: DEFAULT_SCHEMA, models: models)
        )
        expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
      end

      # The discrimination sibling: since NOTHING is uncertain here (`mattr_writer` alone establishes no
      # reader, so this resolves exactly like "no decorator declared" — DEFAULT_SCHEMA's real `users`
      # table, not a stand-down), the check stays fully active rather than silently passing every key.
      it "still flags a genuine typo (checks stay active, not stood down)" do
        diags = plugin_diagnostics(
          run_ar("MattrOnly::Post.where(titel: 'x')\n", schema: DEFAULT_SCHEMA, models: models)
        )
        expect(diags.find { |d| d.rule == "unknown-column" }).not_to be_nil
      end
    end

    # The deeper form of regression #3: a `self.table_name_prefix = "…"` assignment only PROVES a writer
    # exists (or the call itself would raise) — it does not prove a READER does, and Rails' walk tests the
    # reader. `mattr_writer` establishes the former, never the latter, so the assignment must not be
    # trusted just because it type-checks as valid Ruby. (#623 SECOND review — a BLOCKER): the assignment
    # must not be silently DROPPED either, or the module reads as declaring nothing at all, which is
    # exactly the state that used to license the bare guess — it stands the checks down instead.
    context "with only mattr_writer establishing the setter a later assignment goes through" do
      let(:models) do
        {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/mattr_then_assign.rb" => <<~RUBY,
            module MattrThenAssign
              mattr_writer :table_name_prefix
              self.table_name_prefix = "mta_"
            end
          RUBY
          "app/models/mattr_then_assign/post.rb" => "class MattrThenAssign::Post < ApplicationRecord\nend\n"
        }
      end

      let(:schema) do
        <<~SCHEMA
          ActiveRecord::Schema[8.0].define do
            create_table "posts", force: :cascade do |t|
              t.string "decoy"
            end
          end
        SCHEMA
      end

      it "does not apply the untrusted prefix — table_name stays the plain demodulized guess" do
        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("MattrThenAssign::Post").table_name).to eq("posts")
      end

      it "does not trust the guess for columns either — stands down rather than matching the decoy" do
        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("MattrThenAssign::Post").column_names).to be_empty
      end
    end
  end

  # #623 second review — the `readers` gate only tracked `mattr_accessor`, but `respond_to?
  # (:table_name_prefix)` is `true` (verified against bundled activesupport) for a much wider macro
  # family. `cattr_*` are literal aliases of `mattr_*`; the `thread_*` variants are the thread-local
  # siblings; `class_attribute` is Rails' own spelling for `table_name_prefix` on `ActiveRecord::Base`
  # itself, valid on a class namespace now that class bodies are scanned too (#623's first regression).
  describe "the wider reader-establishing macro family (#623 second review)" do
    def scoped_entry(namespace_body, wrapper: "module")
      models = {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/scoped.rb" => "#{wrapper} Scoped\n#{namespace_body}end\n",
        "app/models/scoped/post.rb" => "class Scoped::Post < ApplicationRecord\nend\n"
      }
      _result, index = run_ar_with_index("x = 1\n", models: models, schema: DEFAULT_SCHEMA)
      index.find("Scoped::Post")
    end

    it "folds cattr_accessor's default (a literal alias of mattr_accessor)" do
      entry = scoped_entry(%(  cattr_accessor :table_name_prefix, default: "sc_"\n))
      expect(entry.table_name).to eq("sc_posts")
    end

    it "folds mattr_reader's default" do
      entry = scoped_entry(%(  mattr_reader :table_name_prefix, default: "sc_"\n))
      expect(entry.table_name).to eq("sc_posts")
    end

    it "folds thread_mattr_accessor's default" do
      entry = scoped_entry(%(  thread_mattr_accessor :table_name_prefix, default: "sc_"\n))
      expect(entry.table_name).to eq("sc_posts")
    end

    it "folds class_attribute's default on a class namespace" do
      entry = scoped_entry(%(  class_attribute :table_name_prefix, default: "sc_"\n), wrapper: "class")
      expect(entry.table_name).to eq("sc_posts")
    end

    it "resolves mattr_reader's established reader plus a later assignment supplying the value" do
      entry = scoped_entry(<<~RUBY)
        mattr_reader :table_name_prefix
        mattr_writer :table_name_prefix
        self.table_name_prefix = "sc_"
      RUBY
      expect(entry.table_name).to eq("sc_posts")
    end
  end

  # #623 second review — a BLOCKER: an observed `self.table_name_prefix = "…"` assignment over a reader
  # spelling this walker does not enumerate by name (`class << self; attr_accessor`, `define_singleton_method`,
  # `module_function`, `extend self`, a hand-rolled ivar reader) used to be DISCARDED outright — not applied,
  # but not flagged uncertain either — which reads exactly like "Blog declares nothing," the state that
  # licenses the bare guess. `class << self; attr_accessor` is the representative case: `attr_accessor` is a
  # CallNode, not a DefNode, so {ModelDiscoverer#singleton_class_decorator_values} (which only looks for
  # `DefNode`s) does not track it as a reader, and the assignment must still stand the checks down.
  describe "an assignment over an unrecognised reader spelling stands down (#623 second review)" do
    let(:models) do
      {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/blog.rb" => <<~RUBY,
          module Blog
            class << self
              attr_accessor :table_name_prefix
            end
            self.table_name_prefix = "blog_"
          end
        RUBY
        "app/models/blog/post.rb" => "class Blog::Post < ApplicationRecord\nend\n"
      }
    end

    # A real `posts` table that would corroborate the bare guess if the assignment's declaration were
    # (wrongly) read as "nothing" rather than "uncertain" — the exact BLOCKER repro shape.
    let(:schema) do
      <<~SCHEMA
        ActiveRecord::Schema[8.0].define do
          create_table "posts", force: :cascade do |t|
            t.string "decoy"
          end
        end
      SCHEMA
    end

    it "does not resolve the bare guess with the decoy table's live columns" do
      _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
      expect(index.find("Blog::Post").column_names).to be_empty
    end

    it "does not fire on the decoy table's real column (stood down, not confirmed)" do
      diags = plugin_diagnostics(run_ar("Blog::Post.where(decoy: 'x')\n", schema: schema, models: models))
      expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
    end
  end

  describe "model-level and base-class table_name_prefix (#671)" do
    context "with a literal table_name_prefix declared on the model itself" do
      let(:models) do
        {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/post.rb" => <<~RUBY
            class Post < ApplicationRecord
              self.table_name_prefix = "my_"
            end
          RUBY
        }
      end

      let(:schema) do
        <<~SCHEMA
          ActiveRecord::Schema[8.0].define do
            create_table "my_posts", force: :cascade do |t|
              t.string "title"
            end
          end
        SCHEMA
      end

      it "prepends the model's own prefix to its table name" do
        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("Post").table_name).to eq("my_posts")
      end

      it "accepts a valid column query on the prefixed table" do
        diags = plugin_diagnostics(run_ar("Post.where(title: 'x')\n", schema: schema, models: models))
        expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
      end

      it "flags a typo on the prefixed table" do
        diags = plugin_diagnostics(run_ar("Post.where(headlnie: 'x')\n", schema: schema, models: models))
        expect(diags.find { |d| d.rule == "unknown-column" }).not_to be_nil
      end
    end

    context "with a non-literal table_name_prefix declared on the model itself" do
      let(:models) do
        {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/post.rb" => <<~RUBY
            class Post < ApplicationRecord
              self.table_name_prefix = compute_prefix
            end
          RUBY
        }
      end

      let(:schema) do
        <<~SCHEMA
          ActiveRecord::Schema[8.0].define do
            create_table "posts", force: :cascade do |t|
              t.string "decoy"
            end
          end
        SCHEMA
      end

      it "stands down with empty column names instead of guessing" do
        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("Post").column_names).to be_empty
      end

      it "does not fire unknown-column on the decoy table's column" do
        diags = plugin_diagnostics(run_ar("Post.where(decoy: 'x')\n", schema: schema, models: models))
        expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
      end
    end

    context "with table_name_prefix declared on the base class" do
      let(:models) do
        {
          "app/models/application_record.rb" => <<~RUBY,
            class ApplicationRecord
              self.table_name_prefix = "app_"
            end
          RUBY
          "app/models/post.rb" => "class Post < ApplicationRecord\nend\n",
          "app/models/article.rb" => <<~RUBY
            class Article < ApplicationRecord
              self.table_name_prefix = "art_"
            end
          RUBY
        }
      end

      let(:schema) do
        <<~SCHEMA
          ActiveRecord::Schema[8.0].define do
            create_table "app_posts", force: :cascade do |t|
              t.string "headline"
            end

            create_table "art_articles", force: :cascade do |t|
              t.string "body"
            end
          end
        SCHEMA
      end

      it "inherits the base class prefix on child models" do
        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("Post").table_name).to eq("app_posts")
      end

      it "allows a model to override the base class prefix" do
        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("Article").table_name).to eq("art_articles")
      end

      it "matches columns from the inherited prefix table" do
        diags = plugin_diagnostics(run_ar("Post.where(headline: 'x')\n", schema: schema, models: models))
        expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
      end

      it "flags typos on the inherited prefix table" do
        diags = plugin_diagnostics(run_ar("Post.where(headlnie: 'x')\n", schema: schema, models: models))
        expect(diags.find { |d| d.rule == "unknown-column" }).not_to be_nil
      end
    end

    context "with a non-literal table_name_prefix declared on the base class" do
      let(:models) do
        {
          "app/models/application_record.rb" => <<~RUBY,
            class ApplicationRecord
              self.table_name_prefix = dynamic_prefix
            end
          RUBY
          "app/models/post.rb" => "class Post < ApplicationRecord\nend\n"
        }
      end

      let(:schema) do
        <<~SCHEMA
          ActiveRecord::Schema[8.0].define do
            create_table "posts", force: :cascade do |t|
              t.string "decoy"
            end
          end
        SCHEMA
      end

      it "stands down on inheriting models" do
        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("Post").column_names).to be_empty
      end
    end
  end

  describe "table_name_prefix declared outside model search paths (#678)" do
    let(:schema) do
      <<~SCHEMA
        ActiveRecord::Schema[8.0].define do
          create_table "posts", force: :cascade do |t|
            t.string "decoy"
          end
        end
      SCHEMA
    end

    it "detects external declaration in lib/ and stands down" do
      models = {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/blog/post.rb" => "class Blog::Post < ApplicationRecord\nend\n",
        "lib/blog.rb" => <<~RUBY
          module Blog
            def self.table_name_prefix = "blog_"
          end
        RUBY
      }

      _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
      expect(index.find("Blog::Post").column_names).to be_empty

      diags = plugin_diagnostics(run_ar("Blog::Post.where(decoy: 'x')\n", schema: schema, models: models))
      expect(diags.select { |d| d.rule == "unknown-column" }).to be_empty
    end

    it "detects engine isolate_namespace in lib/ and stands down" do
      models = {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/blog/post.rb" => "class Blog::Post < ApplicationRecord\nend\n",
        "lib/blog/engine.rb" => <<~RUBY
          module Blog
            class Engine < Rails::Engine
              isolate_namespace Blog
            end
          end
        RUBY
      }

      _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
      expect(index.find("Blog::Post").column_names).to be_empty
    end

    it "invalidates warm cache when an outside declaration file is added" do
      initial_files = {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/blog/post.rb" => "class Blog::Post < ApplicationRecord\nend\n",
        "db/schema.rb" => <<~SCHEMA,
          ActiveRecord::Schema[8.0].define do
            create_table "posts", force: :cascade do |t|
              t.string "title"
            end
          end
        SCHEMA
        "demo.rb" => "Blog::Post.where(headlnie: 'a')\n"
      }

      Dir.mktmpdir do |dir|
        Dir.mktmpdir do |cache_root|
          materialize_files(dir, initial_files)
          cold, = run_warm(dir, cache_root)
          expect(unknown_column(cold)).not_to be_nil

          materialize_files(dir, "lib/blog.rb" => "module Blog\ndef self.table_name_prefix = 'blog_'\nend\n")
          warm, counters = run_warm(dir, cache_root)
          expect(counters).to eq(hits: 0, misses: 1)
          expect(unknown_column(warm)).to be_nil
        end
      end
    end

    it "does not invalidate warm cache when an irrelevant file is added outside target directories" do
      initial_files = {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/blog/post.rb" => "class Blog::Post < ApplicationRecord\nend\n",
        "db/schema.rb" => <<~SCHEMA,
          ActiveRecord::Schema[8.0].define do
            create_table "posts", force: :cascade do |t|
              t.string "title"
            end
          end
        SCHEMA
        "demo.rb" => "Blog::Post.where(title: 'a')\n"
      }

      Dir.mktmpdir do |dir|
        Dir.mktmpdir do |cache_root|
          materialize_files(dir, initial_files)
          cold, = run_warm(dir, cache_root)
          expect(unknown_column(cold)).to be_nil

          materialize_files(dir, "tmp/scratch.rb" => "module Blog\ndef self.table_name_prefix = 'blog_'\nend\n")
          warm, counters = run_warm(dir, cache_root)
          expect(counters).to eq(hits: 1, misses: 0)
          expect(unknown_column(warm)).to be_nil
        end
      end
    end
  end

  describe "abstract parents in nested models and exotic reader spellings (#679)" do
    describe "abstract parent classes in nested models" do
      let(:schema) do
        <<~SCHEMA
          ActiveRecord::Schema[8.0].define do
            create_table "comments", force: :cascade do |t|
              t.string "content"
            end
          end
        SCHEMA
      end

      it "resolves demodulized table name with live columns when nested in an abstract class" do
        models = {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/base.rb" => <<~RUBY,
            class Base < ApplicationRecord
              self.abstract_class = true
            end
          RUBY
          "app/models/base/comment.rb" => <<~RUBY
            class Base::Comment < ApplicationRecord
            end
          RUBY
        }

        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("Base::Comment").table_name).to eq("comments")
        expect(index.find("Base::Comment").column_names).to include("content")

        diags_valid = plugin_diagnostics(run_ar("Base::Comment.where(content: 'ok')\n", schema: schema, models: models))
        expect(diags_valid.select { |d| d.rule == "unknown-column" }).to be_empty

        diags_typo = plugin_diagnostics(run_ar("Base::Comment.where(typo: 1)\n", schema: schema, models: models))
        expect(diags_typo.find { |d| d.rule == "unknown-column" }).not_to be_nil
      end

      it "recognizes primary_abstract_class on the parent class" do
        models = {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/base.rb" => <<~RUBY,
            class Base < ApplicationRecord
              primary_abstract_class
            end
          RUBY
          "app/models/base/comment.rb" => <<~RUBY
            class Base::Comment < ApplicationRecord
            end
          RUBY
        }

        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("Base::Comment").table_name).to eq("comments")
        expect(index.find("Base::Comment").column_names).to include("content")
      end

      it "stands down when nested in a non-abstract model class" do
        models = {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/post.rb" => "class Post < ApplicationRecord\nend\n",
          "app/models/post/comment.rb" => "class Post::Comment < ApplicationRecord\nend\n"
        }

        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("Post::Comment").column_names).to be_empty
      end
    end

    describe "four exotic reader spellings without assignment" do
      let(:schema) do
        <<~SCHEMA
          ActiveRecord::Schema[8.0].define do
            create_table "vt_posts", force: :cascade do |t|
              t.string "headline"
            end

            create_table "posts", force: :cascade do |t|
              t.string "decoy"
            end
          end
        SCHEMA
      end

      it "recognizes singleton attr_reader paired with instance variable write (spelling 1)" do
        models = {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/vault.rb" => <<~RUBY,
            module Vault
              class << self
                attr_reader :table_name_prefix
              end
              @table_name_prefix = "vt_"
            end
          RUBY
          "app/models/vault/post.rb" => "class Vault::Post < ApplicationRecord\nend\n"
        }

        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("Vault::Post").table_name).to eq("vt_posts")
        expect(index.find("Vault::Post").column_names).to include("headline")
      end

      it "recognizes define_singleton_method (spelling 2)" do
        models = {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/vault.rb" => <<~RUBY,
            module Vault
              define_singleton_method(:table_name_prefix) { "vt_" }
            end
          RUBY
          "app/models/vault/post.rb" => "class Vault::Post < ApplicationRecord\nend\n"
        }

        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("Vault::Post").table_name).to eq("vt_posts")
        expect(index.find("Vault::Post").column_names).to include("headline")
      end

      it "recognizes module_function with def or symbol argument (spelling 3)" do
        models1 = {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/vault.rb" => <<~RUBY,
            module Vault
              module_function def table_name_prefix = "vt_"
            end
          RUBY
          "app/models/vault/post.rb" => "class Vault::Post < ApplicationRecord\nend\n"
        }

        _result, index1 = run_ar_with_index("x = 1\n", models: models1, schema: schema)
        expect(index1.find("Vault::Post").table_name).to eq("vt_posts")

        models2 = {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/vault.rb" => <<~RUBY,
            module Vault
              def table_name_prefix = "vt_"
              module_function :table_name_prefix
            end
          RUBY
          "app/models/vault/post.rb" => "class Vault::Post < ApplicationRecord\nend\n"
        }

        _result, index2 = run_ar_with_index("x = 1\n", models: models2, schema: schema)
        expect(index2.find("Vault::Post").table_name).to eq("vt_posts")
      end

      it "recognizes extend self with def (spelling 4)" do
        models = {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/vault.rb" => <<~RUBY,
            module Vault
              extend self
              def table_name_prefix = "vt_"
            end
          RUBY
          "app/models/vault/post.rb" => "class Vault::Post < ApplicationRecord\nend\n"
        }

        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("Vault::Post").table_name).to eq("vt_posts")
        expect(index.find("Vault::Post").column_names).to include("headline")
      end

      it "ignores bare mattr_writer without reader and inflects to demodulized table name" do
        models = {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/vault.rb" => <<~RUBY,
            module Vault
              mattr_writer :table_name_prefix
            end
          RUBY
          "app/models/vault/post.rb" => "class Vault::Post < ApplicationRecord\nend\n"
        }

        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("Vault::Post").table_name).to eq("posts")
      end

      it "stands down when mattr_writer is assigned without reader" do
        models = {
          "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
          "app/models/vault.rb" => <<~RUBY,
            module Vault
              mattr_writer :table_name_prefix
              self.table_name_prefix = "vt_"
            end
          RUBY
          "app/models/vault/post.rb" => "class Vault::Post < ApplicationRecord\nend\n"
        }

        _result, index = run_ar_with_index("x = 1\n", models: models, schema: schema)
        expect(index.find("Vault::Post").column_names).to be_empty
      end
    end
  end

  describe "#declared_members (ADR-113 WD4, #1082)" do
    # The lens declaration-map hook: `User` exposes its schema columns, association accessors, declared
    # scopes and enum surface as `{name:, kind:, type:}` rows read off the prepared ModelIndex.
    # rubocop:disable Lint/ConstantDefinitionInBlock, RSpec/LeakyConstantDeclaration
    LENS_MODELS = {
      "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
      "app/models/user.rb" => <<~RUBY,
        class User < ApplicationRecord
          has_many :posts
          has_one :profile
          belongs_to :attachable, polymorphic: true
          scope :admins, -> { where(admin: true) }
          enum status: { active: 0, archived: 1 }
        end
      RUBY
      "app/models/post.rb" => <<~RUBY,
        class Post < ApplicationRecord
          belongs_to :user
        end
      RUBY
      "app/models/profile.rb" => "class Profile < ApplicationRecord\nend\n"
    }.freeze

    LENS_SCHEMA = <<~SCHEMA
      ActiveRecord::Schema[8.0].define do
        create_table "users", force: :cascade do |t|
          t.string "name"
          t.string "email"
          t.boolean "admin"
          t.integer "status", default: 0
        end

        create_table "posts", force: :cascade do |t|
          t.string "title"
          t.references "user", foreign_key: true
        end

        create_table "profiles", force: :cascade do |t|
          t.references "user", foreign_key: true
        end
      end
    SCHEMA
    # rubocop:enable Lint/ConstantDefinitionInBlock, RSpec/LeakyConstantDeclaration

    # Same shape as `run_ar_with_index`, but returns the plugin instance so the examples can call the
    # hook directly — `declared_members` is a lens entry point, not something `check` invokes.
    def plugin_after_run(models:, schema: LENS_SCHEMA)
      files = { "demo.rb" => "x = 1\n" }.merge(models)
      files["db/schema.rb"] = schema if schema
      Dir.mktmpdir do |dir|
        materialize_files(dir, files)
        Dir.chdir(dir) do
          configuration = Rigor::Configuration.new(
            "paths" => ["demo.rb"],
            "plugins" => ["rigor-activerecord"]
          )
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: nil,
            collect_stats: false,
            plugin_requirer: build_plugin_requirer
          )
          guarded_run(runner)
          runner.plugin_registry.find("activerecord")
        end
      end
    end

    def declared_by_kind(plugin, class_name)
      plugin.declared_members(class_name).group_by { |member| member[:kind] }
    end

    it "lists the schema column readers and their `?` predicates, all Dynamic[top]" do
      by_kind = declared_by_kind(plugin_after_run(models: LENS_MODELS), "User")

      reader_names = by_kind.fetch(:column_reader).map { |m| m[:name] }
      expect(reader_names).to include("name", "email", "admin", "status")
      expect(by_kind.fetch(:column_reader).map { |m| m[:type] }.uniq)
        .to eq([Rigor::Type::Combinator.untyped])

      predicate_names = by_kind.fetch(:column_predicate).map { |m| m[:name] }
      expect(predicate_names).to include("name?", "email?", "admin?", "status?")
      expect(by_kind.fetch(:column_predicate).map { |m| m[:type] }.uniq)
        .to eq([Rigor::Type::Combinator.untyped])
    end

    it "lists association readers with the type the call-site path answers" do
      by_kind = declared_by_kind(plugin_after_run(models: LENS_MODELS), "User")
      associations = by_kind.fetch(:association_reader).to_h { |m| [m[:name], m[:type]] }

      expect(associations["posts"].describe).to eq("ActiveRecord::Relation[Post]")
      expect(associations["profile"].describe).to eq("Profile?")
      # A polymorphic accessor has no single static target — the plugin declines rather than invent one.
      expect(associations["attachable"]).to be_nil
    end

    it "lists a declared scope as a Relation[Model] class-side member" do
      by_kind = declared_by_kind(plugin_after_run(models: LENS_MODELS), "User")
      scope = by_kind.fetch(:scope).find { |m| m[:name] == "admins" }

      expect(scope[:type].describe).to eq("ActiveRecord::Relation[User]")
    end

    it "lists a schema-backed enum attribute once, as a column reader" do
      by_kind = declared_by_kind(plugin_after_run(models: LENS_MODELS), "User")

      # `status` is a real column, so the column row already carries the name and no :enum row is
      # emitted for it — a member never lists twice. The predicates Rails generates still ride in
      # :macro_method with their affix-resolved names, and the plugin answers no type for them.
      expect(by_kind.fetch(:column_reader).map { |m| m[:name] }).to include("status")
      expect(by_kind[:enum]).to be_nil

      macro_names = by_kind.fetch(:macro_method).map { |m| m[:name] }
      expect(macro_names).to include("active?", "archived?")
      expect(by_kind.fetch(:macro_method).map { |m| m[:type] }.uniq).to eq([nil])
    end

    it "returns [] for a class the index does not know" do
      plugin = plugin_after_run(models: LENS_MODELS)

      expect(plugin.declared_members("NotAModel")).to eq([])
    end

    it "still lists associations / scopes / enums in reduced mode (no schema)" do
      by_kind = declared_by_kind(plugin_after_run(models: LENS_MODELS, schema: nil), "User")

      expect(by_kind[:column_reader]).to be_nil
      expect(by_kind.fetch(:association_reader).map { |m| m[:name] }).to include("posts", "profile")
      expect(by_kind.fetch(:scope).map { |m| m[:name] }).to include("admins")
      # With no schema the enum attribute has no column row, so it lists under :enum — and `type`
      # stays nil because the plugin answers nothing for the bare attribute at `check`.
      enum = by_kind.fetch(:enum).find { |m| m[:name] == "status" }
      expect(enum[:type]).to be_nil
    end
  end

  describe "association options inherited from a `with_options` group" do
    let(:models) do
      {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/gadget.rb" => "class Gadget < ApplicationRecord\nend\n",
        "app/models/widget.rb" => <<~RUBY
          class Widget < ApplicationRecord
            with_options optional: true do
              belongs_to :gadget
            end
            with_options class_name: "Gadget" do
              belongs_to :tool
            end
            with_options polymorphic: true do
              belongs_to :thing
            end
          end
        RUBY
      }
    end

    def reader_type(reader)
      source = "widget = Widget.find(1)\nRigor.dump_type(widget.#{reader})\n"
      run_ar(source, schema: nil, models: models).diagnostics
                                                 .select { |d| d.qualified_rule == "dump.type" }
                                                 .map { |d| d.message.sub("dump_type: ", "") }
    end

    it "types the readers as Rails does once the group's options are applied" do
      expect(reader_type("gadget")).to eq(["Gadget?"])
      expect(reader_type("tool")).to eq(["Gadget"])
      expect(reader_type("thing")).to eq(["Dynamic[top]"])
    end
  end

  # Issue #1821 — `"\xff".to_sym` raises EncodingError; a `define_singleton_method` name no Symbol holds is
  # not looked up.
  describe "a namespace module with an invalid-byte define_singleton_method name" do
    it "still discovers the models inside it" do
      models = {
        "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
        "app/models/blog.rb" => "module Blog\n  define_singleton_method(\"\\xff\") { 1 }\nend\n",
        "app/models/blog/post.rb" => "module Blog\n  class Post < ApplicationRecord\n  end\nend\n"
      }
      _result, index = run_ar_with_index("x = 1\n", models: models, schema: "")
      expect(index.find("Blog::Post")).not_to be_nil
    end
  end

  # ADR-128 WD1 — the facade answers `maybe` where the ancestor chain was cut at `ResolutionChain::LIMIT`, and the
  # plugin reads `maybe` as "a project definition may exist": it declines, as the discovery walk always has. Each
  # example pairs the cut project with an uncut control, so the decline is the chain's and not the fixture's.
  describe "a model whose ancestor chain runs past the budget" do
    def cut_count = Rigor::Scope::ResolutionChain::LIMIT + 5

    def cut_modules
      "#{(1..cut_count).map { |i| "module CutM#{i}\n  def cut_m#{i}; end\nend" }.join("\n")}\n"
    end

    def cut_includes = (1..cut_count).map { |i| "  include CutM#{i}" }.join("\n")

    # `extend` folds a module's own `def`s into the extender, so the singleton chain is cut through a module that
    # includes the others.
    def cut_singleton_source = "#{cut_modules}module CutExt\n#{cut_includes}\nend\nclass Post\n  extend CutExt\nend\n"

    def hits(source, rule)
      find_diagnostics(source).select { |d| d.rule == rule }.map { |d| [d.line, d.message] }
    end

    def dumped_after(prefix, body)
      lines = find_diagnostics("#{prefix}#{body}").select { |d| d.qualified_rule == "dump.type" }
      lines.map(&:message)
    end

    it "declines the class-side `find(1, 2)` Array reading, which an uncut model keeps" do
      body = "Rigor.dump_type(Post.find(1, 2))\n"

      expect(dumped_after("", body)).to eq(["dump_type: Array[Post]"])
      expect(dumped_after(cut_singleton_source, body)).to eq(["dump_type: Dynamic[top]"])
    end

    it "declines the block form's `Post?` reading, which an uncut model keeps" do
      body = "Rigor.dump_type(Post.find { |post| post.title == \"x\" })\n"

      expect(dumped_after("", body)).to eq(["dump_type: Post?"])
      expect(dumped_after(cut_singleton_source, body)).to eq(["dump_type: Dynamic[top]"])
    end

    it "makes no `find` model-call note for the many-id and block forms, keeping the one-id note" do
      body = "Post.find(1, 2)\nPost.find { |post| post.title == \"x\" }\nPost.find(1)\n"
      uncut = hits(body, "model-call").map(&:first)
      cut = hits("#{cut_singleton_source}#{body}", "model-call")

      expect(uncut).to eq([1, 2, 3])
      expect(cut.map(&:last)).to eq(["`Post.find` returns Post (table: `posts`)"])
    end

    it "declines the implicit-self column reader, which an uncut model answers `untyped`" do
      _result, index = run_ar_with_index("x = 1\n", models: ASSOCIATION_MODELS, schema: DEFAULT_SCHEMA)
      plugin = Rigor::Plugin::Activerecord.allocate
      plugin.instance_variable_set(:@model_index, index)
      call_node = Prism.parse("title").value.statements.body.first
      contribution = lambda do |source|
        root = Prism.parse(source).value
        scope = Rigor::Inference::ScopeIndexer.index(root, default_scope: Rigor::Scope.empty)[root]
        plugin.dynamic_return_type(
          call_node: call_node, scope: scope.with_self_type(Rigor::Type::Combinator.nominal_of("Post")),
          receiver_type: Rigor::Type::Combinator.untyped
        )
      end

      expect(contribution.call("class Post\nend\n")).to eq(Rigor::Type::Combinator.untyped)
      expect(contribution.call("#{cut_modules}class ApplicationRecord\nend\nclass Post < ApplicationRecord\n" \
                               "#{cut_includes}\nend\n")).to be_nil
    end
  end

  # Issue #2968 (review of #2977) — `Reflection.project_method_defined` answers `maybe` on a model whose instance side
  # is open (`attr_accessor(*FLAGS)`), so the implicit-self column tier declines there. The engine's own veto on a
  # top-level `def` of the same name must read the open side too, or the top-level `def title = nil` binds and
  # `title.upcase` reports on `nil`.
  describe "an implicit-self column read on a model with an open instance side" do
    def undefined_on(post_body)
      models = DEFAULT_MODELS.merge("app/models/post.rb" => "class Post < ApplicationRecord\n#{post_body}end\n",
                                    "lib/top.rb" => "def title = nil\n")
      paths = %w[app/models/post.rb lib/top.rb]
      result = run_plugin(source: "", files: models.merge("db/schema.rb" => DEFAULT_SCHEMA), paths: paths)
      result.diagnostics.select { |d| d.qualified_rule == "call.undefined-method" }.map(&:message)
    end

    it "does not bind a top-level def of the column's name" do
      body = "  FLAGS = %i[pinned]\n  attr_accessor(*FLAGS)\n  def shout = title.upcase\n"
      expect(undefined_on(body)).to be_empty
    end

    it "does not bind it without the open side either (control)" do
      expect(undefined_on("  def shout = title.upcase\n")).to be_empty
    end
  end

  # Issue #2994 — `Reflection.project_method_defined` answers `maybe` on a model whose instance side mixes in a module
  # no table names (`include(*MODS)`), so the implicit-self column tier declines there, and the #618 veto reads the same
  # mark, so the top-level `def title = nil` does not bind either. Witnessed on Ruby 4.0.5 with activerecord 8.1.3 and
  # sqlite3: `Post.new(title: "x").shout` returns "X" under `include(*MODS)` and under `include M1`.
  describe "an implicit-self column read on a model that splats a module in" do
    def undefined_on(post_body)
      models = DEFAULT_MODELS.merge("app/models/post.rb" => "class Post < ApplicationRecord\n#{post_body}end\n",
                                    "lib/mods.rb" => "module M1\n  def m1 = 1\nend\nMODS = [M1]\n",
                                    "lib/top.rb" => "def title = nil\n")
      paths = %w[app/models/post.rb lib/mods.rb lib/top.rb]
      result = run_plugin(source: "", files: models.merge("db/schema.rb" => DEFAULT_SCHEMA), paths: paths)
      result.diagnostics.select { |d| d.qualified_rule == "call.undefined-method" }.map(&:message)
    end

    it "does not bind a top-level def of the column's name" do
      expect(undefined_on("  include(*MODS)\n  def shout = title.upcase\n")).to be_empty
    end

    it "does not bind it beside a literal include either (control)" do
      expect(undefined_on("  include M1\n  def shout = title.upcase\n")).to be_empty
    end
  end

  # Issue #4221 — names with invalid bytes, or in a file of another encoding.
  describe "names that are not UTF-8 text" do
    it "keeps the table's other columns beside an `id:` type with invalid bytes" do
      schema = "create_table \"users\", id: \"\\xff\" do |t|\n  t.string \"email\"\nend\n"
      diags = plugin_diagnostics(run_ar("User.where(email: 'a')\nUser.where(emial: 'a')\n", schema: schema))

      expect(diags.map(&:rule)).to eq(%w[model-call unknown-column])
    end

    it "reads the other declarations of a model that names scopes, associations and columns in us-ascii" do
      model = <<~'RUBY'
        # coding: us-ascii
        class User < ApplicationRecord
          has_many :"p\xB1"
          has_many :x, class_name: "X\xB1"
          scope :"s\xB1", -> { all }
          enum :"e\xB1", [:"v\xB1"]
          alias_attribute :"n\xB1", :email
          alias_attribute :mail, :email
          validates :"d\xB1", presence: true
        end
      RUBY
      schema = "# coding: us-ascii\ncreate_table \"users\" do |t|\n  t.string \"c\\xB1\"\n  t.string \"email\"\nend\n"
      diags = plugin_diagnostics(run_ar("User.where(mail: 'a')\nUser.where(emial: 'a')\n",
                                        schema: schema, models: { "app/models/user.rb" => model }))

      expect(diags.map(&:rule)).to eq(%w[model-call unknown-column])
    end

    it "reads a condition and an enum value with invalid bytes as computed ones" do
      model = "class User < ApplicationRecord\n  enum :status, [:on, :off]\nend\n"
      schema = "create_table \"users\" do |t|\n  t.integer \"status\"\nend\n"
      source = "# coding: us-ascii\nUser.where(status: :\"on\\xB1\")\n" \
               "User.where(:\"k\\xB1\" => 1)\nUser.where(status: :of)\n"
      diags = plugin_diagnostics(run_ar(source, schema: schema, models: { "app/models/user.rb" => model }))

      expect(diags.select { |d| d.severity == :error }.map { |d| [d.line, d.rule] }).to eq([[4, "unknown-enum-value"]])
    end

    # A name keeps the encoding of its file: `:caf\u00E9` in ISO-8859-1 and in UTF-8 are two Symbols.
    it "matches a table, a column, a scope and an association with calls in the same encoding" do
      latin1 = "# coding: iso-8859-1\n"
      model = "#{latin1}class Caf\xE9 < ApplicationRecord\n  self.table_name = \"caf\xE9s\"\n  " \
              "alias_attribute :pr\xE9, :nom\nend\n".b
      schema = "#{latin1}create_table \"caf\xE9s\" do |t|\n  t.string \"nom\"\nend\n".b
      source = "#{latin1}Caf\xE9.where(nom: 1)\nCaf\xE9.where(pr\xE9: 1)\nCaf\xE9.where(nope: 1)\n".b
      diags = plugin_diagnostics(run_ar(source, schema: schema, models: { "app/models/cafe.rb" => model }))

      expect(diags.map { |d| [d.line, d.rule] }).to eq([[2, "model-call"], [3, "model-call"], [4, "unknown-column"]])
      expect(diags.last.message).to include("Café.where(nope: ...)")
    end
  end

  # Issue #4233 — names of two encodings could not be joined into one message.
  it "suggests a column or enum value to a call in another encoding, in both directions" do
    latin1 = ->(text) { "# coding: iso-8859-1\n#{text}".encode("ISO-8859-1").b }
    model = "class User < ApplicationRecord\n  enum :status, { activé: 0 }\nend\n"
    schema = "create_table \"users\" do |t|\n  t.string \"prénom\"\n  t.integer \"status\"\nend\n"
    source = "User.where(prénomz: 1)\nUser.where(status: :activée)\n"

    [[model, schema, latin1.call(source)],
     [latin1.call(model), latin1.call(schema), source]].each do |models, columns, call|
      diags = plugin_diagnostics(run_ar(call, schema: columns, models: { "app/models/user.rb" => models }))

      expect(diags.select { |d| d.severity == :error }.map(&:message)).to contain_exactly(
        "`User.where(prénomz: ...)` references unknown column `prénomz` on table `users` (did you mean `:prénom`?)",
        "`User.where(status: :activée)` references unknown enum value `:activée` (declared: :activé) " \
        "(did you mean `:activé`?)"
      )
    end
  end
end
