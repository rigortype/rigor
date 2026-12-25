# frozen_string_literal: true

require_relative "../../type"

module Rigor
  module Inference
    class ExpressionTyper
      # The `(receiver, method)` signature the recursion guard's stack holds. A function of its arguments alone.
      module GuardSignature
        module_function

        def of(receiver, method_name) = [receiver_descriptor(receiver), method_name]

        # Issue #3184 — a `Struct` / `Data` instance describes its field values (`Pt(x: 1)`), so recursing on a new
        # instance (`Pt.new(x + 1).m`) would never meet the guard. It is keyed by class and member names; pinned field
        # values unroll under the fuel ({ExpressionTyper#recursion_value_key}).
        def receiver_descriptor(receiver)
          case receiver
          when Type::StructInstance, Type::DataInstance
            kind = receiver.is_a?(Type::StructInstance) ? "Struct" : "Data"
            "#{receiver.class_name || kind}(#{kind}: #{receiver.member_names.join(', ')})"
          else receiver.describe(:short)
          end
        end
        private_class_method :receiver_descriptor

        # An extended (value-keyed) frame is `[plain_signature, value_key]`; a plain frame is the pair itself.
        def extended?(frame) = frame.is_a?(Array) && frame.size == 2 && frame.first.is_a?(Array)

        # The plain signature a guard frame of either form carries.
        def plain(frame) = extended?(frame) ? frame.first : frame
      end
    end
  end
end
