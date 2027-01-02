# frozen_string_literal: true

require_relative "../../type"
require_relative "../array_conversion"
require_relative "../deep_erasure"
require_relative "../dynamic_origin"

module Rigor
  module Inference
    module MethodDispatcher
      # `Kernel#Array`, folded for {KernelDispatch}. Its RBS overloads are `(nil) -> []`, an array-like, and
      # `[T] (T) -> [T]`, which cannot say that most objects with a `to_a` convert. This answers from the
      # argument's type instead:
      #
      #   Array(Constant[nil])         -> Array[bot]      # `[]`
      #   Array(Nominal["Array",[E]])  -> Array[E]        # already an Array
      #   Array(Tuple[T1,T2,…])        -> Array[T1|T2|…]
      #   Array(Union[A,B,…])          -> each member's contribution, joined
      #   Array(Hash / Range / Set / …) -> what RBS's `to_a` answers
      #   Array(a class that may convert another way) -> Array[untyped]
      #   Array(Dynamic[T])            -> Array[Dynamic[what T contributes]]
      #   Array(other Nominal[T])      -> Array[Nominal[T]]
      #
      # For shapes we cannot prove (`Top`, a plain `Dynamic`, …) it returns nil and the RBS tier answers.
      #
      # See `docs/type-specification/value-lattice.md` for the union-distribution contract this mirrors.
      module KernelArray
        module_function

        def try_dispatch(context)
          args = context.args
          return nil if args.length != 1

          arg = args.first
          return converted_type(arg, context) if declared_to_a?(arg, context)

          element = element_type_of(arg, context)
          return nil if element.nil?
          # The carriers beside these two keep the one-element Tuple the RBS tier answers.
          return nil if element.equal?(arg) && !arg.is_a?(Type::Nominal) && !arg.is_a?(Type::Constant)

          Type::Combinator.nominal_of("Array", type_args: [element])
        end

        # The element type the argument contributes to the `Array(arg)` result, mirroring Ruby's coercion:
        #
        # - `nil` becomes `[]` (element type Bot — the empty array contributes no inhabitants).
        # - An Array or Tuple is returned as it is, so it contributes its own elements.
        # - Any other value is asked for `to_ary` and then `to_a`, and contributes what they answer.
        # - A value with neither becomes `[v]`, so the element type is the value's own type.
        #
        # Returns nil for the shapes the tier cannot prove.
        def element_type_of(type, context)
          case type
          when Type::Union then distribute_over_union(type, context)
          when Type::Dynamic then dynamic_element(type, context)
          when Type::Tuple then tuple_element_union(type)
          when Type::Constant
            type.value.nil? ? Type::Combinator.bot : object_element(type, context)
          when Type::Nominal
            nominal_element(type, context)
          else object_element(type, context)
          end
        end

        def nominal_element(type, context)
          case type.class_name
          when "Array" then array_element(type)
          when "NilClass" then Type::Combinator.bot
          else object_element(type, context)
          end
        end

        # A member this tier cannot prove contributes an unknown element, so the others keep theirs.
        def distribute_over_union(union, context)
          Type::Combinator.union(*union.members.map { |member| element_type_of(member, context) || unknown_element })
        end

        # A `Dynamic` may hold more than its static part says (a constant a method mutates), so its elements stay
        # gradual, and a static part with no element does not make the result empty.
        def dynamic_element(type, context)
          return nil if Type::Combinator.untyped?(type)

          element = element_type_of(type.static_facet, context)
          return element if element.nil?
          return unknown_element if element.is_a?(Type::Bot) || element.is_a?(Type::Dynamic)

          DynamicOrigin.dynamic(element, DynamicOrigin::INFERRED_RETURN_UNTYPED)
        end

        # The contribution of a value that is no Array: nil when the carrier names no class. A class object is not asked
        # for a conversion.
        def object_element(type, context)
          name, kind = RbsDispatch::ReceiverProjection.receiver_descriptor(type)
          return nil if name.nil?
          return type if kind == :singleton
          return array_elements(converted_type(type, context)) if declared_to_a?(type, context)

          wrapped?(name, context) ? type : unknown_element
        end

        def wrapped?(name, context)
          context.scope.nil? || ArrayConversion.array_conversion_free?(name, context.scope, to_a: :any)
        end

        # Whether RBS declares the `to_a` Ruby calls on the value. A subclass of Hash may convert its own way
        # (#4160), and a class whose `to_a` or `to_ary` the project writes does. An RBS `to_ary` runs first.
        def declared_to_a?(type, context)
          return false if type.is_a?(Type::Dynamic)

          name, kind = RbsDispatch::ReceiverProjection.receiver_descriptor(type)
          environment = context.environment
          return false if kind != :instance || %w[Array NilClass].include?(name) || below_hash?(name, environment)
          return false if Reflection.instance_method_definition(name, :to_a, environment: environment).nil?
          return false unless Reflection.instance_method_definition(name, :to_ary, environment: environment).nil?

          context.scope.nil? || ArrayConversion.array_conversion_free?(name, context.scope, to_a: :redefined)
        end

        # A Tuple states a length, which holds only for a value that cannot change: a Range is frozen, and a Time
        # answers the same ten fields whatever it holds. A Set or Hash may have grown in another method, through a
        # reader or through an alias by the time it is converted, so it answers an Array of elements.
        def converted_type(type, context)
          answer = to_a_type(type, context)
          name, = RbsDispatch::ReceiverProjection.receiver_descriptor(type)
          return answer if %w[Range Time].include?(name)

          Type::Combinator.nominal_of("Array", type_args: [growable_element(type, array_elements(answer))])
        end

        # The elements a literal was written with say nothing of the ones added since, so they take the mutation
        # floors' `E | Dynamic[top]`. A Hash literal's element stays a pair. Where a class states the elements
        # (`Set[Symbol]`), only a literal among them does: the carrier does not say whether a signature or a literal put
        # it there.
        def growable_element(type, element)
          return mutation_floor(element) if type.is_a?(Type::Constant)

          shape = type.is_a?(Type::HashShape) || (type.is_a?(Type::Difference) && type.base.is_a?(Type::HashShape))
          each_position(element) { |part| shape || literal?(part) ? mutation_floor(part) : part }
        end

        def each_position(type, &)
          case type
          when Type::Bot then mutation_floor(type)
          when Type::Union
            booleans, others = split_bool(type)
            Type::Combinator.union(*booleans, *others.map { |member| each_position(member, &) })
          when Type::Tuple then Type::Combinator.tuple_of(*type.elements.map(&))
          else yield type
          end
        end

        # `true` and `false` together are the whole type `bool`, not two literals.
        def literal?(type)
          _, others = split_bool(type)
          others.any? { |member| member != Type::Combinator.widen_value_pinned(member) }
        end

        def split_bool(type)
          members = type.is_a?(Type::Union) ? type.members : [type]
          booleans, others = members.partition { |member| boolean?(member) }
          booleans.size == 2 ? [booleans, others] : [[], members]
        end

        def boolean?(type) = type.is_a?(Type::Constant) && [true, false].include?(type.value)

        def mutation_floor(type)
          Type::Combinator.union(DeepErasure.widen(type), DynamicOrigin.untyped(DynamicOrigin::WITHHELD_MUTATION_FLOOR))
        end

        # What `to_a` answers, or `Array[untyped]` where that is not an Array.
        def to_a_type(type, context)
          answer = MethodDispatcher.resolve(
            receiver_type: type, method_name: :to_a, arg_types: [],
            environment: context.environment, scope: context.scope
          )
          array?(answer) ? answer : unknown_array
        end

        def array?(type) = type.is_a?(Type::Tuple) || (type.is_a?(Type::Nominal) && type.class_name == "Array")

        def array_elements(type) = type.is_a?(Type::Tuple) ? tuple_element_union(type) : array_element(type)

        def unknown_array
          Type::Combinator.nominal_of("Array", type_args: [unknown_element])
        end

        # The elements come from a conversion the project or a gem wrote, or may have written. This tier does not
        # infer its return.
        def unknown_element = DynamicOrigin.untyped(DynamicOrigin::INFERRED_RETURN_UNTYPED)

        def below_hash?(class_name, environment)
          environment&.class_ordering(class_name, "Hash") == :subclass
        end

        def array_element(nominal)
          return Type::Combinator.untyped if nominal.type_args.empty?

          Type::Combinator.union(*nominal.type_args)
        end

        def tuple_element_union(tuple)
          return Type::Combinator.bot if tuple.elements.empty?

          Type::Combinator.union(*tuple.elements)
        end
      end
    end
  end
end
