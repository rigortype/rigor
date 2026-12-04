# frozen_string_literal: true

require "prism"

require_relative "label_set"

module Rigor
  module Effects
    # The memoizing writes in one instance-method body (ADR-103 WD20, owner ruling 2026-12-05): a write to the
    # receiver's own instance variable that only ever fills it once. {UnitScan} labels such a write
    # `mutate.self.memo` instead of `mutate.self`, and every envelope tolerates that label.
    #
    # Three spellings count:
    #
    # - `@x ||= expr`;
    # - `@x = expr unless @x` and `@x = expr unless defined?(@x)`, modifier or block form, where the
    #   `unless` body is that one write;
    # - `return @x if @x` (or `if defined?(@x)`) as a statement, and a later `@x = expr` in the same statement
    #   list.
    #
    # Narrow on purpose: an ivar counts only when **every** write to it in the body is one of these. A second,
    # unguarded write (`@x = nil` in a reset path, `@x += 1`, a multiple assignment) means the method does
    # change the object's state, and all its writes to that ivar stay `mutate.self`. Writes inside a nested
    # `def` belong to that method and are not looked at. The value expression is not judged here: whatever
    # it does (a file read, a mutated argument) the scan labels as usual.
    module MemoShape
      WRITE_NODES = [
        Prism::InstanceVariableWriteNode, Prism::InstanceVariableOperatorWriteNode,
        Prism::InstanceVariableOrWriteNode, Prism::InstanceVariableAndWriteNode, Prism::InstanceVariableTargetNode
      ].freeze
      private_constant :WRITE_NODES

      LABEL = LabelSet.new(["mutate.self.memo"])

      # {.writes} for one body, walked on the first ask only, so a body that writes no ivar pays nothing.
      class Lazy
        def initialize(body)
          @body = body
        end

        # {LABEL} for a memoizing write, `otherwise` for any other.
        def label(node, otherwise)
          (@writes ||= MemoShape.writes(@body)).include?(node) ? LABEL : otherwise
        end
      end

      module_function

      # @return the memoizing write nodes of `body`, compared by identity.
      def writes(body)
        found = Set.new.compare_by_identity
        return found unless body.is_a?(Prism::Node)

        by_name = Hash.new { |hash, name| hash[name] = [] }
        guarded = Set.new.compare_by_identity
        collect(body, nil, nil, by_name, guarded)
        statement_guarded(body, guarded)
        by_name.each_value do |nodes|
          nodes.each { |node| found << node } if nodes.all? { |node| guarded.include?(node) }
        end
        found
      end

      def collect(node, parent, grandparent, by_name, guarded)
        return if node.is_a?(Prism::DefNode) && !parent.nil?

        if WRITE_NODES.any? { |klass| node.is_a?(klass) }
          by_name[node.name] << node
          memo = node.is_a?(Prism::InstanceVariableOrWriteNode) && memo_statement?(node, parent, grandparent)
          guarded << node if memo
        elsif (name = reflective_write_name(node))
          by_name[name] << node
        end
        node.compact_child_nodes.each { |child| collect(child, node, parent, by_name, guarded) }
      end

      # A memo write is a statement whose value nothing in the method reads on: not the receiver of a mutation
      # (`(@d ||= []) << x`), not a local's value (`list = (@e ||= [])`), and not a parenthesised operand. A
      # literal `true`, `false` or `nil` is a one-shot flag (`@closed ||= true`), which is state, not a cache.
      def memo_statement?(node, parent, grandparent)
        parent.is_a?(Prism::StatementsNode) && !grandparent.is_a?(Prism::ParenthesesNode) && !flag_value?(node.value)
      end

      def flag_value?(value)
        value.is_a?(Prism::TrueNode) || value.is_a?(Prism::FalseNode) || value.is_a?(Prism::NilNode)
      end

      # `instance_variable_set(:@x, …)` on self, with a literal name, is a write to `@x` like any other.
      def reflective_write_name(node)
        return nil unless node.is_a?(Prism::CallNode) && node.name == :instance_variable_set
        return nil unless node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)

        first = node.arguments&.arguments&.first
        name = first.unescaped if first.is_a?(Prism::SymbolNode) || first.is_a?(Prism::StringNode)
        name&.match?(/\A@[^@]/) ? name.to_sym : nil
      end

      # The `return @x if @x` form and the `unless` form, read off each statement list directly, since a Prism
      # node does not know its parent. The `return` guard only covers a later write in the same list.
      def statement_guarded(body, guarded)
        each_statements(body, nil) do |statements|
          guard_seen = Set.new
          statements.body.each do |statement|
            name = return_guard_name(statement)
            if name
              guard_seen << name
            elsif statement.is_a?(Prism::InstanceVariableWriteNode) && guard_seen.include?(statement.name) &&
                  !flag_value?(statement.value)
              guarded << statement
            end
            unless_write = unless_memo_write(statement)
            guarded << unless_write if unless_write
          end
        end
      end

      # A parenthesised list is an operand, not a run of statements, so it is skipped (see {memo_statement?}).
      def each_statements(node, parent, &)
        return unless node.is_a?(Prism::Node)

        yield node if node.is_a?(Prism::StatementsNode) && !parent.is_a?(Prism::ParenthesesNode)
        node.compact_child_nodes.each do |child|
          next if child.is_a?(Prism::DefNode)

          each_statements(child, node, &)
        end
      end

      # `unless <guard on @x>; @x = expr; end`, with no `else`: the write, or nil.
      def unless_memo_write(statement)
        return nil unless statement.is_a?(Prism::UnlessNode) && statement.else_clause.nil?

        body = statement.statements&.body
        return nil unless body&.size == 1

        write = body.first
        return nil unless write.is_a?(Prism::InstanceVariableWriteNode)

        guard_name(statement.predicate) == write.name && !flag_value?(write.value) ? write : nil
      end

      # `return @x if <guard on @x>`: the ivar's name, or nil.
      def return_guard_name(statement)
        return nil unless statement.is_a?(Prism::IfNode) && statement.subsequent.nil?

        body = statement.statements&.body
        return nil unless body&.size == 1 && body.first.is_a?(Prism::ReturnNode)

        returned = body.first.arguments&.arguments
        return nil unless returned&.size == 1 && returned.first.is_a?(Prism::InstanceVariableReadNode)

        name = guard_name(statement.predicate)
        name == returned.first.name ? name : nil
      end

      # The ivar a guard tests: `@x` or `defined?(@x)`.
      def guard_name(predicate)
        case predicate
        when Prism::InstanceVariableReadNode then predicate.name
        when Prism::DefinedNode
          predicate.value.is_a?(Prism::InstanceVariableReadNode) ? predicate.value.name : nil
        end
      end
    end
  end
end
