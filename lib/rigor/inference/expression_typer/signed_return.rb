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
        # `untyped`: such a callee gets no signature. It is kept too where a project class overrides the callee, for
        # {ExpressionTyper#degrade_if_overridable} to turn into `Dynamic[top]`: the declared union would pass that gate.
        #
        # `owner` is the class the asking rung resolved the `def` to, the one that gate asks about, or nil from a rung
        # that answers a method of no class (a top-level `def`, a refinement): the run signs none of those. `stack` is
        # the recursion guard's.
        def of(folded, def_node, receiver, owner, typer, stack)
          return folded if folded.nil? || owner.nil? || !signed?(def_node, receiver, owner, typer.scope)
          # A frame inside its own cycle stays as it is: each level of the unrolling would infer the body once more.
          return folded if stack.any? { GuardSignature.plain(it) == GuardSignature.of(receiver, def_node.name) }

          kind = receiver.is_a?(Type::Singleton) ? :singleton : :instance
          return folded if typer.overridden_value_return?(folded, owner, def_node.name, kind)

          signed = yield
          return folded if signed.nil? || signed.erase_to_rbs == "untyped"

          folded.accepts(signed).no? ? signed : folded
        end

        # A private or protected method gets no signature unless the run asks for them. The visibility is the one
        # recorded beside the `def`, which an inherited method's receiver does not have.
        def signed?(def_node, receiver, owner, scope)
          signed_returns = scope.discovery.signed_returns
          return false if signed_returns.nil?
          return true if signed_returns == :all || receiver.is_a?(Type::Singleton)

          !%i[private protected].include?(scope.discovered_method_visibility(owner, def_node.name))
        end
        private_class_method :signed?
      end
    end
  end
end
