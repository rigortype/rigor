# frozen_string_literal: true

require_relative "../../type"
require_relative "../dynamic_origin"

module Rigor
  module Inference
    module MethodDispatcher
      # Issue #4315 — `Range#size` answers an Integer only for a range that counts in Integers: a String or Date
      # range answers `nil`. {ShapeDispatch}'s size tier therefore reads a non-nil Integer on a `Range` nominal only
      # when its element type is known to be Integer. Every other `Range` nominal reads `Dynamic[top]`, not the RBS
      # union `Integer | Float | nil`: the element type often does not say which range it is, and the union would
      # report the `nil` on code whose ranges are Integers. The element type also does not say whether a range is
      # endless, so a `Range[Integer]` that is endless, whose size is `Float::INFINITY`, still reads an Integer.
      module RangeSize
        module_function

        # `Dynamic[top]` when `method_name` on `nominal` is a `size` the element type cannot vouch for, else nil.
        def unknown_size(nominal, method_name)
          return nil unless nominal.class_name == "Range" && method_name == :size
          return nil if nominal.type_args.size == 1 && integer_element?(nominal.type_args.first)

          DynamicOrigin.untyped(DynamicOrigin::INFERRED_RETURN_UNTYPED)
        end

        def integer_element?(element)
          case element
          when Type::Constant then element.value.is_a?(Integer)
          when Type::Nominal then element.class_name == "Integer"
          when Type::IntegerRange then true
          when Type::Union then element.members.all? { |member| integer_element?(member) }
          when Type::Difference then integer_element?(element.base)
          else false
          end
        end
      end
    end
  end
end
