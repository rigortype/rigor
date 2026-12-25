# frozen_string_literal: true

require_relative "../../type"

module Rigor
  module Inference
    module MethodDispatcher
      # Issue #4315 — `Range#size` answers an Integer only for a range that counts in Integers: a String or Date
      # range answers `nil`. {ShapeDispatch}'s size tier therefore tightens `size` on a `Range` nominal only when
      # its element type is known to be Integer; for any other range the RBS tier answers
      # `Integer | Float | nil`. The element type does not say whether a range is endless, so a `Range[Integer]`
      # that is endless, whose size is `Float::INFINITY`, still reads an Integer.
      module RangeSize
        module_function

        # Whether the size tier must leave `method_name` on `nominal` to the RBS tier.
        def declines?(nominal, method_name)
          return false unless nominal.class_name == "Range" && method_name == :size

          nominal.type_args.size != 1 || !integer_element?(nominal.type_args.first)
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
