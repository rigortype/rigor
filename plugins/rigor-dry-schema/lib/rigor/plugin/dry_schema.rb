# frozen_string_literal: true

require "prism"

require "rigor/plugin"
require "rigor/source/utf8_text"

require_relative "dry_schema/schema_scanner"
require_relative "dry_schema/result_shape"

module Rigor
  module Plugin
    # rigor-dry-schema — Tier A per
    # [ADR-12](../../../../../docs/adr/12-dry-rb-packaging.md) and the
    # slicing plan in
    # [docs/design/20260517-dry-validation-slicing.md](../../../../../docs/design/20260517-dry-validation-slicing.md).
    #
    # Recognises the canonical dry-schema declaration shapes:
    #
    #     NewUserSchema = Dry::Schema.Params do
    #       required(:email).filled(:string)
    #       required(:age).value(:integer)
    #       optional(:nickname).maybe(:string)
    #     end
    #
    #     ProductJSON = Dry::Schema.JSON do
    #       required(:sku).filled(:string)
    #     end
    #
    #     RawSchema = Dry::Schema.define do
    #       required(:foo).value(:string)
    #     end
    #
    # and publishes the resulting `{schema_const_fqn => {required: {key => underlying_class}, optional:
    # {…}}}` table as the `:dry_schema_table` cross-plugin fact (ADR-9). Downstream `rigor-dry-validation`
    # consumes the fact for per-Contract typed-payload synthesis.
    #
    # ## Predicate type recognition
    #
    # Each `required(:key).<predicate>(<arg>)` row maps the predicate argument to an underlying Ruby
    # class via the dry-schema canonical-type vocabulary:
    #
    # - `:string` / `:integer` / `:float` / `:decimal` / `:symbol` / `:bool` / `:nil` / `:date` /
    #   `:date_time` / `:time` / `:hash` / `:array` map to their underlying class.
    # - The four predicate verbs `filled` / `value` / `maybe` / `each` are accepted on the same row; their
    #   semantic difference (whether the value is nullable or coerced) does not change the underlying
    #   class for Rigor's purposes.
    # - References to dry-types aliases (`value(Types::Email)`, `filled(Types::String)`) resolve through
    #   the `:dry_type_aliases` ADR-9 fact published by `rigor-dry-types` when that plugin is loaded;
    #   without it the row degrades to "no type contribution from this key".
    #
    # ## Floor / ceiling (slice 1)
    #
    # Slice 1 ships the **floor**:
    #
    # - Top-level `Foo = Dry::Schema.{Params,JSON,define} { ... }` assignments. Class-level constants
    #   (`class Bar; SCHEMA = Dry::Schema.Params { ... }; end`) work too — the walker prefixes the
    #   enclosing constant chain.
    # - `required(:key).<predicate>(:type_symbol_or_constant)` rows for the canonical-type vocabulary
    #   above.
    # - Publishes the table; no diagnostics in this slice.
    #
    # Landed since: typed `result.to_h` returns, via the {.dynamic_return} rule below rather than the
    # ADR-16 Tier C substrate the README originally projected — Tier C synthesises methods on a class
    # from a class-level DSL call, and this is a return type for a call chain off a constant.
    #
    # Landed since (issue #137): `each do ... end` element-type recursion ({SchemaScanner#each_block_type_info})
    # and the `dry-schema.unknown-type` `:info` diagnostic ({SchemaScanner#unknown_type_issues}), wired
    # below via {.node_file_context} + {.node_rule}.
    #
    # The **ceiling** (still open):
    #
    # - Nested schemas OUTSIDE an `each` (`required(:x).schema do ... end` with no `each` in the chain) —
    #   the key is still kept as untyped; only the `each`-wrapped nested form recurses.
    # - `predicates(:size?)` / other fine-grained predicate constraint walks.
    # - `dry-schema.unknown-predicate` — deliberately NOT shipped; see {SchemaScanner.unknown_type_issues}
    #   for why (no reliable static signal without a full predicate registry; risks flagging correct code).
    # - `rigor-dry-validation` integration — landed separately in that plugin's own slices 2/3 (issue #137).
    class DrySchema < Rigor::Plugin::Base
      manifest(
        id: "dry-schema",
        target_gems: ["dry-schema"],
        version: "0.1.0",
        description: "Recognises `Dry::Schema.{Params,JSON,define} { ... }` declarations " \
                     "and publishes the per-schema typed-key table.",
        produces: [:dry_schema_table],
        consumes: [{ plugin_id: "dry-types", name: :dry_type_aliases, optional: true }]
      )

      # ADR-37 dynamic return — `NewUserSchema.call(input).to_h` yields the schema's own
      # `HashShape[{email: String, ?nickname: String}]` instead of the untyped hash the DSL's boundary
      # otherwise leaves behind. The shape's required/optional split and its open extra-key policy are
      # argued in {ResultShape}.
      #
      # Gated on the method name alone, not on a `Dry::Schema::Result` receiver: this plugin ships no RBS
      # overlay for dry-schema, so in an ordinary project the receiver of `.to_h` is untyped and a
      # `receivers:` gate would never fire. The cost of the wider gate is bounded — the engine compiles
      # `methods:` into its registry name gate, so the block is consulted only for `.to_h` calls, and its
      # first act rejects any chain that is not `<Const>.call(...).to_h` before the table is touched.
      dynamic_return methods: [:to_h] do |call_node, _scope|
        result_shape_for(call_node)
      end

      # ADR-37 slice 1c two-pass: the "collect" half of `dry-schema.unknown-type` (issue #137's ceiling
      # diagnostic). Walks the already-parsed file root once via {SchemaScanner.unknown_type_issues}; the
      # `node_rule` below is the "validate" half that turns each collected issue into a Diagnostic.
      node_file_context do |root, _scope|
        SchemaScanner.unknown_type_issues(root)
      end

      # Fires exactly once per file: `Prism::ProgramNode` is the AST root, and the engine's node walker
      # visits the root itself before descending (see `Source::NodeWalker#walk_with_ancestors`). Cheaper
      # than a `Prism::CallNode` rule re-matching every call site in the file — the collect pass already
      # did the real walk.
      node_rule Prism::ProgramNode do |_node, _scope, path, issues|
        next [] if issues.nil? || issues.empty?

        issues.map do |issue|
          key, symbol = issue.values_at(:key, :symbol).map { |name| Rigor::Source::Utf8Text.of(name.to_s) }
          diagnostic(
            issue[:node],
            path: path,
            message: "`#{key}` uses `:#{symbol}`, which is not a recognised dry-schema " \
                     "canonical type symbol (see the plugin README's predicate type table)",
            severity: :info,
            rule: "dry-schema.unknown-type"
          )
        end
      end

      # Walks every project file once during `prepare(services)` to build the schema table, then publishes
      # via the ADR-9 fact store. Mirrors the rigor-dry-types `#prepare` shape — the walk is bounded by
      # `paths:`, parse errors degrade silently.
      def prepare(services)
        type_aliases = services.fact_store.read(plugin_id: "dry-types", name: :dry_type_aliases) || {}
        table = SchemaScanner.scan(paths: scannable_paths(services), io_boundary: io_boundary,
                                   type_aliases: type_aliases, parser: method(:parse_source))
        return if table.empty?

        services.fact_store.publish(
          plugin_id: manifest.id,
          name: :dry_schema_table,
          value: table
        )
      end

      def init(_services)
        @scannable_paths = nil
        @result_shapes = {}
      end

      private

      # The HashShape for a `<Const>.call(...).to_h` chain, or nil when the chain isn't that shape, names
      # no schema in the table, or names one that declares no key.
      # Memoised per schema name INCLUDING nil: a carrier is a value object, and the miss is the common
      # case on any project that calls `to_h` on something that isn't a schema result.
      def result_shape_for(call_node)
        name = ResultShape.schema_name(call_node)
        return nil if name.nil?

        # `||=` rather than a plain read of an `init`-assigned ivar: `dynamic_return_type` rescues every
        # StandardError to nil, so a NoMethodError here would turn the whole feature off in silence.
        shapes = (@result_shapes ||= {})
        return shapes[name] if shapes.key?(name)

        entry = read_fact(plugin_id: manifest.id, name: :dry_schema_table)&.[](name)
        shapes[name] = entry.nil? ? nil : ResultShape.build(entry)
      end

      # ADR-45 WD1b (#613 / #630) — the classification probes go through the boundary, so an entry that
      # is not there yet (or stops being a directory) is a recorded dependency of the scan's input set.
      # #1803 — so is the walk: `IoBoundary#glob` records which `.rb` files the entry holds, and a file
      # `exclude:` keeps out of analysis, which no analysed-file row covers, reaches the run-result caches
      # when it appears or disappears. The matches are spelled under `entry`, as `Dir.glob` spelled them.
      def scannable_paths(services)
        @scannable_paths ||= services.configuration.paths.flat_map do |entry|
          if io_boundary.directory?(entry)
            prefix = "#{File.absolute_path(entry)}/"
            io_boundary.glob(entry, "**/*.rb").map { |path| File.join(entry, path.delete_prefix(prefix)) }
          elsif io_boundary.file?(entry) && entry.end_with?(".rb")
            [entry]
          else
            []
          end
        end.uniq.freeze
      end
    end

    Rigor::Plugin.register(DrySchema)
  end
end
