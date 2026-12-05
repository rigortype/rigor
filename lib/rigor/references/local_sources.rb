# frozen_string_literal: true

require "prism"

module Rigor
  module References
    # ADR-136 WD3 — where each local of one local scope (a `def`, a class or module body, the program) gets its value,
    # for {ValueSources}: `name => [source…]`, a source being a node whose value the local may take, or {SAFE} for one
    # a caller or a `rescue` fills. The sources are each write's value, a multiple assignment's or a `for`'s right-hand
    # side, a pattern's subject, a parameter default, and the call a block parameter's block is passed to. A nested
    # `def`, class, module or `class << …` body is a scope of its own and is not read.
    #
    # Two readings are guards today: a `for` variable's collection (the verdict reads a local a loop writes as
    # `site.fragile-flow` first) and a parameter default (the engine types an optional parameter's reads as untyped,
    # which the verdict reads first).
    module LocalSources
      module_function

      SAFE = :safe
      # Nodes that open a local scope of their own.
      SCOPE_GATES = [Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode].freeze
      WRITES = [
        Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
        Prism::LocalVariableAndWriteNode
      ].freeze
      # Parameters a caller fills, which the engine types as it does today.
      CALLER_PARAMETERS = [
        Prism::RequiredParameterNode, Prism::RestParameterNode, Prism::RequiredKeywordParameterNode,
        Prism::KeywordRestParameterNode, Prism::BlockParameterNode, Prism::BlockLocalVariableNode
      ].freeze
      TARGETS = [
        Prism::LocalVariableTargetNode, Prism::RequiredParameterNode, Prism::OptionalParameterNode,
        Prism::RestParameterNode, Prism::RequiredKeywordParameterNode, Prism::OptionalKeywordParameterNode
      ].freeze

      def collect(root)
        found = Hash.new { |hash, key| hash[key] = [] }
        stack = [root]
        until stack.empty?
          node = stack.pop
          next if !node.equal?(root) && SCOPE_GATES.any? { |gate| node.is_a?(gate) }

          pairs(node)&.each { |name, source| found[name] << source }
          stack.concat(node.compact_child_nodes)
        end
        found
      end

      def pairs(node)
        case node
        when *WRITES then [[node.name, node.value]]
        when Prism::MultiWriteNode then bind(targets([*node.lefts, node.rest, *node.rights]), node.value)
        when Prism::ForNode then bind(targets(node.index), node.collection)
        when Prism::MatchPredicateNode, Prism::MatchRequiredNode then bind(targets(node.pattern), node.value)
        when Prism::CaseMatchNode then bind(node.conditions.flat_map { |arm| targets(arm.pattern) }, node.predicate)
        else parameter_pairs(node)
        end
      end

      def parameter_pairs(node)
        case node
        when Prism::RescueNode then node.reference && bind(targets(node.reference), SAFE)
        when Prism::MatchWriteNode then bind(node.targets.map(&:name), SAFE)
        when Prism::OptionalParameterNode, Prism::OptionalKeywordParameterNode then [[node.name, node.value],
                                                                                     [node.name, SAFE]]
        when *CALLER_PARAMETERS then node.name && [[node.name, SAFE]]
        when Prism::CallNode then node.block.is_a?(Prism::BlockNode) ? bind(parameter_names(node.block), node) : nil
        when Prism::LambdaNode then bind(parameter_names(node), SAFE)
        end
      end

      def bind(names, source) = names.map { |name| [name, source] }

      # The names a block's or a lambda's parameters bind; numbered parameters and `it` included.
      def parameter_names(block)
        parameters = block.parameters
        case parameters
        when Prism::BlockParametersNode
          (parameters.parameters ? targets(parameters.parameters) : []) + parameters.locals.map(&:name)
        when Prism::NumberedParametersNode then (1..parameters.maximum).map { |index| :"_#{index}" }
        when Prism::ItParametersNode then [:it]
        else []
        end
      end

      # The local names a target, a parameter list or a pattern binds (`node` may be an Array of them).
      def targets(node)
        names = []
        stack = node.is_a?(Array) ? node.dup : [node]
        until stack.empty?
          current = stack.pop
          next if current.nil?

          names << current.name if TARGETS.any? { |kind| current.is_a?(kind) } && current.name
          stack.concat(current.compact_child_nodes)
        end
        names
      end
    end
  end
end
