# frozen_string_literal: true

require_relative "../../type"
require_relative "../optimistic_origin"

module Rigor
  module Inference
    module MethodDispatcher
      # Issue #4315 — `Range#size` answers `nil` for a range that does not count, as a String or Date range, or
      # raises. {ShapeDispatch}'s size tier reads `non-negative-int` for every `Range`; where every member of the
      # element type but `nil` is known to be no `Numeric`, this marks the call {OptimisticOrigin}, so a nil test on
      # the size does not fold. The type stays. Every other element type gets no mark: an unknown one, `nil` alone
      # (an open end), and any member that is a `Numeric`, a class below it or a class or module above it.
      module RangeSize
        module_function

        # Records the mark on a `size` call whose `Range` receiver does not count, and answers nil.
        def mark_uncounted(context)
          return unless context.method_name == :size && context.call_node.is_a?(Prism::CallNode)

          receiver = context.receiver
          return unless receiver.is_a?(Type::Nominal) && receiver.class_name == "Range"
          return unless receiver.type_args.size == 1 && context.scope
          return unless uncounted?(receiver.type_args.first, context)

          context.scope.record_optimistic_origin(context.call_node, OptimisticOrigin::IMPLICITLY_RETURNS_NIL)
          nil
        end

        # Whether some member of `element` is not `nil`, and every such member is known to be no `Numeric`.
        def uncounted?(element, context)
          members = element.is_a?(Type::Union) ? element.members : [element]
          members = members.reject { |member| nil_member?(member) }
          !members.empty? && members.all? { |member| no_numeric?(member, context) }
        end

        def nil_member?(member) = class_name_of(member) == "NilClass"

        def no_numeric?(member, context)
          case member
          when Type::Union then uncounted?(member, context)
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

        # Whether `name` is a known class that is neither `Numeric`, below it nor above it. A superclass the source
        # writes is read before the environment, which may hold only a stub for the name.
        def outside_numeric?(name, context)
          environment = context.environment || context.scope.environment
          return false if environment.nil?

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
          return false unless scope.declared_class?(name) && !scope.discovery.declared_module?(name)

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
