# frozen_string_literal: true

require_relative "../../type"
require_relative "../array_conversion"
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
          return to_a_type(arg, context) if declared_to_a?(arg, context)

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
            type.class_name == "Array" ? array_element(type) : object_element(type, context)
          when Type::Singleton, Type::DataClass, Type::StructClass, Type::BoundMethod then type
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
          facet = type.static_facet
          return nil if facet.is_a?(Type::Top)

          element = element_type_of(facet, context)
          return element if element.nil?
          return unknown_element if element.is_a?(Type::Bot) || element.is_a?(Type::Dynamic)

          DynamicOrigin.dynamic(element, DynamicOrigin::INFERRED_RETURN_UNTYPED)
        end

        # The contribution of a value that is no Array: nil when the carrier names no class.
        def object_element(type, context)
          name, = RbsDispatch::ReceiverProjection.receiver_descriptor(type)
          return nil if name.nil?
          return array_elements(to_a_type(type, context)) if declared_to_a?(type, context)

          wrapped?(name, context) ? type : unknown_element
        end

        def wrapped?(name, context)
          return !below_hash?(name, context.environment) if context.scope.nil?

          ArrayConversion.array_conversion_free?(name, context.scope, to_a: :any)
        end

        # Whether RBS declares the `to_a` Ruby calls on the value. A subclass of Hash may convert its own way
        # (#4160), and a class whose `to_a` or `to_ary` the project writes does.
        def declared_to_a?(type, context)
          return false if type.is_a?(Type::Dynamic) || type.is_a?(Type::Singleton)

          name, = RbsDispatch::ReceiverProjection.receiver_descriptor(type)
          return false if name.nil? || %w[Array NilClass].include?(name) || below_hash?(name, context.environment)
          return true if name == "Hash" && context.scope.nil?
          return false if Reflection.instance_method_definition(name, :to_a, environment: context.environment).nil?

          context.scope.nil? || ArrayConversion.array_conversion_free?(name, context.scope, to_a: :redefined)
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
