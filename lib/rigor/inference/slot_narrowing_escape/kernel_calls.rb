# frozen_string_literal: true

require "prism"

require_relative "../../effects/catalog"
require_relative "../unmodelled_use"

module Rigor
  module Inference
    module SlotNarrowingEscape
      # The `Kernel` functions a slot narrowing survives: the ones that only print what they are handed, and the
      # conversion functions.
      module KernelCalls
        module_function

        # A `Kernel` call the effect catalogue (ADR-103) says touches nothing but the output streams, which the
        # project does not redefine: `puts`, `p`, `warn`, `format`. It reads what it is handed and keeps none of it.
        def borrowing?(node, scope)
          return false unless node.instance_of?(Prism::CallNode) && receiverless?(node)

          entry = Effects::Catalog.default.lookup("Kernel", node.name.to_s, posture: false)
          return false if entry.nil? || entry.labels.top?
          return false unless entry.labels.to_a.all? { |label| label.start_with?("io.output") }

          !redefined?(node, scope)
        end

        # A call of one of `Kernel`'s conversion functions (`Integer(y)`, `Array(y)`, `URI(y)`), the methods it names
        # like a class, which the project does not redefine. It converts its argument and runs no method of `self`,
        # so it writes nothing it was not handed. Not a borrow: `Hash(h)` answers `h` itself.
        def conversion?(node, scope)
          return false unless node.block.nil? && receiverless?(node) && /\A[A-Z]/.match?(node.name)

          loader = scope.environment.rbs_loader
          return false if loader.nil? || loader.instance_method(class_name: "Kernel", method_name: node.name).nil?

          !redefined?(node, scope)
        end

        def receiverless?(node) = node.receiver.nil? || node.receiver.instance_of?(Prism::SelfNode)

        def redefined?(node, scope)
          own = scope.self_type
          class_name = own.respond_to?(:class_name) ? own.class_name : "Object"
          UnmodelledUse.project_definer?(scope, class_name, node.name)
        end
      end
      private_constant :KernelCalls
    end
  end
end
