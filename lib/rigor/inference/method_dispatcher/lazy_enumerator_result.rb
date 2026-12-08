# frozen_string_literal: true

require_relative "../../type"

module Rigor
  module Inference
    module MethodDispatcher
      # Issue #3800 — what a call on a lazy enumerator answers where the signature it dispatched to speaks for every
      # enumerable. CRuby builds the enumerator a method returns through `rb_enumeratorize`, which hands a lazy
      # receiver an `Enumerator::Lazy` (`lazy.each_slice(2)`, `lazy.each_with_index`, `lazy.to_enum`,
      # `lazy.chunk_while { }`), while `Enumerable`, `Enumerator` and `Kernel` declare `Enumerator[X, R]`. Read as
      # declared, the block of a following `.map { }` runs inside the call and answers an `Array`, so a flow rule
      # reads the block's writes too early and `.force` reports on a correct program.
      #
      # {.lift} rewrites the two eager results a lazy receiver does not answer, for {RbsDispatch}:
      #
      # - `Enumerator[X, …]` becomes `Enumerator::Lazy[X]`, unless `Enumerator::Lazy` declares the method itself.
      #   Its own declarations say what they mean: `eager` answers a plain `Enumerator`.
      # - `Enumerable#zip` without a block answers `Enumerator::Lazy[T]` for the eager form's `Array[T]`. With a
      #   block it runs the block from inside the call and answers `nil`, as declared.
      #
      # Both are read through a `Dynamic` wrapper and a union too, which is how the overloads an untyped argument
      # could not tell apart come back (`lazy.zip(untyped)`).
      #
      # Only a receiver that dispatches as `Enumerator::Lazy` itself is read: a subclass may define any of these.
      module LazyEnumeratorResult
        LAZY = "Enumerator::Lazy"
        private_constant :LAZY

        class << self
          # `result` as the call on a lazy receiver answers it, or `result` itself for any other call.
          #
          # @param result [Rigor::Type, nil] what the return path translated.
          # @param class_name [String, Symbol] the class the receiver dispatched as.
          # @param kind [Symbol] `:instance` or `:singleton`.
          # @param definition the RBS method definition the call reached.
          # @param context [CallContext]
          def lift(result, class_name, kind, definition, context)
            return result unless kind == :instance && class_name.to_s == LAZY
            return result if result.nil? || owner(definition) == LAZY

            if result.is_a?(Type::Dynamic)
              lifted = lift_static(result.static_facet, definition, context)
              return lifted.equal?(result.static_facet) ? result : Type::Combinator.dynamic(lifted)
            end
            lift_static(result, definition, context)
          end

          private

          def lift_static(type, definition, context)
            return lift_members(type, definition, context) if type.is_a?(Type::Union)
            return type unless type.is_a?(Type::Nominal)

            case type.class_name
            when "Enumerator" then lazy_of(type)
            when "Array" then blockless_zip?(definition, context) ? lazy_of(type) : type
            else type
            end
          end

          # The overloads an untyped argument could not tell apart, joined (#521): each answers as it would alone.
          def lift_members(union, definition, context)
            members = union.members.map { |member| lift_static(member, definition, context) }
            members == union.members ? union : Type::Combinator.union(*members)
          end

          def lazy_of(type)
            Type::Combinator.nominal_of(LAZY, type_args: type.type_args.first(1))
          end

          def blockless_zip?(definition, context)
            context.method_name == :zip && context.block_type.nil? && owner(definition) == "Enumerable"
          end

          def owner(definition)
            definition.respond_to?(:defined_in) ? definition.defined_in.to_s.delete_prefix("::") : nil
          end
        end
      end
    end
  end
end
