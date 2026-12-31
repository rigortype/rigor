# frozen_string_literal: true

require "rbs"
require_relative "../param_overlap/bounds"
require_relative "../singleton_type_params"

module Rigor
  module Inference
    module MethodDispatcher
      module OverloadReach
        # ADR-140 WD2 (#3790) — the arms the walk sees: the overloads a call's shape admits, with the ties merged. A tie
        # is two overloads one declaration spells with identical parameters and the same block presence. The merged arm
        # sits at its first member's position. Overloads of two declarations (`...` overloading, a plugin's signature
        # over a collection's) never merge: there the order is the declared precedence.
        module Arms
          # `overloads` are the `RBS::MethodType`s, in declared order; `shape` is the {CallShape::Shape} they share.
          Arm = Data.define(:overloads, :shape) do
            def type_params = overloads.first.type_params
          end

          module_function

          # `admitted` is {CallShape.admitted}'s list of `[type_def, shape]` pairs.
          def merged(admitted, overrides)
            return admitted.map { |type_def, shape| Arm.new([type_def.type].freeze, shape) } if admitted.size < 2

            groups = admitted.group_by do |type_def, _|
              [type_def.member.__id__, type_def.type.block.nil?, parameters_key(type_def.type, overrides)]
            end
            groups.each_value.map do |pairs|
              Arm.new(pairs.map { |type_def, _| type_def.type }.freeze, pairs.first.last)
            end
          end

          # What two overloads with identical parameters share: each parameter's type by its place, without the
          # parameter names, and with the method type variables numbered by first mention, so `[T] (T)` ties with
          # `[S] (S)`. The bounds of the variables it mentions are part of it. A `rigor:v1:param:` override stands in
          # for the type of the parameter it names.
          def parameters_key(method_type, overrides)
            fun = method_type.type
            return nil unless fun.respond_to?(:required_positionals)

            mentioned = []
            spell = lambda do |param|
              param && (overrides[param.name] || numbered(param.type, method_type.type_params, mentioned))
            end
            places = [
              fun.required_positionals.map(&spell), fun.optional_positionals.map(&spell),
              spell.call(fun.rest_positionals), fun.trailing_positionals.map(&spell),
              fun.required_keywords.transform_values(&spell), fun.optional_keywords.transform_values(&spell),
              spell.call(fun.rest_keywords)
            ]
            [places, bounds(method_type.type_params, mentioned)]
          end

          # `type` with each method type variable, `singleton(T)` included, renamed to its index in `mentioned`.
          def numbered(type, type_params, mentioned)
            if type.is_a?(::RBS::Types::Variable) && type_params.any? { |param| param.name == type.name }
              ::RBS::Types::Variable.new(name: number(type.name, mentioned), location: nil)
            elsif SingletonTypeParams.variable_singleton?(type, type_params)
              [:singleton, number(type.name.name, mentioned)]
            else
              type.map_type { |inner| numbered(inner, type_params, mentioned) }
            end
          end

          def number(name, mentioned)
            mentioned << name unless mentioned.include?(name)
            :"#{mentioned.index(name)}"
          end

          # Numbering a bound may mention a further variable, so the list is read until it stops growing.
          def bounds(type_params, mentioned)
            found = []
            while found.size < mentioned.size
              param = type_params.find { |candidate| candidate.name == mentioned[found.size] }
              found << [ParamOverlap::Bounds.upper(param), ParamOverlap::Bounds.lower(param)].map do |bound|
                bound && numbered(bound, type_params, mentioned)
              end
            end
            found
          end

          private_class_method :parameters_key, :numbered, :number, :bounds
        end
      end
    end
  end
end
