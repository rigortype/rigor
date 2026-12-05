# frozen_string_literal: true

require_relative "../inference/global_write_census"

module Rigor
  module Analysis
    # ADR-46 slice 2 — the pure set-algebra core of the incremental step, kept side-effect-free and
    # Runner-independent so the soundness property it encodes is unit-testable without the analysis machinery.
    #
    # Given the files that changed since the baseline run and the baseline's `dependents` index
    # ({Runner#file_dependents}), the **affected closure** the body tier must re-analyse is the changed set
    # plus every file that read a declaration or method body from a changed file. Every other file is served
    # from the per-file diagnostic cache.
    #
    # The soundness invariant (the {Runner}-driven `--verify-incremental` gate and the spec assert it): for an
    # edit whose declaration-structure fingerprint is unchanged (a method-body edit — no symbol created,
    # destroyed, moved, or re-parented), the set of files whose diagnostics actually change is a SUBSET of
    # {affected}. A file outside the closure whose diagnostics changed would be served stale — a manufactured
    # false positive/negative, the failure mode this design exists to prevent. Structural edits (fingerprint
    # changed) are out of this tier's scope — they widen via the negative-dependency / full fallback path
    # (slice 3).
    module Incremental
      module_function

      # Inverts a per-consumer source map (`consumer → enumerable of source files it read from`) into the
      # `dependents` index (`source → Set of consumers that read from it`). The reverse edge the incremental
      # step walks. Returns a frozen hash of frozen Sets; a missing key reads as nil (the default proc is
      # dropped before freezing).
      def invert(sources_by_consumer)
        index = Hash.new { |hash, key| hash[key] = Set.new }
        sources_by_consumer.each do |consumer, sources|
          sources.each { |source| index[source] << consumer }
        end
        index.default_proc = nil
        index.each_value(&:freeze)
        index.freeze
      end

      # The closure the body tier re-analyses. `changed` is any Enumerable of paths; `dependents` maps a
      # source path to the Set of files that read from it (missing key → no dependents). Returns a frozen Set.
      def affected(changed, dependents)
        closure = changed.to_set
        changed.each { |file| closure.merge(dependents[file] || []) }
        closure.freeze
      end

      # ADR-46 slice 4 — inverts a per-consumer symbol-sources map (`consumer → { source_path →
      # Set<"ClassName#method"> }`) into the symbol-level dependents index: `[source_path, symbol] →
      # Set<consumer>`. Used by {affected_with_symbols} to limit fan-out to callers of symbols that actually
      # changed rather than all callers of the file.
      def invert_symbols(symbol_sources_by_consumer)
        index = Hash.new { |h, k| h[k] = Set.new }
        symbol_sources_by_consumer.each do |consumer, sources_by_file|
          sources_by_file.each do |source, symbols|
            symbols.each { |sym| index[[source, sym]] << consumer }
          end
        end
        index.default_proc = nil
        index.each_value(&:freeze)
        index.freeze
      end

      # ADR-46 slice 4 — given a set of changed file paths and two per-file symbol fingerprint maps (before
      # and after), returns the frozen Set of `[path, symbol]` pairs whose fingerprints differ (added,
      # removed, or body-changed).
      def changed_symbol_pairs(changed_files, fingerprints_before, fingerprints_after)
        pairs = Set.new
        changed_files.each do |path|
          before = fingerprints_before[path] || {}
          after  = fingerprints_after[path]  || {}
          (before.keys | after.keys).each do |sym|
            pairs << [path, sym] if before[sym] != after[sym]
          end
        end
        pairs.freeze
      end

      # ADR-46 slice 4 — the symbol-granularity affected closure.
      #
      # A consumer is included when:
      # (a) it is itself a changed file,
      # (b) it has an ancestry dep on a changed file (always re-checked — file-level), or
      # (c) it has a symbol dep on a `[file, symbol]` pair that changed.
      #
      # Consumers that only have symbol deps on a changed file, and none of their tracked symbols changed,
      # are NOT included — the slice 4 precision win.
      def affected_with_symbols(changed_files, changed_pairs, symbol_dependents, ancestry_dependents)
        closure = changed_files.to_set
        changed_files.each { |file| closure.merge(ancestry_dependents[file] || []) }
        changed_pairs.each { |pair| closure.merge(symbol_dependents[pair] || []) }
        closure.freeze
      end

      # ADR-46 slice 3 — the symbol keys (`"ClassName#method"`) that are present in a changed file's
      # after-fingerprints but were absent from its before-fingerprints: a symbol that *appeared* in this
      # edit. A symbol that merely moved between files still appears here for the destination file, but its
      # negative-dependents set is empty (nobody missed a name that already resolved elsewhere), so the
      # over-report costs nothing. Returns a frozen Set of symbol-key Strings.
      def appeared_symbols(changed_files, fingerprints_before, fingerprints_after)
        appeared = Set.new
        changed_files.each do |path|
          before = fingerprints_before[path] || {}
          after  = fingerprints_after[path]  || {}
          (after.keys - before.keys).each { |sym| appeared << sym }
        end
        appeared.freeze
      end

      # ADR-46 slice 3 — the qualified class/module names *declared* in a changed file's after-state that
      # were absent from its before-state: a class that appeared in this edit. (For an added file the
      # before-set is empty, so every class it declares appears.) A class that merely moved files still
      # appears here, but its negative-dependents are empty, so the over-report costs nothing. Returns a
      # frozen Set of qualified class-name Strings. `decls_before` / `decls_after` map a path to its Set of
      # declared class names.
      def appeared_classes(changed_files, decls_before, decls_after)
        appeared = Set.new
        changed_files.each do |path|
          before = decls_before[path] || Set.new
          after  = decls_after[path]  || Set.new
          appeared.merge(after - before)
        end
        appeared.freeze
      end

      # Issue #1459 — the method names some file in `paths` started or stopped defining in this edit, on any class or
      # side. A consumer whose answer asked whether the program defines a name anywhere
      # (`Inference::BlockCallTiming.project_defines_anywhere?`) recorded a `defines:<name>` edge whichever way it
      # answered. `paths` MUST include removed files, whose every name vanished. `before` / `after` map a path to the
      # Set of names it defines (`Inference::ScopeIndexer.defined_method_names`); a path absent from either side
      # defines nothing there.
      def changed_defined_names(paths, before, after)
        moved = Set.new
        paths.each { |path| moved.merge((before[path] || Set.new) ^ (after[path] || Set.new)) }
        moved.freeze
      end

      # Issue #2158 — the `global_census:` keys whose entries moved in this edit: one for every entry that appeared in
      # or vanished from a file's `global_write_census` ({Inference::GlobalWriteCensus.dependency_key}). `paths` MUST
      # include removed files, whose whole census vanished. `before` / `after` map a path to that file's census Set (nil
      # when it records nothing).
      def changed_global_census_keys(paths, before, after)
        moved = Set.new
        paths.each do |path|
          ((before[path] || Set.new) ^ (after[path] || Set.new)).each do |entry|
            moved << "global_census:#{Inference::GlobalWriteCensus.dependency_key(entry)}"
          end
        end
        moved.freeze
      end

      # The {Inference::ScopeIndexer.visibility_entries} entries that carry a leading marker before `class, slot`.
      MARKED_VISIBILITY_ENTRIES = %i[contested module_function].freeze

      # Issue #2134 — the `<class>#<method>` slots whose visibility entries or contests moved in this edit: one for
      # every entry that appeared in or vanished from a file's {Inference::ScopeIndexer.visibility_entries}, a
      # singleton slot's `[:singleton, name]` read as `name` (the wildcard slot as `*`), plus `*#<method>`, which the
      # "is the name private anywhere" readers record. That key fires for an entry of any visibility: the merge is
      # last-writer-wins, so dropping a `public :foo` can uncover another file's `private :foo`. `paths` MUST include
      # removed files. Issue #2161 — a `[:module_function, owner, name]` entry fires `<owner>#<name>` the same way.
      def changed_visibility_slots(paths, before, after)
        moved = Set.new
        paths.each do |path|
          ((before[path] || Set.new) ^ (after[path] || Set.new)).each do |entry|
            class_name, slot = MARKED_VISIBILITY_ENTRIES.include?(entry.first) ? entry.drop(1) : entry
            name = slot.is_a?(Array) ? slot.last : slot
            moved << "#{class_name}##{name}" << "*##{name}"
          end
        end
        moved.freeze
      end

      # Issue #1120 — the method names whose refinements moved in this edit. A consumer whose answer consulted the
      # refinement table recorded a `refinement:<method>` edge whichever way it answered, because the answer is a
      # function of the whole project's refinements of that name. `paths` MUST include removed files, whose whole
      # before-table vanished. `before` / `after` map a path to that file's `{refined class => {method =>
      # [modules]}}` table (nil when it refines nothing).
      #
      # Issue #1664 — every name a changed file refines, before or after the edit, not only the entries that
      # appeared or vanished: the typed refined arm answers with a refine body's inferred return, which an edit
      # inside the body changes while the table stays the same. A changed file's refinements are therefore all
      # re-checked, which over-reports an edit elsewhere in the file and costs only the consumers of its names.
      def changed_refinement_names(paths, before, after)
        moved = Set.new
        paths.each do |path|
          (refinement_entries(before[path]) | refinement_entries(after[path])).each do |(_refined, method_name, _)|
            moved << method_name
          end
        end
        moved.freeze
      end

      def refinement_entries(table)
        entries = Set.new
        table&.each do |refined, methods|
          methods.each do |method_name, modules|
            modules.each { |refining| entries << [refined, method_name, refining] }
          end
        end
        entries
      end

      # Issue #1820 — adds to `per_file` (`{path => Set}`) a frozen `[class, superclass as written]` pair in each file
      # that declares a class with a superclass, so {changed_class_declarations} reports a subclass edge appearing or
      # vanishing beside the class names.
      def add_superclass_edges(per_file, class_sources, superclasses)
        return per_file if superclasses.nil? || superclasses.empty?

        superclasses.each do |child, parent|
          edge = [child, parent.nil? ? "*" : parent.to_s].freeze
          (class_sources[child] || EMPTY_FILES).each { |file| per_file[file] << edge }
        end
        per_file
      end

      EMPTY_FILES = [].freeze
      private_constant :EMPTY_FILES

      # Issue #639 — the SYMMETRIC reading of {appeared_classes}: the names whose declaration in a file
      # appeared OR VANISHED. Appearance alone answered the miss side, which was the only side recording a
      # `class:` edge; a bare reference that RESOLVED now records one too, and what invalidates it is the
      # declaration going away. `paths` MUST therefore include REMOVED files — a removed file has no
      # after-state, so its whole before-set vanished — which is the same reason
      # {changed_constant_publications} diffs over `changed + removed`.
      def changed_class_declarations(paths, decls_before, decls_after)
        moved = Set.new
        paths.each do |path|
          before = decls_before[path] || Set.new
          after  = decls_after[path]  || Set.new
          moved.merge(after ^ before)
        end
        moved.freeze
      end

      # Issue #1833 — the `[class name, mark]` pairs that appeared in or vanished from the class marks of the files an
      # edit touched: a Symbol key of a `discovered_parameter_envelopes` bucket (the class-wide marks of
      # `Scope::DiscoveryIndex`) or a `[ENVELOPE_REMOVED_KIND, name]` entry. A file may mark a class it does not declare
      # (`x.singleton_class.prepend(Comparable)`, `o.extend(Helper)` in a method body), so neither the class-declaration
      # diff nor a reader's edge to the declaring files sees such a mark appear or vanish.
      #
      # `before` and `after` are lists of envelope tables (`{class name => bucket}`): the touched files' seed-bundle
      # tables before the edit, and the merged table of the re-parsed files after it. The diff is of their unions, which
      # moves whenever the project's union of marks moves (the untouched files contribute the same marks to both).
      # Returns a frozen Set of frozen `[class name, mark]` pairs.
      def changed_class_marks(before, after)
        (class_marks(before) ^ class_marks(after)).freeze
      end

      def class_marks(tables)
        marks = Set.new
        tables.each do |table|
          table&.each do |class_name, bucket|
            bucket.each_key { |key| marks << [class_name, key].freeze if class_mark?(key) }
          end
        end
        marks
      end

      def class_mark?(key)
        key.is_a?(Symbol) || (key.is_a?(Array) && ENTRY_MARK_KINDS.include?(key.first))
      end

      # Issue #2901 — a class-body macro call or computed definer can be filed on a class another file declares
      # (`X.class_eval { my_attr :a }`), so they diff as marks too. Issue #2998 — a singleton prepend diffs as one so a
      # new file that prepends to a class object's singleton fires the `mark:` edge a singleton chain search files.
      ENTRY_MARK_KINDS = [Scope::DiscoveryIndex::ENVELOPE_REMOVED_KIND, Scope::DiscoveryIndex::ENVELOPE_BODY_CALL_KIND,
                          Scope::DiscoveryIndex::ENVELOPE_COMPUTED_DEFINER_KIND,
                          Scope::DiscoveryIndex::ENVELOPE_HOOK_EXTEND_KIND,
                          Scope::DiscoveryIndex::ENVELOPE_SAME_CLASS_KIND,
                          Scope::DiscoveryIndex::ENVELOPE_SINGLETON_PREPEND_KIND,
                          Scope::DiscoveryIndex::ENVELOPE_CLASS_MIXED_VIA_KIND].freeze
      private_constant :ENTRY_MARK_KINDS

      # Issue #1661 — the names of the classes and modules whose unpositioned mixin edges
      # (`Scope::DiscoveryIndex#unpositioned_mixins`, `"*"` included) appeared or vanished in the files an edit
      # touched. A file can taint a module it does not otherwise change the chain of (`module Comparable;
      # include(*MODS); end`, `Comparable.include(x) if c`), and an external chain entry has no declaring file
      # for a reader's edge to name. `before` and `after` are lists of `{class => {side => [names]}}` tables,
      # diffed as unions like {changed_class_marks}. Returns a frozen Set of class names.
      def changed_unpositioned_owners(before, after)
        moved = unpositioned_edges(before) ^ unpositioned_edges(after)
        moved.to_set { |(owner, _side, _name)| owner }.freeze
      end

      def unpositioned_edges(tables)
        edges = Set.new
        tables.each do |table|
          table&.each do |owner, sides|
            sides.each { |side, names| names.each { |name| edges << [owner, side, name].freeze } }
          end
        end
        edges
      end

      # Issue #644 — the qualified constant names whose PUBLICATION could have moved in this edit: the names
      # whose per-file census descriptor differs between the before- and after-state of any file in `paths`.
      # The value-constant twin of {appeared_classes}, and deliberately NOT its analogue — a class either
      # exists or does not, whereas a constant's published answer is a function of the whole project's write
      # set for the name, so a *name* diff is the wrong question. All four ways the answer moves are a
      # descriptor change and none of them is an appearance:
      #
      # - the value edited (`[50]` -> `[7]`),
      # - the write becoming unpublishable or publishable again (`[50]` <-> `:unpublishable`),
      # - a SECOND declarer appearing, which drops the name to `Dynamic` (`{}` -> `{NAME => …}` in that file),
      # - a second declarer going away, which restores the precise answer.
      #
      # `paths` MUST therefore include removed files as well as changed and added ones; a removed file's
      # after-state is simply absent, so its whole before-census counts as changed. Returns a frozen Set of
      # qualified-name Strings. `before` / `after` map a path to `{name => descriptor}`.
      def changed_constant_publications(paths, before, after)
        moved = Set.new
        paths.each do |path|
          was = before[path] || {}
          now = after[path]  || {}
          # `eql?`, not `==`: `[1] == [1.0]` is TRUE, so `LIMIT = 1` becoming `LIMIT = 1.0` would move the
          # published type (`Constant[1]` -> `Constant[1.0]`) while this diff called it unchanged. The
          # declaration signature backstops that case today; the producer must not depend on it.
          (was.keys | now.keys).each { |name| moved << name unless was[name].eql?(now[name]) }
        end
        moved.freeze
      end

      # ADR-46 slice 3 — the consumers to re-check because a name they looked up and *missed* (a negative
      # dependency) now resolves. `keys` is the set of negative-dependency keys (`"toplevel:foo"` /
      # `"method:C#m"`) the appeared symbols would satisfy; `negative_dependents` maps each key to the Set of
      # consumers that recorded the miss. Returns a frozen Set of consumer paths.
      def negative_closure(keys, negative_dependents)
        closure = Set.new
        keys.each { |key| closure.merge(negative_dependents[key] || []) }
        closure.freeze
      end

      # The files whose per-file diagnostics differ between two runs. Each argument maps a path to its
      # diagnostic list; diagnostics are compared structurally via {Diagnostic#to_h} so identity / ordering
      # of the objects themselves does not matter. A file present in one run and absent (zero diagnostics) in
      # the other counts as changed.
      def changed_files(before_by_file, after_by_file)
        (before_by_file.keys | after_by_file.keys).each_with_object(Set.new) do |path, changed|
          before = (before_by_file[path] || []).map(&:to_h)
          after = (after_by_file[path] || []).map(&:to_h)
          changed << path unless before == after
        end.freeze
      end
    end
  end
end
