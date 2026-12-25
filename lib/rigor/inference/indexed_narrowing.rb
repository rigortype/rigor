# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "dynamic_origin"
require_relative "mutation_widening"
require_relative "unknown_store_widening"
require_relative "chain_read_stability"
require_relative "indexed_narrowing/slot_write"

module Rigor
  module Inference
    # Closes the "`params[:f] ||= []; params[:f] << x`" precision gap surfaced by the Redmine
    # 6.1.2 `Query#as_params` survey.
    #
    # After `receiver[key] ||= default` the next read at `receiver[key]` is known non-nil, but
    # Rigor types each `Hash#[]` independently and the subsequent `<<` / `[]=` / other mutator
    # dispatches against the un-narrowed result — which on a `HashShape{}` carrier folds to
    # `Constant[nil]`.
    #
    # This module is the address-recogniser + invalidator shared by
    # {Inference::StatementEvaluator}'s `eval_index_or_write` handler (which RECORDS the
    # narrowing) and `eval_call` (which INVALIDATES on intervening writes / mutators) and by
    # {Inference::ExpressionTyper}'s `call_type_for` (which CONSUMES the narrowing when typing a
    # follow-up `[]` read).
    #
    # **Stable receivers.** A receiver is "stable" iff it is a `LocalVariableReadNode` or
    # `InstanceVariableReadNode`. Method-call chains (`foo.bar[:k]`) and other shapes are
    # rejected because a follow-up read against an identical-looking AST chain has no guarantee
    # of resolving to the same runtime value — narrowing it would invent a fact.
    #
    # **Stable keys.** A key is "stable" iff it is a literal `SymbolNode` / `StringNode` /
    # `IntegerNode`. Local-variable keys (`params[field]`) are excluded for the same
    # invent-a-fact reason: the local could be rebound between the `||=` and the read.
    #
    # **Invalidation.** What an intervening write on the receiver leaves of its slot narrowings:
    # - Rebinding the receiver variable drops them (handled inside `Scope#with_local` / `Scope#with_ivar`).
    # - A store into the same literal slot — `receiver[key] = value`, an index target, or a compound
    #   `receiver[key] op= value` / `&&=` (issue #1218) — replaces it: the narrowing is dropped, and the
    #   evaluator may record the stored value. A store under another literal key keeps it.
    # - Any other store, and a mutator from {MutationWidening::SHAPE_MUTATORS} (e.g. `params.merge!(x)`,
    #   `params.default = 0`), floors it to `Dynamic[top]`, or drops it where the write is proven able to
    #   empty or replace the slot (e.g. `params.delete(:f)`, `params.clear`, `params[k] = nil`): see
    #   {SlotWrite} (issue #4151).
    #
    # The last two are implemented in `StatementEvaluator#eval_call`'s post-dispatch path through
    # {.invalidate_after_call}.
    module IndexedNarrowing
      # Literal Prism nodes whose Ruby value the analyzer trusts as a stable address. Symbol /
      # String are the dominant Hash key shapes; Integer covers numerically-keyed Hashes and
      # Array indices.
      STABLE_KEY_NODES = [Prism::SymbolNode, Prism::StringNode, Prism::IntegerNode].freeze

      module_function

      # Returns `[receiver_kind, receiver_name]` when `node` is a `LocalVariableReadNode` or
      # `InstanceVariableReadNode`, otherwise nil.
      def stable_receiver(node)
        case node
        when Prism::LocalVariableReadNode then [:local, node.name]
        when Prism::InstanceVariableReadNode then [:ivar, node.name]
        end
      end

      # Returns the literal Ruby value when `node` is a stable key shape, otherwise nil.
      # Symbols → `Symbol`, Strings → `String` (unescaped), Integers → `Integer`.
      def stable_key(node)
        case node
        when Prism::SymbolNode then node.unescaped.to_sym
        when Prism::StringNode then node.unescaped
        when Prism::IntegerNode then node.value
        end
      end

      # Returns `[receiver_kind, receiver_name, key]` when the CallNode is a `receiver[key]` read
      # or write whose receiver and key are both stable, otherwise nil. Used by both the recorder
      # (for `IndexOrWriteNode`'s receiver/arguments triplet) and the invalidator (for `CallNode
      # :[]=` / mutator calls). Treats only the FIRST argument as the key; `:[]=`'s second
      # argument is the rvalue and is not part of the address.
      def stable_address(receiver_node, key_node)
        receiver = stable_receiver(receiver_node)
        return nil if receiver.nil?

        key = stable_key(key_node)
        return nil if key.nil?

        [receiver.first, receiver.last, key]
      end

      # Issue #544 — whether the RECEIVER's type is precise enough for a recorded slot value to be a
      # fact. A `Dynamic` / `Top` constituent means the collection can hold a caller-supplied value at
      # the slot that `||=` keeps, so recording the default alone would invent a fact (mail's
      # `options[:count] ||= :all` folded a reachable `count: 1` path away). Unions walk their members;
      # everything else — the tracked `HashShape` / `Tuple` carriers this feature was built for, and
      # plain nominals whose RBS read already answers honestly — passes.
      def fully_tracked_receiver_type?(type)
        case type
        when Type::Dynamic, Type::Top then false
        when Type::Union then type.members.all? { |m| fully_tracked_receiver_type?(m) }
        else true
        end
      end

      # Looks up a recorded narrowing for `receiver[key]` against `scope`, returning the narrowed
      # type or nil when no entry applies. Used by ExpressionTyper's `[]` dispatch to refine the
      # result of a stable indexed read.
      def lookup_for_call(node, scope)
        return nil unless node.is_a?(Prism::CallNode)
        return nil unless node.name == :[]
        return nil if node.arguments.nil?
        return nil unless node.arguments.arguments.size == 1

        address = stable_address(node.receiver, node.arguments.arguments.first)
        return nil if address.nil?

        scope.indexed_narrowing(*address)
      end

      # Removes recorded narrowings invalidated by `call_node`. Two patterns:
      #
      # - `receiver[key] = value` (a `:[]=` against a stable receiver): {.invalidate_indexed_write}.
      # - Any mutator from `SHAPE_MUTATORS` against a stable receiver: {SlotWrite.mutator} floors or
      #   drops EVERY entry rooted at that receiver. A {HashLookupMutation} name rebinds no slot, but it
      #   changes what a read of one answers — a missing slot's default, or whether a literal key still
      #   finds its pair — so it floors them.
      #
      # Returns the updated scope. Always-safe (only forgets; never invents).
      def invalidate_after_call(call_node:, current_scope:)
        return current_scope unless call_node.is_a?(Prism::CallNode)

        if call_node.name == :[]=
          widen_mutated_slot(call_node, invalidate_indexed_write(call_node, current_scope))
        elsif mutator?(call_node.name)
          invalidate_mutator(call_node, current_scope)
        else
          current_scope
        end
      end

      # The String table too: `s[0] ||= "x"; s.delete_prefix!("x")` leaves `s[0]` nil.
      def mutator?(method_name)
        MutationWidening::SHAPE_MUTATORS.include?(method_name)
      end

      # What a store through `[]=` leaves of the receiver's narrowings. `node` is the `[]=` call, an index target
      # (a multi-assign slot, a `for` index, a rescue reference) or a compound index write (`h[k] += v`,
      # `h[k] &&= v`, `h[k] ||= v`); every form reads only `receiver` and `arguments`, and only a `[]=` call's last
      # argument is the stored value rather than an index; a compound write or a target passes it as `stored`.
      #
      # Issue #1218 — a literal single index drops that one slot and leaves the others. Any other index list on a
      # stable receiver — a key that is not a literal (`h[k] = 1` may be `h[:e] = 1`), a multi-index splice
      # (`s[0, 1] = [1, 2]` shifts every later slot), a splat — may write any slot, so {SlotWrite.store} floors or
      # drops every narrowing on the receiver. So does a negative Integer index on a receiver not shown to be a
      # `Hash`: on an `Array` `a[-1]` is the slot some non-negative index also names. An unstable receiver records
      # no narrowing.
      def invalidate_indexed_write(node, current_scope, stored: nil)
        receiver = stable_receiver(node.receiver)
        return current_scope if receiver.nil?

        indexes = index_arguments(node)
        address = indexes.size == 1 ? stable_address(node.receiver, indexes.first) : nil
        post = address ? current_scope.without_indexed_narrowing(*address) : current_scope
        return post if address && !(negative_index?(address.last) && !hash_receiver?(post.type_of(node.receiver)))

        SlotWrite.store(post, receiver, node, indexes, stored)
      end

      # Whether the literal `key` may name the same slot as another literal key: a negative Integer, unless the
      # receiver is a `Hash`, which tells `-1` from every other key.
      def aliasing_index?(key, receiver_type)
        negative_index?(key) && !hash_receiver?(receiver_type)
      end

      def negative_index?(key) = key.is_a?(Integer) && key.negative?

      def hash_receiver?(receiver_type) = carrier_receiver_type?(receiver_type, HASH_CARRIER)

      VERBATIM_STORE_CARRIERS = %w[Hash Array].freeze
      HASH_CARRIER = %w[Hash].freeze
      private_constant :VERBATIM_STORE_CARRIERS, :HASH_CARRIER

      # Whether a store through `[]=` on a receiver of `receiver_type` at the literal `key` leaves exactly the stored
      # value at that slot, so a recorded narrowing may claim it. Only a `Hash` or `Array` carrier (a shape, a tuple,
      # a `Hash` / `Array` nominal, refined or not) does, for every member of a union. A `String`'s `[]=` splices
      # (`s[0] = "xy"` leaves `s[0] == "x"`), and a project class's `[]=` may store anything. A negative Integer key
      # aliases a non-negative one on an `Array` ({.aliasing_index?}), so it records only on a `Hash`.
      def verbatim_slot?(receiver_type, key)
        carrier_receiver_type?(receiver_type, VERBATIM_STORE_CARRIERS) && !aliasing_index?(key, receiver_type)
      end

      def carrier_receiver_type?(type, classes)
        members = type.is_a?(Type::Union) ? type.members : [type]
        members.all? { |member| classes.include?(UnknownStoreWidening.carrier_class(member)) }
      end

      def index_arguments(node)
        args = node.arguments&.arguments || []
        node.is_a?(Prism::CallNode) ? args[0...-1] : args
      end

      def invalidate_mutator(call_node, current_scope)
        receiver = stable_receiver(call_node.receiver)
        return widen_mutated_slot(call_node, current_scope) if receiver.nil?

        SlotWrite.mutator(current_scope, receiver, call_node.receiver, call_node.name,
                          call_node.arguments&.arguments || [])
      end

      # {.invalidate_mutator} for a writer no `CallNode` spells (`h.default ||= 0`, an attribute target).
      def invalidate_writer(receiver_node, writer, current_scope)
        receiver = stable_receiver(receiver_node)
        return current_scope unless receiver && mutator?(writer)

        SlotWrite.mutator(current_scope, receiver, receiver_node, writer, [])
      end

      # A mutator whose receiver is the element a `(receiver, key)` narrowing records — `h[k] << x`,
      # `h[k][:x] = v`, or `(h[k] ||= []) << x`, whose value is that element — changes the object the
      # narrowing holds, so the narrowing is widened as the mutator widens that value, or floored to `Dynamic[top]` when
      # the widening declines. Without the widening `groups[:a] ||= []; groups[:a] << 1` kept reading `groups[:a]` as
      # `[]` and folded `groups[:a].size == 0`; issue #1223's threading of a receiver's write made the parenthesised
      # spelling record the same narrowing. Dropping instead of flooring would read the slot back as the receiver's
      # declared value type, and a second mutator on it (`h[k] << 1; h[k] << 2`) reported a nil receiver.
      def widen_mutated_slot(call_node, current_scope)
        address = element_address(call_node.receiver)
        return current_scope if address.nil?

        recorded = current_scope.indexed_narrowing(*address)
        return current_scope if recorded.nil?

        widened = MutationWidening.widen_for_mutator(recorded, call_node.name) ||
                  string_slot_floor(recorded, call_node.name) ||
                  DynamicOrigin.untyped(DynamicOrigin::WITHHELD_MUTATION_FLOOR)

        current_scope.with_indexed_narrowing(*address, widened)
      end

      # A String mutator the widening declines on a String slot — a `String` nominal it may not grow, a refinement it
      # does not model — still leaves the same object in the slot, so the `||=` proof that the slot is non-nil stands.
      # The narrowing is kept, floored to `String` so no value or refinement pin outlives the rewrite. Dropping it read
      # `h[:name]` back as the declared `String?` after `h[:name].strip!` and reported a nil receiver on correct code.
      def string_slot_floor(recorded, method_name)
        return nil unless StringMutation::MUTATORS.include?(method_name)

        members = recorded.is_a?(Type::Union) ? recorded.members : [recorded]
        return nil unless members.all? { |member| UnknownStoreWidening.carrier_class(member) == "String" }

        Type::Combinator.nominal_of("String")
      end

      ELEMENT_WRITE_NODES = [Prism::IndexOrWriteNode, Prism::IndexAndWriteNode, Prism::IndexOperatorWriteNode].freeze
      private_constant :ELEMENT_WRITE_NODES

      # The `(receiver, key)` address of a single-key element read `h[k]`, or of an index compound write
      # (`h[k] ||= v`) whose value is that element, bare or parenthesised on its own; nil otherwise.
      def element_address(node)
        while node.is_a?(Prism::ParenthesesNode) && node.body.is_a?(Prism::StatementsNode) && node.body.body.size == 1
          node = node.body.body.first
        end
        return nil unless (node.is_a?(Prism::CallNode) && node.name == :[] && node.block.nil?) ||
                          ELEMENT_WRITE_NODES.include?(node.class)

        args = node.arguments&.arguments
        args&.size == 1 ? stable_address(node.receiver, args.first) : nil
      end

      # Companion invalidator for single-hop method-chain narrowings. Drops every `(receiver, *)`
      # chain narrowing rooted at the call's OUTER stable receiver, for any intervening method call
      # against the same receiver. A call against `x.last` (the OUTER receiver is a `CallNode`, not a
      # stable root) does NOT drop narrowings keyed on `x`, so the worked-site `x.last << y`
      # pattern correctly preserves the chain narrowing for any further `x.last` read in the same
      # body. Always-safe (only forgets; never invents).
      #
      # Issue #3807 — a call proven to read the root without writing it, and to answer the same value when repeated
      # ({ChainReadStability.stable_read?}), drops nothing: re-reading `o.r` is not evidence that it changed. The
      # proof is asked only where the root holds a fact to lose.
      def invalidate_chain_after_call(call_node:, current_scope:)
        return current_scope unless call_node.is_a?(Prism::CallNode)

        receiver = stable_receiver(call_node.receiver)
        return current_scope if receiver.nil?

        dropped = current_scope.without_method_chain_narrowings_for(*receiver)
        return dropped if dropped.equal?(current_scope) || !ChainReadStability.stable_read?(call_node, current_scope)

        current_scope
      end
    end
  end
end
