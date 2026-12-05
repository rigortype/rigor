# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"

module Rigor
  module Inference
    # ADR-135 WD11 (issue #3558) — the frozen proof for a local: whether every value the frame can bind to it is a
    # frozen value expression, so no code the engine did not model can have changed the object it holds.
    #
    # A frozen value expression is a String literal the parser marks frozen (`# frozen_string_literal: true`),
    # `.freeze` on an Array, Hash or String literal, a Symbol, a number, `nil`, `true` or `false`, and a
    # conditional, `&&`, `||` or parenthesised expression each of whose values is one (the left of an `&&` is its
    # value only where it is `nil` or `false`). `dup`, `String.new`, `+"x"`,
    # an interpolated String and a chilled literal are not.
    #
    # The proof reads the whole frame body and not the flow: it holds only when every write of the name in the
    # frame is a plain assignment of such an expression. Any other binder of the name declines it: a parameter of
    # the frame or of a block or lambda in it, a compound or multiple assignment, a `for`, `rescue` or pattern
    # target. Declining floors the local, so the reading can only cost precision. A frame write the frame does not
    # show (`eval("s = +'x'")`) is not read; the frame-access floor ({UnmodelledUse.frame_floor}) is what answers it.
    #
    # {.proof} answers {DEEP} when nothing reachable from the object can change (a frozen String, or a frozen
    # container each of whose elements is itself deep), {SHALLOW} for a frozen container holding something that
    # can, which proves its arity and keys only (WD11: "frozen proves the container's own shape only"), and nil
    # when the local is not proven frozen.
    module FrozenLocal
      DEEP = :deep
      SHALLOW = :shallow
      IMMUTABLE_LITERALS = Set[
        Prism::SymbolNode, Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode, Prism::ImaginaryNode,
        Prism::NilNode, Prism::TrueNode, Prism::FalseNode
      ].freeze
      OTHER_BINDERS = Set[
        Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode,
        Prism::LocalVariableTargetNode
      ].freeze
      CLOSURES = Set[Prism::BlockNode, Prism::LambdaNode].freeze
      BRANCHES = Set[Prism::IfNode, Prism::UnlessNode, Prism::ElseNode].freeze
      private_constant :IMMUTABLE_LITERALS, :OTHER_BINDERS, :CLOSURES, :BRANCHES

      module_function

      # {DEEP}, {SHALLOW} or nil for the local `name` of the frame `scope` runs in.
      def proof(scope, name)
        frame = scope.match_frame
        return nil if frame.nil? || frame.body.nil?
        return nil if frame.parameters && binds?(frame.parameters, name)

        grade = written_grade(frame.body, name, :unwritten)
        grade == :unwritten ? nil : grade
      end

      # Whether a parameter list names `name`.
      def binds?(node, name)
        return true if node.respond_to?(:name) && node.name == name

        bound = false
        node.rigor_each_child { |child| bound ||= binds?(child, name) }
        bound
      end

      # The weakest grade over every write of `name` under `node`, starting from `grade`; nil as soon as one binder
      # is not a frozen value expression. A nested method or class body is read too, though its locals are its own:
      # a same-named local there can only weaken or decline the proof.
      def written_grade(node, name, grade)
        klass = node.class
        if klass == Prism::LocalVariableWriteNode
          return nil if node.name == name && (grade = weaker(grade, value_grade(node.value))).nil?
        elsif OTHER_BINDERS.include?(klass)
          return nil if node.name == name
        elsif CLOSURES.include?(klass)
          return nil if node.locals.include?(name)
        end

        node.rigor_each_child { |child| grade &&= written_grade(child, name, grade) }
        grade
      end

      def weaker(left, right)
        return right if left == :unwritten
        return nil if right.nil?

        left == DEEP && right == DEEP ? DEEP : SHALLOW
      end

      # The grade of one value expression, or nil when it is not proven frozen.
      def value_grade(node)
        klass = node.class
        return DEEP if IMMUTABLE_LITERALS.include?(klass)
        return (node.frozen? ? DEEP : nil) if klass == Prism::StringNode
        return frozen_call_grade(node) if klass == Prism::CallNode
        return branch_grade(node) if BRANCHES.include?(klass)
        return both_grade(node.left, node.right) if klass == Prism::OrNode
        # `a && b` answers `b`, or `a` where it is `nil` or `false`.
        return value_grade(node.right) if klass == Prism::AndNode
        return last_grade(node.body) if klass == Prism::ParenthesesNode

        nil
      end

      # `.freeze` on a fresh literal: a String (interpolated or not) is deep, an Array or Hash as deep as its
      # elements.
      def frozen_call_grade(node)
        return nil unless node.name == :freeze && node.arguments.nil? && node.block.nil?

        receiver = node.receiver
        case receiver
        when Prism::StringNode, Prism::InterpolatedStringNode then DEEP
        when Prism::ArrayNode then elements_grade(receiver.elements)
        when Prism::HashNode then pairs_grade(receiver.elements)
        end
      end

      def elements_grade(elements)
        elements.all? { |element| value_grade(element) == DEEP } ? DEEP : SHALLOW
      end

      def pairs_grade(pairs)
        pairs.all? { |pair| pair.is_a?(Prism::AssocNode) && value_grade(pair.value) == DEEP } ? DEEP : SHALLOW
      end

      # An `if`, `unless` or `else`: every arm must be frozen, and a missing arm answers `nil`, which is.
      def branch_grade(node)
        return last_grade(node.statements) if node.is_a?(Prism::ElseNode)

        other = node.is_a?(Prism::IfNode) ? node.subsequent : node.else_clause
        return last_grade(node.statements) if other.nil?

        both_grade_of(last_grade(node.statements), value_grade(other))
      end

      def both_grade(left, right) = both_grade_of(value_grade(left), value_grade(right))

      def both_grade_of(left, right)
        return nil if left.nil? || right.nil?

        left == DEEP && right == DEEP ? DEEP : SHALLOW
      end

      # The grade of a statement list's value: its last statement, or `nil` for an empty one.
      def last_grade(statements)
        return DEEP if statements.nil?
        return value_grade(statements) unless statements.is_a?(Prism::StatementsNode)

        last = statements.body.last
        last.nil? ? DEEP : value_grade(last)
      end
    end
  end
end
