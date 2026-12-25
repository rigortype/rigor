# frozen_string_literal: true

require_relative "../../type"
require_relative "guard_signature"

module Rigor
  module Inference
    class ExpressionTyper
      # #4247 — in a sig-gen run (`DiscoveryIndex#signed_returns`), the return of a callee the run writes a signature
      # for. `rigor check` reads that declaration at the call, so a fold through the call's own arguments (`uni(true)`
      # to `:a` where `uni` returns `:a?`) would write a return the check then rejects.
      module SignedReturn
        module_function

        # `folded`, or the return the block infers with every parameter unknown, which stands in for the declaration.
        # The fold is kept where it accepts that return, which is what the check asks, and where that return erases to
        # `untyped`: such a callee gets no signature. `stack` is the recursion guard's.
        def of(folded, def_node, receiver, scope, stack)
          return folded if folded.nil? || !written?(def_node, receiver, scope)
          # A frame inside its own cycle answers with a transient iterate, which stays as it is.
          return folded if stack.any? { GuardSignature.plain(it) == GuardSignature.of(receiver, def_node.name) }

          signed = yield
          return folded if signed.nil? || signed.erase_to_rbs == "untyped"

          folded.accepts(signed).no? ? signed : folded
        end

        # A top-level `def` gets no signature, nor does a private or protected one unless the run asks for them.
        def written?(def_node, receiver, scope)
          signed_returns = scope.discovery.signed_returns
          return false if signed_returns.nil?
          return false unless receiver.respond_to?(:class_name) && receiver.class_name
          return false if scope.discovery.recorded_def_nesting(def_node) == []
          return true if signed_returns == :all || receiver.is_a?(Type::Singleton)

          !%i[private protected].include?(scope.discovered_method_visibility(receiver.class_name, def_node.name))
        end
        private_class_method :written?
      end
    end
  end
end
