# frozen_string_literal: true

require_relative "../../../type"
require_relative "../../../reflection"
require_relative "../../rbs_type_translator"

module Rigor
  module Inference
    module MethodDispatcher
      module RbsDispatch
        # Issue #1795 — reads a method-level type variable nested inside a positional parameter's type
        # (`[T] (Array[T]) -> Array[T]`, `[K, V] (Hash[K, V])`, `[U] (array[U])`) by matching that type against the
        # argument's structurally. {TypeVarBinding} decides which parameters are asked and whether a variable was read
        # everywhere the overload names it; this answers what one argument says.
        #
        # A variable is answered only where the argument states it. Whatever does not match (an argument with no type
        # arguments, an empty literal, an interface, a proc, a contravariant position) declines every variable named
        # there, and a declined variable stays declined whatever another position of the same parameter says.
        module NestedTypeVars
          # What one argument says of one variable: `type`, and whether an invariant position stated it, so that no
          # other type will do.
          Reading = Data.define(:type, :exact)

          class << self
            # `{ name => [Reading, …] }` for each of `names` that `arg` states at every place `type` names it.
            def read(type, arg, names, environment)
              Reader.new(names, environment).read(type, arg)
            end

            # The one type the readings of a variable agree on, or nil on a conflict. Covariant positions union, as
            # repeated bare occurrences do. An invariant position admits one type: `[T] (Box[T], Box[T])` called with a
            # `Box[Integer]` and a `Box[String]` has no `T`, and neither has `[T] (Box[T], T)` when the value is not of
            # the box's type.
            def solve(readings)
              solved = Type::Combinator.union(*readings.map(&:type))
              exact = readings.find(&:exact)
              return solved if exact.nil?

              # A bare argument keeps its literal, and `1` is of a `Box[Integer]`'s type.
              exact.type == Type::Combinator.widen_value_pinned(solved) ? exact.type : nil
            end
          end

          # One argument's walk. Not frozen: it collects as it goes, and {NestedTypeVars.read} drops it.
          class Reader
            # Nesting plus alias expansions; a guard against a recursive alias, not a semantic limit.
            DEPTH_LIMIT = 8
            private_constant :DEPTH_LIMIT

            NIL_ARM = ::RBS::Types::Bases::Nil.new(location: nil)
            private_constant :NIL_ARM

            def initialize(names, environment)
              @names = names
              @environment = environment
              @readings = {}
              @declined = []
            end

            def read(type, arg)
              match(type, arg, false, false, 0)
              @readings.except(*@declined)
            end

            private

            def match(type, arg, exact, literal, depth)
              return if named_in(type).empty?
              return decline(type) if depth > DEPTH_LIMIT

              case type
              when ::RBS::Types::Variable then record(type, arg, exact, literal)
              when ::RBS::Types::Alias then match_alias(type, arg, exact, literal, depth)
              when ::RBS::Types::Optional then match_arms([type.type, NIL_ARM], type, arg, exact, literal, depth)
              when ::RBS::Types::Union then match_arms(type.types, type, arg, exact, literal, depth)
              when ::RBS::Types::ClassInstance, ::RBS::Types::Tuple
                each_member(arg) { |member| match_member(type, member, exact, literal, depth) }
              else decline(type)
              end
            end

            def named_in(type) = @names.select { |name| type.free_variables.include?(name) }

            def decline(type)
              @declined |= named_in(type)
            end

            # The element is widened off its value-pinned members: what a container holds is stated by its class, and
            # the container the method answers may be given other values (`x = f([1]); x << 2`). An element read off a
            # `literal` also loses the shape of a collection inside it ({#erase}).
            def record(type, arg, exact, literal)
              return decline(type) unless evidence?(arg)

              bound = literal ? erase(arg) : Type::Combinator.widen_value_pinned(arg)
              (@readings[type.name] ||= []) << Reading.new(type: bound, exact: exact)
            end

            # `f([[], []])` returns the inner arrays themselves, and a store through one (`x.first << 1`) reaches no
            # binding the engine widens. So an inner literal is read as its class, with a `Dynamic[top]` arm for what a
            # later store may add.
            def erase(type)
              case type
              when Type::Union then Type::Combinator.union(*type.members.map { |member| erase(member) })
              when Type::Tuple then gradual("Array", [type.elements])
              when Type::HashShape then gradual("Hash", [key_types(type), type.pairs.values])
              else Type::Combinator.widen_value_pinned(type)
              end
            end

            def gradual(class_name, args)
              args = args.map do |types|
                Type::Combinator.union(*types.map { |type| erase(type) }, Type::Combinator.untyped)
              end
              Type::Combinator.nominal_of(class_name, type_args: args)
            end

            def key_types(shape) = shape.pairs.keys.map { |key| Type::Combinator.constant_of(key) }

            # `Dynamic[top]` is "we could not tell", `bot` an element no value was seen for, and `top` names no class.
            def evidence?(arg)
              !Type::Combinator.untyped?(arg) && !arg.is_a?(Type::Bot) && !arg.is_a?(Type::Top)
            end

            def match_alias(type, arg, exact, literal, depth)
              expanded = @environment&.rbs_loader&.expand_type_alias(type)
              expanded ? match(expanded, arg, exact, literal, depth + 1) : decline(type)
            end

            # A union parameter is read through its one arm that is not an interface: `array[T]` is
            # `Array[T] | _ToAry[T]`, and an Array answers through the first. With two such arms (`T | Array[T]`) the
            # argument does not say which it took. The `nil` of a parameter that admits it is no evidence of `T`.
            def match_arms(arms, type, arg, exact, literal, depth)
              naming = arms.reject { |arm| arm.is_a?(::RBS::Types::Interface) || named_in(arm).empty? }
              return decline(type) unless naming.size == 1 && named_in(naming.first) == named_in(type)

              nilable = arms.any?(::RBS::Types::Bases::Nil)
              each_member(arg) do |member|
                match(naming.first, member, exact, literal, depth + 1) unless nilable && nil_type?(member)
              end
            end

            def each_member(arg, &) = arg.is_a?(Type::Union) ? arg.members.each(&) : yield(arg)

            def nil_type?(type)
              (type.is_a?(Type::Constant) && type.value.nil?) ||
                (type.is_a?(Type::Nominal) && type.class_name.delete_prefix("::") == "NilClass")
            end

            def match_member(type, arg, exact, literal, depth)
              return match_tuple(type, arg, exact, literal, depth) if type.is_a?(::RBS::Types::Tuple)

              target = type.name.to_s.delete_prefix("::")
              actuals, literal = type_args_as(target, arg)
              params = @environment&.rbs_loader&.class_declaration_type_params(target) || []
              return decline(type) unless actuals && actuals.size == type.args.size && params.size == actuals.size

              type.args.each_with_index do |formal, index|
                match_type_arg(formal, actuals[index], params[index], exact, literal, depth)
              end
            end

            # `unchecked out` is how core spells a mutable container read covariantly (`Array`, `Hash`, `Set`).
            def match_type_arg(formal, actual, param, exact, literal, depth)
              case param.variance
              when :covariant then match(formal, actual, exact, literal, depth + 1)
              when :invariant then match(formal, actual, true, literal, depth + 1)
              else decline(formal)
              end
            end

            def match_tuple(type, arg, exact, literal, depth)
              return decline(type) unless arg.is_a?(Type::Tuple) && arg.elements.size == type.types.size

              type.types.zip(arg.elements) { |formal, actual| match(formal, actual, exact, literal, depth + 1) }
            end

            # The type arguments `arg` carries as a `target` and whether they were read off a literal, or nil when it
            # is not one or states none.
            def type_args_as(target, arg)
              class_name, args, literal = applied_class(arg)
              return nil if class_name.nil?
              return [args, literal] if class_name == target

              args = args.map { |type_arg| literal ? erase(type_arg) : Type::Combinator.widen_value_pinned(type_arg) }
              lists = ancestor_type_args(target, class_name, args)
              lists && [lists, false]
            end

            def applied_class(arg)
              case arg
              when Type::Nominal then [arg.class_name.delete_prefix("::"), arg.type_args, false]
              when Type::Tuple
                arg.elements.empty? ? nil : ["Array", [Type::Combinator.union(*arg.elements)], true]
              when Type::HashShape then hash_class(arg)
              when Type::Refined, Type::Difference then applied_class(arg.base)
              end
            end

            # An open shape's unseen keys may hold any value, so it states neither argument.
            def hash_class(shape)
              return nil if shape.pairs.empty? || shape.open?

              ["Hash", [Type::Combinator.union(*key_types(shape)), Type::Combinator.union(*shape.pairs.values)], true]
            end

            # `Array[Integer]` as an `Enumerable` is `[Integer]`, and `Hash[Symbol, Integer]` as one is
            # `[[Symbol, Integer]]`. The caller widens `args`, since a value pinned inside that pair is out of
            # {#record}'s reach. An ancestor reached with two different argument lists states none.
            def ancestor_type_args(target, class_name, args)
              definition = Rigor::Reflection.instance_definition(class_name, environment: @environment)
              return nil if definition.nil?

              lists = definition.ancestors.ancestors.filter_map do |ancestor|
                ancestor.args if ancestor.respond_to?(:args) && ancestor.name.to_s.delete_prefix("::") == target
              end
              return nil unless lists.uniq.size == 1

              type_vars = definition.type_params.zip(args).to_h.compact
              lists.first.map do |type|
                RbsTypeTranslator.translate(type, type_vars: type_vars, alias_expander: @environment.rbs_loader)
              end
            end
          end
          private_constant :Reader
        end
      end
    end
  end
end
