# frozen_string_literal: true

require "rbs"

require_relative "rbs_loader"

module Rigor
  class Environment
    # Issue #3597 — whether an RBS interface (or, issue #4209, a method) is the project's own: every declaration of it
    # is synthesized from the project's source (an inline `#:` / `@rbs!` buffer) or written in a file the loader reads
    # from one of the user's configured `signature_paths:`. An interface core, stdlib, a gem, an rbs-collection
    # directory or a plugin declares answers false. It is the question `RbsLoader#project_authored_entry?` asks of a
    # class, asked of one interface at a time through the loader's public readers, so it needs no memo and no line in
    # the loader (ADR-116 C3).
    #
    # A file is one the loader reads from a signature path when `Dir.glob("<path>/**/*.rbs")` lists it
    # (`RbsLoader.project_sig_files`), which no path through a dot-directory does: with `signature_paths: [.]` the
    # `.gem_rbs_collection/` tree is under the root and is not the project's. {PATTERN} is matched against the path
    # below the root, by the same rules. A file under an rbs-collection directory is a library's wherever the directory
    # is: a directory the loader reads as a library path (a bundled gem's `sig/` too), and anything under the lockfile's
    # install `path:` (`Environment#rbs_collection_root`), which also holds the gems the lockfile does not name.
    module ProjectAuthoredInterfaces
      PATTERN = "**/*.rbs"

      module_function

      # `interface_name` is read through `to_s`, with or without the leading `::`.
      def include?(environment, interface_name)
        loader = environment.rbs_loader
        entry = loader&.interface_definition(interface_name.to_s)&.entry
        !entry.nil? && declarations?(environment, RbsLoader.entry_declarations(entry))
      end

      # Issue #4209 — the same question of a method: whether every overload of `method_def` is written by the
      # project. A project `| ...` overload on a library method leaves the library's overloads in it, so it answers
      # false.
      def declares_method?(environment, method_def)
        declarations?(environment, method_def.defs.map(&:member))
      end

      def declarations?(environment, declarations)
        loader = environment.rbs_loader
        return false if loader.nil?

        buffers = declarations.map { |decl| RbsLoader.declaration_buffer_name(decl) }
        return false if buffers.empty? || buffers.any?(&:nil?)

        roots = directories(loader.project_signature_paths)
        libraries = directories(loader.library_signature_paths + [environment.rbs_collection_root].compact)
        buffers.all? do |name|
          virtual?(loader, name) || project_file?(File.absolute_path(name), roots, libraries)
        end
      end

      def directories(paths)
        paths.map { |path| "#{File.expand_path(path.to_s)}/" }
      end

      def virtual?(loader, buffer_name)
        loader.virtual_rbs.any? { |name, _content| name == buffer_name }
      end

      def project_file?(path, roots, libraries)
        return false if libraries.any? { |directory| path.start_with?(directory) }

        roots.any? do |root|
          path.start_with?(root) && File.fnmatch?(PATTERN, path.delete_prefix(root), File::FNM_PATHNAME)
        end
      end
    end
  end
end
