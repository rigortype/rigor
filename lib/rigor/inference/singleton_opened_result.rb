# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "../source/reflective_call"
require_relative "../type"

module Rigor
  module Inference
    # Issue #3847 — the calls whose answer is their receiver after it may have gained singleton methods Rigor does not
    # enumerate: `o.extend(M)` (and its `send` / `public_send` / `__send__` spellings, read through
    # {Source::ReflectiveCall}), and `o.tap { |x| ... }` whose block opens `x`'s singleton (`x.extend(M)`,
    # `x.define_singleton_method`, `def x.m`, `class << x`, a call on `x.singleton_class`, `x.instance_eval` /
    # `x.instance_exec`). The answer keeps the dispatched type as the static facet of a `Dynamic`, so a method the
    # receiver's class lacks is not reported on it, and the value carries the same through a local, a method's
    # return and an argument. The statement form `o.extend(M)` on a local is the lexical exemption of
    # `CheckRules::LexicalMethodSites`; this covers the forms whose value is used.
    #
    # The module set is not read: the receiver's methods stay its class's, as a facet, and every other name is open.
    module SingletonOpenedResult
      OPENERS = Set[:extend, :define_singleton_method, :singleton_class, :instance_eval, :instance_exec].freeze
      private_constant :OPENERS

      module_function

      # `result` as a `Dynamic` over itself when `node` answers a receiver whose singleton it may have opened.
      # @param node [Prism::CallNode]
      # @param result [Rigor::Type]
      # @return [Rigor::Type]
      def apply(node, result)
        return result if result.is_a?(Type::Dynamic) || result.is_a?(Type::Bot)
        return result unless opens?(node)

        Type::Combinator.dynamic(result)
      end

      # @param node [Prism::CallNode]
      # @return [Boolean]
      def opens?(node)
        case node.name
        when :extend then true
        when :tap then tap_opens?(node.block)
        else
          invocation = Source::ReflectiveCall.invocation(node)
          !invocation.nil? && Source::ReflectiveCall.may_name?(invocation, :extend)
        end
      end

      # @param block [Prism::Node, nil]
      # @return [Boolean]
      def tap_opens?(block)
        return false unless block.is_a?(Prism::BlockNode)

        name = block_parameter(block.parameters)
        !name.nil? && opens_local?(block.body, name)
      end

      # The name the block's first parameter binds, `:it` for an `it` block, `:_1` for a numbered one.
      # @param params [Prism::Node, nil]
      # @return [Symbol, nil]
      def block_parameter(params)
        case params
        when Prism::ItParametersNode then :it
        when Prism::NumberedParametersNode then :_1
        when Prism::BlockParametersNode
          first = params.parameters&.requireds&.first
          first.name if first.is_a?(Prism::RequiredParameterNode)
        end
      end

      # @param node [Prism::Node, nil]
      # @param name [Symbol]
      # @return [Boolean]
      def opens_local?(node, name)
        return false if node.nil?
        return true if opening_of?(node, name)

        found = false
        node.rigor_each_child { |child| found ||= opens_local?(child, name) }
        found
      end

      # @param node [Prism::Node]
      # @param name [Symbol]
      # @return [Boolean]
      def opening_of?(node, name)
        case node
        when Prism::CallNode then OPENERS.include?(node.name) && local_named?(node.receiver, name)
        when Prism::DefNode then local_named?(node.receiver, name)
        when Prism::SingletonClassNode then local_named?(node.expression, name)
        else false
        end
      end

      # @param node [Prism::Node, nil]
      # @param name [Symbol]
      # @return [Boolean]
      def local_named?(node, name)
        case node
        when Prism::LocalVariableReadNode then node.name == name
        when Prism::ItLocalVariableReadNode then name == :it
        else false
        end
      end
    end
  end
end
