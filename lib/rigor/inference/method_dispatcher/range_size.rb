# frozen_string_literal: true

require_relative "../../type"
require_relative "../dynamic_origin"

module Rigor
  module Inference
    module MethodDispatcher
      # Issue #4315 — `Range#size` answers `nil` for a range that does not count, as a String or Date range, or
      # raises. {ShapeDispatch}'s size tier reads `non-negative-int` for every `Range`; this answers ahead of it,
      # with `Dynamic[top]`, only where the element type has a member known to be no `Numeric`. Every other element
      # type keeps the tier's answer: an unknown one, `nil` alone (an open end), and a `Numeric`, a class below it
      # or a class or module above it. So a nil test on the size of a range of unknown element type still folds.
      module RangeSize
        module_function

        # `Dynamic[top]` for a `size` call on a `Range` that may not count, else nil.
        def uncounted_size(context)
          return nil unless context.method_name == :size && (context.args.nil? || context.args.empty?)

          receiver = context.receiver
          return nil unless receiver.is_a?(Type::Nominal) && receiver.class_name == "Range"
          return nil unless receiver.type_args.size == 1
          return nil unless no_numeric?(receiver.type_args.first, context)

          DynamicOrigin.untyped(DynamicOrigin::INFERRED_RETURN_UNTYPED)
        end

        def no_numeric?(element, context)
          case element
          when Type::Union then element.members.any? { |member| no_numeric?(member, context) }
          when Type::Difference, Type::Refined then no_numeric?(element.base, context)
          else
            name = class_name_of(element)
            !name.nil? && name != "NilClass" && outside_numeric?(name, context)
          end
        end

        # The class a carrier names, or nil where it names none.
        def class_name_of(element)
          case element
          when Type::Nominal then element.class_name
          when Type::Constant then element.value.class.name
          when Type::Tuple then "Array"
          when Type::HashShape then "Hash"
          end
        end

        # Whether `name` is a known class that is neither `Numeric`, below it nor above it.
        def outside_numeric?(name, context)
          environment = context.environment || context.scope&.environment
          return false if environment.nil?

          if environment.class_known?(name)
            !environment.rbs_module?(name) && environment.class_ordering(name, "Numeric") == :disjoint
          else
            !context.scope.nil? && project_class_outside_numeric?(name, context.scope, environment)
          end
        end

        # The same question of a class only the project's source declares: the first superclass outside the project
        # decides, and a chain that writes none ends at `Object`. A superclass the tables cannot read, or one the
        # environment does not know, leaves it unknown.
        def project_class_outside_numeric?(name, scope, environment)
          return false unless scope.discovered_classes.key?(name) && !scope.discovery.declared_module?(name)

          chain = Scope::ResolutionChain.for(scope, name, :instance, :constants)
          return false if chain.truncated?

          chain.record(scope)
          external = chain.entries.find { |entry| entry.external? && entry.superclass_edge }
          return written_superclass_readable?(chain.level_classes.compact.last, scope) if external.nil?

          parent = external.candidates.find { |candidate| environment.class_known?(candidate) }
          !parent.nil? && %i[disjoint superclass].include?(environment.class_ordering(parent, "Numeric"))
        end

        def written_superclass_readable?(class_name, scope)
          !scope.discovered_superclasses.key?(class_name) || !scope.superclass_of(class_name).nil?
        end
      end
    end
  end
end
