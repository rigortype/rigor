# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "captured_locals"
require_relative "indexed_narrowing"
require_relative "reflective_ivar_write"
require_relative "report_doubt"
require_relative "slot_contents_doubt"
require_relative "slot_narrowing_escape"

module Rigor
  module Inference
    # Issues #4097 and #4303 — a write of a slot or variable inside an operand the evaluator types rather than evaluates
    # (`return (h[:k] = 5)`, `c.n += (x = 5)`), or in the exception list of a `rescue` clause, runs, and no pass applies
    # it, so the narrowing of `h[:k]` or the binding of `x` outlives it. It keeps its type and takes a `:typed`
    # {ReportDoubt} mark, which only withholds reports.
    #
    # The writes are read off the syntax, so the operand is not typed again for them. The mark is made on the scope the
    # expression holding the operand is entered with, or the scope the `rescue` clause is: the rest of the expression,
    # the code after it and the `retry` edge read it from there. A test that runs before the write in the same
    # expression or loop is then not reported either.
    #
    # Whether an operand is typed apart from the one before it rests on whether the scope between them is another object
    # (`StatementEvaluator#thread_operand`), so a `:typed` mark MUST NOT make or save a scope that another rule's mark
    # would not: {.passed_on} and {.added} keep the two apart, and a mark without a reason beside it is `:plain`. What
    # {SlotContentsDoubt} adds to a mark decides no scope either, so each of them judges the mark without it.
    #
    # A write through another name, a mutation of the object in the slot, and a call that may write the receiver unseen
    # are {SlotNarrowingEscape}'s. A rebind of the receiver itself in such an operand marks the receiver, not its slots.
    module TypedOperandDoubt
      INDEX_WRITES = Set[
        Prism::IndexOrWriteNode, Prism::IndexAndWriteNode, Prism::IndexOperatorWriteNode, Prism::IndexTargetNode
      ].freeze
      TARGETS = Set[
        Prism::LocalVariableTargetNode, Prism::InstanceVariableTargetNode, Prism::ClassVariableTargetNode,
        Prism::GlobalVariableTargetNode
      ].freeze
      # The nodes that bind the variable targets under them.
      BINDERS = Set[
        Prism::MultiWriteNode, Prism::ForNode, Prism::RescueNode, Prism::InNode, Prism::MatchWriteNode,
        Prism::MatchPredicateNode, Prism::MatchRequiredNode
      ].freeze
      # The nodes whose parts do not run where they are written.
      UNRUN = Set[Prism::DefNode, Prism::DefinedNode].freeze
      # The nodes whose body has its own locals and another `self`. A class variable or global there may be the same.
      OWN_BODY = Set[Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode].freeze
      ALONE = Set[:typed].freeze
      PLAIN = %i[plain].freeze
      private_constant :INDEX_WRITES, :TARGETS, :BINDERS, :UNRUN, :OWN_BODY, :ALONE, :PLAIN

      module_function

      # {.mark} for each typed operand the expression `node` holds. The block answers the part of a node that is typed,
      # or nil for a node that is evaluated. What it answers for a block is its parameters, which are the block's own.
      def mark_held(node, scope, nesting = 0, inner = 0, &typed_part)
        scope = mark(typed_part.call(node), scope, nesting, deeper(node, inner))
        scope = mark_list(node, scope, nesting, inner) if node.instance_of?(Prism::RescueNode)
        scope = mark_splats(node, scope, nesting, inner) if node.instance_of?(Prism::WhenNode)
        return scope if UNRUN.include?(node.class)

        nesting = deeper(node, nesting)
        each_part(node, inner) { |child, within| scope = mark_held(child, scope, nesting, within, &typed_part) }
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

      # {.mark} for the exception list of `rescue_node`, which runs before its clause and before every later one, and
      # for the operands of its reference (`rescue => h[x = 1]`).
      def mark_list(rescue_node, scope, nesting = 0, inner = 0)
        scope = mark(rescue_node.reference, scope, nesting, inner)
        rescue_node.exceptions.reduce(scope) { |acc, listed| mark(listed, acc, nesting, inner) }
      end

      # {.mark} for each splat in the list of `when_node`. The evaluator evaluates the other tests.
      def mark_splats(when_node, scope, nesting, inner)
        when_node.conditions.grep(Prism::SplatNode).reduce(scope) { |acc, splat| mark(splat, acc, nesting, inner) }
      end

      # `scope` with a mark on each variable a write in `operands` rebinds and each slot narrowing one may have made
      # stale. `nesting` counts the blocks and lambdas between the operand and the node, past which a block's own local
      # is not the variable. `inner` adds to it for variables alone: in the body of an {OWN_BODY} node no local, and no
      # instance variable, is the one of that name here, however many blocks it is in. `bound` is true below a
      # node of {BINDERS} in the operand: where the operand is a pattern itself, the evaluator binds its targets.
      def mark(operands, scope, nesting = 0, inner = 0, bound = false) # rubocop:disable Style/OptionalBooleanParameter
        return scope if operands.nil? || UNRUN.include?(operands.class)

        scope = mark_variable(operands, scope, nesting + inner, bound)
        scope = mark_write(operands, scope, nesting) unless scope.indexed_narrowings.empty?
        bound ||= BINDERS.include?(operands.class)
        nesting = deeper(operands, nesting)
        each_part(operands, inner) { |child, within| scope = mark(child, scope, nesting, within, bound) }
        scope
      end

      # An instance, class or global variable the scope does not bind reads a type that covers all its writes. A local
      # it does not bind is marked: a join gives it the `nil` of the arm that did not write it.
      def mark_variable(node, scope, nesting, bound)
        klass = node.class
        if CapturedLocals::LOCAL_WRITE_NODES.include?(klass)
          return scope if node.depth < nesting || (TARGETS.include?(klass) && !bound)

          return scope.with_report_doubt([:local, node.name], :typed)
        end

        written = CapturedLocals::NON_LOCAL_WRITE_NODES.include?(klass)
        name = written ? node.name : ReflectiveIvarWrite.literal_name(node)
        return scope if name.nil? || (TARGETS.include?(klass) && !bound) || CapturedLocals.bound_type(scope, name).nil?

        kind = CapturedLocals.variable_kind(name)
        nesting == Float::INFINITY && kind == :ivar ? scope : scope.with_report_doubt([kind, name], :typed)
      end

      # Each child of `node` with the `inner` of {.mark} for it.
      def each_part(node, inner)
        body = node.body if OWN_BODY.include?(node.class)
        node.rigor_each_child { |child| yield child, child.equal?(body) ? Float::INFINITY : inner }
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
      private_class_method :deciding, :mark_splats, :each_part, :deeper, :mark_variable, :mark_write, :writer?,
                           :stored_key
    end
  end
end
