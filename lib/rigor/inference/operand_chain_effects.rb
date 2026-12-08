# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "indexed_narrowing"
require_relative "operand_effects"

module Rigor
  module Inference
    # Issue #3799 — whether an expression `StatementEvaluator` would otherwise type as a pure value holds an effect
    # ({OperandEffects}), or a write through a root whose method-chain facts `scope` holds.
    #
    # A statement-position call on a stable root drops every `(root, *)` chain fact
    # ({IndexedNarrowing.invalidate_chain_after_call}), and so does a compound attribute write or an attribute target
    # (`StatementEvaluator#widen_attribute_write`). A call that is another expression's operand is typed through
    # `ExpressionTyper` and reaches neither, unless the operand holds a write {OperandEffects} counts: after
    # `return unless o.r.is_a?(String)`, `puts(o.r = 4)` left `o.r` read as `String`. Answering yes here makes the
    # evaluator thread the operand as it threads one that writes a local, so the write reaches the same drop the
    # statement form reaches, a write on one branch joins with the branch that skipped it, and an operand after it is
    # typed from the scope it left.
    #
    # Only a call written as a write counts ({.write?}): an attribute or index write (`o.r = v`, `o&.r = v`,
    # `o[k] = v`), a compound attribute write, an attribute or index target, and a `send` / `public_send` /
    # `__send__` whose first argument is a literal Symbol or String naming a writer (`o.send(:r=, v)`). Any other
    # call on the root keeps the operand a pure value and the fact with it, although the same call as a statement
    # drops it: a reader no proof covers ({ChainReadStability.stable_read?}) is such a call, and after a guard on
    # one reader, passing another reader of the same root as an argument and reading the guarded one again is code
    # people write (`return unless pair.key.is_a?(Sym); f(pair.value); pair.key.unescaped`). Counting it reported
    # that code, and a false positive outranks agreeing with the statement form (ADR-5).
    #
    # The answer reads the scope, so it costs nothing where the scope holds no chain fact, and it is a yes only for a
    # write through a root that holds one. `scope` is the scope the expression is entered from.
    #
    # {.right_operand?} answers for the right operand of an `&&` / `||`, whose edges the evaluator otherwise narrows
    # afresh from the whole condition: `if o.r.is_a?(String) && (o.r = 2)` read `o.r` as `String` in the body, the
    # fact the left operand narrows put back past the write. That fact is not in the entry scope, so the answer does
    # not read one: it is a yes for an attribute write on any stable root.
    #
    # A block or lambda body is not looked into: the evaluator runs it as statements of its own, and the call that
    # holds it does not drop a fact for what its block does, in statement position either. A `def`, class or module
    # body is a scope of its own, and `defined?` evaluates nothing.
    module OperandChainEffects
      # The writer calls that are not a `CallNode`: `o.r += 1`, `o.r ||= v`, `o.r &&= v`, and the targets `o.r` and
      # `o[k]` of a multiple assignment.
      WRITER_NODES = Set[
        Prism::CallOperatorWriteNode, Prism::CallOrWriteNode, Prism::CallAndWriteNode, Prism::CallTargetNode,
        Prism::IndexTargetNode
      ].freeze
      SEND_NAMES = Set[:send, :public_send, :__send__].freeze
      SKIPPED_NODES = Set[
        Prism::BlockNode, Prism::LambdaNode, Prism::DefNode, Prism::ClassNode, Prism::ModuleNode,
        Prism::SingletonClassNode, Prism::DefinedNode
      ].freeze
      private_constant :WRITER_NODES, :SEND_NAMES, :SKIPPED_NODES

      module_function

      def any?(node, scope)
        OperandEffects.any?(node) || drops_chain_fact?(node, scope)
      end

      # Whether `node` holds a write through a root whose chain facts `scope` holds.
      def drops_chain_fact?(node, scope)
        return false if scope.method_chain_narrowings.empty? || !node.is_a?(Prism::Node)

        drop?(node, scope)
      end

      # Whether `node`, the right operand of an `&&` / `||`, holds an effect or an attribute write on a stable root.
      def right_operand?(node)
        OperandEffects.any?(node) || (node.is_a?(Prism::Node) && writer?(node))
      end

      def writer?(node)
        klass = node.class
        return false if SKIPPED_NODES.include?(klass)

        written = WRITER_NODES.include?(klass) || (klass == Prism::CallNode && node.attribute_write?)
        return true if written && IndexedNarrowing.stable_receiver(node.receiver)

        found = false
        node.rigor_each_child { |child| found ||= writer?(child) }
        found
      end
      private_class_method :writer?

      def drop?(node, scope)
        klass = node.class
        return false if SKIPPED_NODES.include?(klass)
        return true if write?(node, klass) && narrowed_root?(node.receiver, scope)

        found = false
        node.rigor_each_child { |child| found ||= drop?(child, scope) }
        found
      end
      private_class_method :drop?

      # Whether `node` is written as a write through its receiver.
      def write?(node, klass)
        return WRITER_NODES.include?(klass) unless klass == Prism::CallNode

        node.attribute_write? || (SEND_NAMES.include?(node.name) && writer_selector?(node.arguments))
      end
      private_class_method :write?

      def writer_selector?(arguments)
        selector = arguments&.arguments&.first
        (selector.is_a?(Prism::SymbolNode) || selector.is_a?(Prism::StringNode)) && selector.unescaped.end_with?("=") &&
          !%w[== != <= >= ===].include?(selector.unescaped)
      end
      private_class_method :writer_selector?

      def narrowed_root?(receiver, scope)
        root = IndexedNarrowing.stable_receiver(receiver)
        !root.nil? && !scope.without_method_chain_narrowings_for(*root).equal?(scope)
      end
      private_class_method :narrowed_root?
    end
  end
end
