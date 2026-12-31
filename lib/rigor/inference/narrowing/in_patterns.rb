# frozen_string_literal: true

require "prism"

require_relative "../../source/node_children"
require_relative "../../type"
require_relative "../match_rebinding"
require_relative "../operand_effects"
require_relative "case_miss_verdict"
require_relative "complements"

module Rigor
  module Inference
    module Narrowing
      # The `in` patterns whose edges say something about the subject: a bare class (ADR-47 WD3a) and a value pattern
      # of literals alone (issue #4255), and the `nil` a wider type loses (issue #4385). Plain
      # functions on Prism nodes and `Rigor::Type` values; binding them into a scope is `Narrowing`'s.
      module InPatterns
        NO_NAMES = [].freeze

        module_function

        # The class-constant node of a `in C` / `in C => x` pattern (the only `in` shapes whose match is pure
        # `is_a?`), or nil for any pattern that deconstructs, binds, or matches a value.
        def bare_class_node(pattern)
          case pattern
          when Prism::ConstantReadNode, Prism::ConstantPathNode
            pattern
          when Prism::CapturePatternNode
            value = pattern.value
            value if value.is_a?(Prism::ConstantReadNode) || value.is_a?(Prism::ConstantPathNode)
          end
        end

        # The literal nodes of a pattern made of literals alone (`lit`, `lit | lit`, `(lit)`, `lit => x`), or nil.
        def literal_nodes(pattern)
          case pattern
          when Prism::IntegerNode, Prism::StringNode, Prism::SymbolNode,
               Prism::TrueNode, Prism::FalseNode, Prism::NilNode
            [pattern]
          when Prism::ParenthesesNode then literal_nodes(pattern.body)
          when Prism::CapturePatternNode then literal_nodes(pattern.value)
          when Prism::AlternationPatternNode
            left = literal_nodes(pattern.left)
            right = literal_nodes(pattern.right)
            left && right && (left + right)
          end
        end

        # The index of the first `in` clause of `conditions` whose pattern may run code of the program's
        # ({.may_run_code?}), or nil. An `in` test is not evaluated (#1501), so what such code does to the subject does
        # not show, and no search of the node finds every way it can.
        def first_opaque(conditions, scope)
          conditions.index { |clause| clause.is_a?(Prism::InNode) && may_run_code?(clause.pattern, scope) }
        end

        # Whether trying `pattern` against the subject may run code that gives the subject another value, through a
        # closure or another object as well as by a write it shows: a guard, a lambda, an interpolation, a command
        # literal, `self`, a constant other than a library's class or module with core's `===`
        # ({CaseMissVerdict.core_case_equality?}), a `^(…)` around anything but a literal, or any `^name`, whose type
        # covers only the writes of its own class. A `===`, conversion or test redefined on a core class in a way the
        # engine does not see is not looked for.
        def may_run_code?(pattern, scope)
          case pattern
          when Prism::IfNode, Prism::UnlessNode, Prism::LambdaNode, Prism::EmbeddedStatementsNode,
               Prism::EmbeddedVariableNode, Prism::XStringNode, Prism::InterpolatedXStringNode, Prism::SelfNode,
               Prism::PinnedVariableNode
            true
          when Prism::ConstantReadNode, Prism::ConstantPathNode
            !CaseMissVerdict.core_case_equality?(pattern, scope)
          when Prism::PinnedExpressionNode then !literal?(pattern.expression)
          else pattern.compact_child_nodes.any? { |child| may_run_code?(child, scope) }
          end
        end

        def literal?(node)
          case node
          when Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode, Prism::ImaginaryNode, Prism::StringNode,
               Prism::SymbolNode, Prism::RegularExpressionNode, Prism::TrueNode, Prism::FalseNode, Prism::NilNode
            true
          else false
          end
        end

        # `[body_scope, falsey_scope]` for an `in` clause of literals or with a `nil` alternative, or nil where it
        # narrows nothing. `place` puts the clause against the first one that may run code ({.first_opaque}): nil when
        # there is none, -1 before it, 0 or 1 at or past it. Before it the unmatched edge is left as it was, which that
        # clause's code would carry the narrowing past, and from it on the body too.
        def clause_scopes(subject, pattern, scope, place)
          literals = literal_nodes(pattern)
          return [scope, scope] if literals && place && !place.negative?

          edges = literals &&
                  Narrowing.send(:keep_gradual_marks, pattern, scope, literal_edges(subject, pattern, scope))
          edges ||= singleton_edges(subject, pattern, scope) unless place
          edges = OptimisticOrigin.keep_narrowed_marks(scope, edges) do |probe, *at|
            literal_edges(subject, pattern, probe, at) || singleton_edges(subject, pattern, probe)
          end
          edges && place ? [edges.first, scope] : edges
        end

        # Issue #4255 — `literal === subject`, for a local or instance variable the pattern does not itself bind.
        def literal_edges(subject, pattern, scope, miss_target = nil, rewritten = NO_NAMES)
          literals = literal_nodes(pattern)
          slot = literals && Narrowing.send(:case_subject_slot, subject, scope)
          return nil unless literals && slot && %i[local ivar].include?(slot.kind)
          return nil if (rewritten | OperandEffects.written_variables(pattern)).map(&:to_sym).include?(slot.name)

          types = literals.map { |node| Narrowing.send(:static_literal_type, node, scope) }
          truthy, falsey = literal_types(slot.current, types)
          truthy && Narrowing.send(:literal_slot_edges, scope, slot, truthy, falsey, miss_target)
        end

        # The `nil`, `true` and `false` among the alternatives of `pattern` where `nil` is one, else none. One of them
        # matches every subject equal to it whatever the other alternatives do, so a subject no alternative matched is
        # none of them. `true` and `false` alone narrow nothing here (issue #4385 asks for `nil`).
        def nil_alternatives(pattern)
          nodes = singleton_alternatives(pattern)
          nodes.any?(Prism::NilNode) ? nodes : NO_NAMES
        end

        def singleton_alternatives(pattern)
          case pattern
          when Prism::NilNode, Prism::TrueNode, Prism::FalseNode then [pattern]
          when Prism::ParenthesesNode then singleton_alternatives(pattern.body)
          when Prism::CapturePatternNode then singleton_alternatives(pattern.value)
          when Prism::AlternationPatternNode
            singleton_alternatives(pattern.left) + singleton_alternatives(pattern.right)
          else NO_NAMES
          end
        end

        # Issue #4385 — `[matched, unmatched]` for a pattern with a `nil` alternative over a subject {.literal_edges}
        # does not narrow (`String?`), or nil where nothing leaves the subject. The unmatched edge is the entry scope
        # with the subject's type alone narrowed as `when` narrows it: `nil === x` runs no match, so what `when` forgets
        # there stays. The matched edge is the entry scope, so nothing inside a `nil` arm reads differently. An instance
        # variable of a finite union of literals keeps its unmatched edge (issue #4255).
        def singleton_edges(subject, pattern, scope, rewritten = NO_NAMES)
          nodes = nil_alternatives(pattern)
          slot = singleton_slot(subject, pattern, scope, rewritten) unless nodes.empty?
          return nil unless slot
          return nil if slot.kind == :ivar && literal_types(slot.current, [Type::Combinator.constant_of(nil)])

          type = Narrowing.send(:case_when_types, scope, slot.current, nodes).last
          return nil if type == slot.current

          marked = Narrowing.send(:unwrap_case_subject, subject).is_a?(Prism::LocalVariableReadNode) &&
                   scope.gradual_narrowing?(slot.name)
          unmatched = Narrowing.send(:case_when_falsey_scope, scope, slot, type, marked)
          CaseLiterals.keep_range_marks(scope, [scope, unmatched])
        end

        # The slot {.singleton_edges} narrows, or nil: the pattern runs no code and matches no Regexp, and no
        # enclosing chain writes the subject. A capture writes only where the pattern matched.
        def singleton_slot(subject, pattern, scope, rewritten)
          return nil if may_run_code?(pattern, scope) ||
                        MatchRebinding::Operands.known_regexp_pattern?(pattern, scope)

          slot = Narrowing.send(:case_subject_slot, subject, scope)
          slot unless slot.nil? || rewritten.map(&:to_sym).include?(slot.name)
        end

        # `outer`, and the variables `node` writes or captures into when it is an `&&` / `||` chain or a conditional
        # that holds an `expr in pattern`. A literal pattern on one of them narrows nothing anywhere in it, whose
        # edges lay one operand's over the value another left.
        def chain_names(node, outer)
          case node
          when Prism::AndNode, Prism::OrNode, Prism::IfNode, Prism::UnlessNode
            match_predicate_in?(node) ? outer | OperandEffects.written_variables(node) : outer
          else outer
          end
        end

        def match_predicate_in?(node)
          return true if node.is_a?(Prism::MatchPredicateNode)

          node.rigor_each_child { |child| return true if match_predicate_in?(child) }
          false
        end

        # `[matched, unmatched]` of `current` under `literal === current` for each of `literals` in turn, or nil where
        # {Complements.literal_test_edges} answers nil.
        def literal_types(current, literals)
          edges = literals.map { |literal| Complements.literal_test_edges(current, literal, :===) }
          return nil if edges.any?(&:nil?)

          unmatched = literals.reduce(current) do |rest, literal|
            Complements.literal_test_edges(rest, literal, :===).last
          end
          [Type::Combinator.union(*edges.map(&:first)), unmatched]
        end

        # Whether the unmatched edge of a literal pattern removes a member of `type`.
        def literal_removes?(pattern, type, scope)
          nodes = literal_nodes(pattern)
          _, unmatched = literal_types(type, nodes.map { |node| scope.type_of(node) }) if nodes
          return unmatched != type if unmatched

          nodes = nil_alternatives(pattern)
          !nodes.empty? && Narrowing.send(:case_when_types, scope, type, nodes).last != type
        end
      end
    end
  end
end
