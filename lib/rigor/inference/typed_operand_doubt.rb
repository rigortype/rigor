# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "indexed_narrowing"
require_relative "report_doubt"
require_relative "slot_contents_doubt"
require_relative "slot_narrowing_escape"

module Rigor
  module Inference
    # Issue #4097 — a write to a slot inside an operand the evaluator types rather than evaluates (`return (h[:k] = 5)`,
    # `c.n += (h[:k] = 5; 1)`) runs, and no pass applies it, so the narrowing of `h[:k]` outlives it. The narrowing
    # keeps its type and takes a `:typed` {ReportDoubt} mark, which only withholds reports.
    #
    # The writes are read off the syntax, so the operand is not typed again for them. The mark is made on the scope the
    # expression holding the operand is entered with: the rest of the expression, the code after it and the `retry` edge
    # read it from there. A test that runs before the write in the same expression is then not reported either.
    #
    # Whether an operand is typed apart from the one before it rests on whether the scope between them is another object
    # (`StatementEvaluator#thread_operand`), so a `:typed` mark MUST NOT make or save a scope that another rule's mark
    # would not: {.passed_on} and {.added} keep the two apart, and a mark without a reason beside it is `:plain`. What
    # {SlotContentsDoubt} adds to a mark decides no scope either, so each of them judges the mark without it.
    #
    # A write through another name, a mutation of the object in the slot, and a call that may write the receiver unseen
    # are {SlotNarrowingEscape}'s. A rebind of the receiver itself in such an operand marks nothing.
    module TypedOperandDoubt
      INDEX_WRITES = Set[
        Prism::IndexOrWriteNode, Prism::IndexAndWriteNode, Prism::IndexOperatorWriteNode, Prism::IndexTargetNode
      ].freeze
      ALONE = Set[:typed].freeze
      PLAIN = %i[plain].freeze
      private_constant :INDEX_WRITES, :ALONE, :PLAIN

      module_function

      # {.mark} for each typed operand the expression `node` holds. The block answers the part of a node that is typed,
      # or nil for a node that is evaluated.
      def mark_held(node, scope, nesting = 0, &typed_part)
        scope = mark(typed_part.call(node), scope, nesting)
        return scope if node.instance_of?(Prism::DefNode)

        nesting = deeper(node, nesting)
        node.rigor_each_child { |child| scope = mark_held(child, scope, nesting, &typed_part) }
        scope
      end

      # `reasons`, a mark's or nil, as a write of the marked value hands them on. One that is only spelled in an operand
      # or a closure (`replaced` false) hands on no `:typed`.
      def passed_on(reasons, replaced)
        return reasons if replaced || reasons.nil? || !reasons.include?(:typed)

        reasons - ALONE unless deciding(reasons) == ALONE
      end

      # The mark `current`, or nil, with `reasons` added: `current` itself where that adds nothing.
      def added(current, reasons)
        return reasons if current.nil?

        held = deciding(current)
        added = deciding(reasons)
        new = added - held
        new = new.reject { |reason| reason == :plain } unless held == ALONE
        new.empty? && !(held == ALONE && added.empty?) ? current : unite(current, reasons)
      end

      # The reasons of two marks together. A mark without a reason leaves `:plain` beside `:typed`.
      def unite(mine, theirs)
        united = mine | theirs
        bare = deciding(united) == ALONE && (deciding(mine).empty? || deciding(theirs).empty?)
        (bare ? united | PLAIN : united).freeze
      end

      # `reasons` without those that MUST NOT decide whether a scope is another object.
      def deciding(reasons) = reasons - SlotContentsDoubt::REASONS

      # `scope` with a mark on each slot narrowing a write in `operands` may have made stale. `nesting` counts the
      # blocks and lambdas between the operand and the node, past which a block's own local is not the receiver.
      def mark(operands, scope, nesting = 0)
        return scope if operands.nil? || scope.indexed_narrowings.empty? || operands.instance_of?(Prism::DefNode)

        scope = mark_write(operands, scope, nesting)
        nesting = deeper(operands, nesting)
        operands.rigor_each_child { |child| scope = mark(child, scope, nesting) }
        scope
      end

      def deeper(node, nesting)
        node.instance_of?(Prism::BlockNode) || node.instance_of?(Prism::LambdaNode) ? nesting + 1 : nesting
      end

      def mark_write(node, scope, nesting)
        return scope unless writer?(node)

        receiver = IndexedNarrowing.stable_receiver(node.receiver)
        return scope unless receiver && SlotNarrowingEscape.reads?(node.receiver, *receiver, nesting)

        stored = stored_key(node)
        scope.indexed_narrowings.each_key do |slot|
          next unless [slot.receiver_kind, slot.receiver_name] == receiver
          next unless stored.nil? || stored == slot.key

          scope = scope.with_report_doubt([*receiver, slot.key], :typed)
        end
        scope
      end

      # A `send` of a mutator floors the narrowing already, and an attribute writer (`h.default ||= 0`) changes no slot
      # that is there.
      def writer?(node)
        INDEX_WRITES.include?(node.class) ||
          (node.instance_of?(Prism::CallNode) && IndexedNarrowing.mutator?(node.name))
      end

      # The one literal key `node` stores under, or nil where it may write any slot of its receiver: a mutator, a key
      # that is not a literal, or a negative index, which may name the slot another index does.
      def stored_key(node)
        return nil if node.instance_of?(Prism::CallNode) && node.name != :[]=

        indexes = IndexedNarrowing.index_arguments(node)
        key = IndexedNarrowing.stable_key(indexes.first) if indexes.size == 1
        key unless IndexedNarrowing.negative_index?(key)
      end
      private_class_method :deciding, :deeper, :mark_write, :writer?, :stored_key
    end
  end
end
