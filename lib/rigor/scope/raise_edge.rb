# frozen_string_literal: true

require_relative "field_policy"
require_relative "../inference/dynamic_origin"

module Rigor
  # ADR-139 R2 (#3789) — the scope a raise edge enters its clause with, folded over the edge's raise sources
  # ({Inference::RaiseSources::Collector}) one `Scope` field at a time, by the field's {FieldPolicy} class:
  #
  # - a `binding` every source holds as the identical object keeps it; any other name reads `Dynamic[top]`, one only
  #   some of the sources bind included;
  # - a `fact` every source holds stays. A slot narrowing, a method-chain fact or a guard's narrowing of a constant
  #   that some source does not hold identically reads `Dynamic[top]`: removing it would hand the read back to the
  #   declared type, and a declared `V?` reports a `nil` no one stored. Only a fact this scope holds is floored; none
  #   is created. A fact of a kind with no type of its own (a `FactStore` fact, a `bot` guard's classes, a
  #   struct-fold mark) that fails is absent;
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
    # locals and the instance variables the retry widening gave it.
    # Its marks fold as any clause's do; no program is known whose answer depends on that.
    #
    # `written` is what the code the clause runs after writes by syntax ({Inference::UnshownWrites}). A name of it that
    # no source moved floors too: the evaluator may not have entered the write.
    #
    # `keep_mutated` keeps the binding of a variable that code moved without writing it, where this scope holds it as a
    # collection whose contents say nothing of what it holds ({#open_contents_class}).
    def at_raise_edge(sources, retried: false, keep_mutated: false, written: sources.written)
      floored = RAISE_EDGE_BINDINGS.reduce(fold_raise_marks(sources)) do |scope, field|
        moved = sources.moved_names(field)
        scope = scope.floor_unshown_bindings(field, written, moved)
        next scope if retried && RETRY_EDGE_BINDINGS.include?(field)

        moved.reduce(scope) do |acc, name|
          next acc if keep_mutated && acc.only_mutated?(field, name, sources, written)

          acc.floor_raised_binding(field, name)
        end
      end
      floored.at_raise_edge_facts(sources, written)
    end

    # The fact half of {#at_raise_edge}: this scope with each fact some source does not hold absent, and its bindings
    # and marks as they are. A reader of the index off the check path records the clause under it (parameter inference,
    # `type-of`).
    def at_raise_edge_facts(sources, written = sources.written)
      kept = keep_raised_constants(sources, written)
      kept = kept.keep_raised_indexed(sources, written).keep_raised_chains(sources, written)
      kept.keep_raised_sets(sources)
    end

    protected

    # This scope with `name` of the binding table `field` reading `Dynamic[top]`: the value is withheld, because a
    # write the edge cannot place may have ended it.
    def floor_raised_binding(field, name)
      floor = raise_floor
      case field
      when :locals then with_local(name, floor)
      when :ivars then with_ivar(name, floor).without_ivar_guard(name)
      when :cvars then with_cvar(name, floor)
      when :globals then with_global(name, floor)
      else raise ArgumentError, "no raise-edge floor for the binding table #{field.inspect}"
      end
    end

    # This scope with each name of `written` that it binds in the table `field` and no source moved reading
    # `Dynamic[top]`. An instance, class or global variable bound to a literal shape that `written` mutates goes with
    # them: a store some source shows would have widened the shape. {Inference::ClauseContentFloor} has already taken
    # what a local's object holds.
    def floor_unshown_bindings(field, written, moved)
      Inference::RaiseSources.binding_table(self, field).reduce(self) do |acc, (name, type)|
        next acc if moved.include?(name) || Type::Combinator.untyped?(type)
        next acc unless written.name?(name) { admits_falsey?(type) } ||
                        (field != :locals && written.mutated?(name) &&
                         Inference::AliasMutationFloor.literal_shape?(type))

        acc.floor_raised_binding(field, name)
      end
    end

    # Whether `written` does not hold `name`, this scope binds it to a carrier with open contents, and every source
    # that sees it binds an object of the same class: the code only mutated it, and this scope's answer covers what
    # each mutation left. A guard's narrowing or a call moves a binding without a write too, but one that took a `nil`
    # or another class away shows it at the source before, and one that brought it in at the source after.
    def only_mutated?(field, name, sources, written)
      return false if written.names.include?(name)

      carrier = one_class(Inference::RaiseSources.binding_table(self, field)[name]) { |type| open_contents_class(type) }
      return false if carrier.nil?

      kind = Inference::RaiseSources::BINDING_KINDS.fetch(field)
      sources.every? do |source, view|
        held = Inference::RaiseSources.binding_table(source, field)[name]
        sources.silent?(kind, name, source, view) ||
          one_class(held) { |type| Inference::UnknownStoreWidening.carrier_class(type) } == carrier
      end
    end

    # The one class the block answers for `type`, or for each member of a union, nil where they differ.
    def one_class(type, &)
      classes = Inference::ContentJoin.union_members(type).map(&).uniq
      classes.first if classes.size == 1
    end

    # The class of `type` where it is an `Array` or `Hash` each of whose type arguments holds a `Dynamic`, or a plain
    # `String`: a read of its contents answers nothing a mutation can make stale. Nil for any other type, a literal, a
    # shape and a refinement included.
    def open_contents_class(type)
      return nil unless type.is_a?(Type::Nominal)
      return type.class_name if type.class_name == "String"
      return nil unless %w[Array Hash].include?(type.class_name) && !type.type_args.empty?

      open = type.type_args.all? { |arg| Inference::ContentJoin.union_members(arg).any?(Type::Dynamic) }
      open ? type.class_name : nil
    end

    # A constant has no binding, so its fact is the guard's record as well as the type: a source that only narrowed the
    # constant further holds the entry's record still, and nothing has rebound the constant since that guard. A
    # narrowing that fails reads `Dynamic[top]`, as a slot narrowing does.
    def keep_raised_constants(sources, written)
      floor = raise_floor
      @constant_narrowings.reduce(self) do |acc, (key, type)|
        next acc if type == floor

        record = @guard_records[[:constant, key]]
        held = !written.constants.include?(key.split("::").last) && sources.every? do |source, _view|
          source.constant_narrowings[key].equal?(type) ||
            (record && source.guard_records[[:constant, key]].equal?(record))
        end
        held ? acc : acc.floor_raised_constant(key)
      end
    end

    # This scope with the constant reference `key` reading `Dynamic[top]` under no guard record: there is no earlier
    # binding a later call could restore it to.
    def floor_raised_constant(key)
      rebuild(constant_narrowings: @constant_narrowings.merge(key => raise_floor).freeze,
              guard_records: @guard_records.except([:constant, key]).freeze)
    end

    # A slot narrowing some source does not hold identically reads the floor issue #4094 defines, as a narrowing a
    # call may have made stale does ({Inference::SlotNarrowingEscape}), whether or not that source holds one for the
    # slot.
    def keep_raised_indexed(sources, written)
      floor = Inference::SlotNarrowingEscape.floor
      @indexed_narrowings.reduce(self) do |acc, (key, type)|
        next acc if type == floor
        next acc if !written.slot?(key.receiver_name, key.key) { admits_falsey?(type) } &&
                    sources.fact_identical?(key, type, :indexed) { |source| source.indexed_narrowings[key] }

        acc.with_indexed_narrowing(key.receiver_kind, key.receiver_name, key.key, floor)
      end
    end

    # A method-chain fact likewise: a fact of `Dynamic[top]` on the same chain.
    def keep_raised_chains(sources, written)
      floor = raise_floor
      @method_chain_narrowings.reduce(self) do |acc, (key, type)|
        next acc if type == floor
        next acc if !written.chain?(key.receiver_name, key.method_name) { admits_falsey?(type) } &&
                    sources.fact_identical?(key, type, :chain) { |source| source.method_chain_narrowings[key] }

        acc.with_method_chain_narrowing(key.receiver_kind, key.receiver_name, key.method_name, floor)
      end
    end

    # Whether a `||=` over a value of `type` may store.
    def admits_falsey?(type) = !Inference::Narrowing.narrow_falsey(type).is_a?(Type::Bot)

    # The value a binding or a chain fact this edge cannot place reads.
    def raise_floor = Inference::DynamicOrigin.untyped(Inference::DynamicOrigin::WITHHELD_MUTATION_FLOOR)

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
