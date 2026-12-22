# frozen_string_literal: true

module Rigor
  module Inference
    module MethodDispatcher
      # A type variable an overload declares for itself shadows the receiver class's of the same name. Every reader of
      # one overload's types through the receiver's map goes through {.shadow}: overload selection, the keyword-hash
      # distribution, the argument and block bindings behind the return type (#4027), and the block-parameter probe
      # (#4080).
      module TypeVarShadowing
        module_function

        # The receiver's `type_vars` as `method_type`'s types are read: the names the overload declares leave the map,
        # so the block and argument positions bind them (`[T] (T) -> T` on a `Box[Integer]` reads `String` for
        # `plain("s")`), and a name neither binds translates to `Dynamic[top]`. Every declared name is the method's
        # own here: a class parameter that RBS substituted in under one of them is renamed apart at lookup
        # ({Environment::AncestorCapture}, #4081). `type_vars` itself when no name collides, without allocating.
        #
        # A sibling of the block path's rule on #3994 (`own_variables_shadowed`), not the same function: that one
        # drops the names whose binding is still the receiver's own entry.
        def shadow(method_type, type_vars)
          return type_vars if type_vars.empty?

          params = method_type.respond_to?(:type_params) ? method_type.type_params : nil
          return type_vars if params.nil? || params.none? { |param| type_vars.key?(param.name) }

          type_vars.except(*params.map(&:name))
        end
      end
    end
  end
end
