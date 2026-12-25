# frozen_string_literal: true

require "prism"

require "rigor/plugin"
require "rigor/source/symbol_name"
require "rigor/source/utf8_text"

require_relative "dry_validation/contract_scanner"
require_relative "dry_validation/params_shape"

module Rigor
  module Plugin
    # rigor-dry-validation — Tier A per
    # [ADR-12](../../../../../docs/adr/12-dry-rb-packaging.md) and the
    # slicing plan in
    # [docs/design/20260517-dry-validation-slicing.md](../../../../../docs/design/20260517-dry-validation-slicing.md).
    #
    # Slice 1 floor:
    #
    # - Walks the project for `class T < Dry::Validation::Contract` subclasses and publishes the
    #   resulting set of contract class FQNs as the `:dry_validation_contracts` ADR-9 cross-plugin fact.
    # - Ships an RBS overlay (`sig/dry_validation.rbs`) typing `Dry::Validation::Contract#call` (returns
    #   Result) and `Dry::Validation::Result#{success?, failure?, to_h}`. The manifest's
    #   `signature_paths: ["sig"]` auto-contributes the overlay (ADR-25) — no project-side wiring needed.
    #
    # Landed since (issue #137):
    #
    # - **Slice 2** — when `rigor-dry-schema` is loaded, a Contract's `params { ... }` block (the SAME
    #   dry-schema DSL a top-level `Dry::Schema.X { ... }` body uses) refines
    #   `NewUserContract.new.call(input).to_h` from the RBS overlay's generic `Hash[Symbol, untyped]` to
    #   the schema-typed `HashShape`. See {ContractScanner.scan_schema_blocks} + {ParamsShape}.
    # - **Slice 3** — `json { ... }` adapter parity with `params { ... }`. Same mechanism, same fact.
    # - **`dry-validation.rule-key-mismatch`** — a `rule(:key)` referencing a key absent from the
    #   Contract's own `params`/`json` block. Hard-gated: see {ContractScanner.rule_key_issues}'s doc for
    #   the two all-or-nothing checks that keep it silent on anything not statically resolvable.
    #
    # Without `rigor-dry-schema` loaded, `result.to_h` still types per the RBS overlay's generic
    # `Hash[Symbol, untyped]` and `rule-key-mismatch` never fires — this plugin ships no required/optional
    # walker of its own; it delegates to dry-schema's (see {ContractScanner}'s module doc for why that is
    # a deliberate hard precondition, not a degrade-gracefully fallback).
    #
    # No ADR-3 amendment is needed for the validation surface itself; `Dry::Validation::Result` is a
    # generic class, not a sum type (the `success?` / `failure?` predicates narrow via existing bool flow
    # facts).
    class DryValidation < Rigor::Plugin::Base
      manifest(
        id: "dry-validation",
        target_gems: ["dry-validation"],
        version: "0.1.0",
        description: "Recognises `class T < Dry::Validation::Contract` subclasses, publishes the " \
                     "contract FQN set, and (with rigor-dry-schema loaded) refines each contract's " \
                     "`result.to_h` to its `params`/`json` schema shape.",
        produces: %i[dry_validation_contracts dry_validation_params],
        consumes: [{ plugin_id: "dry-types", name: :dry_type_aliases, optional: true }],
        # Auto-contribute the bundled RBS overlay (Contract#call -> Result, Result#success?/#to_h/...)
        # per ADR-25, so no project-side signature_paths wiring is needed.
        signature_paths: ["sig"]
      )

      # ADR-37 dynamic return — refines `NewUserContract.new.call(input).to_h` to the per-contract
      # `HashShape` when {#result_shape_for} finds one. Gated on the method name alone (mirrors
      # rigor-dry-schema's `.to_h` rule); the chain match is in {ParamsShape.contract_name}, because the
      # RBS overlay's generic `Result` cannot select a per-contract shape. Otherwise returns nil and the
      # overlay's generic hash type stands.
      dynamic_return methods: [:to_h] do |call_node, _scope|
        result_shape_for(call_node)
      end

      # ADR-37 slice 1c two-pass — the "collect" half of `dry-validation.rule-key-mismatch`. Reads the
      # same `:dry_type_aliases` fact as `#prepare`, straight from `services.fact_store` (no `#read_fact`
      # memo: `services` here is run-wide, unlike the per-call `dynamic_return` blocks).
      node_file_context do |root, _scope|
        type_aliases = services.fact_store.read(plugin_id: "dry-types", name: :dry_type_aliases) || {}
        ContractScanner.rule_key_issues(root, type_aliases)
      end

      # Fires once per file (see rigor-dry-schema's identical `Prism::ProgramNode` rule for why).
      node_rule Prism::ProgramNode do |_node, _scope, path, issues|
        next [] if issues.nil? || issues.empty?

        issues.map do |issue|
          hint = Rigor::Plugin::Base.suggest(issue[:key], issue[:known_keys])
          suffix = hint ? " (did you mean `:#{Rigor::Source::Utf8Text.of(hint)}`?)" : ""
          diagnostic(
            issue[:node],
            path: path,
            message: "rule(:#{Rigor::Source::Utf8Text.of(Rigor::Source::SymbolName.text(issue[:node]))}) references a key not declared by " \
                     "`#{Rigor::Source::Utf8Text.of(issue[:contract_fqn])}`'s params/json schema#{suffix}",
            severity: :error,
            rule: "dry-validation.rule-key-mismatch"
          )
        end
      end

      def prepare(services)
        contracts = ContractScanner.scan(paths: scannable_paths(services), io_boundary: io_boundary,
                                         parser: method(:parse_source))
        unless contracts.empty?
          services.fact_store.publish(
            plugin_id: manifest.id,
            name: :dry_validation_contracts,
            value: contracts
          )
        end

        type_aliases = services.fact_store.read(plugin_id: "dry-types", name: :dry_type_aliases) || {}
        params_table = ContractScanner.scan_schema_blocks(paths: scannable_paths(services),
                                                          io_boundary: io_boundary,
                                                          type_aliases: type_aliases,
                                                          parser: method(:parse_source))
        return if params_table.empty?

        services.fact_store.publish(
          plugin_id: manifest.id,
          name: :dry_validation_params,
          value: params_table
        )
      end

      def init(_services)
        @scannable_paths = nil
        @params_shapes = {}
      end

      private

      # The HashShape for a `<Const>.new.call(...).to_h` chain, or nil when the chain isn't that shape,
      # names no contract in the table, or the contract's `params`/`json` shape declares no key.
      # `params` wins over `json` when (unusually) a Contract declares both — mirrors dry-schema's own
      # per-name memoisation, including nil, for the same reason: the miss is the common case.
      def result_shape_for(call_node)
        name = ParamsShape.contract_name(call_node)
        return nil if name.nil?

        shapes = (@params_shapes ||= {})
        return shapes[name] if shapes.key?(name)

        entry = read_fact(plugin_id: manifest.id, name: :dry_validation_params)&.[](name)
        row = entry && (entry[:params] || entry[:json])
        shapes[name] = row.nil? ? nil : ParamsShape.build(row)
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

    Rigor::Plugin.register(DryValidation)
  end
end
