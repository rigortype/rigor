# frozen_string_literal: true

require_relative "../../type"
require_relative "../optimistic_origin"

module Rigor
  module Inference
    module MethodDispatcher
      # Issue #4315 — `Range#size` answers `nil` for a range that does not count, as a String or Date range, or
      # raises. {ShapeDispatch}'s size tier reads `non-negative-int` for every `Range`, and the type stays; this
      # marks the call {OptimisticOrigin} by what the element type says of every member but `nil` (an open end):
      #
      # - each known to be a `Numeric`: no mark, the range counts;
      # - each known to be no `Numeric`: {OptimisticOrigin::IMPLICITLY_RETURNS_NIL}, so a nil test on the size
      #   neither reports nor drops an arm, and `rigor sig-gen` adds the `nil`;
      # - anything else, a raw `Range` and an unknown element type included: {OptimisticOrigin::DERIVED}, so a nil
      #   test on the size is not reported, while the engine types the program as before.
      module RangeSize
        module_function

        # Records the mark on a `size` call whose `Range` receiver may not count, and answers nil.
        def mark_uncounted(context)
          return unless context.method_name == :size && context.call_node.is_a?(Prism::CallNode)

          receiver = context.receiver
          return unless receiver.is_a?(Type::Nominal) && receiver.class_name == "Range" && context.scope

          cause = cause_for(receiver.type_args, context)
          context.scope.record_optimistic_origin(context.call_node, cause) if cause
          nil
        end

        def cause_for(type_args, context)
          return OptimisticOrigin::DERIVED unless type_args.size == 1

          element = type_args.first
          members = element.is_a?(Type::Union) ? element.members : [element]
          members = members.reject { |member| nil_member?(member) }
          return if members.all? { |member| numeric?(member, context) }
          return OptimisticOrigin::IMPLICITLY_RETURNS_NIL if members.all? { |member| no_numeric?(member, context) }

          OptimisticOrigin::DERIVED
        end

        def nil_member?(member) = class_name_of(member) == "NilClass"

        # Whether `member` is known to be a `Numeric`.
        def numeric?(member, context)
          case member
          when Type::Difference, Type::Refined then numeric?(member.base, context)
          when Type::IntegerRange, Type::FloatRange then true
          else
            name = class_name_of(member)
            !name.nil? && numeric_class?(name, context)
          end
        end

        # Whether `member` is known to be no `Numeric`.
        def no_numeric?(member, context)
          case member
          when Type::Difference, Type::Refined then no_numeric?(member.base, context)
          else
            name = class_name_of(member)
            !name.nil? && outside_numeric?(name, context)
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

        # Whether the class `name` is `Numeric` or below it. A superclass the source writes is read before the
        # environment, which may hold only a stub for the name.
        def numeric_class?(name, context)
          environment = context.environment || context.scope.environment
          return false if environment.nil?

          written = context.scope.discovered_superclasses.key?(name)
          name = external_superclass(name, context.scope, environment) if written
          !name.nil? && %i[equal subclass].include?(environment.class_ordering(name, "Numeric"))
        end

        # Whether `name` is a known class that is neither `Numeric`, below it nor above it, read as {#numeric_class?}
        # reads it. A module is beside `Numeric`, so never known.
        def outside_numeric?(name, context)
          environment = context.environment || context.scope.environment
          return false if environment.nil? || context.scope.discovery.declared_module?(name)

          if environment.class_known?(name) && !context.scope.discovered_superclasses.key?(name)
            !environment.rbs_module?(name) && environment.class_ordering(name, "Numeric") == :disjoint
          else
            project_class_outside_numeric?(name, context.scope, environment)
          end
        end

        # The same question of a class the project's source declares: the first superclass outside the project
        # decides, and a chain that writes none ends at `Object`. A superclass the tables cannot read, or one the
        # environment does not know, leaves it unknown.
        def project_class_outside_numeric?(name, scope, environment)
          return false unless scope.declared_class?(name)

          chain = Scope::ResolutionChain.for(scope, name, :instance, :constants)
          return false if chain.truncated?

          chain.record(scope)
          external = chain.entries.find { |entry| entry.external? && entry.superclass_edge }
          return written_superclass_readable?(chain.level_classes.compact.last, scope) if external.nil?

          parent = environment_class(external, environment)
          !parent.nil? && %i[disjoint superclass].include?(environment.class_ordering(parent, "Numeric"))
        end

        # The first superclass outside the project of a class its source declares, or nil where the chain has none
        # the environment knows.
        def external_superclass(name, scope, environment)
          chain = Scope::ResolutionChain.for(scope, name, :instance, :constants)
          chain.record(scope)
          external = chain.entries.find { |entry| entry.external? && entry.superclass_edge }
          external && environment_class(external, environment)
        end

        def environment_class(entry, environment) = entry.candidates.find { |name| environment.class_known?(name) }

        def written_superclass_readable?(class_name, scope)
          !scope.discovered_superclasses.key?(class_name) || !scope.superclass_of(class_name).nil?
        end
      end
    end
  end
end
