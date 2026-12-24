# frozen_string_literal: true

require_relative "../reflection"
require_relative "definition_sites/file_read"

module Rigor
  module Reflection
    # ADR-119, amendment 2026-12-02 (A6–A8; #143 S2, issue #3562) — where a definition is written: a key to byte
    # ranges in its declaring files. It reads the fold view's per-file bundles and the declaring files' bytes, and
    # nothing project-wide: a position comes from one file's own rows and one parse of that file's bytes, tied to
    # the SHA-256 of those bytes.
    #
    # Not loaded with `Reflection`: it heads the declaration walk and the indexer, which the engine-free paths
    # (ADR-104) load `Reflection` without. A reader that wants sites requires this file.
    #
    # The rules, each failing closed:
    #
    # - **Strict read.** A `def` site is read by its handle row's node id and dropped unless the node's name,
    #   source fingerprint and lexical nesting equal the row's. The digest compared with the bundle's is computed
    #   from the bytes that were parsed.
    # - **Every `def` row.** A handle keeps a file's last `def` of a name; the range rows keep them all, so a
    #   key's `def` sites in a file are the handle's node and every row of that owner, name and side.
    # - **The member-reader condition.** Those sites are the file's whole site set only when the handle names a
    #   `def` of that name and the slot is neither possible nor contested ({KeySites} `status`).
    # - **The contributor rule.** Every file whose bundle records the key must yield a site, or the answer holds
    #   none.
    #
    # Member sites (`attr_*`, aliases, `define_method`, `Struct` / `Data` members) are not read here; a key that
    # needs one answers `:member_reader`.
    class DefinitionSites
      # One site. `range` and `selection` are `[start, finish]` byte offsets into the bytes whose SHA-256 is
      # `digest`: the whole definition and its name. `mechanism` is `:def`, `:block_def` (a `def` written in a
      # block, which a handle of the file attributes to the key), `:unattributed_def`, `:header`,
      # `:superclass_header` (a `class` header with a superclass clause) or `:constant_write`.
      Site = Data.define(:path, :digest, :range, :selection, :mechanism)

      # The sites of one key, and how far a reader may rely on them:
      #
      # - `:whole` — `sites` are every site of the key the bundles record.
      # - `:member_reader` — some contributing file may hold another definer of the key (an `attr_*`, a
      #   `define_method`, an alias, a `def` that may not run). `sites` are the `def`s read so far, never an answer
      #   on their own.
      # - `:unrecoverable` — a contributing file yields no site; `:moved` — a contributing file's bytes are not
      #   the ones the fold read; `:absent` — no bundle records the key. `sites` is empty for all three.
      KeySites = Data.define(:sites, :status) do
        def whole? = status == :whole
      end

      # A `def` written in an `included`, `prepended` or `class_methods` block of a concern, with the keys a
      # handle of its file attributes it to. It lands on an includer of the module, or on its `ClassMethods`.
      # `side` is the side of the includer it lands on: `:singleton` for a `def` of a `class_methods` block and for
      # a `def self.x` of an `included` or `prepended` one, else `:instance`.
      BlockDefinition = Data.define(:owners, :site, :side)

      # What the tree says of where one of {Ownerless}' `unattributed` sites lands.
      #
      # - `owner` — for a receiverless `def` written in another `def` of a class or module: that class, under the
      #   fold's name. It defines an instance method of that class when the outer `def` runs. Nil otherwise.
      # - `side` — for a `def` of a concern block that no handle names (an earlier `def` of a name the concern
      #   defines twice): the side of the includer it lands on. Nil otherwise.
      Placement = Data.define(:site, :owner, :side)

      # The `def`s of one name that the range rows of the project file under no owner:
      #
      # - `block_definitions` — those a concern block places ({BlockDefinition});
      # - `unattributed` — every other one, as sites: a `def` in a `class_eval` or DSL block, in another `def`, on
      #   a local's singleton. It may land on any class;
      # - `placements` — what the tree says of where an `unattributed` site lands ({Placement}), for the ones it
      #   says anything of; each site is in `unattributed` too;
      # - `member_rows` — whether some row of the name is no `def` (a literal `define_method` or `alias_method`
      #   name), which only the member reader can place;
      # - `unread` — the files holding such a row whose bytes are not the ones the fold read.
      Ownerless = Data.define(:block_definitions, :unattributed, :placements, :member_rows, :unread) do
        # Whether nothing but concern-block definitions stands: every other member can define the name anywhere.
        def placed? = unattributed.empty? && !member_rows && unread.empty?
      end

      TOP_LEVEL = Inference::ScopeIndexer::TOP_LEVEL_DEF_KEY
      SIDE_KINDS = { instance: %i[instance both].freeze, singleton: %i[singleton both].freeze }.freeze
      STATUSES = %i[moved unrecoverable member_reader whole].freeze
      EMPTY = [].freeze
      private_constant :TOP_LEVEL, :SIDE_KINDS, :STATUSES, :EMPTY

      # The reader over a fold ({Protection::DiscoverySeed::Fold}): its bundles and renames, and the discovery
      # index of its tables, so the rows and the slot certainty describe one project.
      def self.for_fold(fold, source: nil)
        new(bundles: fold.bundles, renames: fold.renames, source: source, discovery: fold.discovery)
      end

      # @param bundles — the fold's per-file bundles, keyed by the path the fold read each file under.
      # @param renames — the fold's compact-header renames, `{name a file's rows carry => name the fold keys}`.
      # @param discovery — the `Scope::DiscoveryIndex` of the same fold, asked whether a key's slot is possible
      #   or contested.
      # @param source — `source.call(path)` answers the bytes to read `path` as (an open buffer's, else the
      #   file's), or nil. Defaults to the file on disk.
      def initialize(bundles:, discovery:, renames: {}, source: nil)
        @bundles = bundles
        @discovery = discovery
        @renames = renames
        @source = source || ->(path) { File.read(path) }
        @files = {}
        @dynamic_sources = {}
        @ownerless = {}
      end

      # The `def` sites of `owner`'s method `name` on `side` (`:instance` or `:singleton`). A top-level `def` is
      # read under `"Object"`, instance side.
      def method_sites(owner, name, side)
        name = name.to_sym
        results = method_contributors(owner.to_s, name, side).map do |path, bundle, local|
          file_method_sites(path, bundle, local, name, side)
        end
        key_sites(results)
      end

      # The owners, under the fold's names, that some file records the method `name` for on `side`: a row of its
      # existence table for the side, or a handle. A top-level `def` has none.
      def method_owners(name, side)
        name = name.to_sym
        owners = @bundles.each_value.flat_map do |bundle|
          rows = bundle[:methods] || {}
          handles = handle_table(bundle, side)
          (rows.keys | handles.keys).select do |local|
            handles.dig(local, name) || SIDE_KINDS.fetch(side).include?(rows.dig(local, name))
          end
        end
        (owners.uniq - [TOP_LEVEL]).map { |local| folded_name(local) }.uniq
      end

      # #4180 — `[local, name, side]` of every method `bundle` records, under the file's own names: its existence
      # table's and its handles'.
      def method_records(bundle)
        SIDE_KINDS.flat_map do |side, kinds|
          existing = (bundle[:methods] || {}).flat_map do |local, names|
            names.filter_map { |name, kind| [local, name, side] if kinds.include?(kind) }
          end
          held = handle_table(bundle, side).flat_map { |local, names| names.keys.map { |name| [local, name, side] } }
          existing | held
        end
      end
      private :method_records

      # #4178 — every class and module some file declares, under the fold's names: the names {#header_sites} reads.
      def declared_names = declaring_classes { true }.map { |_path, _bundle, local| folded_name(local) }.uniq

      # #4178 — every constant some file writes (`NAME = …`, `||=`, a multiple assignment, an alias), under the name
      # the write spells with its lexical prefix, whatever it holds. A compact header the fold re-anchored moves the
      # names written under it, as it moves a class (#4192).
      def written_constant_names
        names = @bundles.values.flat_map { |bundle| (bundle[:constant_writes] || {}).keys }
        names.uniq.reject { |name| name.start_with?(Inference::ScopeIndexer::DYNAMIC_TARGET_PREFIX) }
             .map { |name| folded_name(name) }.uniq
      end

      # The headers that declare the class or module `name`, and the constant writes that create it.
      def header_sites(name)
        results = class_contributors(name.to_s).map do |path, bundle, local|
          file = read(path, bundle)
          next [EMPTY, :moved] if file.nil?

          sites = file.headers.filter_map { |declared, node| header_site(file, node) if declared == local }
          sites.empty? ? [EMPTY, :unrecoverable] : [sites, :whole]
        end
        key_sites(results)
      end

      # ADR-119 A7 — whether the project module `name` is concern-shaped: every body that declares it holds only
      # constant writes of inert values, nested declarations, `extend ActiveSupport::Concern` and `included` /
      # `prepended` / `class_methods` blocks, and some body holds the `extend`. False for any other statement, for
      # a declaring file that cannot be read as the fold read it, for a name declared by a constant write, and for
      # a name no bundle declares.
      def concern_shaped?(name)
        bodies = class_contributors(name.to_s).flat_map do |path, bundle, local|
          file = read(path, bundle)
          return false if file.nil?

          headers = file.headers.filter_map { |declared, node| [file, node] if declared == local }
          return false if headers.empty? || headers.any? { |_file, node| !node.respond_to?(:constant_path) }

          headers
        end
        bodies.all? { |file, header| file.concern_statements?(header) } &&
          bodies.any? { |file, header| file.concern_extend_in?(header) }
      end

      # The `def`s of `name` no range row files under an owner, in every file ({Ownerless}).
      def ownerless(name) = (@ownerless[name.to_sym] ||= read_ownerless(name.to_sym))

      # The keys of `class_name`'s chains that a concern block defines for `name`: the owners of
      # {Ownerless}' `block_definitions` that are an entry of the class's instance or singleton chain, wherever the
      # entry sits. Such a `def` lands on the includer, so it answers ahead of a hit the chain lists first; a reader
      # that lists adds the ones `Reflection.method_definers` does not name as targets.
      #
      # Both chains are read whichever side is asked about: a `def` in `included do` lands on the includer's
      # instance side and a `def self.x` there on its singleton, whichever table the handle files it under. An
      # external entry the project declares is read under every name it may resolve to. Where either chain is cut
      # at its budget the module may sit past the cut, so every block definition of the name stands.
      def block_definers(class_name, name, scope:)
        owners = ownerless(name).block_definitions.flat_map(&:owners).uniq
        return EMPTY if owners.empty?

        chains = SIDE_KINDS.keys.map { |side| Scope::ResolutionChain.for(scope, class_name.to_s, side, :methods) }
        return owners.freeze if chains.any?(&:truncated?)

        on_chain = chains.flat_map(&:entries).flat_map do |entry|
          entry.external? ? [entry.declared_name(scope), *entry.candidates] : [entry.name]
        end
        owners.select { |id| on_chain.include?(id.owner) }.freeze
      end

      private

      def key_sites(results)
        return KeySites.new(sites: EMPTY, status: :absent) if results.empty?

        status = STATUSES.find { |each| results.any? { |_sites, found| found == each } }
        return KeySites.new(sites: EMPTY, status: status) if %i[moved unrecoverable].include?(status)

        sites = results.flat_map(&:first).uniq.sort_by { |site| [site.path, site.range.first] }
        KeySites.new(sites: sites.freeze, status: status)
      end

      # `[path, bundle, the owner's name in that file's rows]` for each file that records the key: a row of its
      # existence table for the side, or a handle. The contributors are every one of them, so a file that records
      # the key by an `attr_*` alone is not passed over.
      def method_contributors(owner, name, side)
        @bundles.flat_map do |path, bundle|
          locals = local_names(owner, bundle[:methods], handle_table(bundle, side))
          locals << TOP_LEVEL if owner == "Object" && side == :instance
          locals.filter_map do |local|
            kind = bundle[:methods]&.dig(local, name)
            handle = handle_table(bundle, side).dig(local, name)
            [path, bundle, local] if handle || SIDE_KINDS.fetch(side).include?(kind)
          end
        end
      end

      def class_contributors(name) = declaring_classes { |folded| folded == name }

      # `[path, bundle, the class's name in that file's rows]` for each class or module a file declares whose
      # name, as the fold keys it, the block accepts.
      def declaring_classes
        @bundles.flat_map do |path, bundle|
          (bundle[:classes]&.keys || EMPTY).filter_map { |local| [path, bundle, local] if yield(folded_name(local)) }
        end
      end

      # The names in `tables` (class-keyed Hashes of one bundle) that the fold keys as `name`.
      def local_names(name, *tables)
        keys = tables.compact.flat_map(&:keys).uniq
        return keys.include?(name) ? [name] : [] if @renames.empty?

        keys.select { |key| folded_name(key) == name }
      end

      # A file's name for a class as the fold keys it: a compact header the fold re-anchored moves, with every
      # name nested under it.
      def folded_name(local)
        renamed = @renames[local]
        return renamed if renamed

        @renames.each do |recorded, reanchored|
          return "#{reanchored}#{local[recorded.length..]}" if local.start_with?("#{recorded}::")
        end
        local
      end

      def file_method_sites(path, bundle, local, name, side)
        file = read(path, bundle)
        return [EMPTY, :moved] if file.nil?

        row = handle_table(bundle, side).dig(local, name)
        # No handle: an `attr_*` or a `define_method` records the key. A handle of another name: an alias took
        # the key, and the `def` rows of the name are not what it answers.
        return [EMPTY, :member_reader] if row.nil? || row[1] != name.to_s

        handle_node = file.strict_def(row)
        return [EMPTY, :unrecoverable] if handle_node.nil?

        uncertain = @discovery.uncertain_def_slot?(folded_name(local), name, side) ||
                    member_definer?(file, bundle, local, name)
        def_sites(file, bundle, handle_node, owned_rows(bundle, local, name, side), uncertain)
      end

      # One file's def-handle rows for a side, `{owner => {name => [node_id, name, fingerprint, nesting]}}`. The
      # two reads are spelled out so the admission census counts them: {#method_contributors} reads them for
      # existence, {#file_method_sites} for the node's identity with the slot's certainty asked beside it
      # (`uncertain_def_slot?`), and {#handle_owners} for identity alone, since its answer is a block definition,
      # which every reader already treats as a possible definer.
      def handle_table(bundle, side)
        (side == :singleton ? bundle[:singleton_def_nodes] : bundle[:def_nodes]) || {}
      end

      # Whether another definer of the key stands in the file that leaves the def slot certain, because the `def`
      # is written after it: an `attr_*` of the name in a body of the owner (or anywhere the reader cannot place),
      # or a `Struct` / `Data` member of the owner. The `def` is what Ruby calls; the member's site is still one of
      # the key's, and only the member reader reads it.
      def member_definer?(file, bundle, local, name)
        base = name.to_s.delete_suffix("=").to_sym
        return true if file.attr_declared?(local, base)

        struct = bundle[:struct_member_layouts]&.dig(local, :members) || EMPTY
        data = bundle[:data_member_layouts]&.[](local) || EMPTY
        struct.include?(base) || data.include?(base)
      end

      # `[sites, status]` of one file for a key whose handle read strictly: the `def` of each row, and the
      # handle's own where no row covers it. A row of the key that is no `def` is a named `module_function :name`,
      # which copies the `def` in effect: a definer only the member reader places. So is a handle whose `def` no
      # row of the key covers.
      def def_sites(file, bundle, handle_node, rows, uncertain)
        nodes = rows.filter_map { |start, finish| file.def_at(start, finish) }
        sites = nodes.map { |node| def_site(file, node, :def) }
        rowed = nodes.any? { |node| node.equal?(handle_node) }
        sites << handle_site(file, bundle, handle_node) unless rowed
        [sites, rowed && nodes.size == rows.size && !uncertain ? :whole : :member_reader]
      end

      # The site of a handle's `def` that no row of the key covers: written in a block, where its range row has no
      # side, or the `def` a named `module_function` copies to the other side.
      def handle_site(file, bundle, node)
        range = [node.location.start_offset, node.location.end_offset]
        blocked = range_rows(bundle).any? { |start, finish, _name, kind, _owner| kind.nil? && [start, finish] == range }
        def_site(file, node, blocked ? :block_def : :def)
      end

      # The range rows `[start, finish]` of the file's `def`s of the key. A top-level `def` has a side and no
      # owner; a row with no side is no owner's.
      def owned_rows(bundle, local, name, side)
        owner = local == TOP_LEVEL ? nil : local
        kinds = SIDE_KINDS.fetch(side)
        range_rows(bundle).filter_map do |start, finish, row_name, kind, row_owner|
          [start, finish] if row_name == name && row_owner == owner && kinds.include?(kind)
        end
      end

      def range_rows(bundle) = (bundle[:deferred_ranges] || {}).each_value.flat_map(&:itself)

      # The keys a handle of the file attributes `node` to, as {SymbolId}s under the fold's names. Each handle is
      # read strictly.
      def handle_owners(file, bundle, node, name)
        SIDE_KINDS.keys.flat_map do |side|
          handle_table(bundle, side).filter_map do |local, rows|
            row = rows[name]
            next unless row && row[0] == node.node_id && file.strict_def(row).equal?(node)

            SymbolId.new(owner: folded_name(local), name: name, side: side)
          end
        end.freeze
      end

      # The file as the fold read it, once per reader; nil when its bytes are not the bundle's.
      def read(path, bundle)
        return @files[path] if @files.key?(path)

        @files[path] = FileRead.load(path, bundle[:digest], bytes_of(path))
      end

      def bytes_of(path)
        @source.call(path)
      rescue SystemCallError
        nil
      end

      def def_site(file, node, mechanism)
        site(file, node.location, node.name_loc, mechanism)
      end

      def header_site(file, node)
        unless node.respond_to?(:constant_path)
          name = node.respond_to?(:name_loc) ? node.name_loc : node.target.location
          return site(file, node.location, name, :constant_write)
        end

        mechanism = node.is_a?(Prism::ClassNode) && node.superclass ? :superclass_header : :header
        site(file, node.location, node.constant_path.location, mechanism)
      end

      def site(file, range, selection, mechanism)
        Site.new(path: file.path, digest: file.digest,
                 range: [range.start_offset, range.end_offset].freeze,
                 selection: [selection.start_offset, selection.end_offset].freeze, mechanism: mechanism)
      end
    end
  end
end

require_relative "definition_sites/buffer_keys"
require_relative "definition_sites/ownerless_rows"
require_relative "definition_sites/declaration_rows"
