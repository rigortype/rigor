# frozen_string_literal: true

require "prism"

require_relative "captured_locals"
require_relative "indexed_narrowing"
require_relative "../source/node_children"

module Rigor
  module Inference
    # Marks a binding whose type may be stale: code the analyzer does not follow may have changed the value since. The
    # type stays, and every reader that types the program keeps reading it; only a reader that reports asks for the mark
    # (`CertaintyGate.doubtful?` with `declines_on: :report`) and says nothing over a value computed from one. So a mark
    # can withhold a report and can never add one, and whoever sets marks may over-approximate at the cost of true
    # reports alone (docs/internal-spec/inference-engine.md § "Optimistic Nil-Free Lookup & `OptimisticOrigin`").
    #
    # `Scope#report_doubts` holds the marks, each under a ref: `[kind, name]` for a variable and `[kind, name, key]` for
    # the slot `name[key]` of one. A slot's mark speaks of the slot's narrowing (`Scope#indexed_narrowing`) and is read
    # only while there is one. This module owns the read side and what a write does to a mark; what sets one is the
    # caller's rule. {SlotNarrowingEscape::DoubtTrigger} is the one there is, for slots, and {.bind} carries its marks
    # to the variables bound from them.
    module ReportDoubt
      # The variable kinds a mark is kept for. A global or a class variable takes a row in each table here when a rule
      # marks one.
      READS = { Prism::LocalVariableReadNode => :local, Prism::InstanceVariableReadNode => :ivar }.freeze
      TARGETS = { Prism::LocalVariableTargetNode => :local, Prism::InstanceVariableTargetNode => :ivar }.freeze
      PLAIN_WRITES = { Prism::LocalVariableWriteNode => :local, Prism::InstanceVariableWriteNode => :ivar }.freeze
      # The writes that compute from the old value, or may keep it.
      COMPOUND_WRITES = {
        Prism::LocalVariableOrWriteNode => :local, Prism::LocalVariableAndWriteNode => :local,
        Prism::LocalVariableOperatorWriteNode => :local, Prism::InstanceVariableOrWriteNode => :ivar,
        Prism::InstanceVariableAndWriteNode => :ivar, Prism::InstanceVariableOperatorWriteNode => :ivar
      }.freeze
      SLOT_WRITES = Set[
        Prism::IndexOrWriteNode, Prism::IndexAndWriteNode, Prism::IndexOperatorWriteNode
      ].freeze
      # The nodes that bind the targets in one part to the value of another.
      DESTRUCTURING = Set[Prism::MultiWriteNode, Prism::MatchRequiredNode, Prism::MatchPredicateNode].freeze
      BINDERS = Set[*PLAIN_WRITES.keys, *COMPOUND_WRITES.keys, *SLOT_WRITES, *DESTRUCTURING].freeze
      private_constant :READS, :TARGETS, :PLAIN_WRITES, :COMPOUND_WRITES, :SLOT_WRITES, :DESTRUCTURING, :BINDERS

      module_function

      # Whether the value of `node` is computed from a marked variable or slot.
      def doubtful?(node, scope)
        return false if node.nil? || scope.report_doubts.empty? || node.instance_of?(Prism::DefNode)
        return true if marked?(node, scope)

        found = false
        node.rigor_each_child { |child| found ||= doubtful?(child, scope) }
        found
      end

      # {.doubtful?} with each read under `node` asked in the scope `scopes` (a scope index) holds for it, so a mark an
      # earlier operand of the same condition set counts (`wr((h)) && h[:k] == 1`). For a reader that only reports, as
      # the mark itself is; `node` is typed in the scope it is entered with whatever this answers.
      def doubtful_within?(node, scopes)
        return false if node.instance_of?(Prism::DefNode)

        scope = scopes[node]
        return true if scope && !scope.report_doubts.empty? && marked?(node, scope)

        found = false
        node.rigor_each_child { |child| found ||= doubtful_within?(child, scopes) }
        found
      end

      # Whether `node` itself reads a marked variable or slot.
      def marked?(node, scope)
        kind = READS[node.class]
        return scope.report_doubts.key?([kind, node.name]) if kind

        slot = slot_ref(node)
        !slot.nil? && scope.report_doubts.key?(slot) && !scope.indexed_narrowing(*slot).nil?
      end

      # The ref of the slot `node` reads (`h[:k]`, `h[:k] ||= v`), or nil.
      def slot_ref(node)
        return nil unless SLOT_WRITES.include?(node.class) || (node.instance_of?(Prism::CallNode) && node.name == :[])

        arguments = node.arguments&.arguments
        IndexedNarrowing.stable_address(node.receiver, arguments.first) if arguments&.size == 1
      end

      # The evaluator's `[type, scope]` for the write `node`, run from `entry`, with the marks of what it wrote.
      def past(node, entry, result)
        type, post = result
        return result if post.report_doubts.empty? || !BINDERS.include?(node.class)

        bound = bind(node, entry, post)
        bound.equal?(post) ? result : [type, bound]
      end

      # `post`, the scope the write `node` left, with a mark on each variable or slot it wrote a doubtful value to, and
      # none on one it wrote a plain value to. `y += 1` and `y ||= 1` compute from the old value, so they keep its mark.
      def bind(node, entry, post)
        return rebind(node, node.value, post) if node.instance_of?(Prism::MultiWriteNode)
        return rebind(node.pattern, node.value, post) if DESTRUCTURING.include?(node.class)

        slot = slot_ref(node) if SLOT_WRITES.include?(node.class)
        ref = slot || written_ref(node)
        return post if ref.nil?
        return post.with_report_doubt(ref) if doubtful?(node.value, post)

        # A slot no narrowing described before the write is stored fresh, so a mark an earlier one left is not its own.
        fresh = slot ? entry.indexed_narrowing(*slot).nil? : PLAIN_WRITES.key?(node.class)
        fresh ? post.without_report_doubt(ref) : post
      end

      def written_ref(node)
        kind = PLAIN_WRITES[node.class] || COMPOUND_WRITES[node.class]
        [kind, node.name] if kind
      end

      # `scope` with each variable target in `targets` (a pattern, a `for` index, a `rescue` reference) bound to parts
      # of `value`, or to a value nothing in the program spells where that is nil.
      def rebind(targets, value, scope)
        return scope if targets.nil? || scope.report_doubts.empty?

        doubt = doubtful?(value, scope)
        target_refs(targets).reduce(scope) do |acc, ref|
          doubt ? acc.with_report_doubt(ref) : acc.without_report_doubt(ref)
        end
      end

      # `scope` with each mark one of `sources` has, where control may come from any of them.
      def carried(sources, scope)
        sources.reduce(scope) do |acc, source|
          source.report_doubts.each_key.reduce(acc) { |inner, ref| inner.with_report_doubt(ref) }
        end
      end

      # `scope`, in which `name` may hold what `arm`, a `break` of a loop, left it, with the mark `arm` has on it.
      def joined(arm, name, scope)
        return scope if arm.report_doubts.empty?

        ref = [CapturedLocals.variable_kind(name), name]
        arm.report_doubts.key?(ref) ? scope.with_report_doubt(ref) : scope
      end

      # `scope`, in which `name` holds what `arms` leave it and nothing else: past `while true`, its `break`s. An arm
      # that leaves the name unbound says nothing, so the mark stands.
      def left_by(arms, name, scope)
        ref = [CapturedLocals.variable_kind(name), name]
        doubt = arms.any? { |arm| arm.report_doubts.key?(ref) || CapturedLocals.bound_type(arm, name).nil? }
        doubt ? scope : scope.without_report_doubt(ref)
      end

      # `scope` where a block's parameters `names` shadow the variables of those names.
      def shadow(names, scope)
        return scope if scope.report_doubts.empty?

        names.reduce(scope) { |acc, name| acc.without_report_doubt([:local, name]) }
      end

      # `scope` with the marks a write the evaluator did not run in place may leave: one in a closure, or in an operand
      # it typed as a value. Such a write may not run, so it takes no mark away.
      def spread(node, scope)
        return scope unless BINDERS.include?(node.class) && doubtful?(node.value, scope)

        bind(node, scope, scope)
      end

      def target_refs(node)
        kind = TARGETS[node.class]
        return [[kind, node.name]] if kind

        refs = []
        node.rigor_each_child { |child| refs.concat(target_refs(child)) }
        refs
      end
    end
  end
end
