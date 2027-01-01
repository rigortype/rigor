# frozen_string_literal: true

require_relative "../../type"
require_relative "../array_conversion"

module Rigor
  module Inference
    module MethodDispatcher
      # `Kernel#Array`, folded for {KernelDispatch}. Its default RBS sig is
      # `Array(untyped) -> Array[untyped]`, which collapses to `Array[Dynamic[top]]` for every caller. This
      # short-circuits with a precise answer when the argument's type lattice tells us what the result
      # element type MUST be:
      #
      #   Array(Constant[nil])         -> Array[bot]      # `[]`
      #   Array(Nominal["Array",[E]])  -> Array[E]        # already an Array
      #   Array(Tuple[T1,T2,…])        -> Array[T1|T2|…]
      #   Array(Union[A,B,…])          -> distribute, then unify
      #   Array(Hash / HashShape)      -> what `to_a` answers (an Array of pairs)
      #   Array(other Nominal[T])      -> Array[Nominal[T]]
      #
      # For receiver shapes we cannot prove (`Top`, `Dynamic`, …) it returns nil and the RBS tier answers
      # with the generic `Array[untyped]` envelope.
      #
      # See `docs/type-specification/value-lattice.md` for the union-distribution contract this mirrors.
      module KernelArray
        module_function

        def try_dispatch(context)
          args = context.args
          return nil if args.length != 1

          arg = args.first
          return hash_to_a_type(arg, context) if hash_value?(arg)

          # A Hash subclass answers `Array[untyped]` here and not nil: the RBS tier's
          # `[T] (T) -> [T]` overload would claim a one-element tuple holding the receiver.
          element = element_type_of(arg, context)
          return nil if element.nil?

          Type::Combinator.nominal_of("Array", type_args: [element])
        end

        # Computes the element type the argument contributes to the `Array(arg)` result, mirroring Ruby's
        # coercion contract:
        #
        # - `nil` becomes `[]` (element type Bot — the empty array contributes no inhabitants).
        # - An existing `Array[E]` is returned as-is, so its element type is `E`.
        # - A `Tuple[T1, T2, …]` is materialised as `Array[T1|T2|…]` (every tuple inhabitant is a tuple,
        #   hence Array-like).
        # - A Hash converts through `to_a`, so it contributes the elements of what `to_a` answers (#4160).
        # - Any other value `v` becomes `[v]`, so the element type is the value's own type.
        #
        # Returns nil for receiver shapes the tier cannot prove (Top, Dynamic, Bot in pre-coercion position),
        # so the caller falls back to the RBS-tier envelope.
        def element_type_of(type, context)
          if hash_value?(type)
            converted = hash_to_a_type(type, context)
            return converted && element_type_of(converted, context)
          end

          case type
          when Type::Union
            distribute_over_union(type, context)
          when Type::Constant
            type.value.nil? ? Type::Combinator.bot : type
          when Type::Nominal
            # A subclass of Hash may convert its own way, so its elements are unknown.
            hash_subclass?(type.class_name, context) ? unknown_element : array_element_or_self(type)
          when Type::Tuple
            tuple_element_union(type)
          end
        end

        def distribute_over_union(union, context)
          contributions = union.members.map { |member| element_type_of(member, context) }
          return nil if contributions.any?(&:nil?)

          Type::Combinator.union(*contributions)
        end

        def hash_value?(type)
          case type
          when Type::HashShape then true
          when Type::Nominal then type.class_name == "Hash"
          when Type::Difference then hash_value?(type.base)
          else false
          end
        end

        # The `to_a` dispatch on one Hash carrier, so a closed shape keeps its per-entry Tuple and an open or
        # optional-key shape answers an Array of pairs. This is not a promise that `Array(h)` and `h.to_a`
        # read alike: a union folds into one Array of its members' elements, and the `h.to_a` call site can
        # spell an open shape differently. A project that redefines how a Hash converts gets `Array[untyped]`.
        def hash_to_a_type(type, context)
          return unknown_array if hash_conversion_redefined?(context)

          MethodDispatcher.resolve(
            receiver_type: type, method_name: :to_a, arg_types: [],
            environment: context.environment, scope: context.scope
          )
        end

        def unknown_array
          Type::Combinator.nominal_of("Array", type_args: [unknown_element])
        end

        # Withheld by rule. No `DynamicOrigin` cause says that of a subclass or a redefinition: the one
        # withheld cause names the mutation floor, and the others read as a gap someone can close.
        def unknown_element = Type::Combinator.untyped

        # `Kernel#Array` asks `to_ary` first and then `to_a`.
        def hash_conversion_redefined?(context)
          scope = context.scope
          return false if scope.nil?
          return true unless ArrayConversion.array_conversion_free?("Hash", scope)
          return true if scope.discovered_method_through_ancestors?("Hash", :to_a, :instance)

          !scope.environment&.project_patched_methods&.lookup(
            class_name: "Hash", method_name: :to_a, kind: :instance
          ).nil?
        end

        # Declared in RBS or in the project's source.
        def hash_subclass?(class_name, context)
          environment = context.environment
          return true if below_hash?(class_name, environment)

          scope = context.scope
          return false if scope.nil?

          chain = Scope::ResolutionChain.for(scope, class_name, :instance, :methods)
          found = chain.search(scope) do |entry|
            entry.external? && entry.candidates.any? { |name| name == "Hash" || below_hash?(name, environment) }
          end
          return true if found

          # Issue #639 — a miss on an undeclared superclass turns when a new file declares it `< Hash`.
          chain.record_external_absence
          false
        end

        def below_hash?(class_name, environment)
          environment&.class_ordering(class_name, "Hash") == :subclass
        end

        def array_element_or_self(nominal)
          return nominal unless nominal.class_name == "Array"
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
