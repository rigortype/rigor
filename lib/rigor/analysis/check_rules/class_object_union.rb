# frozen_string_literal: true

require_relative "../../inference/method_dispatcher/param_overlap"
require_relative "../../scope/discovery_index"

module Rigor
  module Analysis
    module CheckRules
      # Issue #2851 — when `call.argument-type-mismatch` may report a union of class objects (`flag ? String :
      # Symbol`) that no overload of an all-`singleton(...)` parameter accepts. Every condition is part of one proof
      # that the call is refused whatever the argument is, and anything short of it is silent:
      #
      # - the argument itself writes the classes, where Ruby reads `Object`'s own constants
      #   ({ClassObjectFlow#object_constants}). A variable may have been tested, a method overridden, and a name in a
      #   class or module body may be an ancestor's constant;
      # - each class, and each class a parameter takes, is one Ruby defines before it loads a file, and the two are
      #   unrelated ({Inference::MethodDispatcher::ParamOverlap.apart?});
      # - the project binds none of those names, under any owner ({.project_binds?}).
      module ClassObjectUnion
        module_function

        # `classes` are the names of the union's class objects, `parameters` those of the overloads' `singleton(P)`
        # types, and `flow` the {ClassObjectFlow} of the argument's file.
        def refused?(argument, classes, parameters, flow, scope)
          loader = scope.environment&.rbs_loader
          return false if loader.nil? || flow.object_constants(argument)&.sort != classes.sort

          apart = classes.product(parameters).all? do |member, parameter|
            Inference::MethodDispatcher::ParamOverlap.apart?(member, parameter, loader)
          end
          apart && !project_binds?(classes | parameters, scope)
        end

        # Whether the project's source may bind a constant under a segment of one of `names`, whatever the owner: a
        # `class` or `module`, a constant write of any form, a `const_set`, `autoload` or `remove_const`, each filed by
        # its last segment ({Inference::ScopeIndexer::HookEscapes}). A call with a computed name, or one of those
        # method names written as a Symbol or a String (`method(:const_set)`), may bind any. A reopening counts, since
        # the marks do not tell `class String` in `module App` from one of Ruby's.
        def project_binds?(names, scope)
          index = Scope::DiscoveryIndex
          marks = scope.parameter_envelopes_of(index::ENVELOPE_HOOK_REACH_BUCKET)
          return true if marks.key?(index::ENVELOPE_WRITTEN_ANY_MARK) || marks.key?(index::ENVELOPE_DECLARED_ANY_MARK)

          names.flat_map { |name| name.split("::") }.uniq.any? do |segment|
            marks.key?(index.written_mark(segment)) || marks.key?(index.declared_mark(segment))
          end
        end

        private_class_method :project_binds?
      end
    end
  end
end
