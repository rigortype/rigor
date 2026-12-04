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

      DYNAMIC_CONSTANT_SPELLINGS = %w[const_set autoload].freeze
      private_constant :DYNAMIC_CONSTANT_SPELLINGS

      # Where a constant is read ({#lexical_place}): Ruby's `Module.nesting` there, innermost first, and whether
      # `self` is an instance of the innermost class (`:instance`) or the class object (`:singleton`).
      LexicalPlace = Data.define(:nesting, :side) do
        # `scope` as a constant read here sees it: this `Module.nesting`, and `self` as the innermost class's
        # instance or class object. The same two facts the typer's scope carries at the read.
        def over(scope)
          placed = scope.with_lexical_nesting(nesting)
          owner, = nesting
          return placed if owner.nil?

          combinator = Type::Combinator
          placed.with_self_type(side == :instance ? combinator.nominal_of(owner) : combinator.singleton_of(owner))
        end
      end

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

        # A row with no side has no owner either, and a top-level `def` has a side and no owner.
        _from, _to, name, kind, owner = range_rows(bundle).find { |from, to, *| from == start && to == finish }
        return nil if owner.nil?

        copied = handle_table(bundle, :singleton).dig(owner, name)
        sides = kind == :both || (kind == :instance && copied && file.strict_def(copied).equal?(node))
        DefKey.new(owner: folded_name(owner), name: name, sides: sides ? SIDE_KINDS.keys : [kind].freeze)
      end

      # The classes and modules the project declares whose last segment is `segment`, under the fold's names: the
      # top-level one and every nested one (`"X"`, `"A::X"`). A constant reference spelled `X` can name any of them.
      def classes_named(segment)
        suffix = "::#{segment}"
        declaring_classes { |folded| folded == segment || folded.end_with?(suffix) }
          .map { |_path, _bundle, local| folded_name(local) }.uniq
      end

      # Whether a call in `path` gives a constant named `segment` by a literal (`const_set(:X, …)`,
      # `autoload :X, …`) on any receiver: no row records which namespace it lands in. False for a file that is
      # not read.
      def dynamic_constant?(path, segment)
        bundle = @bundles[path]
        file = bundle && read(path, bundle)
        !file.nil? && file.dynamic_constant?(segment)
      end

      # Whether a call in a file that declares the class or module `owner` gives a constant named `segment` by a
      # literal `const_set` or `autoload`. A declaring file that is not read answers true: the call may be there.
      #
      # A file is parsed only where its bytes spell one of the two calls: a namespace is declared in hundreds of
      # files, and nearly none of them holds either. The bytes are still the ones the bundle's digest names.
      def dynamic_constant_of?(owner, segment)
        class_contributors(owner).any? do |path, bundle, _local|
          spelled = spells_dynamic_constant?(path, bundle)
          spelled.nil? || (spelled && read(path, bundle).dynamic_constant?(segment))
        end
      end

      # Whether the bytes of `path` spell `const_set` or `autoload` at all, once per reader; nil for a file whose
      # bytes are not the ones the bundle's digest names.
      def spells_dynamic_constant?(path, bundle)
        return @dynamic_sources[path] if @dynamic_sources.key?(path)

        bytes = bytes_of(path)
        fresh = !bytes.nil? && Digest::SHA256.hexdigest(bytes) == bundle[:digest]
        @dynamic_sources[path] = fresh ? DYNAMIC_CONSTANT_SPELLINGS.any? { |call| bytes.include?(call) } : nil
      end

      # The receiverless `def`s of `name` written as direct statements of a `class << expr` body for an `expr` the
      # rows cannot name (a local): the singleton methods of an object, which answer ahead of its class's.
      # `[sites, unread paths]`. A `def self.x` in a `Class.new` block has such a row too and is not one.
      def object_singleton_defs(name)
        name = name.to_sym
        sites = []
        unread = []
        @bundles.each do |path, bundle|
          rows = range_rows(bundle).select do |_from, _to, row_name, kind, owner|
            row_name == name && kind == :singleton && owner.nil?
          end
          next if rows.empty?

          file = read(path, bundle)
          next unread << path if file.nil?

          rows.each do |from, to, *|
            node = file.def_at(from, to)
            sites << def_site(file, node, :unattributed_def) if node && file.object_singleton_def?(node)
          end
        end
        [sites, unread]
      end

      # The lexical place of byte `offset` of `path`, from the declaration walk over the file: the nesting of the
      # innermost `class` / `module` body or `def` that holds it, and that body's `self`. Nil where the walk lost
      # the chain (below a header that renders no name), in a `def` on a receiver other than `self`, and for a
      # file that is not read. A `class << expr` body pushes nothing and is not told from the body around it.
      def lexical_place(path, offset)
        bundle = @bundles[path]
        file = bundle && read(path, bundle)
        return nil if file.nil?

        nesting, side = file.place_at(offset)
        nesting && side ? LexicalPlace.new(nesting: nesting, side: side) : nil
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
