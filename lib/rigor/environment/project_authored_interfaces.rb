# frozen_string_literal: true

require "rbs"

require_relative "rbs_loader"

module Rigor
  class Environment
    # Issue #3597 — whether an RBS interface is the project's own: every declaration of it is written in a file
    # under the user's configured `signature_paths:` or synthesized from the project's source (an inline `#:`
    # buffer). An interface core, stdlib, a gem, an rbs-collection directory or a plugin declares answers false.
    # It is the question `RbsLoader#project_authored_entry?` asks of a class, asked of one interface at a time
    # through the loader's public readers, so it needs no memo and no line in the loader (ADR-116 C3).
    module ProjectAuthoredInterfaces
      module_function

      # @param loader [RbsLoader]
      # @param interface_name [#to_s] with or without the leading `::`
      def include?(loader, interface_name)
        entry = loader.interface_definition(interface_name.to_s)&.entry
        return false if entry.nil?

        buffers = RbsLoader.entry_declarations(entry).map { |decl| RbsLoader.declaration_buffer_name(decl) }
        return false if buffers.empty? || buffers.any?(&:nil?)

        roots = project_roots(loader)
        buffers.all? { |name| virtual?(loader, name) || under_any?(roots, File.absolute_path(name)) }
      end

      def project_roots(loader)
        loader.project_signature_paths.map { |path| "#{File.expand_path(path.to_s)}/" }
      end

      def virtual?(loader, buffer_name)
        loader.virtual_rbs.any? { |name, _content| name == buffer_name }
      end

      def under_any?(roots, path)
        roots.any? { |root| path.start_with?(root) }
      end
    end
  end
end
