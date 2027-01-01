# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "../source/node_children"
require_relative "content_join"
require_relative "hash_lookup_mutation"
require_relative "mutation_rejoin"
require_relative "deep_erasure"
require_relative "receiver_alias"
require_relative "refinement_mutation"
# `RemoverNarrowing` is loaded with the engine (`scope.rb`), not here: the engine-free value layer requires this file
# and must not pull in the remover narrowing and its holder scan (`spec/rigor/cli/effects_cache_probe_spec.rb`).
require_relative "rewrite_mutation"
require_relative "set_mutation"
require_relative "string_mutation"
require_relative "../effects/object_effects"

module Rigor
  module Inference
    # Issue #3553 — the floors build through {DynamicOrigin}, registered here rather than required: the effects
    # catalogue loads this file as vocabulary on the warm engine-free path (ADR-104), where no floor runs and
    # `dynamic_origin.rb` must stay unloaded. A standalone load that runs a floor loads it on first use; the engine
    # has already required it (`lib/rigor.rb`), so the registration is a no-op there.
    autoload :DynamicOrigin, File.expand_path("dynamic_origin", __dir__)

    # Widens a local- or instance-variable binding after a call whose receiver is that variable
    # AND whose method is a known in-place mutator.
    #
    # Closes the **G1 / G2** flow-folding gaps documented at
    # `docs/notes/20260521-mastodon-cluster4-flow-folding-triage.md`. The user-visible
    # symptom they shared was a spurious `flow.always-truthy-condition` on a `arr.size == N` /
    # `arr.empty?` / `@arr.empty?` check that follows a loop body or sibling method that mutates
    # `arr` / `@arr` in place.
    #
    # **The mechanism.** When source like
    #
    #     arms = [first]                     # arms : Tuple[T]  (size=1)
    #     while peek_pipe?
    #       arms << next_arm                 # mutator call on a local
    #     end
    #     return arms.first if arms.size == 1
    #
    # runs through inference today, the literal `[first]` writes `arms` as `Tuple[T]`. The shape
    # carrier's `size` folds to `Constant[1]`. The body's `arms << next_arm` returns a type for
    # the call expression but does NOT rebind `arms`, so after the loop `arms` still carries the
    # `Tuple[T]` binding — `arms.size == 1` constant-folds to `true` and the user sees a false
    # `flow.always-truthy-condition`.
    #
    # The narrowest correct fix is to **widen the receiver binding at the mutator call site**:
    # replace `arms`'s binding with `Nominal[Array, [union(elements)]]` so the carrier no longer
    # carries the literal arity. Inside a loop body, the post-call body scope then joins with the
    # pre-loop scope through `join_with_nil_injection` → `Scope#join` (which unions per name); the
    # resulting union loses size precision, so the `arms.size` fold returns `Integer` (not
    # `Constant[1]`) and the diagnostic correctly stays silent.
    #
    # The widening is **always type-safe**: it never introduces a new fact, only forgets a
    # literal-shape fact that is no longer justified once mutation occurred. It costs only the
    # precise arity / pair-set the shape carrier was tracking; the underlying nominal stays exact
    # (`Array` / `Hash`) and element types stay as a union of what was there.
    #
    # **Scope.** This slice addresses:
    #
    # - `arr.<mutator>(...)` where `arr` is a local variable.
    # - `@arr.<mutator>(...)` where `@arr` is an instance variable.
    # - `@@arr.<mutator>(...)` / `$arr.<mutator>(...)` where the receiver is a class variable or global, and
    #   `it.<mutator>(...)` on the Ruby 3.4 `it` parameter ({ReceiverAlias.mutated_reads}).
    # - a receiver that *selects* among such variables rather than naming one —
    #   `(kind == :required ? required : optional)[key] = info`, an `if`/`else`, `||` / `&&`. Every
    #   variable the expression can evaluate to is a possible mutation target, so every one widens
    #   (issue #277). See {ReceiverAlias}.
    #
    # Out of scope (left for a separate cycle):
    #
    # - **`retry` flow edge** (e.g. `tries += 1; retry`). The `tries` rebind across `retry` is a
    #   flow-edge issue, not a call-site mutation issue.
    # - **Intervening method call invalidates the ivar binding** (e.g. `if @performed;
    #   perform!; if @performed`). The intra-procedural call effect on ivars is a separate
    #   mutation-effect feature.
    # - **Read-before-write nil** (e.g. `unless @warning_issued; ...; @warning_issued = true`).
    #   Requires tracking the first-write position; flow-sensitive but orthogonal.
    # - **Local-variable mutation inside a block body** (e.g. `arr = []; xs.each { |x| arr <<
    #   x }`) — landed as ADR-56 slice A (`widen_after_block`). **Ivar mutations inside a block
    #   ARE also handled** (ivars live in the method-body scope, not the block-local scope).
    #
    # The remaining three items above are demand-gated; see ADR-56.
    # rubocop:disable-next Metrics/ModuleLength
    module MutationWidening
      # Issue #3553 — the cause every `Dynamic[top]` this floor builds records: a member withheld by rule
      # ({DynamicOrigin::WITHHELD_MUTATION_FLOOR}), spelled as the literal so loading this file does not load
      # `dynamic_origin.rb`: see the `autoload` above.
      FLOOR = :withheld_mutation_floor

      # Array mutators that change either the size or the element set of a literal-shape carrier
      # (Tuple). Receiver-mutating methods only — non-mutating siblings (`map` vs `map!`,
      # `select` vs `select!`) stay precise.
      #
      # `<<` and `[]=` are the dominant survey cases; the bang variants and the size-mutators
      # cover the rest of the Mastodon cluster-4 G1 catalogue.
      ARRAY_MUTATORS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:array_mutators))

      # Hash mutators that invalidate a `HashShape` carrier. Same principle as `ARRAY_MUTATORS`:
      # only the receiver-mutating methods are listed. A name both classes define is listed in
      # both tables — being in `ARRAY_MUTATORS` does not put it here, and `shift`'s absence let
      # `k = { a: 1 }; k.shift` keep the literal shape of a hash that is empty at runtime.
      HASH_MUTATORS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:hash_shape_mutators))

      # Every method name {#widen_for_mutator} responds to — the one set a body scan asks "could an
      # in-place call on this name change its binding?" against (issue #587: the block-return
      # threading gate). Derived from the tables rather than spelled out, so the scan and the
      # widening it predicts cannot drift apart. The Set-only names ({SetMutation::MUTATORS}) stay out: the scans read
      # a name without its receiver, and `merge` on a Hash returns a new Hash (issue #2294).
      SHAPE_MUTATORS = (ARRAY_MUTATORS | HASH_MUTATORS | HashLookupMutation::MUTATORS | StringMutation::MUTATORS).freeze

      # Methods that return the receiver (or a shallow copy) and cannot mutate it. They must not
      # trigger widening or any other receiver-fact invalidation. The list is intentionally
      # narrow — only methods whose purity is unconditional and whose return value is the
      # receiver itself (or a copy that leaves the original untouched).
      PURE_SELF_RETURNERS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_list(:pure_self_returners))

      module_function

      # True when `method_name` is a pure self-returner that must
      # not invalidate the receiver's facts.
      def pure_self_returner?(method_name) = PURE_SELF_RETURNERS.include?(method_name)

      NO_ARG_TYPES = [].freeze

      # Returns a scope with the call's receiver widened, for every variable the receiver expression
      # can evaluate to ({ReceiverAlias.candidates}) whose current binding is a literal-shape carrier
      # (`Tuple` / `HashShape`) or an empty-witness refinement (`non-empty-array` /
      # `non-empty-hash`) AND whose call name is a known in-place mutator for that shape.
      # Returns `current_scope` unchanged otherwise.
      #
      # `arg_types` carries the mutator call's argument types, already typed by the caller in the
      # scope the arguments are evaluated in. They are what the widened carrier JOINS its added
      # content evidence from (issue #560); an empty list means "no evidence", which reproduces the
      # pre-join behaviour exactly.
      # `rewritten_element` is the element a typed element rewriter stores ({RewriteMutation.typed}), or `nil`.
      def widen_after_call(call_node:, current_scope:, arg_types: NO_ARG_TYPES, rewritten_element: nil)
        return current_scope if pure_self_returner?(call_node.name)

        if RemoverNarrowing.candidate?(call_node)
          narrowed = narrow_remover_receiver(call_node, current_scope, arg_types)
          return narrowed if narrowed
        end

        widen_receiver_aliases(call_node.receiver, call_node.name, current_scope, arg_types:, rewritten_element:,
                                                                                  removes_nil: removes_nil?(call_node))
      end

      # Issue #2608 — a remover that narrows its receiver by what it removes ({RemoverNarrowing}): the receiver's
      # binding widens as any mutator's does, then loses what the call provably took out. This answers before the
      # #2555 remover floor, so a synthesised carrier a store grew keeps its precise reading (`parts << maybe_nil;
      # parts.compact!` reads `Array[String]`). `nil` when the call narrows nothing; the caller then takes the
      # ordinary path, the floor included.
      def narrow_remover_receiver(call_node, scope, arg_types)
        read = call_node.receiver
        getter, builder = ALIAS_ACCESSORS[read.class]
        name = ReceiverAlias.read_name(read)
        current = scope.public_send(getter, name)
        return nil if RemoverNarrowing.end_remover?(call_node) && !RemoverNarrowing.takes_last_nil?(current, call_node)
        return nil if current.nil? || remover_receiver_held?(call_node, scope, name, current)
        return nil unless RemoverNarrowing.core_remover?(current, call_node, scope)

        narrowed = RemoverNarrowing.narrow_shape(current, call_node)
        if narrowed.nil?
          synthesised = synthesised_binding?(scope, getter, name)
          base = widen_for_mutator(current, call_node.name, arg_types:, synthesised:)
          gradual = RemoverNarrowing.nil_remover?(call_node) && !RemoverHolderScan::NilRemoval.owned?(scope, name)
          narrowed = RemoverNarrowing.narrow(base || current, call_node, scope, gradual:)
        end
        return nil if narrowed.nil?
        return scope if narrowed == current

        rebound = MutationRejoin.rebind(scope, builder, name, narrowed, pre_state: current, kind: getter)
        RemoverNarrowing.nil_remover?(call_node) ? rebound.with_construction_fact(name, :nil_removed) : rebound
      end

      def remover_receiver_held?(call_node, scope, name, current)
        return RemoverHolderScan.unsafe_receiver?(scope, name) unless RemoverNarrowing.nil_remover?(call_node)

        RemoverHolderScan::NilRemoval.held?(scope, name, current)
      end

      # Issue #2555 — the removers that may take a `nil` out, which is every one but a `delete` / `delete?` given a
      # non-nil literal: false positives outrank, so a positional remover (`pop`, `shift`, `slice!`, `delete_at`),
      # `subtract` (whose argument may hold `nil`) and a `delete` of an unknown value count. `Hash#delete` removes by
      # key, so whatever value the key held may go ({.floor_grown_carrier} reads the receiver for it).
      NIL_REMOVERS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:nil_removers))
      # The removers that take out what equals their argument (`delete`, `delete?`): a `nil` only when the argument
      # may be one.
      ARGUMENT_REMOVERS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:argument_removers))
      NON_NIL_LITERALS = [
        Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode, Prism::ImaginaryNode, Prism::StringNode,
        Prism::SymbolNode, Prism::TrueNode, Prism::FalseNode
      ].freeze
      private_constant :NON_NIL_LITERALS

      def removes_nil?(call_node)
        return true if NIL_REMOVERS.include?(call_node.name)
        return false unless ARGUMENT_REMOVERS.include?(call_node.name)

        argument = call_node.arguments&.arguments&.first
        NON_NIL_LITERALS.none? { |klass| argument.is_a?(klass) }
      end

      # True when `receiver` names at least one variable whose CURRENT binding is a literal-shape
      # carrier — the only pre-state {#widen_for_mutator} joins into. Callers use it to skip typing a
      # mutator's arguments when nothing will consume them, and `Scope#type_of` memoizes nothing.
      def joinable_receiver?(receiver, scope)
        return false if receiver.nil?

        ReceiverAlias.mutated_reads(receiver).any? do |read|
          getter, = ALIAS_ACCESSORS[read.class]
          next false if getter.nil?

          name = ReceiverAlias.read_name(read)
          nil_removed?(scope, getter, name) ||
            shape_carrier?(scope.public_send(getter, name), synthesised: synthesised_binding?(scope, getter, name))
        end
      end

      # Issue #2555 L3 — whether the binding `getter` / `name` reads carries the `:synthesised` construction fact
      # ({Scope#construction_fact?}). Only a local can: an instance, class or global variable never carries one.
      def synthesised_binding?(scope, getter, name)
        getter == :local && scope.construction_fact?(name)
      end

      # Issue #4185 — whether a remover took the `nil` out of what the local `name` holds, so the element type is no
      # declaration's claim and a stored `nil` joins it again ({RemoverNarrowing::StoredNil}).
      def nil_removed?(scope, getter, name) = getter == :local && scope.construction_fact?(name, :nil_removed)

      # A union carrying a shape member is joinable too (issue #645): {#widen_union} widens that
      # member through the same join, so the arguments the caller would skip are the evidence it
      # needs.
      # A `Constant[String]` counts too since issue #617 residue (4): the gate exists to skip typing arguments
      # nothing will consume, and this carrier IS consumed now — `buf << x` on a `+"ab"` rewrites the binding.
      # An empty-witness `Difference` counts too (issue #936): the `non-empty-array[T]` arm joins the
      # mutator's added element now, so its arguments are evidence this seam consumes rather than
      # arguments nothing will read.
      # A precise `Hash` counts too when its binding carries the `:synthesised` construction fact (issue #2555): the
      # re-join grows it from these arguments.
      # An intersection counts when a member does: `non-empty-lowercase-string`'s witness half reads `tr!`'s
      # replacement ({#widen_string_intersection}).
      def shape_carrier?(type, synthesised: false)
        case type
        when Type::Tuple, Type::HashShape then true
        when Type::Constant then StringMutation.constant?(type) || SetMutation.constant?(type)
        # A re-openable nominal counts since issue #580: skipping it made the one-way door
        # self-fulfilling, since the arm never saw the arg types it grows from.
        # A precise `Array[E]` / `Set[E]` counts since issue #2361, which re-grows it from these arguments.
        when Type::Nominal
          MutationRejoin.regrowable_carrier?(type) || MutationRejoin.precise_array?(type) ||
            SetMutation.regrowable?(type) || (synthesised && MutationRejoin.synthesised_carrier?(type))
        when Type::Difference then type.removes_empty_witness?
        when Type::Union, Type::Intersection then type.members.any? { |m| shape_carrier?(m, synthesised:) }
        else false
        end
      end

      # Widens every variable `receiver` can evaluate to ({ReceiverAlias.mutated_reads}), against `method_name`'s
      # mutator table.
      def widen_receiver_aliases(receiver, method_name, current_scope, arg_types: NO_ARG_TYPES, rewritten_element: nil,
                                 removes_nil: false)
        return current_scope if receiver.nil?

        ReceiverAlias.mutated_reads(receiver).reduce(current_scope) do |acc, read|
          widen_alias_read(method_name, read, acc, arg_types:, rewritten_element:, removes_nil:)
        end
      end

      # Propagate block-body mutations of outer-scope variables back into `outer_scope`. Block
      # bodies live in a child scope; mutations the block body performs on captured outer
      # LOCALS are otherwise invisible to the post-call outer scope (ivars are handled correctly
      # already because they live in the method-body scope, not the block-local scope).
      #
      # Walks the block AST for `<receiver>.<method>(...)` calls, resolves the receiver expression
      # to the variables it can evaluate to ({ReceiverAlias.candidates}), and widens each one
      # against the outer scope. A `LocalVariableReadNode` with `depth == 0` is skipped — Prism's
      # `depth` counts scope hops outward, so `0` means a block-local, not a capture; an
      # `InstanceVariableReadNode` is always method-scope and always applies. The widening is
      # always safe — it can only LOSE precision — so blindly propagating is sound regardless of
      # whether the block actually runs.
      #
      # Recurses into every nested node, blocks included, so chained / nested forms (`arr << f(x); arr <<
      # g(y)`, `arr.push(x) if cond`) are all caught.
      def widen_after_block(call_node:, outer_scope:)
        block = call_node.block
        return widen_after_symbol_proc(call_node, outer_scope) if DeepErasure.symbol_proc_mutation?(block)
        return outer_scope unless block.is_a?(Prism::BlockNode)

        body = block.body
        return outer_scope if body.nil?

        scope = walk_for_outer_mutations(body, outer_scope)
        names = DeepErasure.parameter_names(block.parameters)
        DeepErasure.widen_element_aliases(call_node.receiver, block.body, names, scope)
      end

      # `a.each(&:strip!)` mutates every element `a` hands the block ({DeepErasure.widen_symbol_proc}). Issue #3340 —
      # and where the receiver is a literal Array (`[xs, ys].each(&:clear)`), each element that is a variable read is
      # itself the object the mutator runs on, so it widens as the direct call `xs.clear` widens it.
      def widen_after_symbol_proc(call_node, outer_scope)
        scope = DeepErasure.widen_symbol_proc(call_node, outer_scope)
        receiver = call_node.receiver
        return scope unless receiver.is_a?(Prism::ArrayNode)

        method_name = call_node.block.expression.unescaped.to_sym
        receiver.elements.reduce(scope) { |acc, element| widen_receiver_aliases(element, method_name, acc) }
      end

      def walk_for_outer_mutations(node, scope)
        return scope if node.nil?

        scope = widen_for_outer_receiver(node, scope) if node.is_a?(Prism::CallNode)

        # Descend into every child, including nested blocks. The `LocalVariableReadNode#depth`
        # check inside `widen_for_outer_receiver` keeps nested-block-locals from being widened
        # in the outer scope — only references with `depth >= 1` (true captures of the outer
        # scope's locals) trigger widening, so descending into nested blocks is safe and
        # necessary for the hkt_registry-shape case (an outer collection mutated inside an
        # iterator block whose body is itself inside another block).
        node.rigor_each_child do |child|
          scope = walk_for_outer_mutations(child, scope)
        end
        scope
      end

      def widen_for_outer_receiver(call_node, scope)
        return scope if pure_self_returner?(call_node.name)

        receiver = call_node.receiver
        return scope if receiver.nil?

        # Issue #2335 — a block parameter, an element read or any other receiver that may be an outer local's object.
        if AliasMutationFloor.candidate?(call_node)
          scope = AliasMutationFloor.floor_after_call(call_node, scope) { captured_element_root(receiver) }
        end
        widened = widen_outer_element_read(call_node, scope)
        return widened if widened

        ReceiverAlias.candidates(receiver).reduce(scope) do |acc, read|
          # A block-local read ({ReceiverAlias.block_local?}: a `depth == 0` local, or `it`) is not a
          # capture of the outer scope, so widening its name against the OUTER scope would hit an
          # unrelated same-named binding.
          next acc if ReceiverAlias.block_local?(read)

          # `values: :keep` — this is the block-capture path, and the slice-C content join that runs
          # after it re-adds the appended values' types onto the widened seed, so the seed's own value
          # pinning is still justified (`out = [0]; arr.each { out << x }` never rewrites slot 0). The
          # straight-line paths have no such join, which is why their default is `:widen` (issue #560).
          widen_alias_read(call_node.name, read, acc, values: :keep, unread_arguments: !call_node.arguments.nil?)
        end
      end

      # The outer root of an element read in a block body, whose element {#widen_outer_element_read} widens. (A captured
      # local the receiver names takes the capture path's widening and the block content join after it, which a floor
      # here would not change.)
      def captured_element_root(receiver)
        root = ElementReadWidening.element_read_path(receiver)&.first
        root && !ReceiverAlias.block_local?(root) ? [root.name] : nil
      end

      # Issue #2287 — a mutator on an element read rooted at a captured local (`[0].each { |i| a[i] << 2 }`,
      # `loop { a[0] << 2; break }`) mutates an element the outer binding still carries, and names no variable
      # {ReceiverAlias.candidates} could widen. The element at that path widens in the outer scope as the
      # straight-line {ElementReadWidening.widen_element_read} widens it; a block-local root is skipped as a
      # block-local read is. Answers the widened scope, or `nil` when the receiver is no such read or nothing widened.
      def widen_outer_element_read(call_node, scope)
        path = ElementReadWidening.element_read_path(call_node.receiver)
        return nil if path.nil?

        read, steps = path
        return nil if ReceiverAlias.block_local?(read)

        current = scope.local(read.name)
        widened = current && ElementReadWidening.widen_through_path(current, steps, call_node.name, NO_ARG_TYPES)
        widened && scope.with_mutated_local(read.name, widened)
      end

      # The arms per kind of binding differ only in which pair of `Scope` accessors they use, so they are read out
      # of one table rather than written once per kind: a carrier the widening responds to must not be widened on
      # one kind of binding and left on another. `$g << x; $g == "k"` folded always-truthy on a `$g` Ruby holds
      # as `"kx"` while the table had only the local and ivar rows. A local rebinds through `with_mutated_local`: the
      # mutated binding names the same object, so it keeps the marks a write drops (issue #1287).
      ALIAS_ACCESSORS = Ractor.make_shareable({
                                                Prism::LocalVariableReadNode => %i[local with_mutated_local],
                                                Prism::ItLocalVariableReadNode => %i[local with_mutated_local],
                                                Prism::InstanceVariableReadNode => %i[ivar with_ivar],
                                                Prism::ClassVariableReadNode => %i[cvar with_cvar],
                                                Prism::GlobalVariableReadNode => %i[global with_global]
                                              })

      # `unread_arguments` says the call passes arguments this seam did not type (the block-capture path): a Set,
      # which has no block content join, takes one unknown store for it ({SetMutation.widen}).
      def widen_alias_read(method_name, read, scope, values: :widen, arg_types: NO_ARG_TYPES, unread_arguments: false, # rubocop:disable Metrics/ParameterLists
                           rewritten_element: nil, removes_nil: false)
        getter, builder = ALIAS_ACCESSORS[read.class]
        return scope if getter.nil?

        name = ReceiverAlias.read_name(read)
        current = scope.public_send(getter, name)
        synthesised = synthesised_binding?(scope, getter, name)
        if synthesised && MutationRejoin.floors_grown_carrier?(scope, name, method_name)
          return floor_grown_carrier(scope, builder, name, current, method_name, getter, removes_nil)
        end

        widened = widen_for_mutator(current, method_name, values:, arg_types:, unread_arguments:, rewritten_element:,
                                                          synthesised:)
        if nil_removed?(scope, getter, name)
          widened = RemoverNarrowing::StoredNil.restore(widened || current, method_name, arg_types)
        end
        scope = MutationRejoin.rebind(scope, builder, name, widened, pre_state: current, kind: getter) if widened
        return scope unless synthesised && MutationRejoin.content_adder?(method_name)

        MutationRejoin.grew_unfloored?(current, widened) ? scope.with_construction_fact(name, :grown) : scope
      end

      # Issue #2555 — a remover or filter on a synthesised carrier a store has grown. Nothing narrows the carrier back,
      # so the stored arm would outlive the values the call removes (`parts << nil; parts.compact!`); the carrier takes
      # the `Dynamic[top]` floor it would have carried without the fact. The binding keeps its facts: the floored
      # carrier is gradual, so the synthesised re-join no longer applies to it, and a later remover floors it again.
      def floor_grown_carrier(scope, builder, name, current, method_name, getter, removes_nil)
        drop_nil = removes_nil || (method_name == :delete && MutationRejoin.hash_carrier?(current))
        floored = MutationRejoin.floor_parameters(current, drop_nil:)
        floored = widen_for_mutator(floored, method_name) || floored
        MutationRejoin.rebind(scope, builder, name, floored, pre_state: current, kind: getter)
      end

      # Mutators that can land a NEW value in an EXISTING slot, falsifying that slot's value pinning
      # (`t[0] += 5` holds 6 where `Constant[1]` was — issue #560). Adders, removers, and reorderers
      # leave every surviving slot's value intact, so their widening keeps the pinning; what an ADDER
      # introduces is covered by the {#join_added_elements} join instead, which is why widening the
      # SEED's pinning under `<<` (the shape haml's hand-written sigs pin) is not needed either.
      VALUE_REWRITING_MUTATORS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:value_rewriting_mutators))
      private_constant :VALUE_REWRITING_MUTATORS

      # Returns the widened type for a binding whose receiver is about to be mutated by
      # `method_name`, or `nil` when no widening applies (binding is not a carrier the mutation
      # stands for, OR the method is not a mutator for that shape, OR the carrier is a PRECISE
      # nominal the call stores nothing into — see {MutationRejoin.widen_precise_array}).
      # A `rewritten_element` answers first for the carriers {RewriteMutation.typed} types (issue #2427).
      # `synthesised` says the binding carries the `:synthesised` construction fact (issue #2555,
      # {Scope#construction_fact?}): a precise nominal or Set it holds re-grows without the `Dynamic[top]` floor
      # ({MutationRejoin.widen_synthesised}, {SetMutation.widen}).
      def widen_for_mutator(type, method_name, values: :widen, arg_types: NO_ARG_TYPES, unread_arguments: false,
                            rewritten_element: nil, synthesised: false)
        typed = rewritten_element && type && RewriteMutation.typed(type, method_name, rewritten_element)
        return typed == type ? nil : typed if typed

        widen_carrier(type, method_name, values:, arg_types:, unread_arguments:, rewritten_element:, synthesised:)
      end

      # {#widen_for_mutator} for a carrier no typed element rewrite answered.
      def widen_carrier(type, method_name, values:, arg_types:, unread_arguments:, rewritten_element:,
                        synthesised: false)
        values = :keep unless VALUE_REWRITING_MUTATORS.include?(method_name)
        values = RewriteMutation.values_mode(type, method_name, values)

        return nil if type.nil?
        if SetMutation.set?(type)
          return SetMutation.widen(type, method_name, arg_types, unread_arguments:, synthesised:)
        end

        case type
        when Type::Nominal then MutationRejoin.widen_nominal(type, method_name, values:, arg_types:, synthesised:)
        when Type::Tuple
          return nil unless ARRAY_MUTATORS.include?(method_name)

          join_added_elements(widen_tuple(type, values: values), method_name, arg_types, type.elements)
        when Type::HashShape
          return HashLookupMutation.widen_shape(type, method_name) unless HASH_MUTATORS.include?(method_name)

          join_added_pairs(widen_hash_shape(type, values: values), method_name, arg_types,
                           ContentJoin.hash_shape_key_values(type))
        when Type::Constant then StringMutation.widen_constant(type, method_name)
        when Type::Difference, Type::Refined, Type::Intersection then widen_refinement(type, method_name, arg_types)
        when Type::Union
          widen_union(type, method_name, values:, arg_types:, unread_arguments:, rewritten_element:, synthesised:)
        end
      end

      # `type` with each gradual carrier it is or holds (`Dynamic[Array[...]]`, alone or as a union member) replaced by
      # the carrier it wraps, or nil when it holds none. `Dynamic[top]` wraps no carrier. A content join reads the
      # carrier as it reads the nominal, and {.regradual} makes the carrier in its answer gradual again.
      def gradual_carrier(type)
        case type
        when Type::Dynamic then type.static_facet if gradual_class(type)
        when Type::Union
          return nil unless type.members.any? { |member| gradual_class(member) }

          Type::Combinator.union(*type.members.map { |member| gradual_carrier(member) || member })
        end
      end

      # `joined`, what a content join answered for a {.gradual_carrier}, with each carrier member gradual again. Any
      # other member keeps its type, as the join on the nominal keeps it: the `nil` a loop's zero-iteration path
      # leaves beside a String stays outside the `Dynamic`.
      def regradual(joined)
        members = joined.is_a?(Type::Union) ? joined.members : [joined]
        Type::Combinator.union(*members.map do |member|
          UnknownStoreWidening.carrier_class(member) ? DynamicOrigin.dynamic(member, FLOOR) : member
        end)
      end

      # The carrier class (`"Array"`, `"Hash"`, `"String"`) a gradual `type` wraps, else nil.
      def gradual_class(type)
        UnknownStoreWidening.carrier_class(type.static_facet) if type.is_a?(Type::Dynamic)
      end

      # A `Union` seed is widened MEMBERWISE (issue #645). Declining it outright left a straight-line
      # mutation on a union binding recording nothing at all — `out = flag ? 5 : [2]; out << 2` kept
      # the `[2]` Tuple's arity after the mutation falsified it, so a later `out.size == 1` folds on a
      # value the program never holds.
      #
      # Which members the mutation stands for is {ContentJoin}'s residue partition read from this
      # side, so the straight-line seam and the block seam (#631) agree about a union: a member the
      # mutator's class carries widens through the ordinary non-union path above, every other member
      # survives whole. The two tables are consulted per member rather than once for the union, which
      # is what a name in BOTH of them (`clear`, `delete`, `replace`) needs on a mixed
      # `Array | Hash` seed.
      #
      # `nil` when no member widened — a union with no carrier member, or one whose carriers are
      # already nominal, is untouched exactly as the scalar path leaves them.
      def widen_union(union, method_name, values: :widen, arg_types: NO_ARG_TYPES, unread_arguments: false,
                      rewritten_element: nil, synthesised: false)
        widened_any = false
        members = union.members.map do |member|
          next member unless mutation_carrier?(member, method_name)

          widened = widen_for_mutator(member, method_name, values:, arg_types:, unread_arguments:, rewritten_element:,
                                                           synthesised:)
          next member if widened.nil?

          widened_any = true
          widened
        end
        return nil unless widened_any

        Type::Combinator.union(*members)
      end

      # True when the mutator's own class stands for `member` — the absorbed side of
      # {ContentJoin.array_residue} / {ContentJoin.hash_residue}, whichever table names the call. A
      # {HashLookupMutation} name stands for a Hash member as a Hash mutator does.
      def mutation_carrier?(member, method_name)
        (ARRAY_MUTATORS.include?(method_name) && ContentJoin.array_residue(member).empty?) ||
          ((HASH_MUTATORS.include?(method_name) || HashLookupMutation::MUTATORS.include?(method_name)) &&
            ContentJoin.hash_residue(member).empty?) ||
          (StringMutation::MUTATORS.include?(method_name) &&
            (StringMutation.constant?(member) || StringMutation.refined?(member))) ||
          (SetMutation::MUTATORS.include?(method_name) && SetMutation.carrier?(member))
      end

      # Joins the element evidence the mutator's own ARGUMENTS introduce into the already-widened
      # Array carrier (issue #560). Without it the widening keeps only the SEED's elements, which
      # under-covers precisely the value the mutation added: `u = [1, 2]; u.push(6)` left
      # `Array[1 | 2]`, so `u.last == 6` constant-folded to false and fired a false always-falsey on
      # correct code. {ContentJoin} owns the algebra — including the seed-admissibility gate that
      # keeps a heterogeneous accumulator from growing a member a hand-written signature rejects.
      #
      # The added evidence is **value-pin widened** first, so the join never manufactures a NEW
      # constant fold in place of the one it removes: `opts[:mode] = :fast` must not leave
      # `Constant[:fast]` as the whole value bound and let a later `opts[:mode] == :fast` fold to
      # `Constant[true]` — that would trade an always-falsey FP for an always-truthy one on the same
      # shape. Widening it is also what makes the seed's class set the right admissibility test.
      #
      # Non-adders (removers, reorderers) introduce no element evidence and return the widened
      # carrier untouched.
      #
      # `seed_elements` is the PRE-STATE literal's own element list, not the widened carrier's —
      # `[]` and `[x]` on an untyped `x` widen to the SAME `Array[Dynamic[top]]`, and only the
      # literal distinguishes "no evidence" from "one slot holds something unknown".
      #
      # **The join records what it saw; it never CLOSES the parameter.** That is
      # {#gradual_floor}'s job, and the reason is the seam this method sits on rather than anything
      # about Array or Hash.
      #
      # A mutator whose arguments do not describe what it stores ({RewriteMutation}) takes that module's gradual
      # arm first, on every path that reaches this join: the literal arms, the refinement arm, and the re-join.
      def join_added_elements(widened, method_name, arg_types, seed_elements)
        widened = RewriteMutation.arm(widened, method_name)
        return widened unless ContentJoin::ARRAY_CONTENT_ADDERS.include?(method_name)

        added = value_pin_widened(ContentJoin.array_added_elements(method_name, arg_types))
        return widened if added.empty? && arg_types.empty?

        admitted = added.empty? ? NO_ADDED_EVIDENCE : ContentJoin.admissible_evidence(seed_elements, added)
        ContentJoin.join_array_content(widened, gradual_floor(admitted))
      end

      # Straight-line evidence is ALWAYS incomplete, so a straight-line join may never close the
      # parameter it contributes to.
      #
      # This seam sees ONE store — the call being evaluated. The widening it feeds replaces the
      # literal carrier with a `Nominal`, and {MutationRejoin.widen_nominal} re-grows a `Nominal`
      # only while a parameter still carries a gradual arm, so a join that closed the parameter
      # would leave the NEXT store invisible. Closing over one sample of a growing
      # population is therefore a wrong type, not an imprecise one:
      #
      #     a = []
      #     a.push(1)          # joins -> Array[Integer]
      #     a.push("s")        # DECLINED -- pre-state is a closed Nominal now
      #     a.last.upcase      # correct Ruby, prints "S"
      #
      # closed to `Array[Integer]` and drew `undefined method 'upcase' for Integer` on code that
      # runs fine. `mail`'s `Message#to_yaml` is the same defect one carrier over — `hash = {}`,
      # `hash['headers'] = {}`, then `hash['multipart_body'] = []` appended through the read, where
      # the value parameter kept the first store's Hash arm and had dropped the Array arm.
      #
      # An earlier reading of this blamed the carrier — Array element unions are over positions and
      # survive a missed store, Hash value unions are over keys and do not. The probe above refutes
      # it: `a.last` selects a position exactly as `hash[k]` selects a key, and a dropped arm is a
      # wrong answer either way. The real line is **how much the joining path saw**, and it puts the
      # BLOCK path (ADR-56 slice C) on the other side: `content_writeback_block_captures` scans the
      # whole body and joins every mutator call in it before writing back, so its evidence IS
      # complete for that body and its precise join stays justified — `acc = []; xs.each { |x|
      # acc.push(x) }` keeps reading `Array[Integer]`. Seeing every store is only half of that
      # claim: a store computed from the collection's own contents (`h[k] = h[k] + 1`) is
      # complete evidence only once it holds past the first iteration, which is why that seam
      # iterates such a store to a fixpoint instead of typing it once (ADR-56 WD2.13).
      #
      # `Array[Integer | Dynamic[top]]` still does everything issue #560 needs: a union carrying
      # `Dynamic` cannot constant-fold, so every stale always-falsey the join was written to remove
      # stays removed.
      def gradual_floor(types)
        types + [DynamicOrigin.untyped(FLOOR)]
      end

      # The Hash-side twin of {#join_added_elements}: `h[k] = v` / `h.store(k, v)` join the stored
      # key and value into the widened `Hash[K, V]` carrier, each admitted against its OWN side's
      # seed evidence (a foreign key does not make the value gradual, or the reverse). {RewriteMutation}'s arm lands
      # first, as it does in {#join_added_elements}.
      def join_added_pairs(widened, method_name, arg_types, seed_pairs)
        widened = RewriteMutation.arm(widened, method_name)
        return widened unless ContentJoin::HASH_CONTENT_ADDERS.include?(method_name)
        return widened if arg_types.size < 2

        # A `nil` index marks a splat for the Array splice classifier; the pair seam reads
        # `arg_types.first` as the KEY, where the splat's expansion is an unknown key rather
        # than absent arity — it degrades to untyped, not `nil` (issue #1140).
        added = value_pin_widened([arg_types.first || DynamicOrigin.untyped(FLOOR), arg_types.last])
        return widened unless added.size == 2

        seed_keys, seed_values = seed_pairs
        key = admitted_union(seed_keys, added.first)
        value = admitted_union(seed_values, added.last)
        ContentJoin.join_hash_content(widened, [[key, value]])
      end

      # One carrier for a stored key or value. A `Hash` pair has a single slot per side, so the
      # admissible list folds to a union rather than being truncated — and it takes the same
      # {#gradual_floor} the element side takes, for the same reason: this seam saw one store.
      def admitted_union(seed_members, added)
        admitted = ContentJoin.admissible_evidence(seed_members, [added])
        Type::Combinator.union(*gradual_floor(admitted))
      end

      # A content adder whose arguments the extractor could read NOTHING out of is still one store: the
      # mutation ran, and what it appended is unknown. It therefore takes the ordinary one-store treatment
      # — no admitted evidence, and {#gradual_floor}'s `Dynamic[top]` arm — rather than an answer of its
      # own.
      #
      # An EMPTY `arg_types` is a different case and keeps the pre-join carrier untouched: no argument
      # machinery reached this call at all. The ADR-56 block-capture path is the one that matters — it
      # passes none because its slice-C join re-adds the appended types afterwards, and flooring there
      # would strip seed pinning it keeps on purpose — but it is not the only producer. A genuinely
      # zero-arg adder (`m.concat`) and `content_arg_types`' own rescue land here too; both are runtime
      # no-ops or unanalyzable, so leaving the carrier alone is right for them as well.
      #
      # Getting this wrong once is instructive enough to keep. An earlier cut replaced the carrier with a
      # CLOSED `Array[<seed base>]`, reasoning that the retained constants were falsified so the honest
      # answer was their nominal base. The first half is right — `m = [1, 2]; m.concat(xs)` really can
      # leave `6` at the end, and keeping `Array[1 | 2]` folds `m.last == 6` to false on correct code. The
      # second half broke this file's own rule two methods down (a seam that sees one store may never
      # CLOSE the parameter) and cost exactly what that rule protects: `Array[Symbol]` under haml's
      # hand-written `-> Array[:multi]` brought back the #561 `def.return-type-mismatch`, and
      # `m.last.upcase` after the concat drew `undefined method` on code that is correct when `xs` holds
      # strings.
      #
      # `Array[1 | 2 | Dynamic[top]]` settles all three: the `Dynamic` arm stops the fold, the surviving
      # pinning keeps the accepting form the signature gate documents (`Array[:multi | Dynamic[top]]`), and
      # a union carrying `Dynamic` dispatches quietly.
      #
      # Known and accepted false negative: `m.concat([])` is a runtime no-op, so `m.last == 6` there really
      # is always false, and the `Dynamic` arm suppresses a CORRECT always-falsey. Telling an empty literal
      # argument from an unreadable one is possible in principle; a false negative on a no-op call is a far
      # better trade than the two false positives above.
      NO_ADDED_EVIDENCE = [].freeze

      # Normalizes the types the mutator's arguments contribute, before they join.
      #
      # `widen_value_pinned` erases a constant's VALUE. A stored literal collection needs the same
      # treatment for its literal SHAPE, and for the same reason one step removed: the program keeps
      # a reference to what it stored and mutates it through the slot —
      #
      #     params[:f] ||= []
      #     params[:f] << :status
      #
      # is Redmine's `Query#as_params` idiom, six times over. The `<<` mutates the nested array, and
      # nothing writes that back through the outer Hash's value parameter, so joining the literal
      # `Tuple[]` would pin `Hash[Symbol, []]` on a hash whose slot really holds `[:status]` — a
      # WRONG precise type, and `params[:f].empty?` would fold to `true` off it. That is the same
      # class of stale fold this whole change exists to remove, so the shape goes with the value:
      # `[]` joins as `Array[untyped]`, `{}` as `Hash[untyped, untyped]`. Both are true of the slot
      # no matter what the program does to the object afterwards.
      def value_pin_widened(types)
        types.compact.map { |type| shape_erased(Type::Combinator.widen_value_pinned(type)) }
      end

      def shape_erased(type)
        case type
        when Type::Tuple then widen_tuple(type, values: :widen)
        when Type::HashShape then widen_hash_shape(type, values: :widen)
        else type
        end
      end

      # The empty-witness refinement arm. {RefinementMutation} owns the witness half — whether
      # `xs` is still provably non-empty after `method_name` — and takes the content half from
      # here, so a refinement joins the mutator's added content on exactly the terms the `Tuple` /
      # `HashShape` arms above do (issue #936, ADR-56 WD2.9's deferred branch).
      def widen_difference(difference, method_name, arg_types: NO_ARG_TYPES)
        RefinementMutation.widen(difference, method_name, arg_types) do |base|
          if base.class_name == "Array"
            ARRAY_MUTATORS.include?(method_name) &&
              join_added_elements(base, method_name, arg_types, ContentJoin.collection_element_types(base))
          else
            HASH_MUTATORS.include?(method_name) &&
              join_added_pairs(base, method_name, arg_types, ContentJoin.hash_shape_key_values(base))
          end
        end
      end

      # An intersection of String refinements carrying a predicate one (`non-empty-lowercase-string`) widens member
      # by member: the `Refined` member to `String` ({StringMutation.widen_refined}), a `non-empty-string` member on
      # {#widen_difference}'s witness terms. A member that widened to the bare `String` is implied by the others and
      # drops out, so `s.upcase!` reads `non-empty-string` rather than `non-empty-string & String`. `nil` when the
      # intersection carries no String predicate refinement, or nothing widened.
      def widen_string_intersection(intersection, method_name, arg_types)
        return nil unless intersection.members.any? { |m| StringMutation.refined?(m) }

        members = intersection.members.map { |m| widen_refinement(m, method_name, arg_types) || m }
        base = Type::Combinator.nominal_of("String")
        kept = members.reject { |m| m == base }
        widened = kept.empty? ? base : Type::Combinator.intersection(*kept)
        widened == intersection ? nil : widened
      end

      # The refinement carriers {#widen_carrier} hands on: the empty witness ({#widen_difference}), a String predicate
      # ({StringMutation.widen_refined}) and an intersection of them ({#widen_string_intersection}). `nil` when nothing
      # widened.
      def widen_refinement(type, method_name, arg_types)
        case type
        when Type::Difference then widen_difference(type, method_name, arg_types:)
        when Type::Refined then StringMutation.widen_refined(type, method_name)
        when Type::Intersection then widen_string_intersection(type, method_name, arg_types)
        end
      end

      # `Tuple[A, B, C]` → `Nominal[Array, [union(A, B, C)]]`; under `values: :widen`, each element's
      # VALUE pinning widens to its class nominal (`1 | 2` → `Integer`): a slot-rewriting mutator
      # falsifies values along with the shape — `t = [1, 2]; t[0] += 5` holds `6` at slot 0, so a
      # surviving `Array[1 | 2]` feeds the constant-comparison fold and fires a false always-falsey
      # on `t[0] == 6` (issue #560). An empty tuple has no element evidence, so the widened form
      # carries `untyped` element bound — matches `BlockFolding`'s `tuple_to_array` widening.
      def widen_tuple(tuple, values: :widen)
        element_type =
          if tuple.elements.empty?
            DynamicOrigin.untyped(FLOOR)
          else
            elements = tuple.elements
            elements = elements.map { |e| Type::Combinator.widen_value_pinned(e) } if values == :widen
            elements.size == 1 ? elements.first : Type::Combinator.union(*elements)
          end
        Type::Combinator.nominal_of("Array", type_args: [element_type])
      end

      # Closed `HashShape` → `Nominal[Hash, [Kunion, Vunion]]`. An empty or an open shape degrades to
      # a fully-untyped Hash: an open shape's unseen keys may hold any value, and one {HashLookupMutation}
      # opened reads its DEFAULT for a missing key, so a bound built from the known values alone would
      # pin that read to one of them (`{ a: 1 }` under `default = 0` then `delete(:a)` read `h[:b]` as
      # `1`). Values widen their pinning the same way {#widen_tuple}'s elements do (issue #560):
      # `opts = {headers: false}` then `opts[:encoding] = v` must not keep `false` as the whole value
      # bound — redmine's `import.rb:274` read the stored key back through it and drew a false
      # always-falsey.
      def widen_hash_shape(shape, values: :widen)
        if shape.pairs.empty? || shape.open?
          floor = DynamicOrigin.untyped(FLOOR)
          return Type::Combinator.nominal_of("Hash", type_args: [floor, floor])
        end

        key_type = key_union_for(shape.pairs.keys)
        value_types = shape.pairs.values
        value_types = value_types.map { |v| Type::Combinator.widen_value_pinned(v) } if values == :widen
        Type::Combinator.nominal_of("Hash", type_args: [key_type, Type::Combinator.union(*value_types)])
      end

      # ADR-56 slice C's content JOIN — the other half of this module — lives in {ContentJoin}, which
      # both the block-capture path and the straight-line path above share.
      #
      # `key_union_for` is delegated rather than duplicated: {#widen_hash_shape} and
      # `ContentJoin.hash_shape_key_values` must map a literal key set the SAME way, or a widened
      # carrier and the join that reads it back disagree about the key parameter.
      def key_union_for(keys) = ContentJoin.key_union_for(keys)
    end
  end
end
