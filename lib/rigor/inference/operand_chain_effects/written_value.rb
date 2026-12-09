# frozen_string_literal: true

require "prism"

require_relative "../../source/node_children"
require_relative "../../type"
require_relative "../indexed_narrowing"
require_relative "../method_dispatcher"
require_relative "../narrowing"

module Rigor
  module Inference
    module OperandChainEffects
      # Issue #3799 — the type an attribute holds after one write {OperandChainEffects} weighs, or nil where the
      # write cannot be weighed exactly, which keeps the fact as the engine kept it before.
      module WrittenValue
        LITERAL_NODES = Set[
          Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode, Prism::ImaginaryNode, Prism::StringNode,
          Prism::SymbolNode, Prism::NilNode, Prism::TrueNode, Prism::FalseNode
        ].freeze
        # The value of a slot past the end of the list, where Ruby stores `nil`.
        NIL_SLOT = :nil
        private_constant :LITERAL_NODES, :NIL_SLOT

        module_function

        # The type the attribute `key` holds after `node`, which writes it when it held `before` (nil when not
        # known): the right-hand side of a plain write and a sent writer's one argument; for `||=` `before` itself
        # where it is never falsey (nothing is written), else its truthy part or the value; for `&&=` `before`
        # itself where it is never truthy, else its falsey part or the value; for an operator write what the
        # operator answers on `before`; for an attribute target the value of its slot in `slots`
        # ({.target_slots}). Nil where it is not known: a value that reads or writes the attribute itself
        # (`o.key = (o.key || "x")`), which the scope before any write here types, a target with no slot, a `send`
        # that does not pass one value, an operator with no answer.
        def type(node, key, before, scope, slots)
          case node
          when Prism::CallTargetNode then value_type(slots&.[](node), key, scope)
          when Prism::CallOrWriteNode, Prism::CallAndWriteNode, Prism::CallOperatorWriteNode
            dependent_type(node, before, scope) unless reads?(node.value, key)
          when Prism::CallNode
            arguments = node.arguments&.arguments || []
            value_type(arguments.last, key, scope) if node.attribute_write? || arguments.size == 2
          end
        end

        # `{ target => value node }` for each flat attribute target of the multiple assignment `node`, where the
        # right side is a literal list with no splat, or one literal value Ruby wraps as a one-element list, and
        # the target is a fixed slot: `(o.key, o.value = 7, 1)` stores `7` in `o.key`, `(o.key, = 7)` too, and a
        # slot past the end `nil`. A splat target, a nested one, or another right side has no slot: nil.
        def target_slots(node)
          values = literal_values(node.value)
          return nil unless values

          lefts = node.lefts
          rights = node.rights
          slots = {}
          lefts.each_with_index { |target, index| slots[target] = values[index] || NIL_SLOT }
          offset = node.rest ? [values.size - rights.size, lefts.size].max : lefts.size
          rights.each_with_index { |target, index| slots[target] = values[offset + index] || NIL_SLOT }
          slots
        end

        def literal_values(value)
          if value.is_a?(Prism::ArrayNode)
            elements = value.elements
            elements unless elements.any?(Prism::SplatNode)
          elsif LITERAL_NODES.include?(value.class)
            [value]
          end
        end
        private_class_method :literal_values

        def value_type(value, key, scope)
          return Type::Combinator.constant_of(nil) if value == NIL_SLOT

          scope.type_of(value) if value && !reads?(value, key)
        end
        private_class_method :value_type

        def dependent_type(node, before, scope)
          return nil unless before

          case node
          when Prism::CallOrWriteNode
            kept_part(before, Narrowing.narrow_truthy(before), Narrowing.narrow_falsey(before), node, scope)
          when Prism::CallAndWriteNode
            kept_part(before, Narrowing.narrow_falsey(before), Narrowing.narrow_truthy(before), node, scope)
          else
            MethodDispatcher.dispatch(
              receiver_type: before, method_name: node.binary_operator, arg_types: [scope.type_of(node.value)],
              environment: scope.environment, call_node: node, scope: scope
            )
          end
        end
        private_class_method :dependent_type

        # `before` where the part of it that makes the conditional write run (`replaced`) is empty, else the union
        # of the part that stays (`stays`) and the value written.
        def kept_part(before, stays, replaced, node, scope)
          return before if replaced.is_a?(Type::Bot)

          Type::Combinator.union(stays, scope.type_of(node.value))
        end
        private_class_method :kept_part

        # Whether `node` reads or writes the attribute `key` names through its root: its value then depends on the
        # attribute, which the scope before the expression types.
        def reads?(node, key)
          return false unless node.is_a?(Prism::Node)
          return true if names?(node, key)

          node.rigor_each_child { |child| return true if reads?(child, key) }
          false
        end
        private_class_method :reads?

        def names?(node, (kind, name, attribute))
          mentioned = OperandChainEffects.written(node) == attribute ||
                      (node.is_a?(Prism::CallNode) && node.name == attribute)
          mentioned && IndexedNarrowing.stable_receiver(node.receiver) == [kind, name]
        end
        private_class_method :names?
      end
    end
  end
end
