# frozen_string_literal: true

require_relative "../../type"
require_relative "../optimistic_origin"

module Rigor
  module Inference
    module MethodDispatcher
      # Issue #4315 — `Range#size` answers `nil` for a range that does not count, as a String or Date range, or
      # raises. {ShapeDispatch}'s size tier reads `non-negative-int` for every `Range`, and the type stays. Unless
      # every member of the element type but `nil` (an open end) is known to be a `Numeric`, this marks the call
      # {OptimisticOrigin::REPORT_ONLY}: a condition on the size is not reported, and nothing that types the program
      # sees the mark. A raw `Range` and an unknown element type are marked too, so a wrong guess about a class only
      # withholds a report or keeps one.
      module RangeSize
        module_function

        # Records the mark on a `size` call whose `Range` receiver may not count, and answers nil.
        def mark_uncounted(context)
          return unless context.method_name == :size && context.call_node.is_a?(Prism::CallNode)

          receiver = context.receiver
          return unless receiver.is_a?(Type::Nominal) && receiver.class_name == "Range" && context.scope
          return if receiver.type_args.size == 1 && counted?(receiver.type_args.first, context)

          context.scope.record_optimistic_origin(context.call_node, OptimisticOrigin::REPORT_ONLY)
          nil
        end

        # Whether every member of `element` but `nil` is known to be a `Numeric`.
        def counted?(element, context)
          case element
          when Type::Union then element.members.all? { |member| counted?(member, context) }
          when Type::Difference, Type::Refined then counted?(element.base, context)
          when Type::IntegerRange, Type::FloatRange then true
          when Type::Constant then element.value.nil? || element.value.is_a?(Numeric)
          when Type::Nominal then element.class_name == "NilClass" || numeric_class?(element.class_name, context)
          else false
          end
        end

        # Whether the class `name` is `Numeric` or below it. A superclass the source writes is read before the
        # environment, which may hold only a stub for the name.
        def numeric_class?(name, context)
          environment = context.environment || context.scope.environment
          return false if environment.nil?

          written = context.scope.discovered_superclasses.key?(name)
          name = external_superclass(name, context.scope, environment) if written
          !name.nil? && %i[equal subclass].include?(environment.class_ordering(name, "Numeric"))
        end

        # The first superclass outside the project of a class its source declares, or nil where the chain has none
        # the environment knows.
        def external_superclass(name, scope, environment)
          chain = Scope::ResolutionChain.for(scope, name, :instance, :constants)
          chain.record(scope)
          external = chain.entries.find { |entry| entry.external? && entry.superclass_edge }
          external&.candidates&.find { |candidate| environment.class_known?(candidate) }
        end
      end
    end
  end
end
