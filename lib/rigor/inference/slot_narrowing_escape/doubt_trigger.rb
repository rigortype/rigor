# frozen_string_literal: true

require "prism"

require_relative "../../type"
require_relative "../indexed_narrowing"
require_relative "../intervening_ivar_reset"
require_relative "../report_doubt"
require_relative "../unmodelled_use"
require_relative "relation"

module Rigor
  module Inference
    module SlotNarrowingEscape
      # Issues #4152 and #4144 — a slot narrowing that code not spelled on the receiver may have made stale keeps its
      # type and takes a {ReportDoubt} mark, so no condition on it is reported as constant.
      #
      # The trigger is syntax, and over-approximates: a call or write that mentions a variable {Relation} ties to the
      # receiver, unless {SlotNarrowingEscape.pure?} says the call writes nothing. A needless mark costs a true report.
      # Flooring the slot instead opens the other arm of every test on it, where `y = nil; y = 1 if h[:k]; y.succ` then
      # reports a possible `nil` on correct code; that needs an exact answer to "may this call write the slot".
      module DoubtTrigger
        # The evaluator runs a block's body again until its scope settles, and a local an `->` body writes floors.
        LOOPS = Set[Prism::WhileNode, Prism::UntilNode, Prism::ForNode].freeze
        # The calls whose block reads the receiver as `self`, which names no variable.
        SELF_BLOCKS = %i[instance_eval instance_exec].freeze
        # The classes whose instances no code can change.
        IMMEDIATE_CLASSES = Set["Integer", "Symbol", "TrueClass", "FalseClass", "NilClass"].freeze
        private_constant :LOOPS, :SELF_BLOCKS, :IMMEDIATE_CLASSES

        module_function

        # `scope` with each slot marked that a loop body in `node` may make stale, before the body is read: a
        # later pass reads what an earlier one wrote.
        def before_statement(node, scope, evaluator)
          return scope if scope.indexed_narrowings.empty? || !loops?(node)

          mark(node, scope, Walk.new(evaluator, scope, 0), flowing: false, active: false)
        end

        # `scope` with each slot marked that `node` may have made stale. `flowing` is {SlotNarrowingEscape.sweep}'s: the
        # evaluator runs the statement lists of `node` itself.
        def after(node, scope, evaluator, before, flowing)
          return scope if scope.indexed_narrowings.empty? && scope.report_doubts.empty?

          mark(node, scope, Walk.new(evaluator, before, 0), flowing: flowing, active: true)
        end

        def loops?(node)
          return true if LOOPS.include?(node.class)
          return false if node.instance_of?(Prism::DefNode)

          found = false
          node.rigor_each_child { |child| found ||= loops?(child) }
          found
        end

        # Children first, so a write reads the marks the calls in its value made. `active` is false until a loop is
        # entered ({.before_statement}).
        def mark(node, scope, walk, flowing:, active:)
          return scope if node.instance_of?(Prism::DefNode)

          active ||= LOOPS.include?(node.class)
          flowing &&= UnmodelledUse.flow_node?(node)
          node.rigor_each_child do |child|
            next if flowing && child.instance_of?(Prism::StatementsNode)

            scope = mark(child, scope, walk, flowing: flowing, active: active)
          end
          active ? ReportDoubt.spread(node, mark_slots(node, scope, walk)) : scope
        end

        def mark_slots(node, scope, walk)
          return scope unless site?(node)

          relation = harmless = nil
          scope.indexed_narrowings.each_key do |key|
            ref = [key.receiver_kind, key.receiver_name, key.key]
            next if TypedOperandDoubt.passed_on(scope.report_doubts[ref], false)
            # A slot this statement stored holds what it stored.
            next unless walk.before.indexed_narrowings.key?(key)

            relation ||= Relation.of(walk.before)
            next unless reaches?(node, key, relation, scope)

            harmless = harmless?(node, scope, walk) if harmless.nil?
            break if harmless

            scope = scope.with_report_doubt(ref)
          end
          scope
        end

        def site?(node)
          UnmodelledUse.hand_off_node?(node) || WRITE_NODES.include?(node.class) ||
            node.instance_of?(Prism::ForwardingSuperNode)
        end

        def harmless?(node, scope, walk)
          return false if node.instance_of?(Prism::CallNode) && SELF_BLOCKS.include?(node.name)

          SlotNarrowingEscape.pure?(node, scope, walk)
        end

        # A call or write spelled on the receiver itself is {IndexedNarrowing}'s and {SlotNarrowingEscape}'s. A bare
        # `super` hands on every parameter and spells none.
        def reaches?(node, key, relation, scope)
          return true if node.instance_of?(Prism::ForwardingSuperNode)

          on = node.receiver if node.respond_to?(:receiver)
          return false if on && IndexedNarrowing.stable_receiver(on) == [key.receiver_kind, key.receiver_name]

          relation.mentions?(node, key.receiver_name) { |part| hands_no_object?(part, key, scope) } ||
            (relation.rooted?(key.receiver_name) && InterveningIvarReset.candidate?(node))
        end

        # Whether `part` of a call hands on nothing the slot `key` can be written through: a read of a slot that holds
        # a value with no content of its own, and `**h`, a copy of the receiver, where the slot `key` holds such a one.
        def hands_no_object?(part, key, scope)
          case part
          when Prism::CallNode
            slot = ReportDoubt.slot_ref(part)
            # A store that puts an object in that slot before `part` runs mentions the receiver itself.
            !slot.nil? && !TypedOperandDoubt.passed_on(ReportDoubt.mark_of(part, scope), false) &&
              immediate?(scope.indexed_narrowing(*slot))
          when Prism::AssocSplatNode
            receiver = [key.receiver_kind, key.receiver_name]
            IndexedNarrowing.stable_receiver(part.value) == receiver &&
              immediate?(scope.indexed_narrowing(*receiver, key.key))
          else false
          end
        end

        # A bare class is not asked: no condition on a slot that reads `Integer` folds, so there is no report to keep.
        def immediate?(type)
          case type
          when Type::Union then type.members.all? { |member| immediate?(member) }
          when Type::Constant then IMMEDIATE_CLASSES.include?(type.value.class.name)
          when Type::IntegerRange then true
          else false
          end
        end
      end
      private_constant :DoubtTrigger
    end
  end
end
