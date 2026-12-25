# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "../type"
require_relative "alias_mutation_floor"
require_relative "captured_locals"
require_relative "opaque_mutation"
require_relative "slot_narrowing_escape"
require_relative "unknown_store_widening"

module Rigor
  module Inference
    # Issues #3340 and #1257 — what the locals a rescue clause enters with can still say of the objects they hold.
    #
    # ADR-139 R2 (`Scope#at_raise_edge`) keeps a binding that is the identical type object at every raise source. A
    # call nested in an operand applies no effect to the scope (#1257), so `work(fill!(xs), s)` leaves `xs` at the
    # identical `[]` although Ruby has filled the array when `work` raises. This scan supplements R2 until #1257 gives
    # an operand call its effects, and goes away with it. It takes a local's content, never its binding: a name the
    # body moves reads `Dynamic[top]` by R2 whatever this answers.
    #
    # A reader off the check path keeps the clause's own bindings ({StatementEvaluator#raised_entries}), so for it
    # this is also what a mutation made as a statement leaves.
    module ClauseContentFloor
      # The nodes that name a local.
      MENTION_NODES = Set[*CapturedLocals::LOCAL_WRITE_NODES, Prism::LocalVariableReadNode].freeze
      private_constant :MENTION_NODES

      module_function

      # `scope`, the entry of a clause reached by raising from `body`, past what `body` may have done to the objects its
      # locals hold. Each local `body` mutates in place (`CapturedLocals.loop_content_mutations`) reads what it can
      # hold after any prefix of `body` ran ({.past_any_prefix}), and each local `body` hands to unread code, or
      # mutates through a literal `send`, a `Method` object or a symbol block, takes one unknown store
      # ({OpaqueMutation.floor_reached}). A body that can mutate nothing `scope` binds
      # ({CapturedLocals.may_touch_capture?}, an allocation-free scan) skips the first half, and a scope that binds no
      # literal shape the second.
      def enter(scope, body)
        floored = scope
        if CapturedLocals.may_touch_capture?(body, scope)
          floored = CapturedLocals.loop_content_mutations(body, scope).reduce(scope) do |acc, (name, sites)|
            type = acc.local(name)
            type.nil? ? acc : acc.with_mutated_local(name, past_any_prefix(type, sites, body, name))
          end
        end
        if AliasMutationFloor.local_besides?(floored, nil) { |t| AliasMutationFloor.literal_shape?(t) }
          floored = OpaqueMutation.floor_reached(body, floored)
        end
        floored.equal?(scope) ? scope : floor_facts(scope, floored)
      end

      # `floored` with each slot narrowing and method-chain fact `scope` held on a local whose content floored reading
      # `Dynamic[top]` (issue #4094's floor), not gone: the fact may be stale, and without it the read answers the
      # receiver's declared type, where a declared `V?` reports a `nil` no one stored.
      def floor_facts(scope, floored)
        floor = SlotNarrowingEscape.floor
        floored = scope.indexed_narrowings.reduce(floored) do |acc, (key, _)|
          next acc if acc.indexed_narrowings.key?(key)

          acc.with_indexed_narrowing(key.receiver_kind, key.receiver_name, key.key, floor)
        end
        scope.method_chain_narrowings.reduce(floored) do |acc, (key, _)|
          next acc if acc.method_chain_narrowings.key?(key)

          acc.with_method_chain_narrowing(key.receiver_kind, key.receiver_name, key.method_name, floor)
        end
      end

      # A closed hash shape the body does nothing to but remove from keeps its shape with every key optional
      # ({AliasMutationFloor.removed_keys_shape}): nothing was stored, and a read of a key the body may have deleted
      # still answers its `nil`, so `h.delete(k); raise` then `h[k].x` in the clause reports. That holds only where
      # the removers are everything the body does with the local ({.only_removed?}). Any other binding takes the
      # unknown store of every site, with the gradual arm where its contents stay value-pinned, as a loop body's
      # later pass enters (`StatementEvaluator#unknown_store_binding`).
      def past_any_prefix(type, sites, body, name)
        if type.is_a?(Type::HashShape) && only_removed?(body, name, sites)
          shape = AliasMutationFloor.removed_keys_shape(type, sites.first.name)
          return shape if shape
        end
        widened = UnknownStoreWidening.widen(type, sites)
        UnknownStoreWidening.value_pinned_collection?(widened) ? UnknownStoreWidening.gradual_content(widened) : widened
      end

      # True when every read of the local `name` under `body` is the receiver of one of `sites`, each a blockless
      # remover or reorderer called on the local itself. Any other mention may reach the object another way: a
      # `send`, a `yield`, an alias, an element read, a remover's own block (whose parameters are the values), an
      # argument. Then the body may have stored, and the shape's value pins do not stand.
      def only_removed?(body, name, sites)
        sites.all? { |site| own_remover?(site, name) } && mentions_of(body, name) == sites.size
      end

      def own_remover?(site, name)
        site.is_a?(Prism::CallNode) && UnknownStoreWidening::VALUE_PRESERVING.include?(site.name) &&
          site.block.nil? && site.receiver.is_a?(Prism::LocalVariableReadNode) && site.receiver.name == name
      end

      # How many times `node` reads or writes the local `name`, at any depth.
      def mentions_of(node, name)
        count = MENTION_NODES.include?(node.class) && node.name == name ? 1 : 0
        node.rigor_each_child { |child| count += mentions_of(child, name) }
        count
      end

      private_class_method :floor_facts, :past_any_prefix, :only_removed?, :own_remover?, :mentions_of
    end
  end
end
