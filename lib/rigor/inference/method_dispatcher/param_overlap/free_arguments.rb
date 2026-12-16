# frozen_string_literal: true

require "rbs"
require_relative "bounds"

module Rigor
  module Inference
    module MethodDispatcher
      module ParamOverlap
        # ADR-140 WD1 (#2823) — whether an interface's type arguments constrain nothing: `_Each[X]` over a variable the
        # method binds for itself takes whatever the bare `_Each` takes, as a bare `X` takes every value.
        #
        # The arguments must be distinct variables of the overload, each unbounded, and mentioned by no other parameter
        # and no other variable's bound. A shared variable may have no one binding that suits both arguments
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

            overload.type.each_param.one? { |param| mentions?(param.type, name) }
          end

          def bounds(param) = [Bounds.upper(param), Bounds.lower(param)].compact

          def mentions?(type, name)
            case type
            when ::RBS::Types::Variable then type.name == name
            when ::RBS::Types::ClassSingleton then type.name.namespace.empty? && type.name.name == name
            else type.each_type.any? { |inner| mentions?(inner, name) }
            end
          end

          private_class_method :free?, :bounds, :mentions?
        end
      end
    end
  end
end
