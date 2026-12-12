# frozen_string_literal: true

require_relative "field_policy"
require_relative "../inference/dynamic_origin"
require_relative "../inference/unknown_store_widening"

module Rigor
  # ADR-139 R2 (#3789) — the scope a raise edge enters its clause with, folded over the edge's raise sources
  # ({Inference::RaiseSources::Collector}) one `Scope` field at a time, by the field's {FieldPolicy} class:
  #
  # - a `binding` every source holds as the identical object keeps it; any other name reads `Dynamic[top]`, one only
  #   some of the sources bind included;
  # - a `fact` every source holds stays; any other is absent;
  # - a `mark` follows its own rule in {Scope#join}, over the sources, and goes with a binding that floors;
  # - a `frame`, `side_table` or `environment` field is the entry's.
  #
  # Bindings are not joined: the sources over-approximate the points the body raises from, so a union would hold a
  # value no raise carries, and report it (#1397). The tables are persistent, so a source that moved nothing is an
  # `equal?` per field.
  class Scope
    RAISE_EDGE_BINDINGS = FieldPolicy::ROWS.filter_map { |field, row| field if row.fetch(:class) == :binding }.freeze
    # The tables the retry widening carries into a retried body and its clauses (ADR-139 E6).
    RETRY_EDGE_BINDINGS = %i[locals ivars].freeze
    private_constant :RAISE_EDGE_BINDINGS, :RETRY_EDGE_BINDINGS

    # The entry of a clause reached by raising from any of `sources`, from this scope: the one the body was entered
    # with, less what its own entry rules forget. A `retried` clause, one of a `begin` a `retry` targets, keeps the
    # locals, the instance variables and the marks the retry widening gave it.
    def at_raise_edge(sources, retried: false)
      marked = retried ? self : fold_raise_marks(sources)
      bindings = retried ? RAISE_EDGE_BINDINGS - RETRY_EDGE_BINDINGS : RAISE_EDGE_BINDINGS
      floored = bindings.reduce(marked) do |scope, field|
        sources.moved_names(field).reduce(scope) do |acc, name|
          field == :globals && frame_special?(name) ? acc : acc.floor_raised_binding(field, name)
        end
      end
      floored.at_raise_edge_facts(sources)
    end

    # The entry a reader of the index off the check path records the clause under (parameter inference, `type-of`): the
    # fact half, with what the body may have stored in each local it moved. Such a reader takes the binding as the value
    # the clause hands on, so a literal shape the body mutated must not reach it. A `retried` clause keeps its locals as
    # the retry widening gave them.
    def at_raise_edge_unwithheld(sources, retried: false)
      facts = at_raise_edge_facts(sources)
      return facts if retried

      sources.moved_names(:locals).reduce(facts) do |acc, name|
        type = acc.local(name)
        next acc unless type && Inference::UnknownStoreWidening.callee_floorable?(type)

        acc.with_mutated_local(name, Inference::UnknownStoreWidening.callee_block_floor(type))
      end
    end

    protected

    # This scope with `name` of the binding table `field` reading `Dynamic[top]`: the value is withheld, because a
    # write the edge cannot place may have ended it.
    def floor_raised_binding(field, name)
      floor = Inference::DynamicOrigin.untyped(Inference::DynamicOrigin::WITHHELD_MUTATION_FLOOR)
      case field
      when :locals then with_local(name, floor)
      when :ivars then with_ivar(name, floor).without_ivar_guard(name)
      when :cvars then with_cvar(name, floor)
      when :globals then with_global(name, floor)
      else raise ArgumentError, "no raise-edge floor for the binding table #{field.inspect}"
      end
    end

    # The fact half of {#at_raise_edge}: this scope with each fact some source does not hold absent, and its bindings
    # and marks as they are.
    def at_raise_edge_facts(sources)
      kept = keep_raised_constants(sources)
      kept = kept.keep_raised_indexed(sources).keep_raised_chains(sources)
      kept.keep_raised_sets(sources)
    end

    # A constant has no binding, so its fact is the guard's record as well as the type: a source that only narrowed the
    # constant further holds the entry's record still, and nothing has rebound the constant since that guard.
    def keep_raised_constants(sources)
      @constant_narrowings.reduce(self) do |acc, (key, type)|
        record = @guard_records[[:constant, key]]
        held = sources.every? do |source, _view|
          source.constant_narrowings[key].equal?(type) ||
            (record && source.guard_records[[:constant, key]].equal?(record))
        end
        held ? acc : acc.without_constant_narrowing(key)
      end
    end

    def keep_raised_indexed(sources)
      @indexed_narrowings.reduce(self) do |acc, (key, type)|
        next acc if sources.fact_identical?(key, type, :indexed) { |source| source.indexed_narrowings[key] }

        acc.without_indexed_narrowing(key.receiver_kind, key.receiver_name, key.key)
      end
    end

    def keep_raised_chains(sources)
      @method_chain_narrowings.reduce(self) do |acc, (key, type)|
        next acc if sources.fact_identical?(key, type, :chain) { |source| source.method_chain_narrowings[key] }

        acc.without_method_chain_narrowing(key.receiver_kind, key.receiver_name, key.method_name)
      end
    end

    # The three fact sets with no type of their own.
    def keep_raised_sets(sources)
      facts = fact_store.facts.select { |fact| raised_fact_held?(fact, sources) }
      guards = @bot_guard_classes.select { |ref, names| raised_guard_held?(ref, names, sources) }
      safe = sources.fold(@struct_fold_safe_locals) do |acc, source, _view|
        source.struct_fold_safe_locals.equal?(acc) ? acc : acc & source.struct_fold_safe_locals
      end
      return self if facts.size == fact_store.facts.size && guards.size == @bot_guard_classes.size &&
                     safe.size == @struct_fold_safe_locals.size

      rebuild(fact_store: Analysis::FactStore.new(facts: facts), bot_guard_classes: guards.freeze,
              struct_fold_safe_locals: safe.freeze)
    end

    def raised_fact_held?(fact, sources)
      sources.every? do |source, view|
        source.fact_store.equal?(fact_store) || source.fact_store.facts.include?(fact) ||
          Array(fact.target).any? { |target| sources.silent?(target.kind, target.name, source, view) }
      end
    end

    def raised_guard_held?(ref, names, sources)
      sources.every? do |source, view|
        source.bot_guard_classes[ref] == names || sources.silent?(*ref, source, view)
      end
    end

    # The marks of this scope joined with each source's, by the rules {#join} gives them.
    def fold_raise_marks(sources)
      sources.fold(self) do |acc, source, view|
        next acc if acc.same_raise_marks?(source)

        acc.join_raise_marks(view ? source.hiding_raise_marks(acc, sources, view) : source)
      end
    end

    def same_raise_marks?(other)
      @declaration_sourced.equal?(other.declaration_sourced) &&
        @published_constant_sourced.equal?(other.published_constant_sourced) &&
        @repeated_or_writes.equal?(other.repeated_or_writes) &&
        @optimistic_locals.equal?(other.optimistic_locals) && @optimistic_ivars.equal?(other.optimistic_ivars) &&
        @local_origins.equal?(other.local_origins) && @ivar_origins.equal?(other.ivar_origins) &&
        @guard_records.equal?(other.guard_records) && @construction_facts.equal?(other.construction_facts)
    end

    def join_raise_marks(other)
      rebuild(
        join_construction_facts(@construction_facts, other.construction_facts),
        declaration_sourced: join_declaration_sourced(other),
        published_constant_sourced: join_published_constant_sourced(other),
        repeated_or_writes: join_repeated_or_writes(other),
        optimistic_locals: join_optimistic_marks(@optimistic_locals, other.optimistic_locals),
        optimistic_ivars: join_optimistic_marks(@optimistic_ivars, other.optimistic_ivars),
        local_origins: join_origins(@local_origins, other.local_origins),
        ivar_origins: join_origins(@ivar_origins, other.ivar_origins),
        guard_records: join_guard_records(other, { global: @globals, ivar: @ivars, constant: @constant_narrowings })
      )
    end

    # This source's marks with those on a name its block says nothing of ({Inference::RaiseSources::Collector#silent?})
    # replaced by `acc`'s, so the block's own `x` neither marks nor clears the outer one.
    def hiding_raise_marks(acc, sources, view)
      silent = ->(kind, name) { sources.silent?(kind, name, self, view) }
      rebuild(
        hide_named(:local, @construction_facts, acc.construction_facts, silent),
        declaration_sourced: hide_refs(@declaration_sourced, acc.declaration_sourced, silent),
        published_constant_sourced: hide_refs(@published_constant_sourced, acc.published_constant_sourced, silent),
        optimistic_locals: hide_named(:local, @optimistic_locals, acc.optimistic_locals, silent),
        optimistic_ivars: hide_named(:ivar, @optimistic_ivars, acc.optimistic_ivars, silent),
        local_origins: hide_named(:local, @local_origins, acc.local_origins, silent),
        ivar_origins: hide_named(:ivar, @ivar_origins, acc.ivar_origins, silent)
      )
    end

    private

    # Whether the global `name` is one Ruby keeps per frame or thread (`$~` and its readers, `$_`, `$!`, `$@`, `$?`).
    # `Inference::ErrorInfo`, `LastStatus` and `LastLine` answer those at a clause's entry, not its raise sources.
    def frame_special?(name)
      name == LAST_LINE || ERROR_INFO_GLOBALS.include?(name) || LAST_STATUS_GLOBALS.include?(name) ||
        MATCH_DATA_GLOBAL_NAME.match?(name.name)
    end

    def hide_refs(mine, theirs, silent)
      (mine.reject { |ref| silent.call(mark_kind(ref[0]), ref[1]) } |
        theirs.select { |ref| silent.call(mark_kind(ref[0]), ref[1]) }).to_set
    end

    def hide_named(kind, mine, theirs, silent)
      mine.reject { |name, _| silent.call(kind, name) }.merge(theirs.select { |name, _| silent.call(kind, name) })
    end

    # The variable kind a declaration-sourced ref's own kind marks: `:ivar` and `:global` are their own, and every
    # other (`:local`, `:inferred_param`, `:global_copy`, `:popped_element`, …) marks a local.
    def mark_kind(kind) = %i[ivar cvar global].include?(kind) ? kind : :local
  end
end
