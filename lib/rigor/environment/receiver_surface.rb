# frozen_string_literal: true

module Rigor
  class Environment
    # Issue #3541 (ADR-135 WD4) — what the receiver floor (`Inference::UnmodelledUse`) asks of a core class, kept per
    # loader in `@receiver_surface_cache` (declared as a memo field by {RbsLoader}, which includes this module):
    # which of its instance methods the project's own signatures wrote, and the names on its ancestry.
    #
    # Mixed into {RbsLoader}: it reads the loader's project signature paths, its synthesized RBS and its definitions.
    module ReceiverSurface
      # Issue #3541 (ADR-135 WD4) — true when the instance method `method_name` of `class_name` is one the project's
      # own signatures wrote whole: every declaration sits in a file under the user's `signature_paths:` or in RBS
      # synthesized from the project's source. A method a bundled overlay, a plugin, a gem or an `rbs collection`
      # signature declares is a library's own and answers false, as does one the class does not answer. The names
      # are collected once per loader and class, since the test reads every declaration's buffer name and a caller
      # asks it per call.
      def instance_method_declared_by_project_signature?(class_name, method_name)
        receiver_surface(class_name).first.include?(method_name)
      end

      # Issue #3541 — {#ancestor_names_for} of `class_name`, the class itself included, kept per loader: the receiver
      # floor asks it per call on a literal-shaped local, and the uncached answer builds a new list each time.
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

        surface = [build_project_signature_methods(class_name), ancestor_names_for(class_name)].freeze
        @receiver_surface_cache[class_name] = surface unless surface.last.empty?
        surface
      end

      def build_project_signature_methods(class_name)
        project_files = self.class.project_sig_files(@project_signature_paths)
        virtual_names = @virtual_rbs.to_set(&:first)
        definition = instance_definition(class_name)
        names = Set.new
        return names.freeze if definition.nil? || (project_files.empty? && virtual_names.empty?)

        definition.methods.each do |name, method|
          names << name if project_authored_method?(method, virtual_names, project_files)
        end
        names.freeze
      end

      def project_authored_method?(method_definition, virtual_names, project_files)
        type_defs = method_definition.defs
        !type_defs.empty? && type_defs.all? do |type_def|
          name = self.class.declaration_buffer_name(type_def.member)
          !name.nil? && (virtual_names.include?(name) || project_files.include?(File.absolute_path(name)))
        end
      end
    end
  end
end
