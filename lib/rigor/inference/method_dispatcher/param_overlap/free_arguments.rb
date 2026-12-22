# frozen_string_literal: true

require "rbs"
require_relative "bounds"

module Rigor
  module Inference
    module MethodDispatcher
      module ParamOverlap
        # ADR-140 WD1 (#2823) — whether an interface's type arguments are free: `_Each[X]` over a variable the method
        # binds for itself takes whatever the bare `_Each` takes, as a bare `X` takes every value.
        #
        # The arguments must be distinct variables of the overload, each unbounded, mentioned by exactly one parameter,
        # which is not a rest parameter, and by no other variable's bound. A rest parameter (`*_Coll[X]`) is several
        # arguments sharing its variable, and a shared variable may have no one binding that suits every argument
        # (`[X] (X, _Sink[X])`, whose sink accepts only what it was made for), so it proves nothing.
        module FreeArguments
          module_function

          # @param args — the interface's type arguments, not empty
          # @param overload — the `RBS::MethodType` that spells the parameter, or nil, which proves nothing
          def all?(args, overload)
            return false if overload.nil? || args.uniq.size != args.size

            args.all? { |arg| arg.is_a?(::RBS::Types::Variable) && free?(arg.name, overload) }
          end

          def free?(name, overload)
            own, others = overload.type_params.partition { |param| param.name == name }
            return false if own.empty? || own.any? { |param| bounds(param).any? }
            return false if others.any? { |param| bounds(param).any? { |bound| mentions?(bound, name) } }

            fun = overload.type
            return false if [fun.rest_positionals, fun.rest_keywords].any? { |rest| rest && mentions?(rest.type, name) }

            fun.each_param.one? { |param| mentions?(param.type, name) }
          end

          def bounds(param) = [Bounds.upper(param), Bounds.lower(param)].compact

          def mentions?(type, name)
            case type
            when ::RBS::Types::Variable then type.name == name
            when ::RBS::Types::ClassSingleton
              (type.name.namespace.empty? && type.name.name == name) || inner_mention?(type, name)
            else inner_mention?(type, name)
            end
          end

          # `singleton(C)[X]` yields its arguments where the rbs version has them.
          def inner_mention?(type, name)
            type.respond_to?(:each_type) && type.each_type.any? { |inner| mentions?(inner, name) }
          end

          private_class_method :free?, :bounds, :mentions?, :inner_mention?
        end
      end
    end
  end
end
