# frozen_string_literal: true

module Rigor
  module References
    # ADR-136 WD3 — the class sides a receiver's type stands for, as `[name, side]` pairs ({ReverseAncestry}): an
    # instance of `C` is `["C", :instance]`, the class object `C` is `["C", :singleton]`. Every carrier has an arm or
    # answers {UNRESOLVED}: a carrier no arm names is a refusal, never a guess.
    #
    # `Dynamic` and `top`, alone or as a union member, answer {UNTYPED}. `Object`, `BasicObject` and `Kernel` as an
    # instance answer {UNRESOLVED}: every class descends from them, most without a table edge to say so, so the
    # receiver stands for every class.
    module ReceiverClasses
      UNTYPED = :untyped
      UNRESOLVED = :unresolved

      # Classes whose instances may be any object.
      ROOTS = %w[Object BasicObject Kernel].freeze

      module_function

      # @return an Array of `[name, side]`, or {UNTYPED} / {UNRESOLVED}.
      def of(type)
        sides = []
        verdict = collect(type, sides)
        verdict || sides.uniq
      end

      # Appends `type`'s sides to `sides`; answers a verdict Symbol when the type has none.
      def collect(type, sides)
        case type
        when Type::Union then union(type, sides)
        when Type::Dynamic, Type::Top then UNTYPED
        when Type::Refined, Type::Difference then collect(type.base, sides)
        else
          side = side_of(type)
          return UNRESOLVED if side.nil? || side.first.nil? || (side.last == :instance && ROOTS.include?(side.first))

          sides << side
          nil
        end
      end

      # A union is untyped when any member is; otherwise unresolved when any member is.
      def union(type, sides)
        verdicts = type.members.map { |member| collect(member, sides) }.compact
        verdicts.include?(UNTYPED) ? UNTYPED : verdicts.first
      end

      def side_of(type)
        case type
        when Type::Nominal, Type::StructInstance, Type::DataInstance then [type.class_name&.to_s, :instance]
        when Type::Singleton, Type::StructClass, Type::DataClass then [type.class_name&.to_s, :singleton]
        when Type::Tuple then ["Array", :instance]
        when Type::HashShape then ["Hash", :instance]
        when Type::IntegerRange then ["Integer", :instance]
        when Type::FloatRange then ["Float", :instance]
        when Type::Constant then constant_side(type.value)
        end
      end

      def constant_side(value)
        return nil if value.is_a?(Module)

        [value.class.name, :instance]
      end
    end
  end
end
