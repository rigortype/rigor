# frozen_string_literal: true

require_relative "../../type"
require_relative "../rbs_type_translator"

module Rigor
  module Inference
    module MethodDispatcher
      module OverloadSelector
        module_function

        # Issue #2379 — every overload a supertype argument may select, when a nominal argument is wider than the
        # parameter of the overload the call selected, `chosen`: `Integer#-` with a `Numeric` argument matched no
        # overload and took the first, `(Integer) -> Integer`, although the runtime takes `(Float)`, `(Rational)` or
        # `(Complex)` for those subclasses. Answers, in affinity order, every strictly typed overload whose every
        # parameter takes its argument or is taken by a nominal one; nil when no argument is wider than `chosen`'s
        # parameter or `chosen` is the only such overload.
        #
        # Issue #3749 — a catch-all `chosen` that takes the whole argument (`(Object)`, `(untyped)`) is contested too
        # when an overload declared before it has a parameter the argument is wider than and overlaps:
        # `(Integer) | (Float) | (Object)` at a `Numeric` reached `(Object)` alone, though an `Integer` value takes
        # `(Integer)`. Declaration order, not {ReceiverAffinity}'s: the affinity pass moves `(Object)` to the front
        # for any receiver. The answer is those earlier overloads and `chosen`, strictly typed or not; an overload
        # declared after `chosen` is shadowed by it and stays out.
        # rubocop:disable-next Metrics/ParameterLists -- the selection inputs.
        def contested_matches(method_definition, chosen, arg_types:, self_type:, instance_type:, type_vars:,
                              block_required:, environment:)
          return nil unless arg_types.any?(Type::Nominal)

          shared = { arg_types: arg_types, self_type: self_type, instance_type: instance_type,
                     type_vars: type_vars, block_required: block_required,
                     param_overrides: RbsExtended.param_type_override_map(method_definition, environment: environment),
                     environment: environment, keywords_last: false }
          return shadowed_matches(method_definition.method_types, chosen, shared) unless wider_argument?(chosen, shared)

          overloads = ReceiverAffinity.reorder(method_definition.method_types, self_type: self_type,
                                                                               environment: environment)
          matches = overlapping_overloads(overloads, shared)
          matches.empty? || (matches.size == 1 && matches.first.equal?(chosen)) ? nil : matches
        end

        class << self
          private

          # Whether a nominal argument is strictly wider than the parameter `method_type` binds it to: the parameter
          # does not take the whole argument, and the argument takes the parameter (`Numeric` against `(Integer)`).
          #
          # `shapes: false` passes over a tuple or record parameter, or a union of only those (#2428, #3788): a nominal
          # argument, such as an `Array`, a `Hash` or an `Object`, is no evidence the call reaches that overload, so a
          # shape does not contest a catch-all the call selected over it. Today a union with any other member is read
          # whole: the argument is wider than it only when it takes every member, that other one included. #3790
          # (ADR-140, union row) changes that.
          def wider_argument?(method_type, shared, shapes: true)
            fun = method_type.type
            arg_types = shared[:arg_types]
            return false unless fun.respond_to?(:required_positionals) && arity_compatible?(fun, arg_types.size)

            shared = OverloadSelector.shadowing(method_type, shared)
            params = positional_params_for(fun, arg_types.size)
            index = -1
            params.any? do |param|
              arg = arg_types[index += 1]
              next false unless arg.is_a?(Type::Nominal)

              param_type = translate_param(param, shared)
              next false if !shapes && shapes_only?(param_type)

              !param_type.accepts(arg, mode: :gradual).yes? && arg.accepts(param_type, mode: :gradual).yes?
            end
          end

          # Whether `type` is a tuple or record, or a union of nothing else.
          def shapes_only?(type)
            return type.members.all? { |m| m.is_a?(Type::Tuple) || m.is_a?(Type::HashShape) } if type.is_a?(Type::Union)

            type.is_a?(Type::Tuple) || type.is_a?(Type::HashShape)
          end

          # Every strictly typed overload, in `overloads`' order, that engages the call's block shape and overlaps the
          # arguments.
          def overlapping_overloads(overloads, shared)
            overloads.select do |method_type|
              engages_block_shape?(method_type, shared[:block_required]) &&
                strictly_typed_params?(method_type, shared) && overlaps?(method_type, shared)
            end
          end

          # #3749 — `chosen` takes the whole argument. The overloads declared before it that bind a nominal argument
          # to a narrower parameter they overlap (the selector passed them over only because they do not take the
          # whole argument), in declaration order, followed by `chosen`; nil when there is none.
          def shadowed_matches(declared, chosen, shared)
            earlier = declared.take_while { |method_type| !method_type.equal?(chosen) }.select do |method_type|
              engages_block_shape?(method_type, shared[:block_required]) &&
                strictly_typed_params?(method_type, shared) &&
                wider_argument?(method_type, shared, shapes: false) && overlaps?(method_type, shared)
            end
            earlier.empty? ? nil : earlier << chosen
          end

          # The strict pass's test with a nominal argument also counting where it takes the parameter: some value of
          # a `Numeric` reaches `(Float)`.
          def overlaps?(method_type, shared)
            fun = method_type.type
            shared = OverloadSelector.shadowing(method_type, shared)
            ok = KeywordArguments.accepted_by?(fun, shared, true) { |*kv| accepts_param?(*kv, shared, true, true) }
            return false unless ok

            arg_types = shared[:arg_types]
            return false unless arity_compatible?(fun, arg_types.size)

            each_param_accepts?(positional_params_for(fun, arg_types.size), arg_types) do |param, arg|
              accepts_param?(param, arg, shared, true) ||
                (arg.is_a?(Type::Nominal) && arg.accepts(translate_param(param, shared), mode: :gradual).yes?)
            end
          end

          # A parameter's type as the selector reads it: the `rigor:v1:param:` override, else the translated RBS type.
          def translate_param(param, shared)
            shared[:param_overrides][param.name] || RbsTypeTranslator.translate(
              param.type,
              self_type: shared[:self_type],
              instance_type: shared[:instance_type],
              type_vars: shared[:type_vars],
              alias_expander: shared[:environment]&.rbs_loader
            )
          end
        end
      end
    end
  end
end
