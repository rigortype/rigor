# frozen_string_literal: true

module Rigor
  module Reflection
    # {DefinitionSites}' reads for a position in one file (#143 S3, issue #3563): what discovery filed the `def` or
    # the declaration at a source range under. A reader that starts from a cursor asks these, then asks the key's
    # sites. Like every read of the class they take the file's own bundle rows and its own parse, and nothing
    # project-wide.
    class DefinitionSites
      # What {#def_key} answers: the owner and name discovery filed a `def` under, and its `sides` (`:instance`,
      # `:singleton`, or both).
      DefKey = Data.define(:owner, :name, :sides)

      # Whether the fold read `path`, and `source` answers for it the bytes the fold read: the buffer of a file
      # that is not one of the project's is in no bundle, and no row here describes it.
      def reads?(path)
        bundle = @bundles[path]
        !bundle.nil? && !read(path, bundle).nil?
      end

      # What discovery recorded for the `def` whose source range is `[start, finish)` in `path`: its owner under
      # the fold's name, its name, and the sides it defines the method on. Both sides for a `def` that
      # `module_function` covers, by the row's kind or by a singleton-side handle of the file naming that same
      # `def`. Nil for a `def` the rows file under no owner or no side (a top-level `def`, a `def` in a block or in
      # another `def`, a `def` on another object's singleton), for a range that is no `def` row of the file, and
      # for a file the fold did not read as `source` answers it.
      def def_key(path, start, finish)
        bundle = @bundles[path]
        file = bundle && read(path, bundle)
        return nil if file.nil?

        node = file.def_at(start, finish)
        return nil if node.nil?

        _from, _to, name, kind, owner = range_rows(bundle).find { |from, to, *| from == start && to == finish }
        return nil if kind.nil? || owner.nil?

        copied = handle_table(bundle, :singleton).dig(owner, name)
        sides = kind == :both || (kind == :instance && copied && file.strict_def(copied).equal?(node))
        DefKey.new(owner: folded_name(owner), name: name, sides: sides ? SIDE_KINDS.keys : [kind].freeze)
      end

      # The fold's name for the class or module the node at `[start, finish)` in `path` declares (a `class` or
      # `module` header, or the constant write that creates one), or nil.
      def declared_name(path, start, finish)
        bundle = @bundles[path]
        file = bundle && read(path, bundle)
        return nil if file.nil?

        local, _node = file.headers.find do |_declared, node|
          node.location.start_offset == start && node.location.end_offset == finish
        end
        local && folded_name(local)
      end
    end
  end
end
