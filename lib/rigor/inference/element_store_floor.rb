# frozen_string_literal: true

require_relative "../type"
require_relative "dynamic_origin"
require_relative "mutation_widening"
require_relative "refinement_mutation"
require_relative "rewrite_mutation"
require_relative "set_mutation"
require_relative "unknown_store_widening"

module Rigor
  module Inference
    # Issue #2426 — what a typed `Array[E]` / `Set[E]` holds once calls known by name alone may have run on it. The
    # class-ivar census asks: `@a = ARGV.dup` in one method, `@a << 1` in another, and `Array[String]` at every other
    # method's entry reported `@a.last.abs` on correct code.
    #
    # A call that can store makes the element `Dynamic[top]`. `E` is not kept beside the gradual arm, as
    # {UnknownStoreWidening.dynamic_elements} does not keep it: `String | Dynamic[top]` still fails an `Integer`
    # parameter with the `1` another method pushed. A call that only removes or reorders leaves `E` standing.
    module ElementStoreFloor
      module_function

      # `type` after calls named `names`. A `non-empty-array[E]` floors its base, and keeps the witness only when no
      # name can empty it. Any other type, a `Hash` included (#4159), is returned as it is.
      def widen(type, names)
        base = type.is_a?(Type::Difference) ? type.base : type
        return type unless base.is_a?(Type::Nominal) && base.type_args.size == 1
        return type unless names.any? { |name| stores?(base.class_name, name) }

        gradual = DynamicOrigin.untyped(DynamicOrigin::WITHHELD_MUTATION_FLOOR)
        floored = Type::Combinator.nominal_of(base.class_name, type_args: [gradual])
        return floored unless type.is_a?(Type::Difference) && names.all? { |name| keeps_witness?(base, name) }

        Type::Combinator.difference(floored, type.removed)
      end

      # Whether a call named `name` can put an element into an instance of `class_name` that was not there before.
      def stores?(class_name, name)
        case class_name
        when "Array"
          MutationWidening::ARRAY_MUTATORS.include?(name) && !UnknownStoreWidening::VALUE_PRESERVING.include?(name)
        when "Set" then SetMutation::CONTENT_ADDERS.include?(name) || RewriteMutation::REPLACED["Set"].key?(name)
        else false
        end
      end

      def keeps_witness?(base, name)
        !MutationWidening::ARRAY_MUTATORS.include?(name) ||
          RefinementMutation.preserves_witness?(base.class_name, name)
      end
    end
  end
end
