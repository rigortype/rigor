# frozen_string_literal: true

require "digest"
require "json"
require_relative "../value_semantics"
require_relative "file_digest"
require_relative "../rooted_glob"

module Rigor
  module Cache
    # Cache invalidation descriptor — the typed-slot schema fixed by
    # [`docs/design/20260505-cache-slice-taxonomy.md`](../../../docs/design/20260505-cache-slice-taxonomy.md).
    # Value object, fully immutable after construction. Filesystem reads happen only in the `FileEntry.stat`,
    # `FileEntry.kind` and `GlobEntry.compute` builders and in {#fresh?}. The storage layer
    # ([`Rigor::Cache::Store`](store.rb), v0.0.8 slice 2) consumes descriptors but does not extend them.
    #
    # The descriptor has six slots (`files`, `gems`, `plugins`, `configs`, `dependencies`, `globs`); every slot is
    # an array of typed entries; an empty array means "no dependency in this slot". Composition unions by key per
    # slot; conflicts on the comparison fields raise {Conflict}.
    #
    # See ADR-2 § "Registration, Configuration, and Caching" for the design rationale and ADR-6 for the storage
    # backend decisions that consume this schema.
    class Descriptor
      # Bumped on incompatible schema changes. The storage layer mixes this into the cache key, so a bump
      # implicitly invalidates every cached value. v2 added the `dependencies` slot for ADR-10 per-gem-version
      # cache slice invalidation. v3: `RbsLoader.build_env_for` now synthesizes `module`s for namespaces a
      # project's `signature_paths:` RBS references but never declares, so the marshalled RBS env cached by an
      # older Rigor (which would leave those signatures inert) MUST be rebuilt for the synthesis to take effect.
      # v4: ADR-60 WD3 added the `globs` slot ({GlobEntry}) for the record-and-validate plugin-producer cache;
      # the new slot changes `#to_canonical_hash` (and is Marshal-dumped inside `fetch_or_validate` entry
      # pairs), so entries written by an older Rigor must read as misses.
      # v5: ADR-87 WD1/WD2 changed the dependency-side freshness format — {FileEntry} gains the `:stat`
      # comparator (a packed `digest + size + mtime_ns + ctime_ns + inode + recording_instant` tuple) and
      # {GlobEntry}'s aggregate signature is now a SHA-256 over per-file STAT tuples rather than per-file
      # content digests. Old entries must read as misses so the first writable run rebuilds them in the new
      # format for a clean one-shot migration (the #57 marker discipline: the bump clears the root and
      # reclaims the unreadable bytes).
      # v6: #237 — `append_stub_declarations` now emits the declaration KIND each referenced-type stub needs
      # (`interface` / `type` / `module` / `class`) and validates each declaration on its own, so a project
      # whose RBS dangles an interface or type-alias reference gets stubs where an older Rigor discarded the
      # whole batch and cached an env in which those signatures are inert. Same reasoning as v3: the
      # marshalled env is the cached value, so it MUST be rebuilt for the fix to take effect.
      # v7: #526 — the def-index seed bundles gain the `:extends` table (`extend M` / `extend self` /
      # bare `module_function`), which `finalize_def_index` folds into the singleton-side method tables. A
      # pre-7 bundle would silently contribute no extends for an unchanged file, so cached bundles must
      # read as misses once and rebuild carrying the slot.
      # v8: #577 / ADR-45 WD1 — a plugin {Plugin::IoBoundary} read that finds its path MISSING now records
      # an absence row ({FileEntry.absent}: `:exists` / `"false"`) into the run-result and plugin-producer
      # dependency descriptors, so a file that appears after a run which probed for it (a `db/schema.rb`
      # added to a schema-less project) invalidates the warm entry. A pre-8 entry carries no absence rows
      # and would validate fresh across exactly that edit, so cached entries must read as misses once and
      # rebuild carrying the rows.
      # v9: #979 — the run-result dependency descriptor now carries a names-only {GlobEntry} directory
      # listing per RBS signature root, so a `.rbs` file APPEARING under one (a `sig/roles.rbs` declaring the
      # interface a `conforms-to` names) invalidates the warm entry. A pre-9 entry carries no signature-root
      # row and would validate fresh across exactly that edit — the #577 reasoning, one slot over — so cached
      # entries must read as misses once and rebuild carrying the rows.
      # v10: #1123 — the def-index seed bundles gain the `:prepends` table, the instance-ancestor-ORDER half
      # of the `include` table (`prepend M`, and `Recv.prepend(M)`), which `Scope#user_def_through_ancestors`
      # searches ahead of a class's own `def`s. A pre-10 bundle would silently contribute no prepends for an
      # unchanged file, so that file's consumers would keep answering with the pre-fix MRO — cached bundles
      # must read as misses once and rebuild carrying the slot.
      # v11: #1558 — a plugin producer served from its own cache now replays its entry's dependency rows into
      # the plugin's IoBoundary, so the run-result entry and the entry of any producer computed after it carry
      # the served value's inputs. A pre-11 entry written while a producer hit lacks those rows and would
      # validate fresh across exactly the edit they exist to catch. A checkout's source digest already moved
      # every such key, and a release clears the root through `Store::PAYLOAD_ABI_VERSION`; the bump closes
      # the remaining window, a same-`VERSION` build installed as `gems/rigortype-<VERSION>`, which
      # {EngineSource} treats as version-pinned (#285) and so keys on the version alone.
      # v12: the def-index seed bundles gain the `:unpositioned_mixins` table, the mixin edges whose order is
      # not a fact, which an ancestor-order reader declines on. A pre-12 bundle would silently contribute no
      # such edge for an unchanged file, so cached bundles must read as misses once and rebuild carrying it.
      # v13/v14: #1587 — the prepend table keeps every statement (a repeated `prepend` is no longer collapsed at
      # the freeze) and a module written to both the include and the prepend table, or a repeated `extend`, is
      # named unpositioned. A pre-14 bundle would hold the collapsed prepend list and miss the taint for an
      # unchanged file, so cached bundles must read as misses once and rebuild.
      # v15: #1592 — an `extend` (or a `class << self` include) written inside a block the walk used to skip is
      # now recorded and named unpositioned. A pre-15 bundle would hold neither for an unchanged file.
      # v16: ADR-119 WD1 — the def-index seed bundles gain the `:siblings` Hash (the `possible_*` / `contested_*`
      # halves of the discovery pairs). A pre-16 bundle would contribute no sibling for an unchanged file, so cached
      # bundles must read as misses once and rebuild carrying it.
      # v17: ADR-119 WD3 — the def-contribution producers fill the siblings (a conditional `def`'s name possible, its
      # def-node slot and envelope contested). A pre-17 bundle carries the empty siblings of the walk before them, so
      # an unchanged file would fold as "no possible fact" where a cold walk records one.
      # v18: ADR-119 WD3 — the visibility walk fills `contested_discovered_method_visibilities`; a pre-18 bundle
      # carries it empty, so an unchanged file's conditional visibility would fold as certain.
      # v19: #1555 / #1962 — the run-result dependency descriptor now carries a `:kind` row per analysis root,
      # `pre_eval:` entry and project signature root (configured, or the auto-detected `sig`), so one that
      # appears, vanishes or changes kind invalidates the warm entry. A
      # pre-19 entry carries none of them and would validate fresh across exactly those edits, so cached
      # entries must read as misses once and rebuild carrying the rows.
      # v20: #1977 — the `--incremental` run-result slot records a `:kind` row, not an existence row, per analysis
      # root, `pre_eval:` entry and project signature root. A pre-20 slot's existence row validates fresh across a
      # directory replaced by a file of the same name, so it must read as a miss once and rebuild.
      # v21: #1984 — the visibility walk records each class's singleton slots (`[:singleton, name]`) in the seed
      # bundles' `method_visibilities`. A pre-21 bundle carries none for an unchanged file, so cached bundles must read
      # as misses once and rebuild carrying them.
      # v22: #3567 — an `include`, `prepend` or `extend` outside a method body on a receiver that is no constant and no
      # lexical `self` (`obj.extend(M)`, `[K].each { |k| k.prepend(M) }`) now marks `M` object-extended, and one whose
      # argument names no constant marks `?`. A pre-22 bundle carries neither for an unchanged file.
      # v23: ADR-137 slice S1, issue #3774 — the def-index seed bundles gain `:surface_writes`, each file's
      # surface-write rows. A pre-23 bundle carries none for an unchanged file, so cached bundles must read as misses
      # once and rebuild carrying them.
      # v24: #2851 — the `<hook-reach>` bucket of the def-index seed bundles gains a `<declared:K>` mark per `class`,
      # `module` and literal `autoload` or `remove_const`. A pre-24 bundle carries none for an unchanged file, whose
      # binding of a core name would then go unseen.
      SCHEMA_VERSION = 24

      # Per-slot entry value objects. Constructors validate enums / required fields and freeze the resulting
      # struct so no caller can mutate after the entry is in a Descriptor.

      class FileEntry
        include Rigor::ValueSemantics

        # `:stat` (ADR-87 WD1) is the stat-then-digest comparator for the validation-only dependency
        # descriptor; its `value` packs the content digest PLUS a `(size, mtime_ns, ctime_ns, inode)` stat
        # tuple and the run's recording instant, so validation can skip the SHA-256 when the stat is unmoved.
        # It MUST NOT be placed in a descriptor used as a cache KEY (its value carries machine-local,
        # per-run-nondeterministic stat data); {RbsDescriptor.build}'s env-cache `files` therefore stay
        # `:digest`, while the {Runner} run-dependency descriptor and plugin {IoBoundary} reads use `:stat`.
        VALID_COMPARATORS = %i[digest stat mtime kind exists].freeze

        # The two `:exists` values — `File.exist?`'s answer rendered with `to_s`, which is what
        # {Descriptor#file_entry_fresh?} compares the live answer against.
        PRESENT = "true"
        ABSENT = "false"

        attr_reader :path, :comparator, :value

        value_fields :path, :comparator, :value

        def initialize(path:, comparator:, value:)
          unless VALID_COMPARATORS.include?(comparator)
            raise ArgumentError,
                  "FileEntry comparator must be one of #{VALID_COMPARATORS.inspect}, got #{comparator.inspect}"
          end

          @path = path.to_s.dup.freeze
          @comparator = comparator
          @value = value.to_s.dup.freeze
          freeze
        end

        # ADR-87 WD1 — builds a `:stat` entry, packing the supplied content `digest` with the file's live stat
        # tuple. Falls back to a plain `:digest` entry when the file cannot be stat-ed (a race between the
        # digest and the stat), so the resulting entry is always valid to re-validate.
        def self.stat(path:, digest:)
          packed = FileDigest.pack_stat(path, digest)
          return new(path: path, comparator: :digest, value: digest) if packed.nil?

          new(path: path, comparator: :stat, value: packed)
        end

        # A `:stat` row whose recording instant is no later than `limit_ns`: any file whose recorded mtime is at or
        # after `limit_ns` is then racy, and validation re-hashes it instead of trusting its stat tuple. Any other
        # row, and one whose instant is already earlier, is returned as is.
        def with_recording_instant_at_most(limit_ns)
          return self unless comparator == :stat

          parts = value.split
          return self unless parts.size == 6 && Integer(parts[5], 10) > limit_ns

          parts[5] = limit_ns.to_s
          self.class.new(path: path, comparator: comparator, value: parts.join(" "))
        rescue ArgumentError
          self
        end

        # ADR-45 WD1 (#577) — the absence row: fresh while `path` does not exist, stale the moment anything
        # (a file, a directory, a symlink) comes into existence there. {Plugin::IoBoundary#read_file}
        # records one when a read fails because the path is missing, so a value computed on "X is absent"
        # invalidates when X appears. Validation is a single `File.exist?` — no stat tuple, no digest,
        # nothing that can move on an unchanged tree — so an absence row never costs a warm run its hit.
        def self.absent(path:)
          new(path: path, comparator: :exists, value: ABSENT)
        end

        # ADR-45 WD1b (#613) — {.absent}'s positive twin: fresh while `path` exists, stale once it is gone.
        # {Plugin::IoBoundary#file?} / `#directory?` record one when an existence probe found what it asked
        # for and the plugin never read the bytes (a discovery root it globbed, a config file whose mere
        # presence switched a mode). It is the weakest file row — a rewrite in place leaves it fresh — so it
        # is only ever the row for a dependency that really is on existence alone; a read records the `:stat`
        # row over it.
        def self.present(path:)
          new(path: path, comparator: :exists, value: PRESENT)
        end

        # The four `:kind` values, in the order {Analysis::Runner}'s path expansion asks: a directory, a regular
        # file, something else that exists (a FIFO, a socket), nothing (a missing path or a dangling symlink).
        # Each predicate follows symlinks, as the expansion's do.
        KIND_DIRECTORY = "directory"
        KIND_FILE = "file"
        KIND_OTHER = "other"
        KIND_ABSENT = "absent"

        # #1962 — the kind row: fresh while `path` is still the same kind of thing, stale once it appears,
        # vanishes, or a directory and a file trade places. It is the row for an analysis root, whose
        # diagnostics (`no such file or directory`, `not a Ruby file`) answer to exactly that and to nothing
        # else about the path, and for a `pre_eval:` entry and a signature root: an existence row would read a
        # directory replaced by a file of the same name as fresh (ADR-45 WD1b's bound), and what the path holds
        # has rows of its own (the analysed-file set the key carries, a signature root's `.rbs` rows).
        def self.kind(path:)
          new(path: path, comparator: :kind, value: kind_of(path))
        end

        def self.kind_of(path)
          if File.directory?(path) then KIND_DIRECTORY
          elsif File.file?(path) then KIND_FILE
          elsif File.exist?(path) then KIND_OTHER
          else KIND_ABSENT
          end
        end

        # @return whether this row records the path as absent (see {.absent}).
        def absent?
          comparator == :exists && value == ABSENT
        end

        def to_h
          { "path" => path, "comparator" => comparator.to_s, "value" => value }
        end
      end

      class GemEntry
        include Rigor::ValueSemantics

        attr_reader :name, :requirement, :locked

        value_fields :name, :requirement, :locked

        def initialize(name:, requirement:, locked: nil)
          @name = name.to_s.dup.freeze
          @requirement = requirement.to_s.dup.freeze
          @locked = locked.nil? ? nil : locked.to_s.dup.freeze
          freeze
        end

        def to_h
          { "name" => name, "requirement" => requirement, "locked" => locked }
        end
      end

      class PluginEntry
        include Rigor::ValueSemantics

        attr_reader :id, :version, :config_hash

        value_fields :id, :version, :config_hash

        def initialize(id:, version:, config_hash: nil)
          @id = id.to_s.dup.freeze
          @version = version.to_s.dup.freeze
          @config_hash = config_hash.nil? ? nil : config_hash.to_s.dup.freeze
          freeze
        end

        def to_h
          { "id" => id, "version" => version, "config_hash" => config_hash }
        end
      end

      class ConfigEntry
        include Rigor::ValueSemantics

        attr_reader :key, :value_hash

        value_fields :key, :value_hash

        def initialize(key:, value_hash:)
          @key = key.to_s.dup.freeze
          @value_hash = value_hash.to_s.dup.freeze
          freeze
        end

        def to_h
          { "key" => key, "value_hash" => value_hash }
        end
      end

      # Per-(gem, version, mode) row carrying the cache slice boundary for ADR-10 dependency-source inference.
      # A `bundle update` that bumps a listed gem's pinned version produces a different `gem_version` here and
      # therefore a fresh cache key — invalidating exactly that gem's slice without disturbing other gems'
      # slices or the project's own cache.
      #
      # `mode` mirrors the [Configuration::Dependencies::VALID_MODES](../configuration/dependencies.rb) enum
      # (`:disabled` / `:when_missing` / `:full`); a mode change for the same gem also forces invalidation
      # because the inferred shapes depend on whether RBS overrides the walk.
      class DependencyEntry
        include Rigor::ValueSemantics

        VALID_MODES = %i[disabled when_missing full].freeze

        attr_reader :gem_name, :gem_version, :mode

        value_fields :gem_name, :gem_version, :mode

        def initialize(gem_name:, gem_version:, mode:)
          unless VALID_MODES.include?(mode)
            raise ArgumentError,
                  "DependencyEntry mode must be one of #{VALID_MODES.inspect}, got #{mode.inspect}"
          end

          @gem_name = gem_name.to_s.dup.freeze
          @gem_version = gem_version.to_s.dup.freeze
          @mode = mode
          freeze
        end

        def to_h
          { "gem_name" => gem_name, "gem_version" => gem_version, "mode" => mode.to_s }
        end
      end

      # ADR-60 WD3 / ADR-87 WD2 — one glob's-worth of watched files, covering content change, addition, AND
      # removal in a single aggregate `value`. Pre-ADR-87 the value was a SHA-256 over sorted
      # `"<path>\0<content-sha256>\n"` rows — sound but it re-READ + re-hashed every file's CONTENT on every
      # validation (the ~40 MB gitlab plugin-prepass tax). ADR-87 WD2 keeps the identical one-hash shape (small
      # to Marshal, deterministic, composition-safe) but hashes STAT TUPLES instead of content: the value is a
      # SHA-256 over sorted `"<path>\0<size>\0<mtime_ns>\0<ctime_ns>\0<inode>\n"` rows. {.fresh?} re-globs +
      # re-stats and compares — reading ZERO file-content bytes on an unchanged tree — while any content edit
      # (which moves mtime + ctime) still moves the signature. `RIGOR_STRICT_VALIDATION` / `cache.validation:
      # digest` restores the content-hash signature for a filesystem whose stat cannot be trusted. A single
      # aggregate hash is the right granularity here: a watched dependency is all-or-nothing (one changed file
      # invalidates the producer's cache regardless), so per-file partial re-hashing bought nothing but a heavy
      # per-file table to Marshal. The trade vs the old content signature is that a bare `touch` (moved stat,
      # identical content) now invalidates the glob — rare, and only forces the same recompute the old form
      # paid on EVERY run.
      class GlobEntry
        include Rigor::ValueSemantics

        ROW_SEPARATOR = "\n"
        FIELD_SEPARATOR = "\0"
        private_constant :ROW_SEPARATOR, :FIELD_SEPARATOR

        # `:stat` is the ADR-87 WD2 signature above — it answers "did anything under this glob change",
        # appearance and edit alike. `:names` (#979) answers only "did the SET of matching paths change":
        # its rows are the sorted relative names, so a file whose bytes are unchanged never moves the
        # signature however its stat tuple moved. A row exists to catch appearance/disappearance only —
        # edits to the files it lists are already carried by their own `:stat` {FileEntry} rows — and a
        # names row must therefore survive what those rows survive. A `:stat` glob over a signature tree
        # would not: ADR-87 WD1 lets a `:stat` file row fall back to its recorded content digest when the
        # tuple moves, so a `git checkout`, a `bundle install` or a CI cache restored over a fresh checkout
        # keeps the file rows fresh while it would move every glob signature, turning every such run into a
        # full re-analysis. `:names` also reads no stat at all, so it costs a `Dir.glob` and nothing else.
        #
        # `:kinds` (#1959) is `:names` plus each match's `File.lstat` file type: the set moves it, and so does a
        # path that keeps its name and changes kind (a file `gen` replaced by a directory `gen/`, a symlinked
        # directory replaced by a real one). It reads one `lstat` per match and no content, so a `touch` or an
        # edit leaves it fresh.
        VALID_MODES = %i[stat names kinds].freeze

        attr_reader :root, :pattern, :value

        value_fields :root, :pattern, :mode, :value

        def initialize(root:, pattern:, value:, mode: :stat)
          raise ArgumentError, "GlobEntry mode must be one of #{VALID_MODES.inspect}, got #{mode.inspect}" \
            unless VALID_MODES.include?(mode)

          @root = root.to_s.dup.freeze
          @pattern = pattern.to_s.dup.freeze
          @mode = mode
          @value = value.to_s.dup.freeze
          freeze
        end

        # Defaulted rather than an `attr_reader` because an entry Marshal-loaded from a store written before
        # the field existed carries no `@mode` ivar; every such entry was recorded under the stat signature.
        def mode
          @mode || :stat
        end

        # Builds the entry for the glob's CURRENT filesystem state.
        def self.compute(root:, pattern:, mode: :stat)
          new(root: root, pattern: pattern, mode: mode,
              value: signature_for(root: root, pattern: pattern, mode: mode))
        end

        # The aggregate signature the entry's `value` carries: SHA-256 over the sorted per-file rows. In the
        # default (`:stat`) mode a row is the file's `(path, size, mtime_ns, ctime_ns, inode)` tuple — NO
        # content read; in strict mode a row is `(path, content-sha256)`, restoring the pre-ADR-87 authority.
        # In `:names` mode a row is the path alone, stat-free, so only the matching SET moves the signature; in
        # `:kinds` mode it is the path and its kind (a symlink's followed kind, {#followed_symlink_kind}).
        # Per-file stat failures (a file vanishing between the glob and the stat) drop the row — same race
        # posture as {Descriptor#file_entry_fresh?}. `Dir.glob` returns sorted entries by default so the row
        # order — and therefore the signature — is stable.
        def self.signature_for(root:, pattern:, mode: :stat)
          paths = RootedGlob.glob(root, pattern)
          return Digest::SHA256.hexdigest(paths.map { |path| "#{path}#{ROW_SEPARATOR}" }.join) if mode == :names
          return kinds_signature(paths) if mode == :kinds

          strict = FileDigest.strict_validation?
          rows = paths.filter_map do |path|
            st = File.stat(path)
            next nil unless st.file?

            if strict
              "#{path}#{FIELD_SEPARATOR}#{FileDigest.hexdigest(path)}#{ROW_SEPARATOR}"
            else
              "#{path}#{FIELD_SEPARATOR}#{st.size}#{FIELD_SEPARATOR}#{FileDigest.ns_of(st.mtime)}" \
                "#{FIELD_SEPARATOR}#{FileDigest.ns_of(st.ctime)}#{FIELD_SEPARATOR}#{st.ino}#{ROW_SEPARATOR}"
            end
          rescue StandardError
            nil
          end
          Digest::SHA256.hexdigest(rows.join)
        end

        # #1959 — what `path` itself is, a symlink not followed: `:file`, `:directory`, `:symlink` or `:other`, and
        # `:absent` for a path that vanished between the glob and the `lstat`.
        def self.lstat_kind(path)
          case File.lstat(path).ftype
          when "file" then :file
          when "directory" then :directory
          when "link" then :symlink
          else :other
          end
        rescue SystemCallError
          :absent
        end

        def self.kinds_signature(paths)
          rows = paths.map do |path|
            kind = lstat_kind(path)
            # Issue #3481 (round 2) — a symlink row must move when its target flips between
            # a directory and anything else (coverage gates on the followed `directory?`):
            # record the followed kind for a link, dangling included.
            kind = followed_symlink_kind(path) if kind == :symlink
            "#{path}#{FIELD_SEPARATOR}#{kind}#{ROW_SEPARATOR}"
          end
          Digest::SHA256.hexdigest(rows.join)
        end
        private_class_method :kinds_signature

        # What a symlink at `path` resolves to: `:symlink_directory`, `:symlink_file`,
        # `:symlink_other`, or `:symlink_dangling` when the target is gone.
        def self.followed_symlink_kind(path)
          case File.stat(path).ftype
          when "directory" then :symlink_directory
          when "file" then :symlink_file
          else :symlink_other
          end
        rescue SystemCallError
          :symlink_dangling
        end
        private_class_method :followed_symlink_kind

        # ADR-87 WD2 — fresh iff re-globbing + re-stat-ing reproduces the recorded signature. Zero file-content
        # bytes are read in the default mode, no stat at all in `:names`, and one `lstat` per match in `:kinds`
        # (plus one followed `stat` per symlink).
        # Any failure reads as stale (recompute), never a crash. A stored signature recorded under the opposite
        # validation mode simply mismatches and recomputes.
        def self.fresh?(entry)
          signature_for(root: entry.root, pattern: entry.pattern, mode: entry.mode) == entry.value
        rescue StandardError
          false
        end

        # Composition key — {.compose} unions per (root, pattern, mode) slot; two contributions for the same
        # slot must agree on the value or {Conflict} is raised. Within one run the same glob stat-reads
        # identically, so contributions never conflict. The mode is part of the key because the two signatures
        # over one (root, pattern) are different questions, not rival answers to the same one.
        def slot_key
          "#{root}\0#{pattern}\0#{mode}"
        end

        def to_h
          h = { "root" => root, "pattern" => pattern, "value" => value }
          # Omitted in the default mode so a descriptor carrying only stat globs keeps its pre-#979 canonical
          # bytes: this FIELD moves no producer's key. (Every key still moved once with SCHEMA_VERSION 9,
          # which the storage layer mixes in; that is the #979 migration, not the mode.)
          h["mode"] = mode.to_s unless mode == :stat
          h
        end
      end

      # Raised when {.compose} encounters incompatible entries under the same key (file digest mismatch,
      # gem-locked disagreement, …). Callers handle the exception by invalidating the cache slice rather than
      # choosing one contribution silently.
      class Conflict < StandardError; end

      attr_reader :files, :gems, :plugins, :configs, :dependencies, :globs

      def initialize(files: [], gems: [], plugins: [], configs: [], dependencies: [], globs: [])
        @files = files.dup.freeze
        @gems = gems.dup.freeze
        @plugins = plugins.dup.freeze
        @configs = configs.dup.freeze
        @dependencies = dependencies.dup.freeze
        @globs = globs.dup.freeze
        freeze
      end

      # ADR-45 — re-validates this descriptor's recorded {FileEntry}s against the current filesystem. Used by
      # the record-and-validate run-result cache: a value cached alongside its dependency descriptor is fresh
      # iff every recorded file still matches. Only `files` and `globs` are checked — non-file inputs (config / gems /
      # version) belong in the cache *key*, not the validated dependency set — so a descriptor carrying any
      # non-file slot is never considered fresh (it was built wrong for this use). ADR-60 WD3 adds `globs`
      # alongside `files` as a re-validatable slot: a {GlobEntry} is fresh when re-globbing
      # reproduces its recorded value. ADR-45 WD1 (#577): an absence row ({FileEntry.absent}) is fresh
      # while its path is still missing — the negative half of the dependency set.
      def fresh?
        return false unless gems.empty? && plugins.empty? && configs.empty? && dependencies.empty?

        files.all? { |entry| file_entry_fresh?(entry) } &&
          globs.all? { |entry| glob_entry_fresh?(entry) }
      end

      # File-comparator strictness ordering. `:stat` is strictest (it carries the content digest AND a stat
      # tuple, so it validates content-authoritatively while short-circuiting on an unmoved stat); `:digest` is
      # deterministic across machines; `:mtime` is cheaper but local; `:kind` answers what the path is and
      # `:exists` only whether it is there, the weakest signal. Ranking `:stat` and `:digest` apart guarantees a
      # path contributed under both never raises a value {Conflict} (their `value` strings differ by
      # construction) — the stricter one wins and its value is used.
      COMPARATOR_STRICTNESS = { stat: 4, digest: 3, mtime: 2, kind: 1, exists: 0 }.freeze
      private_constant :COMPARATOR_STRICTNESS

      # Composes any number of descriptors into a single descriptor whose slots are the union of the inputs'
      # slots. Conflicts raise {Conflict}; idempotent contributions (same key, same value) collapse to a
      # single entry.
      def self.compose(*descriptors)
        return new if descriptors.empty?

        files = compose_files(descriptors.flat_map(&:files))
        gems = compose_by_key(descriptors.flat_map(&:gems), :name)
        plugins = compose_by_key(descriptors.flat_map(&:plugins), :id)
        configs = compose_by_key(descriptors.flat_map(&:configs), :key)
        dependencies = compose_by_key(descriptors.flat_map(&:dependencies), :gem_name)
        globs = compose_by_key(descriptors.flat_map(&:globs), :slot_key)
        new(files: files, gems: gems, plugins: plugins, configs: configs,
            dependencies: dependencies, globs: globs)
      end

      # @param params — inputs the producer was called with
      # @return hex SHA-256 cache key for the value
      def cache_key_for(producer_id:, params: {})
        payload = {
          "schema_version" => SCHEMA_VERSION,
          "producer_id" => producer_id.to_s,
          "params" => self.class.canonicalize_value(params),
          "descriptor" => to_canonical_hash
        }
        Digest::SHA256.hexdigest(JSON.generate(payload))
      end

      # Canonical UTF-8 JSON serialisation. Slots appear in lexicographic order; entries are sorted by their
      # key field so two equivalent descriptors produce identical bytes.
      def to_canonical_bytes
        JSON.generate(to_canonical_hash).b
      end

      def to_canonical_hash
        {
          "configs" => sort_entries(configs, "key").map(&:to_h),
          "dependencies" => sort_entries(dependencies, "gem_name").map(&:to_h),
          "files" => sort_entries(files, "path").map(&:to_h),
          "gems" => sort_entries(gems, "name").map(&:to_h),
          "globs" => globs.sort_by { |e| [e.root, e.pattern, e.mode.to_s] }.map(&:to_h),
          "plugins" => sort_entries(plugins, "id").map(&:to_h)
        }
      end

      def ==(other)
        other.is_a?(Descriptor) &&
          to_canonical_bytes == other.to_canonical_bytes
      end
      alias eql? ==

      def hash
        to_canonical_bytes.hash
      end

      class << self
        # Recursively coerces a Ruby value into a JSON-canonical structure: hash keys are stringified and
        # sorted; arrays preserve order; symbols stringify; everything else is JSON-renderable.
        def canonicalize_value(value)
          case value
          when Hash
            value.to_a.map { |k, v| [k.to_s, canonicalize_value(v)] }.sort_by(&:first).to_h
          when Array
            value.map { |v| canonicalize_value(v) }
          when Symbol
            value.to_s
          else
            value
          end
        end
      end

      private

      def file_entry_fresh?(entry)
        case entry.comparator
        when :digest
          # `FileDigest` serves a per-run memo when a run is active (validation digests overlap the
          # dependency descriptor's), and falls back to a direct digest otherwise — same value either way.
          File.file?(entry.path) && FileDigest.hexdigest(entry.path) == entry.value
        when :stat
          # ADR-87 WD1 — stat-then-digest: stat first, re-hash only when the tuple moved (or the racy window
          # fires, or strict mode forces it). A stat failure raises and the outer rescue reads it as stale.
          FileDigest.stat_fresh?(entry.path, entry.value)
        when :mtime
          File.exist?(entry.path) && File.mtime(entry.path).to_i.to_s == entry.value
        when :kind
          FileEntry.kind_of(entry.path) == entry.value
        when :exists
          File.exist?(entry.path).to_s == entry.value
        else
          false
        end
      rescue StandardError
        false
      end

      # ADR-60 WD3 / ADR-87 WD2 — recomputes the entry's signature over the live tree and compares it. Any
      # failure reads as stale (recompute), never a crash.
      def glob_entry_fresh?(entry)
        GlobEntry.fresh?(entry)
      end

      def sort_entries(entries, key)
        entries.sort_by { |e| e.to_h.fetch(key).to_s }
      end

      def self.compose_by_key(entries, key)
        grouped = entries.group_by { |e| e.public_send(key) }
        grouped.map do |_k, group|
          unique = group.uniq
          if unique.size == 1
            unique.first
          else
            raise Conflict,
                  "cache descriptor conflict on #{key}=#{group.first.public_send(key).inspect}: " \
                  "got #{unique.size} incompatible entries"
          end
        end
      end
      private_class_method :compose_by_key

      def self.compose_files(entries)
        grouped = entries.group_by(&:path)
        grouped.map do |path, group|
          merge_file_group(path, group)
        end
      end
      private_class_method :compose_files

      def self.merge_file_group(path, group)
        strictest_rank = group.map { |e| COMPARATOR_STRICTNESS.fetch(e.comparator) }.max
        strictest = group.select { |e| COMPARATOR_STRICTNESS.fetch(e.comparator) == strictest_rank }
        values = strictest.map(&:value).uniq
        unless values.size == 1
          raise Conflict,
                "cache descriptor conflict on file=#{path.inspect}: " \
                "got #{values.size} disagreeing values under the stricter comparator"
        end

        strictest.first
      end
      private_class_method :merge_file_group
    end
  end
end
