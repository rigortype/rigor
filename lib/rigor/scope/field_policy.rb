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

      # ADR-138 G2 (#3779, slice R3): what each field does at a run point (`run_point`, the restore
      # `Scope#forget_guard_narrowings` makes where `Inference::GuardRebinding.may_rebind?` answers true: where
      # {Inference::RunPoint} reaches `:foreign`, or where its walk meets a write the subscriber counts) and at the
      # entry of a deferred body (`deferred_entry`, `MatchRebinding.block_entry` for a lambda or a block that runs
      # later), with the reason for both:
      #
      # - `keep` — the field is left as it is;
      # - `restore` — some of its entries take a weaker value: the union with a guard's pre-guard binding, or
      #   `Dynamic[top]`;
      # - `floor` — some of its entries take ADR-135 WD6's floor;
      # - `reset` — some of its entries are removed or unbound.
      #
      # The rows hold the behaviour of the day slice R3 landed; each behaviour slice of ADR-138 that changes one
      # amends its row.
      RUN_POINT_POLICIES = %i[keep restore floor reset].freeze

      ROWS = {
        locals: {
          class: :binding, fail_closed: :dynamic_top, run_point: :keep, deferred_entry: :restore,
          reason: "A run point restores no local; the local half of WD2 is slice R6. A deferred body reads a " \
                  "captured local its frame writes after the closure as `Dynamic[top]` " \
                  "(`DeferredCaptureWrites.entry`, WD3 item 2)."
        },
        ivars: {
          class: :binding, fail_closed: :dynamic_top, run_point: :restore, deferred_entry: :restore,
          reason: "`Scope#forget_guard_narrowings` restores an ivar a class guard narrowed to the union with its " \
                  "pre-guard binding, at a run point and at a deferred entry alike (#1446)."
        },
        cvars: {
          class: :binding, fail_closed: :dynamic_top, run_point: :keep, deferred_entry: :keep,
          reason: "No guard records a class variable, so neither restore reaches one."
        },
        globals: {
          class: :binding, fail_closed: :dynamic_top, run_point: :restore, deferred_entry: :reset,
          reason: "A run point restores a guard-narrowed global to the union with its pre-guard binding (#1429). A " \
                  "deferred entry does that too and unbinds the frame-local specials: `$!`, `$@` and `$?` " \
                  "(`FreshFrameBlocks.closure_entry`), `$_` (`LastLine.block_entry`) and the match globals " \
                  "(`MatchRebinding.block_entry`)."
        },
        fact_store: {
          class: :fact, fail_closed: :absent, run_point: :keep, deferred_entry: :reset,
          reason: "The run-point restore drops no fact. A deferred entry that widens a captured local " \
                  "(`DeferredCaptureWrites.entry`) rebinds it through `Scope#with_local`, which drops the facts " \
                  "whose target is that local."
        },
        indexed_narrowings: {
          class: :fact, fail_closed: :absent, run_point: :keep, deferred_entry: :reset,
          reason: "The run-point restore leaves them: indexed narrowings across a run point are ADR-138's stated " \
                  "limit. A deferred entry that widens a captured local (`DeferredCaptureWrites.entry`) rebinds it " \
                  "through `Scope#with_local`, which drops the local's entries."
        },
        method_chain_narrowings: {
          class: :fact, fail_closed: :absent, run_point: :keep, deferred_entry: :reset,
          reason: "The run-point restore leaves them: method-chain narrowings across a run point are ADR-138's " \
                  "stated limit. A deferred entry that widens a captured local (`DeferredCaptureWrites.entry`) " \
                  "rebinds it through `Scope#with_local`, which drops the local's entries."
        },
        constant_narrowings: {
          class: :fact, fail_closed: :absent, run_point: :restore, deferred_entry: :restore,
          reason: "`Scope#forget_guard_narrowings` restores a guard-narrowed constant to the union with its " \
                  "pre-guard binding (#1429)."
        },
        bot_guard_classes: {
          class: :fact, fail_closed: :absent, run_point: :keep, deferred_entry: :reset,
          reason: "The run-point restore leaves the classes a guard left `bot`, which the restored binding no longer " \
                  "reads. A deferred entry that widens a captured local (`DeferredCaptureWrites.entry`) rebinds it " \
                  "through `Scope#with_local`, which drops the local's entry."
        },
        struct_fold_safe_locals: {
          class: :fact, fail_closed: :absent, run_point: :keep, deferred_entry: :keep,
          reason: "A per-local proof the predicate does not read."
        },
        declaration_sourced: {
          class: :mark, fail_closed: :own_join, run_point: :keep, deferred_entry: :reset,
          reason: "The run-point restore keeps the mark: it withholds findings on the seed, and a restore does not " \
                  "reseed. A deferred entry that widens a captured local (`DeferredCaptureWrites.entry`) rebinds it " \
                  "through `Scope#with_local`, which drops the local's mark."
        },
        published_constant_sourced: {
          class: :mark, fail_closed: :own_join, run_point: :keep, deferred_entry: :reset,
          reason: "The run-point restore keeps the mark, as it keeps `declaration_sourced`. A deferred entry that " \
                  "widens a captured local (`DeferredCaptureWrites.entry`) rebinds it through `Scope#with_local`, " \
                  "which drops the local's mark."
        },
        repeated_or_writes: {
          class: :mark, fail_closed: :own_join, run_point: :keep, deferred_entry: :keep,
          reason: "A record of writes the evaluator has seen; no code at a run point retracts one."
        },
        optimistic_locals: {
          class: :mark, fail_closed: :own_join, run_point: :keep, deferred_entry: :reset,
          reason: "The run-point restore leaves ADR-101's mark. A deferred entry that widens a captured local " \
                  "(`DeferredCaptureWrites.entry`) rebinds it through `Scope#with_local`, which drops the local's " \
                  "mark."
        },
        optimistic_ivars: {
          class: :mark, fail_closed: :own_join, run_point: :keep, deferred_entry: :keep,
          reason: "ADR-101's mark is kept on a binding a restore leaves alone."
        },
        local_origins: {
          class: :mark, fail_closed: :own_join, run_point: :keep, deferred_entry: :reset,
          reason: "The run-point restore changes no local's origin. A deferred entry that widens a captured local " \
                  "(`DeferredCaptureWrites.entry`) rebinds it through `Scope#with_local`, which drops the local's " \
                  "origin."
        },
        ivar_origins: {
          class: :mark, fail_closed: :own_join, run_point: :keep, deferred_entry: :keep,
          reason: "Where an ivar's value came from; a restore changes no ivar's origin."
        },
        guard_records: {
          class: :mark, fail_closed: :own_join, run_point: :reset, deferred_entry: :reset,
          reason: "`Scope#forget_guard_narrowings` empties the records once it has restored each one, at a run point " \
                  "and at a deferred entry."
        },
        # A fact set that mostly intersects, but whose `:grown` member joins by union and floors the carrier
        # (`Scope#join_fact_sets`). Dropping the set would drop a floor, so it follows its own join, as the
        # declaration-sourced mark does.
        construction_facts: {
          class: :mark, fail_closed: :own_join, run_point: :keep, deferred_entry: :reset,
          reason: "ADR-135's grants and floors are asked at their own triggers (WD12), not at the run-point restore; " \
                  "WD2's `:local` records are slice R6. A deferred entry that widens a captured local " \
                  "(`DeferredCaptureWrites.entry`) rebinds it through `Scope#with_local`, which drops the local's " \
                  "facts."
        },
        # Narrowing rewrites `self_type` in flow (`Scope#with_self_type`). The entry's is sound because the entry
        # dominates every source of an edge inside one body and `self` never rebinds there.
        self_type: {
          class: :frame, fail_closed: :entry, run_point: :keep, deferred_entry: :keep,
          reason: "`self` does not rebind at a run point, and a block or lambda body keeps the enclosing `self`."
        },
        source_path: {
          class: :frame, fail_closed: :entry, run_point: :keep, deferred_entry: :keep,
          reason: "A property of the file."
        },
        lexical_nesting: {
          class: :frame, fail_closed: :entry, run_point: :keep, deferred_entry: :keep,
          reason: "A property of where the code is written."
        },
        singleton_class_body: {
          class: :frame, fail_closed: :entry, run_point: :keep, deferred_entry: :keep,
          reason: "A property of where the code is written."
        },
        opaque_block_self: {
          class: :frame, fail_closed: :entry, run_point: :keep, deferred_entry: :keep,
          reason: "Stamped at a block's entry by the call's own rule, not by a run point."
        },
        block_self_unknown: {
          class: :frame, fail_closed: :entry, run_point: :keep, deferred_entry: :keep,
          reason: "Stamped at a block's entry by the call's own rule, not by a run point."
        },
        match_frame: {
          class: :frame, fail_closed: :entry, run_point: :keep, deferred_entry: :keep,
          reason: "The frame body a block body still belongs to."
        },
        declared_refinements: {
          class: :frame, fail_closed: :entry, run_point: :keep, deferred_entry: :keep,
          reason: "Refinements are lexical; no code at a run point changes which are in effect."
        },
        dynamic_origins: {
          class: :side_table, fail_closed: :shared, run_point: :keep, deferred_entry: :keep,
          reason: "A per-node record shared by reference, not flow state."
        },
        void_origins: {
          class: :side_table, fail_closed: :shared, run_point: :keep, deferred_entry: :keep,
          reason: "A per-node record shared by reference, not flow state."
        },
        plugin_typed_calls: {
          class: :side_table, fail_closed: :shared, run_point: :keep, deferred_entry: :keep,
          reason: "A per-node record shared by reference, not flow state."
        },
        optimistic_origins: {
          class: :side_table, fail_closed: :shared, run_point: :keep, deferred_entry: :keep,
          reason: "A per-node record shared by reference, not flow state."
        },
        environment: {
          class: :environment, fail_closed: :entry, run_point: :keep, deferred_entry: :keep,
          reason: "The run's environment, fixed for the run."
        },
        discovery: {
          class: :environment, fail_closed: :entry, run_point: :keep, deferred_entry: :keep,
          reason: "The run's discovery tables, fixed for the run."
        }
      }.transform_values(&:freeze).freeze

      IVARS = ROWS.keys.map { |field| :"@#{field}" }.freeze
      private_constant :IVARS

      # Whether two scopes hold the same state in every field, the ones `Scope#==` leaves out included: what typing a
      # node from either answers is then the same.
      def self.same_state?(left, right)
        IVARS.all? do |name|
          mine = left.instance_variable_get(name)
          other = right.instance_variable_get(name)
          mine.equal?(other) || mine == other
        end
      end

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
