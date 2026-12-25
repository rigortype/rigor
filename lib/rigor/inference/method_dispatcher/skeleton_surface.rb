# frozen_string_literal: true

require_relative "../dynamic_origin"
require_relative "../../environment/skeleton_classes"

module Rigor
  module Inference
    module MethodDispatcher
      # Issue #4310 — the skeleton-class tier: a call no tier above could answer on a class whose RBS is a skeleton
      # ({Rigor::Environment::SkeletonClasses}) answers `Dynamic[top]`, for the instance and the class object alike.
      # It sits below every real resolution tier, so what the skeleton does declare, and what the project's source or
      # a plugin says, answers first.
      module SkeletonSurface
        module_function

        def try_dispatch(context)
          receiver_type = context.receiver
          return nil unless receiver_type.is_a?(Type::Nominal) || receiver_type.is_a?(Type::Singleton)

          class_name = receiver_type.class_name
          return nil unless Rigor::Environment::SkeletonClasses.include?(class_name)
          return nil unless context.environment&.rbs_loader&.class_known?(class_name)
          return nil if project_declares?(context, receiver_type)

          DynamicOrigin.untyped(DynamicOrigin::EXTERNAL_GEM_WITHOUT_RBS, scope: context.scope, node: context.call_node)
        end

        # Whether the project's own source defines the name the call asks for, on the class or a module it takes in. The
        # call ladder re-types that `def` behind the dispatcher, so this tier declines and leaves it the answer.
        def project_declares?(context, receiver_type)
          scope = context.scope
          return false if scope.nil?

          class_name = receiver_type.class_name
          method_name = context.method_name
          return !scope.singleton_def_for(class_name, method_name).nil? if receiver_type.is_a?(Type::Singleton)

          scope.discovered_method?(class_name, method_name, :instance) ||
            !scope.user_def_through_ancestors(class_name, method_name).first.nil?
        end
        private_class_method :project_declares?
      end
    end
  end
end
