# frozen_string_literal: true

require_relative "../../type"
require_relative "../optimistic_origin"

module Rigor
  module Inference
    module MethodDispatcher
      # Issue #4315 — `Range#size` answers `nil` for a range that does not count, as a String or Date range, or
      # raises. {ShapeDispatch}'s size tier reads `non-negative-int` for every `Range`, and the type stays. Unless
      # every member of the element type but `nil` (an open end) is `Integer`, `Float`, `Rational`, `Complex` or
      # `Numeric` itself, this marks the call {OptimisticOrigin::REPORT_ONLY}: a condition on the size is not
      # reported, and nothing that types the program sees the mark. A subclass of `Numeric` counts only as far as it
      # defines what Ruby counts with, so it is marked too, as a raw `Range` and an unknown element type are.
      module RangeSize
        module_function

        COUNTED_CLASSES = %w[Integer Float Rational Complex Numeric NilClass].freeze

        # Records the mark on a `size` call whose `Range` receiver may not count, and answers nil.
        def mark_uncounted(context)
          return unless context.method_name == :size && context.call_node.is_a?(Prism::CallNode)

          receiver = context.receiver
          return unless receiver.is_a?(Type::Nominal) && receiver.class_name == "Range" && context.scope
          return if receiver.type_args.size == 1 && counted?(receiver.type_args.first)

          context.scope.record_optimistic_origin(context.call_node, OptimisticOrigin::REPORT_ONLY)
          nil
        end

        # Whether every member of `element` but `nil` is one of the counted numbers.
        def counted?(element)
          case element
          when Type::Union then element.members.all? { |member| counted?(member) }
          when Type::Difference, Type::Refined then counted?(element.base)
          when Type::IntegerRange, Type::FloatRange then true
          when Type::Constant then element.value.nil? || element.value.is_a?(Numeric)
          when Type::Nominal then COUNTED_CLASSES.include?(element.class_name)
          else false
          end
        end
      end
    end
  end
end
