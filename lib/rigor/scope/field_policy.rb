# frozen_string_literal: true

module Rigor
  class Scope
    # ADR-139 gate EG1 (#3789), the row table ADR-138 G2 shares: one row per `Scope` field, giving the field's class and
    # the value it takes when an edge cannot prove what it holds. `spec/rigor/scope/field_policy_spec.rb` fails a field
    # of {Scope#initialize} without a row, and a row naming no field, so a new field cannot reach an edge unclassified.
    #
    # The classes, and the fail-closed value each allows:
    #
    # - `binding` — a variable table. Fail-closed is `:dynamic_top`: a binding the edge cannot prove floors to
    #   `Dynamic[top]`.
    # - `fact` — a narrowing or a grant that licenses a precise answer. Fail-closed is `:absent`: the fact is dropped.
    # - `mark` — a mark or record set that joins in a direction of its own. Either direction can withhold: a
    #   union-joined mark withholds a finding or floors a carrier where any source holds it, an intersection-joined one
    #   (`declaration_sourced`'s :ivar/:local refs) only where every source does. Fail-closed is `:own_join`: the
    #   field's own rule in {Scope#join}, folded over the edge's sources; a mark on a floored binding goes with it.
    # - `frame` — a property of the body, stamped at its entry or narrowed from it. Fail-closed is `:entry`: the
    #   entry's value, which every source of an edge inside the body is dominated by.
    # - `side_table` — a per-node record shared by reference, not flow state. Fail-closed is `:shared`.
    # - `environment` — the run's environment and discovery tables. Fail-closed is `:entry`.
    #
    # {.check!} runs when `scope.rb` loads (EG1), so a field without a row fails at load, not only in the spec.
    # ADR-139's edge slices read the rows, and ADR-138 R3 adds its run-point columns to the same rows.
    module FieldPolicy
      FAIL_CLOSED = {
        binding: :dynamic_top,
        fact: :absent,
        mark: :own_join,
        frame: :entry,
        side_table: :shared,
        environment: :entry
      }.freeze

      ROWS = {
        locals: { class: :binding, fail_closed: :dynamic_top },
        ivars: { class: :binding, fail_closed: :dynamic_top },
        cvars: { class: :binding, fail_closed: :dynamic_top },
        globals: { class: :binding, fail_closed: :dynamic_top },
        fact_store: { class: :fact, fail_closed: :absent },
        indexed_narrowings: { class: :fact, fail_closed: :absent },
        method_chain_narrowings: { class: :fact, fail_closed: :absent },
        constant_narrowings: { class: :fact, fail_closed: :absent },
        bot_guard_classes: { class: :fact, fail_closed: :absent },
        struct_fold_safe_locals: { class: :fact, fail_closed: :absent },
        declaration_sourced: { class: :mark, fail_closed: :own_join },
        published_constant_sourced: { class: :mark, fail_closed: :own_join },
        repeated_or_writes: { class: :mark, fail_closed: :own_join },
        optimistic_locals: { class: :mark, fail_closed: :own_join },
        optimistic_ivars: { class: :mark, fail_closed: :own_join },
        local_origins: { class: :mark, fail_closed: :own_join },
        ivar_origins: { class: :mark, fail_closed: :own_join },
        guard_records: { class: :mark, fail_closed: :own_join },
        # A fact set that mostly intersects, but whose `:grown` member joins by union and floors the carrier
        # (`Scope#join_fact_sets`). Dropping the set would drop a floor, so it follows its own join, as the
        # declaration-sourced mark does.
        construction_facts: { class: :mark, fail_closed: :own_join },
        # Narrowing rewrites `self_type` in flow (`Scope#with_self_type`). The entry's is sound because the entry
        # dominates every source of an edge inside one body and `self` never rebinds there.
        self_type: { class: :frame, fail_closed: :entry },
        source_path: { class: :frame, fail_closed: :entry },
        lexical_nesting: { class: :frame, fail_closed: :entry },
        singleton_class_body: { class: :frame, fail_closed: :entry },
        opaque_block_self: { class: :frame, fail_closed: :entry },
        block_self_unknown: { class: :frame, fail_closed: :entry },
        match_frame: { class: :frame, fail_closed: :entry },
        declared_refinements: { class: :frame, fail_closed: :entry },
        dynamic_origins: { class: :side_table, fail_closed: :shared },
        void_origins: { class: :side_table, fail_closed: :shared },
        plugin_typed_calls: { class: :side_table, fail_closed: :shared },
        optimistic_origins: { class: :side_table, fail_closed: :shared },
        environment: { class: :environment, fail_closed: :entry },
        discovery: { class: :environment, fail_closed: :entry }
      }.transform_values(&:freeze).freeze

      # Raises `ArgumentError` naming each of `fields` without a row and each row naming none of `fields`; returns nil
      # when there is neither.
      def self.check!(fields)
        missing = fields - ROWS.keys
        extra = ROWS.keys - fields
        return nil if missing.empty? && extra.empty?

        raise ArgumentError, "Scope::FieldPolicy: fields without a row: #{missing.inspect}; " \
                             "rows without a field: #{extra.inspect}"
      end
    end
  end
end
