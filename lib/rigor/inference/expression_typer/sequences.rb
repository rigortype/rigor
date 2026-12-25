# frozen_string_literal: true

require "prism"

require_relative "../../source/node_walker"
require_relative "../../type"
require_relative "../captured_locals"
require_relative "../dynamic_origin"
require_relative "../mutation_widening"
require_relative "../receiver_alias"

module Rigor
  module Inference
    class ExpressionTyper
      # Issue #4145 — the value of a statement list written as an expression: `(c = 5; c)`, a `begin` body with its
      # `else`, an interpolation. Its last statement is typed alone, from the scope the expression was entered from,
      # which holds none of the list's own writes: with `c` on `nil`, `(c = 5; c) + 1` reported
      # `undefined method '+' for nil`. So the value is withheld when that statement reads what an earlier one may have
      # written. The list is never evaluated: its value is then the type it always had or an unknown, and a name this
      # test misses leaves a report rather than adding one.
      module Sequences
        COMPOUND_WRITE = /Variable(?:Or|And|Operator)WriteNode\z/
        VARIABLE_WRITES = (CapturedLocals::LOCAL_WRITE_NODES | CapturedLocals::NON_LOCAL_WRITE_NODES).freeze
        # The reads of a name: a compound write reads its target.
        VARIABLE_READS = Set[
          Prism::LocalVariableReadNode, Prism::ItLocalVariableReadNode, Prism::InstanceVariableReadNode,
          Prism::ClassVariableReadNode, Prism::GlobalVariableReadNode,
          *VARIABLE_WRITES.select { |node_class| COMPOUND_WRITE.match?(node_class.name) }
        ].freeze
        MATCH_READS = Set[Prism::NumberedReferenceReadNode, Prism::BackReferenceReadNode].freeze
        CONSTANT_WRITES = Set[
          Prism::ConstantWriteNode, Prism::ConstantOrWriteNode, Prism::ConstantAndWriteNode,
          Prism::ConstantOperatorWriteNode, Prism::ConstantTargetNode, Prism::ConstantPathTargetNode
        ].freeze
        CONSTANT_PATH_WRITES = Set[
          Prism::ConstantPathWriteNode, Prism::ConstantPathOrWriteNode, Prism::ConstantPathAndWriteNode,
          Prism::ConstantPathOperatorWriteNode
        ].freeze
        CONSTANT_READS = Set[
          Prism::ConstantReadNode, Prism::ConstantPathNode, Prism::ConstantOrWriteNode, Prism::ConstantAndWriteNode,
          Prism::ConstantOperatorWriteNode
        ].freeze
        # The forms that write through a receiver without being a call node, an attribute's or an index's.
        RECEIVER_WRITES = Set[
          Prism::CallOrWriteNode, Prism::CallAndWriteNode, Prism::CallOperatorWriteNode, Prism::CallTargetNode,
          Prism::IndexOrWriteNode, Prism::IndexAndWriteNode, Prism::IndexOperatorWriteNode, Prism::IndexTargetNode
        ].freeze
        CALLS = (RECEIVER_WRITES | [
          Prism::CallNode, Prism::YieldNode, Prism::SuperNode, Prism::ForwardingSuperNode
        ]).freeze
        private_constant :COMPOUND_WRITE, :VARIABLE_WRITES, :VARIABLE_READS, :MATCH_READS, :CONSTANT_WRITES,
                         :CONSTANT_PATH_WRITES, :CONSTANT_READS, :RECEIVER_WRITES, :CALLS

        module_function

        # `statements` is the list's statements, or nil for an empty one.
        def type_of_sequence(statements, typer)
          return Type::Combinator.constant_of(nil) if statements.nil?
          return DynamicOrigin.untyped(DynamicOrigin::WITHHELD_MUTATION_FLOOR) if rewritten_read?(statements)

          typer.type_of(statements.last)
        end

        # The value of a `begin` when nothing raises: the body and then the `else`, as one list.
        def type_of_begin_list(node, typer)
          body = node.statements&.body
          return type_of_sequence(body, typer) if node.else_clause.nil?

          clause = node.else_clause.statements
          type_of_sequence(clause && [*body, *clause.body], typer)
        end

        # Whether the last statement reads what an earlier one may have written. A call may write any variable but a
        # local, and a local only when it names it ({.written_through}).
        def rewritten_read?(statements)
          written = Set.new
          called = false
          statements[0...-1].each do |statement|
            Source::NodeWalker.each(statement) do |node|
              called ||= CALLS.include?(node.class)
              collect_writes(node, written)
            end
          end
          return false if written.empty? && !called # Only a saving: a lone statement is not walked.

          Source::NodeWalker.each(statements.last).any? { |node| reads?(node, written, called) }
        end

        def collect_writes(node, written)
          if VARIABLE_WRITES.include?(node.class) || CONSTANT_WRITES.include?(node.class)
            written << node.name
          elsif CONSTANT_PATH_WRITES.include?(node.class)
            written << node.target.name
          else
            written.merge(written_through(node))
          end
        end

        # The variables at the root of the receiver an attribute write, an index write or a mutator goes through.
        def written_through(node)
          return [] unless RECEIVER_WRITES.include?(node.class) || (node.is_a?(Prism::CallNode) &&
            (node.attribute_write? || MutationWidening::SHAPE_MUTATORS.include?(node.name)))

          root = node.receiver
          root = root.receiver while root.is_a?(Prism::CallNode)
          ReceiverAlias.mutated_reads(root).map { |read| ReceiverAlias.read_name(read) }
        end

        def reads?(node, written, called)
          return written.include?(node.name) if CONSTANT_READS.include?(node.class)
          return called || written.include?(:$~) if MATCH_READS.include?(node.class)
          return false unless VARIABLE_READS.include?(node.class)

          name = ReceiverAlias.read_name(node)
          written.include?(name) || (called && name.start_with?("@", "$"))
        end

        private_class_method :rewritten_read?, :collect_writes, :written_through, :reads?
      end
    end
  end
end
