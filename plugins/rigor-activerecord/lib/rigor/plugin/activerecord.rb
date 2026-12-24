# frozen_string_literal: true

require "rigor/plugin"

require_relative "activerecord/schema_table"
require_relative "activerecord/schema_parser"
require_relative "activerecord/structure_sql_parser"
require_relative "activerecord/model_index"
require_relative "activerecord/model_discoverer"
require_relative "activerecord/association_roots"
require_relative "activerecord/analyzer"
require_relative "activerecord/effects"

module Rigor
  module Plugin
    # rigor-activerecord — types ActiveRecord finder + relation calls against the project's `db/schema.rb`
    # and discovered AR model classes.
    #
    # ## Architecture
    #
    # Two cached producers per plugin run:
    #
    # 1. `:schema_table` reads `db/schema.rb` via the `IoBoundary` and parses it through {SchemaParser} into
    #    a {SchemaTable} mapping `table_name → { column_name → Column }`. When `db/schema.rb` is absent it
    #    falls back to a PostgreSQL `db/structure.sql` (`schema_format = :sql` apps) via {StructureSqlParser}.
    # 2. `:model_index` walks every `.rb` file under the configured `model_search_paths`, finds class
    #    declarations whose direct superclass is in `model_base_classes`, and composes them with the schema
    #    table into a {ModelIndex}.
    #
    # Both producers ride `Plugin::Base#cache_for` (ADR-60 WD3 record-and-validate): each producer's
    # in-block boundary reads are captured into its dependency descriptor after the block runs, and
    # `model_index`'s `watch:` covers model-file additions, so editing `db/schema.rb`, editing any model, or
    # adding a new model file invalidates exactly the right cache entry.
    #
    # The per-file `#diagnostics_for_file` hook delegates to {Analyzer}, which walks Prism and emits
    # diagnostics for `Model.find` / `Model.find_by` / `Model.where` calls against the index.
    #
    # ## Reduced mode (no schema file)
    #
    # The schema gates the COLUMN surface and nothing else. When neither file is present — the DB-agnostic
    # Rails pattern of shipping raw migrations and gitignoring `db/schema.rb`, as Redmine does — the plugin
    # builds a columns-less {ModelIndex} from {ModelDiscoverer} output alone and keeps typing table names,
    # finders, scopes and associations off it. Column readers and column-keyed checks then decline exactly
    # as an unrecognised column does: `Analyzer` already treats an empty column set as "cannot check"
    # (view-backed models hit the same path on a schema-PRESENT project), and `#column_return_type` finds
    # no column and contributes nothing. The `:model_index` fact is deliberately NOT published in this mode
    # — see `#prepare`.
    #
    # ## Configuration
    #
    #     plugins:
    #       - gem: rigor-activerecord
    #         config:
    #           schema_file: "db/schema.rb"
    #           structure_sql_file: "db/structure.sql"
    #           model_search_paths: ["app/models"]
    #           model_base_classes: ["ApplicationRecord", "ActiveRecord::Base"]
    #
    # All four keys default to the values shown above. The class name `Rigor::Plugin::Activerecord` (single
    # capital R) is intentional — keeps the constant lookup distinct from `::ActiveRecord` even though the
    # gem name is hyphenated.
    #
    # Note: this plugin does NOT require `active_record` at runtime — it only reads project source, the
    # same way the other examples do. Rigor stays decoupled from Rails.
    class Activerecord < Rigor::Plugin::Base
      manifest(
        id: "activerecord",
        target_gems: ["activerecord"],
        # 0.17.0, 2026-11-25 (#3322) — `SchemaTable::Column` gains a `not_null` member, so a cached 0.16.0
        # payload is not Marshal-compatible; and a nullable column's reader is now answered optimistically
        # nil-free, which changes what a warm run must serve.
        #
        # 0.16.0, 2026-11-13 (#2956) — the `id` column takes the primary key's type (`id: :uuid` reads `String`)
        # instead of always `Integer`, and `serial` / `bigserial` columns read `Integer`. The schema table
        # payload changes, so the bump follows the 0.15.0 entry.
        #
        # 0.15.0, 2026-11-07 (#2945) — `create_table`'s `primary_key: "name"` registers that column, so a query
        # on it, or on an `alias_attribute` targeting it, no longer reports `unknown-column`. The schema table
        # payload changes, and the bump (part of the producer cache KEY) stops a warm run serving the old one.
        #
        # 0.14.0, 2026-10-10 (#1721) — the plugin publishes `:reachability_roots`: the models ActiveRecord loads
        # by name from an association. The association rows gain `macro`, `class_name_option`, `through` and
        # `source_type_option`, so a cached 0.13.0 payload lacks the fields the roots are derived from and
        # would publish none; the bump (part of the producer cache KEY) is what stops a warm run serving it.
        #
        # 0.13.0, 2026-09-24 (#1321) — the class-side `Model.find` with two or more arguments returns
        # `Array[Model]` instead of the model, and its `model-call` note says so. A model that defines its own
        # `self.find` keeps its own answer; the note reads syntax alone and does not see that override. No
        # producer payload changed shape; the bump records the type change as the 0.11.0 and 0.12.0 entries do.
        #
        # 0.12.0, 2026-09-19 (#1089) — a written-receiver read of an enum-backed column returns the enum's
        # KEY type (the key String constants, or `String` for an empty key list) instead of the column's
        # SQL storage type. No producer payload changed shape, but the version is the cache key a project
        # sees and this changes which calls the plugin claims at the written-receiver spelling — a warm
        # run must not serve the pre-change stream (the same call the 0.11.0 bump records).
        #
        # 0.11.0, 2026-09-17 (#963 item 2) — an implicit-self read of a column / association / `column?`
        # predicate inside the model's own `def` is answered `untyped` instead of reaching no path, so the
        # engine's own-method veto sees the member and a same-named top-level `def` stops binding ahead of
        # it. No producer payload changed shape, but the version is the cache key a project sees and this
        # changes which calls the plugin claims — a warm run must not serve the pre-change stream.
        #
        # 0.10.0, 2026-09-17 (#1049) — three macro families join the model entry and the published
        # `:model_index` fact: `delegate`, associations declared in an included concern's `included do`, and
        # the Paperclip / Active Storage attachment macros. `ModelIndex::Entry` gains a `macro_methods`
        # member, so a cached 0.9.0 payload is not Marshal-compatible; and the concern fold WIDENS the
        # association list of models the 0.9.0 payload recorded without it. Both make the bump — part of the
        # producer cache KEY — what stops a warm run serving the pre-change surface to a consumer that fails
        # closed on a name it cannot see.
        #
        # 0.9.0, 2026-09-10 (#534 item 7) — the bundled signatures gained `sig/active_record/framework.rbs`:
        # the Active Record exception hierarchy, the `ActiveModel` namespace and `Arel`. No producer payload
        # changed shape, but the version is the cache key a project sees, and the RBS half of a plugin's
        # contribution rides the same bundle.
        #
        # 0.8.0, 2026-09-02 — a model declared `class ::User` is keyed by its de-rooted name (`"User"`) in
        # the {ModelIndex} and the published `:model_index` fact (#583). The version is part of the
        # producer cache KEY: a cached 0.7.0 index still keys such a model `"::User"`, and `ModelIndex#find`
        # now normalises every query to the de-rooted spelling, so serving that payload warm would miss the
        # model on every lookup until an unrelated model edit happened to invalidate the entry. The same
        # bump covers the second half of the change — a model reopened in a second file is now ONE merged
        # entry rather than the last declaration's, so a cached 0.7.0 entry can also be missing the DSL
        # surface the merge restores.
        #
        # 0.7.0, 2026-09-01 — `table_name` / `quoted_table_name` join the recognised class-side surface, and
        # `ModelIndex::Entry` gains the `table_name_exact` member that gates value-pinning. A Struct member
        # addition is not Marshal-compatible with the cached 0.6.0 payload, so the bump (part of the
        # producer cache key) is what keeps a warm run from loading it.
        #
        # 0.6.0, 2026-09-01 — reduced mode: a missing `db/schema.rb` / `db/structure.sql` degrades to a
        # columns-less {ModelIndex} instead of disabling the plugin. The version is part of the producer
        # cache KEY, so the bump is what stops a warm run from serving the pre-change payload (which,
        # having no `columns_known` ivar, would read as reduced mode on a schema-PRESENT project and
        # withhold the `:model_index` fact).
        #
        # 0.5.0, 2026-05-28 — implicit-self class-side AR call resolution: `select(:uri).group(:uri)` inside
        # a scope lambda body / class-method body now contributes `Relation[Model]` via `scope.self_type`
        # instead of falling through to `Kernel#select` (the IO multiplexer, `Array[String]` return). Plus
        # `:select` added to the relation-entry-point list.
        version: "0.17.0",
        description: "Types ActiveRecord finders against the project's db/schema.rb and AR models.",
        config_schema: {
          "schema_file" => { kind: :string, default: "db/schema.rb" },
          # `schema_format = :sql` projects (GitLab-class apps) commit a PostgreSQL `db/structure.sql`
          # instead of `db/schema.rb`. Used as the fallback schema source when `schema_file` is absent.
          "structure_sql_file" => { kind: :string, default: "db/structure.sql" },
          "model_search_paths" => { kind: :array, default: ["app/models"] },
          "model_base_classes" => { kind: :array, default: %w[ApplicationRecord ActiveRecord::Base] }
        },
        produces: %i[model_index reachability_roots],
        # ADR-25 — the bundled `ActiveRecord::Relation` RBS that relation-typed call sites (`has_many`
        # accessors, `Model.where`, scopes) dispatch against.
        signature_paths: ["sig"],
        # ADR-26 — `ActiveRecord::Relation` is an "open" receiver: it delegates an unbounded set of
        # user-defined scopes / class methods to its model, so `call.undefined-method` must not fire for
        # it. `CheckRules` reads this manifest field and skips the rule for the class.
        #
        # The `sig/active_record/framework.rbs` names (#534 item 7) are open for the narrower reason that
        # file documents: each is declared so the CONSTANT resolves, and none of them enumerates a method
        # surface. `RecordInvalid#record`, `StatementInvalid#sql`, `Arel.star` and every other member left
        # out must stay lenient, so the declaration buys constant resolution and asserts nothing else.
        open_receivers: [
          "ActiveRecord::Relation",
          "ActiveRecord::ActiveRecordError",
          "ActiveRecord::RecordNotFound",
          "ActiveRecord::RecordInvalid",
          "ActiveRecord::RecordNotSaved",
          "ActiveRecord::RecordNotDestroyed",
          "ActiveRecord::ReadOnlyRecord",
          "ActiveRecord::Rollback",
          "ActiveRecord::StaleObjectError",
          "ActiveRecord::ConnectionNotEstablished",
          "ActiveRecord::StatementInvalid",
          "ActiveRecord::WrappedDatabaseException",
          "ActiveRecord::RecordNotUnique",
          "ActiveModel::ValidationError",
          "Arel"
        ],
        # ADR-103 WD2 / WD10 (#387) — the effect layer. rigor-activerecord models ActiveRecord, which is
        # part of Rails, so it opens the framework's own `rails.*` root rather than one named after the
        # plugin; `effect_root:` is granted only because the engine bundles this plugin
        # ({Rigor::Plugin::FirstParty}). Every row's justification is in {Effects}, and the
        # `ActiveRecord::Relation` half is in the bundled `sig/active_record/relation.rbs` instead —
        # tier 1, because the plugin already ships that signature.
        effect_root: "rails",
        effect_labels: ["rails.schema.write"],
        effect_attributions: Effects.attributions,
        effect_edges: Effects.edges
      )

      # The class the bundled `sig/active_record/relation.rbs` describes; `dynamic_return` contributes
      # `ActiveRecord::Relation[Model]` for relation-returning call sites (`has_many` accessors,
      # `Model.where`, scopes).
      RELATION_CLASS_NAME = "ActiveRecord::Relation"

      # Cached: parsed schema table. The producer reads `@schema_file` via `io_boundary.read_file` so the
      # descriptor picks up the digest, then parses through {SchemaParser}. When `db/schema.rb` is absent
      # the producer falls back to a PostgreSQL `db/structure.sql` (`schema_format = :sql` apps) parsed
      # through {StructureSqlParser} — both reads are captured into the record-and-validate descriptor.
      producer :schema_table do |_params|
        SchemaParser.parse(io_boundary.read_file(@schema_file))
      rescue Errno::ENOENT
        StructureSqlParser.parse(io_boundary.read_file(@structure_sql_file))
      end

      # Cached: model index. Walks every model file, then composes the rows with the cached schema table.
      # `watch:` (ADR-60 WD3) covers model-file additions and outside declarations; the discoverer's in-block
      # reads are captured into the record-and-validate dependency descriptor after the block runs.
      producer :model_index,
               watch: lambda {
                 outside = ModelDiscoverer::OUTSIDE_SEARCH_DIRECTORIES.map { |dir| [dir, "**/*.rb"] }
                 [[@model_search_paths, "**/*.rb"], *outside]
               } do |_params|
        discoverer = ModelDiscoverer.new(
          io_boundary: io_boundary,
          search_paths: @model_search_paths,
          base_classes: @model_base_classes,
          parser: method(:parse_source)
        )
        rows = discoverer.discover
        ModelIndex.build(
          model_rows: rows, schema_table: schema_table_or_nil,
          type_override_columns: discoverer.type_override_columns
        )
      end

      def init(_services)
        @schema_file = config.fetch("schema_file")
        @structure_sql_file = config.fetch("structure_sql_file")
        @model_search_paths = Array(config.fetch("model_search_paths")).map(&:to_s)
        @model_base_classes = Array(config.fetch("model_base_classes")).map(&:to_s)
        @schema_table = nil
        @schema_load_attempted = false
        @model_index = nil
        @load_errors = []
      end

      # ADR-9 cross-plugin publication. Builds the model index eagerly during the per-run
      # `prepare(services)` pass and publishes a flat Hash form to the shared fact store so downstream
      # Tier-2 consumers (rigor-actionpack Phase 1 strong-parameter validation, rigor-factorybot Phase 1
      # (c) attribute → column cross-check, future plugins that need to know "what columns does class
      # `User` expose?") can read it without coupling to this plugin's carrier classes.
      #
      # The published shape:
      #
      #     {
      #       "User" => { table: "users", columns: ["id", "name", "email"] },
      #       "Post" => { table: "posts", columns: ["id", "title", "body"] },
      #       ...
      #     }
      #
      # Consumers do `services.fact_store.read(plugin_id: "activerecord", name: :model_index)` and look up
      # by class name — the DE-ROOTED constant path (`"User"`, `"Admin::User"`), never `"::User"`, however
      # the model was declared (#583; see {ModelDiscoverer}). Discovery failures (missing schema,
      # unparseable models) leave the fact unpublished — the consumer's own degrade path runs (typically a
      # no-op).
      def prepare(services)
        index = model_index
        # Issue #1051 — registered HERE, on the run's parent, because `#prepare` is where the schema read is
        # forced and therefore where every load error already exists. The pool's one pre-fork session runs
        # this, so the disclosure is in the coordinator's table before a single worker is forked.
        disclose_load_errors
        return if index.nil? || index.empty?

        # Roots do not read columns, so reduced mode (Redmine) publishes them too.
        publish_association_roots(services, index)
        # Reduced mode stays UNPUBLISHED. Every consumer reads `columns:` as authoritative and fires on a
        # key missing from it — rigor-actionpack's `permit(:title)` check and rigor-shoulda-matchers'
        # `have_db_column(:title)` / `validate_presence_of(:title)` matchers both do — so publishing the
        # reduced index's empty column set would convert this precision win into a false positive on every
        # strong-parameter key and every column matcher in the project. Withholding it leaves those
        # consumers exactly where they are today on a schema-less target: silent.
        return unless index.columns_known?

        services.fact_store.publish(
          plugin_id: manifest.id,
          name: :model_index,
          value: index_to_published_hash(index)
        )
      end

      # ADR-102 WD3 — the models an association loads by name; see {AssociationRoots}. An unavailable
      # inflector (ADR-39: decline, never approximate) leaves the report as it was.
      def publish_association_roots(services, index)
        roots = AssociationRoots.call(index)
        return if roots.empty?

        services.fact_store.publish(plugin_id: manifest.id, name: :reachability_roots, value: roots)
      rescue Rigor::Plugin::Inflector::Unavailable
        nil
      end
      private :publish_association_roots

      def diagnostics_for_file(path:, scope:, root:)
        index = model_index
        # The schema-load disclosure is independent of whether an index was built: reduced mode still
        # produces one (and still analyzes), while a genuine index failure produces one and nothing else.
        # It leaves through the run-scoped channel rather than this method's return, so re-registering here
        # is free — it only matters for a load error appended after `#prepare` already ran.
        disclose_load_errors
        return [] if index.nil? || index.empty?
        return [] if migration_path?(path)

        Analyzer.new(path: path, model_index: index, scope: scope).analyze(root).diagnostics
      end

      # Rails migration files (`db/migrate/<timestamp>_*.rb`) and post-migration files
      # (`db/post_migrate/`) reference the EVOLVING schema at the time the migration was written —
      # `User.where(admin: ...)` is valid when the migration ran on a schema that still had the `admin`
      # column, even though the current `db/schema.rb` no longer carries it. Validating these files
      # against the CURRENT schema is a category error; the column diagnostics MUST stay silent.
      MIGRATION_PATH_PATTERNS = [
        %r{(\A|/)db/migrate/},
        %r{(\A|/)db/post_migrate/}
      ].freeze
      private_constant :MIGRATION_PATH_PATTERNS

      def migration_path?(path)
        return false if path.nil?

        path_s = path.to_s
        MIGRATION_PATH_PATTERNS.any? { |pattern| path_s.match?(pattern) }
      end

      # ADR-113 WD4 (#1082) — enumerates the members this plugin synthesizes on `class_name`, for the
      # `rigor lens` declaration map. The rows come straight from the prepared {ModelIndex} — the same
      # fact the `dynamic_return` gate and {#diagnostics_for_file} already read — so the hook adds no
      # discovery of its own and stays off the `check` hot path (ADR-52): `check` never calls it. An
      # unknown class, a failed index, and a non-model class all answer `[]`; a reduced-mode index (no
      # schema) simply lists no columns.
      #
      # `type` is the most conservative of the answers the plugin gives the member at `check` — a row
      # that claimed a type `check` never produces would misstate the member (ADR-113 treats a lens
      # answer differing from `check` as a bug):
      #
      # - `:scope` — `Relation[Model]`, the class-side answer `Post.published` gets.
      # - `:association_reader` — the same object {#association_return_type} contributes at a call
      #   site: `Relation[Target]` for a collection, `Nominal[Target]` (`| nil` for `has_one` /
      #   `optional: true`) for a singular, and nil for a polymorphic target the plugin cannot type.
      # - `:column_reader` / `:column_predicate` — `Dynamic[top]` ON PURPOSE (#963): that is the
      #   answer the bare, receiver-less read gets inside the model's own `def`, the only answer free
      #   of receiver-type context. A written `user.name` still narrows to the column's type, but the
      #   member-level answer stays dynamic — the precise variant at member level was measured at 57
      #   false positives on mastodon.
      # - `:enum` — the enum's attribute reader (`status`), listed ONLY when no column row already
      #   carries the name (a non-column enum attribute, or a reduced-mode index with no schema). An
      #   enum-backed column appears under `:column_reader` instead, so no member lists twice. The
      #   plugin answers nothing for the bare enum attribute at `check`, so `type` is nil — not
      #   `untyped`, which would claim an answer `check` does not give. The per-value predicates Rails
      #   generates ride in `:macro_method` with their affix-resolved names.
      # - `:macro_method` — `delegate` names, attachment readers, enum predicates (#1049 records names
      #   only): the plugin knows the member exists and answers no type for it, so `type` is nil.
      def declared_members(class_name)
        index = model_index
        return [] if index.nil?

        entry = index.find(class_name)
        return [] if entry.nil?

        untyped = Rigor::Type::Combinator.untyped
        entry.column_names.flat_map do |name|
          [{ name: name, kind: :column_reader, type: untyped },
           { name: "#{name}?", kind: :column_predicate, type: untyped }]
        end +
          entry.associations.map do |association|
            { name: association[:name], kind: :association_reader,
              type: association_return_type(entry, association[:name]) }
          end +
          entry.scopes.map do |name|
            { name: name, kind: :scope, type: relation_of(entry.class_name) }
          end +
          (entry.enums.keys - entry.column_names).map do |column|
            { name: column, kind: :enum, type: nil }
          end +
          entry.macro_methods.map do |name|
            { name: name, kind: :macro_method, type: nil }
          end
      end

      # The class-side finder / relation entry-point names `finder_return_type` recognises. Static half of
      # the `dynamic_return` name gate; the run-time half comes from the model index (scopes,
      # associations, columns).
      FINDER_METHOD_NAMES = %i[
        find find_by! find_by where all order limit none select
        table_name quoted_table_name
      ].freeze
      private_constant :FINDER_METHOD_NAMES

      # Return-type contribution via the run-time `methods:` name gate (ADR-52 slice 5b). `Model.find(id)`
      # narrows the call site's return type to `Nominal[Model]`, so chained calls (`User.find(1).name`)
      # resolve through the analyzer's normal dispatch instead of the RBS-level untyped fall-back; scopes,
      # association accessors, and column readers narrow per the paths below.
      #
      # WHY a method-name gate and not `receivers:` — the ADR-52 "rigor-activerecord blocker": a project
      # model not in RBS types its constant as `Dynamic[top]`, so a receiver-type gate declines exactly the
      # calls this plugin exists for. A *name* gate never reads the receiver type; the block keeps the
      # plugin's own AST-constant / `self_type` / `type_of` resolution, so the Dynamic-constant case still
      # reaches it (the same shape as rigor-sorbet's catalog path). The set — the static finder names ∪
      # every scope, association, and column name (plus `column?` predicate forms) the model index
      # discovered — is exactly the union of names the four resolution paths below can return a type for,
      # so gating on it is byte-identical to the old ungated hook. It is broad (`name`, `id`, …), but
      # membership is one Set probe and the expensive block runs only on candidate hits.
      dynamic_return methods: -> { recognised_method_names } do |call_node, scope|
        contribution_return_type(call_node, scope)
      end

      private

      # The run-time name gate: finders ∪ scopes ∪ associations ∪ column readers (+ `?` predicates).
      # Resolved lazily on first dispatch (after `#prepare` built the index), memoised by the engine.
      # Returns [] when discovery found nothing — the gate then declines every call, matching the old
      # hook's `index.nil? || index.empty?` early return.
      def recognised_method_names
        index = model_index
        return [] if index.nil? || index.empty?

        names = FINDER_METHOD_NAMES.dup
        index.entries.each_value do |entry|
          names.concat(entry.scopes.map(&:to_sym))
          names.concat(entry.association_names.map(&:to_sym))
          entry.column_names.each do |column|
            names << column.to_sym
            names << :"#{column}?"
          end
        end
        names
      end

      # Resolution body for `dynamic_return` — same four-path order, returning a type, or for a nullable
      # column read an `optimistic_nil_free` answer (#3322).
      def contribution_return_type(call_node, scope)
        return nil unless call_node.is_a?(Prism::CallNode)

        index = model_index
        return nil if index.nil? || index.empty?

        if call_node.receiver
          class_call_return_type(call_node, scope, index) ||
            relation_splat_find_return_type(call_node, scope) ||
            relation_call_return_type(call_node, scope, index) ||
            instance_call_return_type(call_node, scope, index)
        else
          implicit_self_class_call_return_type(call_node, scope, index) ||
            implicit_self_instance_member_type(call_node, scope, index)
        end
      end

      def class_call_return_type(call_node, scope, index)
        model_name = constant_receiver_name(call_node.receiver)
        return nil if model_name.nil?

        # A rooted receiver (`::User.find`) renders as `"::User"`; `ModelIndex#find` normalises it.
        entry = index.find(model_name)
        return nil if entry.nil?

        finder_return_type(call_node, entry, scope) ||
          class_scope_return_type(call_node, entry)
      end

      # Implicit-self class-side call: `select(:uri)` / `where(active: true)` inside a `def
      # self.<method>` body, a class body, or a scope lambda body (`scope :x, -> { ... }`). The
      # surrounding `self_type` is `Singleton[Model]` in all three cases, so the same finder / scope /
      # relation entry-point resolution that handles `Model.where(...)` applies.
      #
      # Without this, `select(:uri)` inside a class body falls through to RBS dispatch on
      # `Singleton[Account]`, which finds `Kernel#select` (the IO multiplexer) at `core/kernel.rbs` — its
      # `Array[String]` return masks the AR class-side `select`'s relation return type, so the canonical
      # scope-body idiom
      #
      #   scope :duplicate_uris, -> { select(:uri).group(:uri) }
      #
      # types `select(:uri)` as `Array[String]` and the chained `.group` as `undefined-method`.
      def implicit_self_class_call_return_type(call_node, scope, index)
        return nil if scope.nil?

        self_type = scope.self_type
        return nil unless self_type.is_a?(Rigor::Type::Singleton)

        entry = index.find(self_type.class_name)
        return nil if entry.nil?

        finder_return_type(call_node, entry, scope) ||
          class_scope_return_type(call_node, entry)
      end

      # Implicit-self INSTANCE member read — `name` / `account` written without a receiver inside the
      # model's own `def`, where `self` is `Nominal[Model]`. Both existing instance paths key on a WRITTEN
      # receiver, so this spelling reached no path at all; issue #963 item 2 is what that costs beyond
      # precision. The engine's own-method veto (#618) asks the dispatcher whether a plugin answers the
      # name before letting a same-named top-level `def` bind, and a member no tier answers is a member the
      # top-level `def` binds ahead of — typing `name.upcase` inside `def shout` as the def's `nil` and
      # firing `undefined method 'upcase' for nil` on working Rails code.
      #
      # **`untyped`, not the column's type**, and the difference is measured rather than assumed. The
      # precise variant (the same `association_return_type` / `column_return_type` pair the written-receiver
      # path uses) was run over the corpus and added 57 diagnostics on mastodon and 5 on redmine, all new:
      # `flow.always-truthy-condition` where a predicate reader now folds a guard to a constant, and
      # `call.possible-nil-receiver` where a singular association's `nil` arm survives a `.compact` the
      # engine does not fold. Those are precision questions about the reader's TYPE, and each is a false
      # positive on correct code. What #963 needs is only that the member EXISTS, so the contribution is the
      # ADR-82 WD4 answer `#ruby_type_to_type`'s decline already documents next door: the plugin knows the
      # reader is there and declines to say more here. The site keeps the `Dynamic` it already had, gains
      # the `framework_dsl_boundary` attribution, and the veto gets its answer.
      #
      # The project's OWN definition wins, and is not merely a precision preference: `def name` on the
      # model — or on an ancestor it declares — is an override Ruby dispatches to, and the plugin tier sits
      # ABOVE the engine's body-inference tiers, so answering here would displace the override's real return
      # type with `Dynamic`. `Reflection.project_method_defined(source: :discovered)` is the same table the veto's own
      # discovery arm reads, and it fails toward declining (a budget-exhausted walk answers `maybe`).
      def implicit_self_instance_member_type(call_node, scope, index)
        return nil if scope.nil?
        return nil unless call_node.arguments.nil?
        return nil unless call_node.block.nil?

        self_type = scope.self_type
        return nil unless self_type.is_a?(Rigor::Type::Nominal)

        entry = index.find(self_type.class_name)
        return nil if entry.nil?
        return nil unless instance_member_name?(entry, call_node.name)
        return nil unless Rigor::Reflection.project_method_defined(
          self_type.class_name, call_node.name, kind: :instance, source: :discovered, scope: scope
        ).no?
        return nil if rbs_answers_before_object?(self_type.class_name, call_node.name, scope)

        Rigor::Type::Combinator.untyped
      end

      # A signature the project wrote about the model — or about anything in the model's MRO — is
      # authorship, and this tier sits above `RbsDispatch`, so answering `untyped` for a name RBS declares
      # would displace the declared type at the implicit-self spelling ONLY, leaving `name` and `self.name`
      # typed differently in one method body. Declining restores both: RBS answers the call, and the
      # engine's own veto still sees the member through its pre-`::Object` RBS arm, so a top-level `def` of
      # the name does not bind either.
      #
      # The cut-off is `Inference::ExternalAncestorResolution.declared_before_object?`'s and NOT its
      # own-class sibling's, and the difference is the whole point: RBS's definition builder resolves
      # through ancestors, so a reader declared on a `sig/application_record.rbs` superclass or on an
      # `include`d module comes back with THAT owner, and an own-class test would call it undeclared and
      # displace it one ancestor up. What the cut-off keeps out is an owner at or after a top-level
      # `def`'s own rung — `Object`, `Kernel`,
      # `BasicObject` — whose names say nothing about whether the model answers. Instance-side only, so a
      # sidecar declaring `def self.name` is correctly not counted. Fail-soft: an unreadable environment
      # declines to claim a declaration exists, which leaves the member visible to the veto.
      TOP_LEVEL_DEF_OWNERS = %w[Object Kernel BasicObject].freeze
      private_constant :TOP_LEVEL_DEF_OWNERS

      def rbs_answers_before_object?(class_name, method_name, scope)
        definition = services.reflection.instance_method_definition(class_name, method_name, scope: scope)
        return false if definition.nil? || !definition.respond_to?(:defined_in)

        defined_in = definition.defined_in
        return false if defined_in.nil?

        !TOP_LEVEL_DEF_OWNERS.include?(defined_in.to_s.delete_prefix("::"))
      rescue StandardError
        false
      end

      # Whether the model entry declares `method_name` as an instance-side member: an association accessor,
      # a column reader, or the ActiveRecord-generated `column?` predicate. The same three families
      # `#recognised_method_names` puts in the dispatch gate, asked of ONE entry.
      def instance_member_name?(entry, method_name)
        name = method_name.to_s
        return true unless entry.association(method_name).nil?

        column_name = name.end_with?("?") ? name[0..-2] : name
        !entry.column(column_name).nil?
      end

      # A project `self.find` on the model or an ancestor, or a walk that ran out of budget before ruling one out
      # (`maybe`): the veto fails toward declining, as the discovery walk always has.
      def project_find_defined?(entry, scope)
        project_singleton_defined?(entry, :find, scope)
      end

      # The same veto for any class-side selector the plugin answers in Rails' name (`find`, `select`).
      def project_singleton_defined?(entry, name, scope)
        !Rigor::Reflection.project_method_defined(entry.class_name, name, kind: :singleton, source: :discovered,
                                                                          scope: scope).no?
      end

      # Class-side finders + the class-side relation entry points. `find` returns the model, or an Array of
      # them for two or more ids, or with a block the model or `nil`; `find_by!` returns the model;
      # `find_by` adds the `nil` arm; `where` / `all` / `order` / `limit` / `none` open a relation. The
      # relation then carries its element type
      # through any further chained query method via the bundled `ActiveRecord::Relation` RBS.
      def finder_return_type(call_node, entry, scope)
        case call_node.name
        when :find
          return block_find_return_type(call_node, entry, scope) if call_node.block

          arity = call_argument_count(call_node)
          return nil if arity.zero?

          # `Model.find` is `all.find`, so it answers by arity exactly as the bundled `Relation#find`
          # overloads do, and the comment there says why one argument stays the model.
          model = Rigor::Type::Combinator.nominal_of(entry.class_name)
          return model if arity < 2

          # A model that defines its own `self.find` (`find(owner, id)`) takes two arguments for its own
          # reasons, so the Array reading of Rails' `find` is withheld and the project's method answers.
          return nil if project_find_defined?(entry, scope)

          Rigor::Type::Combinator.nominal_of("Array", type_args: [model])
        when :find_by!
          # The bang variant raises `RecordNotFound` instead of returning `nil`, so the result is
          # non-nullable.
          Rigor::Type::Combinator.nominal_of(entry.class_name)
        when :find_by
          Rigor::Type::Combinator.union(
            Rigor::Type::Combinator.nominal_of(entry.class_name),
            Rigor::Type::Combinator.constant_of(nil)
          )
        when :select then class_select_return_type(call_node, entry, scope)
        when :where, :all, :order, :limit, :none
          # The rest of the query DSL chains through the bundled `ActiveRecord::Relation` RBS once a
          # relation is open.
          relation_of(entry.class_name)
        when :table_name
          table_name_return_type(entry)
        when :quoted_table_name
          # Quoting is adapter-dependent — `"users"` on PostgreSQL, backticked on MySQL — so unlike
          # `table_name` the exact string is not derivable from project source even when the bare name is.
          Rigor::Type::Combinator.nominal_of("String")
        end
      end

      # `:select` was added to close Mastodon's `scope :duplicate_uris, -> { select(:uri).group(:uri).having(...) }`
      # shape: the implicit-self `select(:uri)` inside the scope lambda body had been resolving to `Kernel#select`
      # (IO multiplexer, return `Array[String]`), masking the AR class-side relation entry point.
      #
      # `Model.select` is `all.select`, so a block makes it `Enumerable#select` over the loaded records, as the
      # bundled `Relation#select` overload says (#1408), and the answer is an Array of the model. Fields next to a
      # block answer the Array too, for the reason given on that overload. A model that defines its own
      # `self.select` keeps its own answer for the block forms, as it does for `find`'s block and multi-id
      # forms (`project_find_defined?`); the builder form stays the relation, as `find`'s one-id form stays the
      # model.
      def class_select_return_type(call_node, entry, scope)
        return relation_of(entry.class_name) if call_node.block.nil?
        return nil if project_singleton_defined?(entry, :select, scope)

        Rigor::Type::Combinator.nominal_of("Array", type_args: [Rigor::Type::Combinator.nominal_of(entry.class_name)])
      end

      # `Model.find { |m| … }` / `Model.find(&:pred?)` never reaches the id lookup: `Core.find` passes a
      # block to `super` (`all.find`), whose `Relation#find` does `return super if block_given?`, landing on
      # `Enumerable#find` over the loaded records. So the answer is the element or `nil`, exactly what the
      # bundled `Relation#find` block overload says and what the engine already answers for `Array#find`.
      # The `nil` arm is the search miss, not a worst-case reading: the block-form `find` sites in the
      # survey corpus, all on Arrays, guard it (`&.`, `||=`, `while (x = …)`).
      #
      # Declining here is not neutral: when the model is RBS-known, a decline falls through to
      # `singleton(Model)`, which declares no `find`, and fires `call.undefined-method` on working code.
      # An argument next to the block is `Enumerable#find`'s `ifnone` callable, whose result joins the
      # union. That form is rare enough that it answers `untyped` rather than typing the callable, as the
      # `Relation#find` overload does. A project `self.find` keeps its own answer, as it does for the
      # multi-id form.
      def block_find_return_type(call_node, entry, scope)
        return nil if project_find_defined?(entry, scope)
        return Rigor::Type::Combinator.untyped unless call_argument_count(call_node).zero?

        Rigor::Type::Combinator.union(
          Rigor::Type::Combinator.nominal_of(entry.class_name),
          Rigor::Type::Combinator.constant_of(nil)
        )
      end

      # `Model.table_name` is a String either way; whether it is safe to VALUE-PIN turns on how the name was
      # derived. `Entry#table_name_exact?` holds ONLY for a name the source declared as a String literal
      # (`self.table_name = "…"`, inherited down an STI chain, and not overridden by a computed one). An
      # inflected name is never pinned, however plausible: a `table_name_prefix` / `table_name_suffix` on
      # the namespace, an abstract class (whose real answer is `nil`), and a project-custom inflection rule
      # all silently change the real name, and `Constant["users"]` on any of them is a wrong precise type
      # that value-dependent folding downstream acts on — `Model.table_name == <real name>` folds
      # always-falsey, an error on working code.
      #
      # The schema is deliberately NOT admitted as corroboration for an inflected name. A table existing
      # does not make it THIS model's table: with a `table_name_prefix = "app_"`, `User` reads `app_users`
      # while a `users` table declared by another model would "confirm" the inflection. Prefix / suffix /
      # namespace derivation is not reachably airtight, and a smaller set of pins beats a wrong one.
      # Widening to `String` is monotone imprecision — and it still closes the opacity the call site had,
      # which is the whole measured win.
      #
      # `String` rather than `String | nil` for the abstract-class case follows the same call as
      # `#column_return_type`: under-reporting nil is a false negative, over-reporting it lights up
      # `possible-nil-receiver` on the ordinary idiom, and this project ranks the latter as the worse
      # failure.
      def table_name_return_type(entry)
        return Rigor::Type::Combinator.nominal_of("String") unless entry.table_name_exact?

        Rigor::Type::Combinator.constant_of(entry.table_name)
      end

      # `Post.published` / `Post.recent(5)` — a user-declared `scope` returns a relation of the model
      # regardless of the arguments it takes.
      def class_scope_return_type(call_node, entry)
        return nil unless entry.scope?(call_node.name)

        relation_of(entry.class_name)
      end

      # `ActiveRecord::Relation[Model]` — the type the bundled `sig/active_record/relation.rbs` describes.
      # The class is declared `open_receivers` in the manifest, so a chained scope call the bundled RBS
      # cannot enumerate does not surface as `call.undefined-method` (ADR-26).
      def relation_of(model_class_name)
        Rigor::Type::Combinator.nominal_of(
          RELATION_CLASS_NAME,
          type_args: [Rigor::Type::Combinator.nominal_of(model_class_name)]
        )
      end

      # A scope invoked on an already-typed relation (`User.where(active: true).published`) keeps the
      # relation type through the chain. The bundled `ActiveRecord::Relation` RBS cannot enumerate
      # user-defined scopes, so without this the chain would lose its element type after the first scope
      # call. Non-scope methods decline — the RBS tier resolves `where` / `order` / `each` / `first`
      # precisely. Scopes may take arguments (`relation.recent(5)`), so — unlike `instance_call_return_type`
      # — argument calls are not skipped.
      #
      # The cheap `scope_name?` pre-check is load-bearing: it gates the `scope.type_of(receiver)` call so
      # the receiver type is computed ONLY when the method name could be a scope. `type_of` on a call
      # receiver re-enters dispatch, and calling it for every call node in a long method chain is
      # pathologically expensive — the pre-check keeps the cost off the hot path.
      def relation_call_return_type(call_node, scope, index)
        return nil if call_node.receiver.nil?
        return nil unless scope_name?(call_node.name, index)

        model_name = relation_element_class_name(scope.type_of(call_node.receiver))
        return nil if model_name.nil?

        entry = index.find(model_name)
        return nil if entry.nil?
        return nil unless entry.scope?(call_node.name)

        relation_of(model_name)
      end

      # `relation.find(*ids)` answers by argument count as `Model.find` does (`finder_return_type`), counting a splat or
      # a `**` hash as one argument, which is the policy the bundled `Relation#find` documents: `find(*ids)` is the
      # element, and `find(id, *ids)` and `find(*args, **opts)` are Arrays. The engine lets a splat stand for any
      # number of arguments (#1801), so through the RBS overloads `find(*ids)` would join `Dynamic[Array[Elem] |
      # Elem]`, on which a following `update` or `save` no longer resolves on the model and loses its
      # `io.db.write`. Only a block-less call with a splat is answered here; every other `find` stays with the RBS.
      def relation_splat_find_return_type(call_node, scope)
        return nil unless call_node.name == :find && call_node.block.nil?
        return nil unless call_node.arguments&.arguments&.any?(Prism::SplatNode)

        model_name = relation_element_class_name(scope.type_of(call_node.receiver))
        return nil if model_name.nil?

        model = Rigor::Type::Combinator.nominal_of(model_name)
        return model if call_argument_count(call_node) < 2

        Rigor::Type::Combinator.nominal_of("Array", type_args: [model])
      end

      # Whether `name` is a declared `scope` on ANY model in the index. A run-lifetime memoised Set so the
      # per-call check in `relation_call_return_type` stays O(1).
      def scope_name?(name, index)
        @all_scope_names ||= index.entries.each_value.flat_map(&:scopes).to_set
        @all_scope_names.include?(name.to_s)
      end

      # When `type` is `ActiveRecord::Relation[Nominal[Model]]`, returns the model class name; nil for
      # any other type.
      def relation_element_class_name(type)
        return nil unless type.is_a?(Rigor::Type::Nominal)
        return nil unless type.class_name == RELATION_CLASS_NAME

        element = type.type_args&.first
        element.class_name if element.is_a?(Rigor::Type::Nominal)
      end

      # Instance-side navigation: when the call's receiver resolves to `Nominal[Model]` and the method name
      # matches a discovered association OR a table column, the call site gets a precise return type.
      # Calls with arguments are skipped — accessor / association calls take no args, and argument forms
      # (`user.posts(limit: 10)`, `user.name = x`) route through Rails APIs this slice does not model.
      def instance_call_return_type(call_node, scope, index)
        return nil unless call_node.arguments.nil?

        receiver_type = scope.type_of(call_node.receiver)
        return nil unless receiver_type.is_a?(Rigor::Type::Nominal)

        entry = index.find(receiver_type.class_name)
        return nil if entry.nil?

        association_return_type(entry, call_node.name) ||
          column_return_type(entry, call_node.name)
      end

      # The return type for an association accessor. A `belongs_to` / `has_one` singular association
      # narrows to the target model — `belongs_to` is required (non-`nil`) by default since Rails 5 so it
      # is `Nominal[Target]`, while `has_one` (and an `optional: true` / `required: false` `belongs_to`)
      # adds the `nil` arm. A `has_many` / `has_and_belongs_to_many` collection narrows to
      # `ActiveRecord::Relation[Target]` so chained query / iteration calls resolve. A polymorphic
      # association has no single static target and declines rather than inventing a wrong type.
      def association_return_type(entry, method_name)
        association = entry.association(method_name)
        return nil if association.nil?
        return nil if association[:target].nil?

        case association[:kind]
        when :collection
          relation_of(association[:target])
        when :singular
          target = Rigor::Type::Combinator.nominal_of(association[:target])
          return target unless association[:nullable]

          Rigor::Type::Combinator.union(target, Rigor::Type::Combinator.constant_of(nil))
        end
      end

      # Instance-side column access. `user.name` on a `Nominal[User]` receiver narrows to the column's
      # value type; `user.name?` (the ActiveRecord-generated predicate) narrows to `bool`.
      #
      # The contributed type is deliberately NON-nullable even though the DB column may permit `NULL`:
      # Rails code calls column accessors directly (`user.email.downcase`) as a matter of course, and
      # contributing `T | nil` would light up that idiom with `possible-nil-receiver` across an entire
      # codebase. Under-reporting a nil column is a false negative; over-reporting it is a false positive
      # — and the project ranks the latter as the worse failure.
      #
      # #3322 — the same omission must not become a proof in the other direction. A column the schema does not
      # prove `NOT NULL` ({SchemaTable::Column#not_null?}) is answered through `optimistic_nil_free`, so the engine
      # still types `user.completed_at` as `Time` but does not fold `if user.completed_at.present?` (or `.nil?`,
      # or the bare read) to a constant and report `flow.always-truthy-condition` on the nil check.
      def column_return_type(entry, method_name)
        name = method_name.to_s
        predicate = name.end_with?("?")
        column_name = predicate ? name[0..-2] : name

        column = entry.column(column_name)
        return nil if column.nil?
        return bool_type if predicate

        type = column_value_type(entry, column, column_name)
        column.not_null? || type.is_a?(Rigor::Type::Dynamic) ? type : optimistic_nil_free(type)
      end

      def column_value_type(entry, column, column_name)
        # #1089 — an enum-backed column reads as its KEY (`"active"`), not its SQL storage type
        # (`Integer` for a `t.integer :status` column). Rails returns the configured key as a String from
        # the reader (`user.status # => "active"`), so typing it by `column.ruby_type` makes a correct
        # `user.status.upcase` fire `call.undefined-method` on Integer and lets a wrong `user.status + 1`
        # pass. The writer / `where(status:)` side is out of scope and untouched — it accepts both keys
        # and values.
        return enum_key_type(entry, column_name) if entry.enum?(column_name)

        inner = ruby_type_to_type(column.ruby_type)
        return Rigor::Type::Combinator.untyped if inner.nil?

        column.array? ? Rigor::Type::Combinator.nominal_of("Array", type_args: [inner]) : inner
      end

      # The KEY type of an enum-backed column. {ModelIndex} only records an enum when every key is a
      # static Symbol literal — `parse_enum_call` declines a non-literal values expression outright — so
      # a column in `entry.enums` carries a COMPLETE key set by construction, and the union of the key
      # String constants is exact for the declared enum rather than the wider `String`. The empty-list
      # guard (`enum :status, []` parses) falls back to `String`.
      #
      # Nullability follows `#column_return_type`'s other-column convention: non-nullable, so
      # `user.status.upcase` does not light up `possible-nil-receiver` — Rails code calls enum readers
      # directly as a matter of course, and the same under-report-the-nil trade the parent doc makes
      # applies.
      def enum_key_type(entry, column_name)
        keys = entry.enum_values(column_name)
        return Rigor::Type::Combinator.nominal_of("String") if keys.empty?

        Rigor::Type::Combinator.union(
          *keys.map { |key| Rigor::Type::Combinator.constant_of(key.to_s) }
        )
      end

      # Maps a `SchemaTable::Column#ruby_type` string to a Rigor type. `"Object"` (json / jsonb / a
      # `serialize`d or `mount_uploader`ed column / an unrecognised SQL type) declines — `Nominal[Object]`
      # would be NARROWER than the RBS-erased envelope and could surface false `call.undefined-method` on a
      # value whose real shape the plugin cannot model.
      #
      # ADR-82 WD4 — the caller turns that decline into an explicit `Dynamic[top]` rather than passing the
      # call on. The two are the same type at the site (dispatch widens an unresolved reader to Dynamic
      # anyway), but only the plugin ANSWERING makes the engine record `framework_dsl_boundary`: this is a
      # macro-generated attribute whose value crosses a DSL boundary and stays dynamic, which is exactly the
      # cause WD4 defined and left unattributed. Answering here is honest in the way WD4 requires — the
      # plugin knows the reader exists (the schema declares the column) and knows it cannot type it — where
      # guessing "framework boundary" for any unresolved receiver would not be.
      def ruby_type_to_type(ruby_type)
        case ruby_type
        when "bool" then bool_type
        when "Object", nil then nil
        else Rigor::Type::Combinator.nominal_of(ruby_type)
        end
      end

      # `true | false`, the structural shape RBS `bool` folds to.
      def bool_type
        @bool_type ||= Rigor::Type::Combinator.union(
          Rigor::Type::Combinator.constant_of(true),
          Rigor::Type::Combinator.constant_of(false)
        )
      end

      def constant_receiver_name(node)
        case node
        when Prism::ConstantReadNode then node.name.to_s
        when Prism::ConstantPathNode then constant_path_name(node)
        end
      end

      def constant_path_name(node)
        parts = []
        current = node
        while current.is_a?(Prism::ConstantPathNode)
          parts.unshift(current.name.to_s)
          current = current.parent
        end
        case current
        when nil then "::#{parts.join('::')}"
        when Prism::ConstantReadNode then "#{current.name}::#{parts.join('::')}"
        end
      end

      def call_argument_count(node)
        return 0 if node.arguments.nil?

        node.arguments.arguments.size
      end

      # Marshal-clean Hash form for the cross-plugin fact store. Consumers (rigor-actionpack Phase 1,
      # rigor-factorybot Phase 1 (c), rigor-shoulda-matchers, ...) get a flat `class_name → { table:,
      # columns: }` map without depending on this plugin's `ModelIndex` / `SchemaTable::Column` carrier
      # classes. The keys are the index's own — de-rooted constant paths — and the consumers key into the
      # Hash directly with the plain rendering of the constant they anchor on, with no two-spelling retry
      # (#583).
      def index_to_published_hash(index)
        index.entries.transform_values do |entry|
          {
            table: entry.table_name,
            columns: entry.columns.map(&:name).freeze,
            associations: entry.associations,
            enums: entry.enums,
            scopes: entry.scopes,
            validations: entry.validated_attributes,
            callbacks: entry.callbacks,
            aliases: entry.aliases,
            macro_methods: entry.macro_methods
          }.freeze
        end.freeze
      end

      def model_index
        return @model_index if @model_index

        # A missing schema no longer disables the plugin. `schema_table_or_nil` is still called here — not
        # for its return value (the producer block calls it again, memoised), but because a cache HIT skips
        # the producer block entirely and the reduced-mode disclosure would then never be recorded on a warm
        # run.
        schema_table_or_nil
        # ADR-60 WD3 record-and-validate: the producer's own in-block `ModelDiscoverer` reads are
        # captured into the dependency descriptor after the block runs, and the producer's `watch:` covers
        # model-file additions — so no priming walk is needed.
        @model_index = cache_for(:model_index, params: {}).call
      rescue StandardError => e
        @load_errors << { key: "2-model-index-failed",
                          message: "model index build failed: #{e.class}: #{e.message}",
                          severity: :warning }
        nil
      end

      def schema_table_or_nil
        return @schema_table if @schema_table
        # Memoize the *failure*, not just the success: `model_index` (and thus this method) is invoked per
        # AR call site, so a missing / unreadable schema file would otherwise re-attempt the read and
        # append a fresh interpolated error string to `@load_errors` on every call. On a large Rails app
        # that grew `@load_errors` to millions of retained strings (measured: 4.2 M strings / ~1.5 GB on
        # Redmine). One attempt is enough.
        return nil if @schema_load_attempted

        @schema_load_attempted = true
        # ADR-60 WD3 record-and-validate: the producer reads `@schema_file` in-block, and that read is
        # captured into the dependency descriptor after the block runs — so no priming read is needed
        # here.
        @schema_table = cache_for(:schema_table, params: {}).call
      rescue Plugin::AccessDeniedError => e
        @load_errors << { key: "1-schema-read-refused",
                          message: "rigor-activerecord: #{e.message}#{REDUCED_MODE_SUFFIX}",
                          severity: :warning }
        nil
      rescue Errno::ENOENT
        # NOT an error: a project that commits raw migrations only and gitignores `db/schema.rb` is the
        # DB-agnostic Rails pattern, not a misconfiguration. The plugin still types finders, scopes,
        # associations and table names off the discovered models, so this is a disclosure of REDUCED
        # capability rather than a failure — `:info`, the grade the plugins use for "here is what I
        # recognised", not `:warning`, the grade they use for "I could not run".
        @load_errors << { key: "1-schema-file-missing",
                          message: "rigor-activerecord: schema file `#{@schema_file}` (or " \
                                   "`#{@structure_sql_file}`) not found#{REDUCED_MODE_SUFFIX}",
                          severity: :info }
        nil
      rescue StandardError => e
        # A schema that EXISTS but does not parse is a real, actionable problem — the user meant it to be
        # read. Reduced mode still applies, but the disclosure stays a warning.
        @load_errors << { key: "1-schema-parse-failed",
                          message: "rigor-activerecord: failed to parse `#{@schema_file}`: " \
                                   "#{e.class}: #{e.message}#{REDUCED_MODE_SUFFIX}",
                          severity: :warning }
        nil
      end

      # The half of every schema-load disclosure that says what the plugin still does. Kept as one string so
      # the three paths above cannot drift on the description of the mode they all land in.
      REDUCED_MODE_SUFFIX = "; typing models from source only — column checks " \
                            "(`where(col:)`, column readers) are skipped"
      private_constant :REDUCED_MODE_SUFFIX

      # Project-global disclosures, handed to the engine's run-scoped channel ({Plugin::Base#disclose_once},
      # issue #1051). They are facts about the project's INPUTS — "there is no `db/schema.rb`, so column
      # checks are off" — so the engine positions them at `.rigor.yml:1:1` and emits each `key` once per
      # run.
      #
      # This used to be an `@load_errors_emitted` flag consulted from `#diagnostics_for_file`, which put the
      # row on whichever file this instance saw first. On a Redmine-shape project (migrations only, no
      # `schema.rb`) the per-FILE form before that produced 346 identical rows; on a Solidus monorepo, 999.
      # The flag fixed the count per instance, but a fork-pool worker gets its OWN instance, so `--workers
      # N` re-multiplied it by N and each copy landed on that worker's first file — after #393 possibly an
      # `.erb` template unit, where a schema notice reads as a claim about a view.
      # The `key`s carry an ordinal prefix because the engine emits a plugin's disclosures in KEY order
      # (#1051), and the three schema outcomes — mutually exclusive, since `@schema_load_attempted` memoises
      # the attempt — must still precede a model-index failure the way `@load_errors` records them. Keys are
      # identities, never shown to the user, so the prefix costs nothing but the ordering.
      def disclose_load_errors
        @load_errors.each do |error|
          disclose_once(
            error.fetch(:key),
            message: error.fetch(:message),
            severity: error.fetch(:severity),
            rule: "load-error"
          )
        end
        nil
      end
    end

    Rigor::Plugin.register(Activerecord)
  end
end
