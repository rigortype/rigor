# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "../type"
require_relative "captured_locals"
require_relative "dynamic_origin"
require_relative "narrowing"
require_relative "operand_chain_effects"

module Rigor
  module Inference
    # Issue #4164 — the two edges of a condition that holds `expr in pattern`.
    #
    # The match is typed with every name the pattern binds, and both edges of the condition were narrowed from that
    # scope, so `y` read as bound where the match had failed: `if v in Integer => y; end; y` was `Integer` where Ruby
    # holds `nil`. {.of} rebinds, on each edge where a match did not certainly match, the names its pattern binds,
    # unless the subject's type proves the match succeeds. The rebound type is gradual (`Dynamic[Integer?]`): a
    # `nil` the engine cannot tie to a path the program takes must not report.
    #
    # A match is looked for only where the condition's value says whether it matched: the condition itself, reached
    # through a single-statement parenthesis, `!` / `not`, and an operand of `&&` / `||`. Any other node ends the walk
    # and leaves the edges as they were computed. So does a name the condition writes more than once. The scope after
    # a match that is not a condition is not touched.
    #
    # Normative statement: `docs/type-specification/control-flow-analysis.md`, "One-line pattern match as a
    # condition".
    module MatchPredicateEdges
      BLOCK_NODES = Set[Prism::BlockNode, Prism::LambdaNode].freeze
      private_constant :BLOCK_NODES

      module_function

      # The `[truthy, falsey]` scopes of the condition `node` — {Narrowing.predicate_scopes} of `post`, the scope it
      # leaves, past what its operands write ({OperandChainEffects.edges}) — with the names bound by a match inside it
      # read as Ruby leaves them. `entry` is the scope the condition was entered with.
      def of(node, entry, post)
        edges = OperandChainEffects.edges(node, Narrowing.predicate_scopes(node, post))
        truthy = rebind(node, node, true, entry, edges[0])
        falsey = rebind(node, node, false, entry, edges[1])
        truthy.equal?(edges[0]) && falsey.equal?(edges[1]) ? edges : [truthy, falsey]
      end

      # `edge` after every match under `node`, where `value` is what `node` is known to be on it: true, false, or nil
      # when either. A match under a known-true value certainly matched, and under a known-false one certainly failed.
      def rebind(root, node, value, entry, edge)
        case node
        when Prism::MatchPredicateNode
          value == true ? edge : unmatched(root, node, value, entry, edge)
        when Prism::ParenthesesNode
          inner = sole_statement(node)
          inner ? rebind(root, inner, value, entry, edge) : edge
        when Prism::CallNode
          if negation?(node)
            rebind(root, node.receiver, value.nil? ? nil : !value, entry, edge)
          else
            edge
          end
        when Prism::AndNode, Prism::OrNode
          # A true `&&` and a false `||` say both operands are that value; the other outcome says nothing of either.
          known = value == node.is_a?(Prism::AndNode) ? value : nil
          rebind(root, node.right, known, entry, rebind(root, node.left, known, entry, edge))
        else
          edge
        end
      end

      def sole_statement(node)
        body = node.body
        body.body.first if body.is_a?(Prism::StatementsNode) && body.body.size == 1
      end

      def negation?(node)
        node.name == :! && !node.receiver.nil? && node.arguments.nil? && node.block.nil?
      end

      # `edge` for a match that did not certainly match there. CRuby assigns a pattern's targets as it goes, so a failed
      # match may have assigned any of them, and each name reads what the pattern binds or what it read before, as a
      # gradual type. The target of the outermost `pattern => name` alone is assigned after its pattern matched, so
      # where the match certainly failed a name that was bound still holds what it held.
      def unmatched(root, match, value, entry, edge)
        names = targets(match.pattern)
        return edge if names.empty? || proven?(match, edge)

        capture = match.pattern.target.name if value == false && match.pattern.is_a?(Prism::CapturePatternNode)
        names.reduce(edge) do |scope, name|
          next scope unless scope.local(name) && writes(root, name) == 1

          before = entry.local(name)
          next held(scope, entry, name, before) if name == capture && before

          gradual(scope, name, before || Type::Combinator.constant_of(nil))
        end
      end

      # Whether the match succeeds for every value of the subject, read in the scope the condition leaves: a bare
      # `in name`, or an array pattern of bare names over tuples of exactly that length. Nothing else is proven.
      def proven?(match, scope)
        case (pattern = match.pattern)
        when Prism::LocalVariableTargetNode then true
        when Prism::ArrayPatternNode
          pattern.constant.nil? && pattern.rest.nil? && pattern.requireds.all?(Prism::LocalVariableTargetNode) &&
            tuples_of?(scope.type_of(match.value), pattern.requireds.size)
        else
          false
        end
      end

      def tuples_of?(type, length)
        members = type.is_a?(Type::Union) ? type.members : [type]
        members.all? { |member| member.is_a?(Type::Tuple) && member.elements.size == length }
      end

      def gradual(scope, name, before)
        cause = DynamicOrigin::UNSUPPORTED_SYNTAX
        facets = [scope.local(name), before].flat_map { |type| type.is_a?(Type::Union) ? type.members : [type] }
        facets = facets.map { |type| type.is_a?(Type::Dynamic) ? type.static_facet : type }
        joined = DynamicOrigin.dynamic(Type::Combinator.union(*facets), cause)
        scope.with_local(name, joined).with_local_origin(name, cause)
      end

      # `name` rebound to the value it held before, with the marks that value carried into the condition. Each only
      # withholds a finding, and a rebind drops them.
      def held(scope, entry, name, before)
        scope = scope.with_local(name, before)
        scope = scope.with_local_declaration_mark(name) if entry.declaration_sourced?(:local, name)
        scope = scope.with_popped_element_mark(name) if entry.declaration_sourced?(:popped_element, name)
        scope = scope.with_published_constant_mark(:local, name) if entry.published_constant_sourced?(:local, name)
        cause = entry.optimistic_local(name)
        return scope unless cause

        scope.with_optimistic_local(name, cause, miss: entry.optimistic_local_miss(name))
      end

      # The names `pattern` assigns. A pinned expression is a value the pattern compares with.
      def targets(pattern, names = [])
        case pattern
        when Prism::LocalVariableTargetNode then names << pattern.name
        when Prism::PinnedExpressionNode then nil
        else pattern.rigor_each_child { |child| targets(child, names) }
        end
        names
      end

      # How many nodes under `node` write the local `name` of the condition's own frame. A write inside a block counts
      # when it binds past the block (its `depth`), so a block's own local of that name does not.
      def writes(node, name, nesting = 0)
        own = CapturedLocals::LOCAL_WRITE_NODES.include?(node.class) && node.name == name && node.depth >= nesting
        count = own ? 1 : 0
        nesting += 1 if BLOCK_NODES.include?(node.class)
        node.rigor_each_child { |child| count += writes(child, name, nesting) }
        count
      end
    end
  end
end
