# frozen_string_literal: true

require "prism"

module Rigor
  module Inference
    # Issue #4477 — the locals an argument hands to a callee: the ones that may hold the argument's own object when
    # the call runs. `foo(h)` hands `h`, `foo(h = {})` hands the `h` it writes, and `foo(a = b)` hands both. Parentheses
    # answer their last statement. Anything else (`foo([h])`, `foo(c ? a : b)`) hands none this module names.
    module HandedLocals
      # The writes whose value is also what the local holds, so a local read or written there is handed on too.
      VALUE_WRITES = Set[
        Prism::LocalVariableWriteNode, Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode
      ].freeze
      # The nodes that end the walk: an operator write's operand is not the object it leaves in the local.
      ENDS = Set[Prism::LocalVariableReadNode, Prism::LocalVariableOperatorWriteNode].freeze
      private_constant :VALUE_WRITES, :ENDS

      module_function

      # Yields the read or write node of each local `argument` hands on; both answer `name` and `depth`.
      def each(argument)
        while argument
          klass = argument.class
          if ENDS.include?(klass)
            yield argument
            return
          elsif VALUE_WRITES.include?(klass)
            yield argument
            argument = argument.value
          else
            argument = inner(argument, klass)
          end
        end
      end

      # The node `argument` answers the value of, or nil.
      def inner(argument, klass)
        if klass == Prism::ImplicitNode then argument.value
        elsif klass == Prism::ParenthesesNode
          body = argument.body
          body.instance_of?(Prism::StatementsNode) ? body.body.last : body
        end
      end

      # Whether the block accepts one of them.
      def any?(argument)
        found = false
        each(argument) { |node| found ||= yield(node) }
        found
      end

      # Whether `call_node` hands on a local at all: as an argument, a splat or a keyword's value.
      def passed?(call_node)
        (call_node.arguments&.arguments || []).any? do |argument|
          case argument
          when Prism::KeywordHashNode then argument.elements.any? { |pair| any?(pair.value) { true } }
          when Prism::SplatNode then any?(argument.expression) { true }
          else any?(argument) { true }
          end
        end
      end

      # `[[read, positional], ...]`: the locals `call_node` reads and hands on as `*a` (positional), `**h` or `&h`.
      def spread(call_node)
        parts = (call_node.arguments&.arguments || []).flat_map do |argument|
          case argument
          when Prism::SplatNode then [[argument.expression, true]]
          when Prism::KeywordHashNode then argument.elements.grep(Prism::AssocSplatNode).map { |pair| [pair.value, false] }
          else []
          end
        end
        block = call_node.block
        parts << [block.expression, false] if block.is_a?(Prism::BlockArgumentNode)
        parts.flat_map do |node, positional|
          enum_for(:each, node).filter_map { |handed| [handed, positional] unless write?(handed) }
        end
      end

      # Whether `node`, one {.each} yielded, is a write: its local is bound by the time the call runs, whatever the
      # scope the call was entered with holds.
      def write?(node) = !node.instance_of?(Prism::LocalVariableReadNode)
    end
  end
end
