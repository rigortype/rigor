# frozen_string_literal: true

require "prism"

require_relative "../../source/node_children"
require_relative "../../type"
require_relative "../dynamic_origin"
require_relative "operands"

module Rigor
  module Inference
    module MatchRebinding
      # The match globals past a `===`, `=~`, `!~` or `when` (issues #4085, #4130). Each is its receiver's method, so
      # where the receiver's flow type says no match runs, the name alone should not forget `$~`, `$1`… A flow type
      # can be wrong, and a narrowing kept wrongly reports correct code, so nothing is kept: every match global reads
      # `Dynamic[top]`, on both edges. An operator not judged so forgets by name ({Calls}). `Dynamic[top]` still
      # narrows like any other type, so code that nil-tests `$~` and then uses it unguarded is reported.
      #
      # Inside a block, the block scan counts a `===` receiver, a `when` condition or a pin by its spelling; one that
      # reads a variable is judged the same way ({.judged_read?}, issue #4131).
      #
      # {.past} is asked after every node the statement evaluator evaluates, so it sees an operator wherever it sits:
      # an array, an interpolation, an argument, a `rescue` modifier. Where a statement both forgets and holds an
      # operator judged to run no match, `Dynamic[top]` wins whichever runs last.
      module Operators
        NAMES = Set[:===, :=~, :!~].freeze
        # A String or Symbol `=~`, and the `!~` that runs it, matches its argument.
        STRING_CLASSES = %w[String Symbol].freeze
        # A node whose statements and predicates are each evaluated by themselves.
        CONTAINERS = Set[
          Prism::ProgramNode, Prism::StatementsNode, Prism::IfNode, Prism::UnlessNode, Prism::ElseNode,
          Prism::CaseNode, Prism::CaseMatchNode, Prism::WhenNode, Prism::InNode, Prism::BeginNode, Prism::RescueNode,
          Prism::EnsureNode, Prism::WhileNode, Prism::UntilNode, Prism::ForNode
        ].freeze
        # Code whose match the block scan and the frame rules answer for, or that runs in a frame of its own.
        OTHER_CODE = Set[
          Prism::BlockNode, Prism::LambdaNode, Prism::DefNode, Prism::ClassNode, Prism::ModuleNode,
          Prism::SingletonClassNode
        ].freeze
        private_constant :NAMES, :STRING_CLASSES, :CONTAINERS, :OTHER_CODE

        # What a node holds, in rising order: no operator; one not judged to run no match, which forgets or not by
        # name; a `===` or `when` that nothing forgets on although it is not judged; one judged to run no match.
        NONE, BY_NAME, UNPROVEN, NO_MATCH = (0..3).to_a
        private_constant :NONE, :BY_NAME, :UNPROVEN, :NO_MATCH

        module_function

        # `result`, the `[type, scope]` of evaluating `node` from the scope `before`, with the match globals read as
        # `Dynamic[top]`: every one bound before or after where `node` holds an operator judged to run no match, and
        # every one still bound after where it holds a `===` or `when` that nothing forgets on though not judged. An
        # operator that may run a match forgets as its own rule says, a `Dynamic` binding with the rest.
        def past(node, before, result)
          type, after = result
          return result unless before.match_globals_bound? || after.match_globals_bound?
          return result if CONTAINERS.include?(node.class)

          held = held_by(node, before)
          return doubted(node, before, result) if held < UNPROVEN

          names = match_names(after)
          names |= match_names(before) if held == NO_MATCH
          bound = names.reduce(after) { |acc, name| acc.with_global(name, withheld) }
          # A mark outlives the statement-level forget of a construct judged to run no match.
          [type, held == NO_MATCH ? bound.doubt_forgotten_match_globals(before.forgotten_match_doubts - names) : bound]
        end

        # Issue #4131 — past a call whose block is judged to run no match, the globals stay forgotten and take a mark.
        # One the call did not forget, as past a thread's root block, takes none.
        def doubted(node, before, result)
          type, after = result
          return result unless before.match_globals_bound? && holds_inert_block?(node, before)

          [type, after.doubt_forgotten_match_globals(match_names(before) - match_names(after))]
        end

        def holds_inert_block?(node, scope)
          return true if node.is_a?(Prism::CallNode) && inert_block?(node, scope)

          found = false
          node.rigor_each_child do |child|
            found ||= holds_inert_block?(child, scope) unless OTHER_CODE.include?(child.class)
          end
          found
        end

        # What a narrowing not known to survive reads as.
        def withheld = DynamicOrigin.untyped(DynamicOrigin::INFERRED_RETURN_UNTYPED)

        def match_names(scope) = scope.globals.keys - scope.forget_match_globals.globals.keys

        # True when `node`, a `===` receiver, a `when` condition or a pinned variable inside a block, reads a local or
        # instance variable whose type in `scope`, where the block is written, holds no Regexp (issue #4131). `written`
        # names what the block writes or declares ({MatchRebinding.written_names}), whose type there says nothing about
        # a run of the block; nor does the type of a parameter seeded from its call sites, a lower bound.
        def judged_read?(node, scope, written)
          node = node.variable if node.is_a?(Prism::PinnedVariableNode)
          return false unless node.is_a?(Prism::LocalVariableReadNode) || node.is_a?(Prism::InstanceVariableReadNode)
          return false if written.include?(node.name) || scope.inferred_param?(node.name)

          inert?(Operands.node_type(node, scope), scope) { true }
        end

        # True when `call_node` passes a block whose matching constructs are all judged to run no match
        # ({MatchRebinding.inert_only?}) and forgets for nothing else: not by its own name, its operands or a closure
        # of the frame (which every kept block with such a construct makes).
        def inert_block?(call_node, scope)
          block = call_node.block
          block.is_a?(Prism::BlockNode) && MatchRebinding.inert_only?(block, scope) &&
            !forgets_otherwise?(call_node, scope)
        end

        def forgets_otherwise?(call_node, scope)
          scope.match_rebinding_closure?(keep: false) || Calls.statement_rebinds?(call_node, scope) ||
            MatchRebinding.operands_may_rebind?(call_node, scope)
        end

        def held_by(node, scope)
          held = case node
                 when Prism::CallNode then NAMES.include?(node.name) ? call_holds(node, scope) : NONE
                 when Prism::WhenNode then when_holds(node, scope)
                 else NONE
                 end
          node.rigor_each_child do |child|
            held = [held, held_by(child, scope)].max unless OTHER_CODE.include?(child.class)
          end
          held
        end

        def when_holds(node, scope)
          node.conditions.any? { |condition| Operands.known_regexp_operand?(condition, scope) } ? BY_NAME : UNPROVEN
        end

        def call_holds(node, scope)
          return NO_MATCH if no_match?(node, scope)
          return BY_NAME unless node.name == :=== && !Operands.known_regexp_operand?(node.receiver, scope)

          UNPROVEN
        end

        # True when the receiver's flow type, and for a String or Symbol `=~` / `!~` its argument's, says the call
        # runs no match in this frame. An untyped operand, `Dynamic[top]` and `Object` say nothing.
        def no_match?(node, scope)
          return false if node.receiver.nil?

          inert?(Operands.node_type(node.receiver, scope), scope) do
            arguments = node.arguments&.arguments
            node.name == :=== ||
              (arguments&.size == 1 && inert?(Operands.node_type(arguments.first, scope), scope) { true })
          end
        end

        # True when no value of `type` is a Regexp. The block answers for a String or Symbol.
        def inert?(type, scope, &)
          case type
          when Type::Constant
            !type.value.is_a?(Regexp) && (!(type.value.is_a?(String) || type.value.is_a?(Symbol)) || yield)
          when Type::Singleton, Type::Tuple, Type::HashShape, Type::IntegerRange, Type::FloatRange,
               Type::DataInstance, Type::StructInstance then true
          when Type::Nominal then inert_class?(type.class_name, scope, &)
          when Type::Union then type.members.all? { |member| inert?(member, scope, &) }
          when Type::Difference, Type::Refined then inert?(type.base, scope, &)
          else false
          end
        end

        def inert_class?(class_name, scope)
          environment = scope.environment
          return false unless %i[disjoint unknown].include?(environment.class_ordering(class_name, "Regexp"))

          STRING_CLASSES.none? do |name|
            Operands::REGEXP_CLASS_ORDERINGS.include?(environment.class_ordering(class_name, name))
          end || yield
        end

        private_class_method :withheld, :held_by, :when_holds, :call_holds, :doubted,
                             :holds_inert_block?, :inert_block?,
                             :forgets_otherwise?, :no_match?, :inert?, :inert_class?
      end
    end
  end
end
