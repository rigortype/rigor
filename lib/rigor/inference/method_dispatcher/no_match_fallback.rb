# frozen_string_literal: true

module Rigor
  module Inference
    module MethodDispatcher
      module OverloadSelector
        module_function

        NIL_VALUE = Type::Combinator.constant_of(nil)
        private_constant :NIL_VALUE

        # The overload a call answers when no selection pass matched it. A call with a block, on a method that
        # declares a block overload, reads the block overloads (`block_call_fallback`, #2429) unless `block_fallback`
        # is false. Otherwise prefer an overload that does not REQUIRE a block over `overloads.first`: methods like
        # `Array#filter` / `Enumerable#map` declare the block-bearing overload first (`() { ... } -> Array[Elem]`)
        # and the bare-call overload second (`() -> Enumerator[...]`), and a no-block `[1, 2].filter` yields an
        # `Enumerator`.
        def no_match_fallback(overloads, shared, block_fallback)
          if block_fallback && shared[:block_required] && overloads.any? { |mt| overload_has_block?(mt) }
            return block_call_fallback(overloads, shared)
          end

          [overloads.find { |mt| !overload_requires_block?(mt) } || overloads.first]
        end

        class << self
          private

          # Issue #2429 — the block-less arm's return is what the method answers without a block, so
          # `URI.open(url, read_timeout: 3) { |io| }` read `StringIO | Tempfile` instead of the block's value. The
          # answer is the block overload whose positional parameters admit the call when only one does, or the one every
          # such overload agrees on; otherwise none (`[]`, which the return path reads as `Dynamic[top]`). Admission is
          # by arity, and by a bare-`nil` parameter (#4112): `[3, 1, 2].max_by(2.0) { }` takes `(Integer n) { } ->
          # Array[Elem]`, not rbs 4.3's `(?nil) { } -> Elem?`, since no value that cannot be `nil` reaches a `nil`
          # parameter. Overloads of differing returns that all admit the call are not decided by position. Return types
          # are compared as spelled, so one naming its overload's own `T` agrees with no other: on a `Box[Integer]` the
          # class's `T` is another variable (#4080).
          def block_call_fallback(overloads, shared)
            admitted = overloads.select { |mt| overload_has_block?(mt) && positionals_admit?(mt, shared) }
            return admitted if admitted.size < 2
            return [] if admitted.any? { |mt| returns_shadowing_variable?(mt, shared[:type_vars]) }

            admitted.map { |mt| mt.type.return_type }.uniq.size == 1 ? [admitted.first] : []
          end

          # Whether `method_type`'s return names a variable it declares under the receiver's name for another.
          def returns_shadowing_variable?(method_type, type_vars)
            own = TypeVarShadowing.shadow(method_type, type_vars)
            return false if own.equal?(type_vars)

            method_type.type.return_type.free_variables.any? { |name| type_vars.key?(name) && !own.key?(name) }
          end

          # The call's positional count (less a keyword hash the overload takes as keywords) fits `method_type`'s
          # arity, and no bare-`nil` parameter receives an argument that cannot be `nil`; a splat fits when some count
          # of its elements does (#1801).
          def positionals_admit?(method_type, shared)
            fun = method_type.type
            arg_types = KeywordArguments.selection_positional(method_type, shared)
            splats = shared[:splats]
            return list_admitted?(method_type, arg_types, shared) unless splats

            lists = SplatArity.expansions(fun, arg_types, splats)
            lists.nil? || lists.any? { |list| list_admitted?(method_type, list, shared) }
          end

          def list_admitted?(method_type, arg_types, shared)
            fun = method_type.type
            return false unless arity_compatible?(fun, arg_types.size)

            positional_params_for(fun, arg_types.size).zip(arg_types).none? do |param, arg|
              nil_only_param_refuses?(param, arg, shared)
            end
          end

          # Issue #4112 — whether `param` is exactly `nil` and `arg` provably is not: nothing converts to `nil`
          # implicitly, unlike `Float` to an `Integer` parameter. `arg`'s type must answer a flat `no` to accepting
          # `nil`, so an untyped argument, a union with a `nil` member and an `Object` stay admitted, and that `no`
          # must not be one {.module_or_unknown?} distrusts. Argument matching itself is unchanged, so `max_by(2.0)`,
          # which runs, is not reported.
          def nil_only_param_refuses?(param, arg, shared)
            translate_param(param, shared) == NIL_VALUE && arg.accepts(NIL_VALUE, mode: :gradual).no? &&
              !module_or_unknown?(arg, shared[:environment])
          end

          # Whether `type` names, alone or as a union member, a module or a name not known to be a class. Acceptance
          # answers `no` for `nil` by a class's ancestry, which proves nothing about a module: a project can mix one
          # into `NilClass`, or RBS into `Object`, loaded in the analyzer's own process or not.
          def module_or_unknown?(type, environment)
            case type
            when Type::Union then type.members.any? { |member| module_or_unknown?(member, environment) }
            when Type::Nominal
              loaded = Acceptance.send(:resolve_class, type.class_name)
              loaded ? !loaded.is_a?(Class) : !rbs_class?(type.class_name, environment)
            else false
            end
          end

          def rbs_class?(name, environment)
            return false unless environment&.class_known?(name) && !environment.rbs_module?(name)

            !environment.rbs_loader&.synthesized_type_names&.include?(name.delete_prefix("::"))
          end
        end
      end
    end
  end
end
