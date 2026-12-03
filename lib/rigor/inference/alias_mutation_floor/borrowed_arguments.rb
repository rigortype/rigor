# frozen_string_literal: true

require "prism"

require_relative "shared_slots"

module Rigor
  module Inference
    # Issue #3534 — binding a call's shared arguments at their floor, for the typer's
    # `positional_correspondence`. {.shared_slots} says which argument values another slot of the call may reach;
    # this asks it only of a call that could have one ({.shared_arguments}) and writes the floor into the argument
    # types ({.floor_shared_arguments}).
    module AliasMutationFloor
      module_function

      # The argument values of `call_node` that another slot of the same call may reach ({.shared_slots}), or nil.
      # A body typed from the call binds each at its floor: the parameter is not the callee's one route to the
      # object, so a write through the other route (`twice(a, a)`, `with_block(a) { a << "s" }`) makes the
      # argument's precise type stale inside the body. Asked only of a call with a second slot and an argument the
      # floor could change ({.borrow_candidate?}): this runs for every call that re-types a body, and nearly none
      # has one.
      def shared_arguments(call_node, arguments, arg_types, scope)
        return nil if arguments.nil?
        return nil if arguments.size == 1 && lone_value?(arguments[0]) && call_node.block.nil? &&
                      call_node.receiver.nil?

        index = 0
        size = arguments.size
        while index < size
          return shared_slots(call_node, scope) if borrow_candidate?(arguments[index], arg_types[index])

          index += 1
        end
        nil
      end

      # An argument that is one slot by itself: no splat, and no keywords, each of which is a slot.
      def lone_value?(argument)
        !argument.is_a?(Prism::SplatNode) && !argument.is_a?(Prism::KeywordHashNode)
      end

      # Whether the floor could change what `argument` binds: it is typed as a literal shape ({.literal_shape?})
      # and is not itself a literal, which is a new object no other slot holds. A keyword is asked of each value,
      # and a literal splat's elements are not typed yet, so a splat asks.
      def borrow_candidate?(argument, type)
        case argument
        when Prism::SplatNode then true
        when Prism::KeywordHashNode then keyword_borrow_candidate?(argument, type)
        else !new_object_literal?(argument) && literal_shape?(type)
        end
      end

      def keyword_borrow_candidate?(keyword_hash, type)
        return false unless type.is_a?(Type::HashShape)
        return false if keyword_hash.elements.all? { |element| literal_keyword?(element) }

        type.pairs.each_value.any? { |value| literal_shape?(value) }
      end

      def literal_keyword?(element)
        element.is_a?(Prism::AssocNode) && new_object_literal?(element.value)
      end

      # `arg_types` with each shared argument at its floor. A `...` is last and types as the frame's whole list, so
      # the arguments before it line up with their types.
      def floor_shared_arguments(arguments, arg_types, shared)
        floored = arg_types.dup
        arguments.each_with_index do |argument, index|
          case argument
          when Prism::SplatNode, Prism::ForwardingArgumentsNode then next
          when Prism::KeywordHashNode then floored[index] = floor_shared_keywords(argument, arg_types[index], shared)
          else floored[index] = borrow_floor(arg_types[index]) if shared.include?(argument)
          end
        end
        floored
      end

      # The keyword shape `type` with the value of each shared keyword at its floor: a `k: a` pair by its key, and
      # every value of a shared `**h`.
      def floor_shared_keywords(keyword_hash, type, shared)
        return type unless type.is_a?(Type::HashShape)

        keys = shared_keyword_keys(keyword_hash.elements, type, shared)
        return type if keys.empty?

        pairs = type.pairs.to_h { |key, value| [key, keys.include?(key) ? borrow_floor(value) : value] }
        Type::HashShape.new(pairs, required_keys: type.required_keys, optional_keys: type.optional_keys,
                                   read_only_keys: type.read_only_keys, extra_keys: type.extra_keys)
      end

      def shared_keyword_keys(elements, type, shared)
        elements.flat_map do |element|
          value = sole_statement(element.value)
          if element.is_a?(Prism::AssocNode)
            element.key.is_a?(Prism::SymbolNode) && shared.include?(element.value) ? [element.key.unescaped.to_sym] : []
          elsif value.is_a?(Prism::HashNode)
            shared_keyword_keys(value.elements, type, shared)
          else
            shared.include?(element.value) ? type.pairs.keys : []
          end
        end
      end

      # `node` without the parentheses around a single expression.
      def sole_statement(node)
        return node unless node.is_a?(Prism::ParenthesesNode) && node.body.is_a?(Prism::StatementsNode)

        statements = node.body.body
        statements.size == 1 ? statements.first : node
      end
    end
  end
end
