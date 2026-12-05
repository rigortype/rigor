# frozen_string_literal: true

require_relative "argument_nodes"

module Rigor
  module Inference
    module MethodDispatcher
      # How `OverloadSelector` reads a call whose positional arguments include a splat (`f(*xs, a: v)`), #1801.
      #
      # A splat stands for any number of arguments, so the call's positional count is not known statically. The
      # selector sees each splat as one untyped entry of the argument list, and counted that way it ruled out every
      # overload whose arity the splat may still meet: `ph(*xs, a: "s")` skipped `(Hash[Symbol, String]) -> String`,
      # which takes `{ a: "s" }` when `xs` is empty (`def ph(h) = h; ph(*[], a: "s")` is `{ a: "s" }`). Instead, an
      # overload matches when some count of the splats' elements fits its arity and every argument, the splats'
      # untyped elements included, is accepted at the parameter that count binds it to.
      #
      # A splat of a known tuple (#1813) is not open: {.tuple_expansion} spells the call out as its positional
      # equivalent before any of this runs.
      module SplatArity
        # The most argument lists {.expansions} spells out; past it, the selector only asks that every other argument
        # fit some positional parameter of the overload.
        LIMIT = 32
        private_constant :LIMIT

        module_function

        # Issue #1813 — `args` with each splat entry replaced by the elements of the tuple its operand types as
        # (`xs = [1, 2]; f(*xs)` reads as `f(1, 2)`), or nil to keep the splats open. Every splat of the call must
        # type as one `Tuple`, whose arity is known; an `Array[E]`, a union of tuples or anything else keeps the
        # call's count unknown, and so does an operand other than a local read or an array literal
        # ({.tuple_elements}). As for the body binding's literal expansion (#3157), every element must be
        # {ArgumentNodes.provably_not_hash?}: a splatted array's last element is passed as keywords when it is a
        # `ruby2_keywords` hash. Only a call whose argument nodes are exactly `args` answers, as for
        # {ArgumentNodes.keyword_hash_last?}; an anonymous `*` has no operand to type.
        def tuple_expansion(call_node, args, scope)
          return nil if scope.nil? || args.empty? || !call_node.respond_to?(:arguments)

          arguments = call_node.arguments&.arguments
          return nil if arguments.nil? || arguments.size != args.size || arguments.none?(Prism::SplatNode)

          expanded = []
          arguments.each_with_index do |argument, index|
            next expanded << args[index] unless argument.is_a?(Prism::SplatNode)

            elements = tuple_elements(argument, scope)
            return nil if elements.nil?

            expanded.concat(elements)
          end
          expanded
        end

        # A splat's operand must be a local read or an array literal, as written or parenthesised (`*xs`, `*[a, b]`,
        # `*([a, b])`); a literal's elements are typed as #3157's body binding types them. Any other operand is not
        # typed here: a call operand, which the splat entry's `Dynamic[top]` never typed, would be typed inside the
        # dispatch and write its side tables there, and an instance variable or a constant may hold an array another
        # method grew.
        def tuple_elements(splat, scope)
          operand = tuple_operand(splat.expression)
          return nil if operand.nil?

          type = scope.type_of(operand)
          return nil unless type.is_a?(Type::Tuple)

          elements = type.elements
          elements if elements.all? { |element| ArgumentNodes.provably_not_hash?(element) }
        end

        def tuple_operand(node)
          if node.is_a?(Prism::ParenthesesNode) && node.body.is_a?(Prism::StatementsNode) && node.body.body.size == 1
            node = node.body.body.first
          end
          node if node.is_a?(Prism::LocalVariableReadNode) || node.is_a?(Prism::ArrayNode)
        end

        # The argument lists `arg_types` stands for against `fun`, each splat entry (at `splats`, indices into
        # `arg_types`) repeated as often as `fun`'s positional parameters can take, from none upward; nil past
        # {LIMIT}. An untyped `(?)` parameter list takes any count, so the list as given stands for all of them.
        def expansions(fun, arg_types, splats)
          return [arg_types] unless fun.respond_to?(:required_positionals)

          indices = splats.select { |index| index < arg_types.size }
          return [arg_types] if indices.empty?

          bound = element_bound(fun, arg_types.size - indices.size)
          counts = counts(indices.size, bound)
          return nil if counts.nil?

          counts.map { |count| expand(arg_types, indices, count) }
        end

        # The most splat elements a call with `fixed` other positional arguments can pass to `fun`: up to its maximum
        # arity, or, with a `*rest`, one past filling every other parameter, since further elements land in the rest
        # parameter alike.
        def element_bound(fun, fixed)
          declared = fun.required_positionals.size + fun.optional_positionals.size + fun.trailing_positionals.size
          return declared + 1 if fun.rest_positionals

          [declared - fixed, 0].max
        end

        # Every way to give `splats` splats at most `bound` elements in all, or nil past {LIMIT}.
        def counts(splats, bound)
          combinations = [[]]
          splats.times do
            combinations = combinations.flat_map do |partial|
              (0..(bound - partial.sum)).map { |count| partial + [count] }
            end
            return nil if combinations.size > LIMIT
          end
          combinations
        end

        def expand(arg_types, indices, counts)
          expanded = []
          arg_types.each_with_index do |arg, index|
            position = indices.index(index)
            position ? expanded.concat([arg] * counts[position]) : expanded << arg
          end
          expanded
        end
      end
    end
  end
end
