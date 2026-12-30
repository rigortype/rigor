# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "../source/node_walker"

module Rigor
  module Inference
    # Issue #4145 — whether the type of a statement list written as an expression (`(c = 5; c)`, a `begin` body with its
    # `else`) may be a stale `nil` or `false`. `ExpressionTyper` types its last statement alone, from the scope the
    # expression was entered from, which holds none of the list's own writes: with `c` on `nil`, `(c = 5; c) + 1`
    # reported `undefined method '+' for nil`. So the value is in doubt when that statement reads what an earlier one
    # may have written, and its type can be `nil` or is the literal `false`. A stale type of any other kind is no
    # doubt: withholding on it loses many more true reports than false ones. The typer records the doubt where it types
    # the list (`Scope#sequence_doubts`); {ReportDoubt} reads it as the reason `:sequence`, and no type changes.
    module SequenceDoubt
      COMPOUND_WRITE = /\A(?:Local|Instance|Class|Global)Variable(?:Or|And|Operator)WriteNode\z/
      # The reads of a name: a compound write reads its target.
      VARIABLE_READS = Set[
        Prism::LocalVariableReadNode, Prism::ItLocalVariableReadNode, Prism::InstanceVariableReadNode,
        Prism::ClassVariableReadNode, Prism::GlobalVariableReadNode,
        *Prism.constants.grep(COMPOUND_WRITE).map { |name| Prism.const_get(name) }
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
      # The parts of a value that do not decide it: what one holds may be stale, and the value is not.
      UNREAD = Set[Prism::EnsureNode, Prism::LambdaNode].freeze
      private_constant :COMPOUND_WRITE, :VARIABLE_READS, :MATCH_READS, :CONSTANT_WRITES,
                       :CONSTANT_PATH_WRITES, :CONSTANT_READS, :RECEIVER_WRITES, :CALLS

      module_function

      # `type`, the value `ExpressionTyper` just gave the list `node` in `scope`, with `node` marked where that is in
      # doubt. One such typing is enough for the mark, since all it does is withhold.
      def record(node, type, scope)
        if nil_or_false?(type) && !scope.sequence_doubt?(node)
          statements = statements_of(node)
          scope.record_sequence_doubt(node) if statements && statements.size > 1 && rewritten_read?(statements)
        end
        type
      end

      # The statements whose last one is the value of `node`, or nil where it is no list.
      def statements_of(node)
        case node
        when Prism::ParenthesesNode
          body = node.body
          body.body if body.instance_of?(Prism::StatementsNode)
        when Prism::BeginNode
          body = node.statements&.body
          return body if node.else_clause.nil?

          clause = node.else_clause.statements
          clause && [*body, *clause.body]
        end
      end

      # An unknown is neither. A name the list itself binds first is one in the scope the list is entered from.
      def nil_or_false?(type)
        return true if type.is_a?(Type::Constant) && type.value == false

        members = type.is_a?(Type::Union) ? type.members : [type]
        members.any? do |member|
          (member.is_a?(Type::Constant) && member.value.nil?) ||
            (member.is_a?(Type::Nominal) && member.class_name == "NilClass")
        end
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

        Source::NodeWalker.each(statements.last).any? { |node| reads?(node, written, called) }
      end

      def collect_writes(node, written)
        if CapturedLocals::LOCAL_WRITE_NODES.include?(node.class) ||
           CapturedLocals::NON_LOCAL_WRITE_NODES.include?(node.class) || CONSTANT_WRITES.include?(node.class)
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

      private_class_method :statements_of, :nil_or_false?, :rewritten_read?, :collect_writes, :written_through, :reads?
    end
  end
end
