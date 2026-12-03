# frozen_string_literal: true

module Rigor
  class Environment
    # Issue #3541 (ADR-135 WD4) — what the receiver floor (`Inference::UnmodelledUse`) asks of a core class, kept per
    # loader in `@receiver_surface_cache` (declared as a memo field by {RbsLoader}, which includes this module):
    # which of its instance methods a signature outside Ruby's own wrote, and the names on its ancestry.
    #
    # Mixed into {RbsLoader}: it reads the loader's definitions and its attribution of a declaration to a file.
    module ReceiverSurface
      # True when the instance method `method_name` of `class_name` is one a signature outside Ruby's own wrote
      # whole: every declaration sits outside the `rbs` gem's `core/` and `stdlib/` trees
      # ({RbsLoader#declared_outside_core_stdlib?}) and outside Rigor's core overlay (`data/core_overlay/`), which
      # declares the methods of a Ruby version no rbs release has yet and is core by another route. A project, plugin,
      # gem or `rbs collection` signature answers true: it states what the method returns, never what it does to its
      # receiver, so nothing models the call. False for a method the class does not answer. The names are collected
      # once per loader and class, since the test reads every declaration's buffer name and a caller asks it per call.
      def instance_method_declared_outside_core?(class_name, method_name)
        receiver_surface(class_name).first.include?(method_name)
      end

      # {RbsLoader#ancestor_names_for} of `class_name`, the class itself included, kept per loader: the receiver floor
      # asks it per call on a literal-shaped local, and the uncached answer builds a new list each time.
      def instance_ancestor_names(class_name)
        receiver_surface(class_name).last
      end

      private

      # The two answers above for one class, kept together. An empty ancestor list is an unknown class or a build
      # that raised, and is asked again rather than kept. The floor's carriers (Array, Hash, String, Set) always
      # list themselves at least, so no spec reaches that path.
      def receiver_surface(class_name)
        kept = @receiver_surface_cache[class_name]
        return kept if kept

        surface = [build_outside_core_methods(class_name), ancestor_names_for(class_name)].freeze
        @receiver_surface_cache[class_name] = surface unless surface.last.empty?
        surface
      end

      def build_outside_core_methods(class_name)
        overlay_roots = self.class.core_overlay_sig_paths.map { |root| "#{root}/" }
        names = Set.new
        instance_definition(class_name)&.methods&.each do |name, method|
          names << name if declared_outside_core_stdlib?(method) && !core_overlay_method?(method, overlay_roots)
        end
        names.freeze
      end

      # Whether any declaration of `method_definition` sits in Rigor's core overlay.
      def core_overlay_method?(method_definition, overlay_roots)
        method_definition.defs.any? do |type_def|
          name = self.class.declaration_buffer_name(type_def.member)
          !name.nil? && overlay_roots.any? { |root| File.absolute_path(name).start_with?(root) }
        end
      end
    end
  end
end
