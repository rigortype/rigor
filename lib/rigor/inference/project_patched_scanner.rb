# frozen_string_literal: true

require "prism"

require_relative "../typing_state"
require_relative "project_patched_methods"
require_relative "project_patched_definedness_guard"
require_relative "project_patched_visibility"
require_relative "project_patched_mixins"
require_relative "../analysis/dependency_source_inference/return_type_heuristic"
require_relative "../analysis/parse_error_filter"
require_relative "../source/alias_names"
require_relative "../source/constant_path"
require_relative "../source/node_children"

module Rigor
  module Inference
    # ADR-17 slice 2 — pre-pass scanner. Walks every file the user listed under `pre_eval:` and
    # harvests every `def` / `def self.` declaration inside a class / module body into a
    # {ProjectPatchedMethods} registry the dispatcher consults below the plugin tier, together with every
    # `alias new old` / `alias_method :new, :old` there (issue #1702, read through {Source::AliasNames}).
    #
    # The walker is intentionally a strict subset of {Rigor::Inference::ScopeIndexer}'s machinery: it
    # only needs `class C; def m; end; end` shape recognition, not full inference. Parse errors degrade
    # to a fail-soft `:warning` `pre-eval.parse-error` diagnostic accumulated alongside the registry;
    # per ADR-17 § "Failure modes" a parse failure in a pre-eval file MUST NOT abort the rest of the run.
    module ProjectPatchedScanner # rubocop:disable Metrics/ModuleLength
      # Frozen scan outcome carrying the populated registry and the per-file warnings the runner emits
      # at run start.
      class Result < Data.define(:registry, :diagnostics)
        def initialize(registry:, diagnostics: [])
          super(
            registry: registry,
            diagnostics: diagnostics.freeze
          )
        end
      end

      # An alias the walk met, before {resolve_aliases} knows whether its old name is one the patch files define.
      PendingAlias = Data.define(:class_name, :new_name, :old_name, :kind, :source_path, :source_line)
      private_constant :PendingAlias

      # A `def` written under a definedness guard (`def foo ... unless method_defined?(:foo)`): a polyfill that runs
      # only when nothing bound the name before it, so it never replaces an earlier binding.
      GuardedDef = Data.define(:entry) do
        def source_path = entry.source_path
      end
      private_constant :GuardedDef

      # A `module_function` singleton copy a `def`-form produced (`module_function def x`, or a `def` under a
      # bare `module_function`): `entry` is the copy to bind and `def_entry` the instance entry it was copied
      # from, so {resolve_aliases} records which def the singleton binding answers — a later named
      # `module_function :x` keeps the copy only while that def is proved unchanged (issue #3056).
      SingletonCopy = Data.define(:entry, :def_entry) do
        def source_path = entry.source_path
      end
      private_constant :SingletonCopy

      # A statement the walk does not read that may rebind a method: any call other than a visibility call, a
      # literal-named `alias_method`, or a receiverless `include` / `extend`, plus an `alias` with a computed
      # name and an `undef`. `define_method(:x)`, `class_eval "def x"`, `send(:define_method, ...)` and
      # `attr_reader :x` all make Ruby's next `module_function :x` copy a fresh public body, so after one
      # {resolve_aliases} no longer assumes a copy is unchanged (issue #3056).
      Unread = Data.define(:source_path)
      private_constant :Unread

      # The receiverless calls the walk reads as not rebinding a method of the body's own class.
      MIXIN_CALLS = %i[include extend].freeze
      private_constant :MIXIN_CALLS

      # ADR-129 WD1 — the two per-file inputs of the walk, each a Frame {.walk_file} installs for the file's walk and
      # restores on the way out: the `def`s on the undefined side of a definedness guard, and each `def`'s visibility.
      # Both are frozen once built and read only by {.walk_node}'s callees.
      #
      # G1′: the walk is a Prism traversal that never types, so no `type_of` runs while either is installed.
      GUARDED_DEFS = TypingState.frame(:patched_scanner_guarded_defs, reason: "installed per scanned file's walk",
                                                                      typing_unreachable: true)
      DEF_VISIBILITIES = TypingState.frame(:patched_scanner_def_visibilities, reason: "installed per scanned file",
                                                                              typing_unreachable: true)
      private_constant :GUARDED_DEFS, :DEF_VISIBILITIES

      module_function

      # @param paths — absolute paths to the pre-eval files. The runner has already
      #   validated that each path exists (slice-1 `pre-eval.file-not-found` `:error` covers missing
      #   entries); the scanner does NOT re-check existence.
      # @param buffer — editor-mode buffer binding. When set, the
      #   scanner reads the buffer's physical bytes if a pre-eval entry matches the logical path, so
      #   users editing a monkey-patch file see the in-flight version in their analysis.
      # @return the populated registry plus any per-file warnings.
      def scan(paths, buffer: nil, target_ruby: nil)
        collected = []
        diagnostics = []
        census = Set.new
        paths.each { |path| scan_file(path, collected, diagnostics, buffer, census, target_ruby) }
        pending_mixins, collected = collected.partition { |item| item.is_a?(Mixins::Pending) }
        overrides = {}
        singleton_copies = Set.new
        entries = resolve_aliases(collected, overrides, singleton_copies)
        diagnostics.concat(duplicate_declaration_diagnostics(entries))
        Result.new(
          registry: ProjectPatchedMethods.new(entries: entries, write_census: census.freeze, overrides: overrides,
                                              mixins: Mixins.resolve(pending_mixins, entries),
                                              singleton_copies: singleton_copies),
          diagnostics: diagnostics
        )
      end

      # ADR-17 § "Failure modes" — when two pre-eval entries declare the same `(class_name, method_name,
      # kind)` triple, the last-listed one wins, as at runtime where the later `def` replaces the earlier. Emit
      # one `:info` `pre-eval.duplicate-declaration` diagnostic per SHADOWED entry, reported on that earlier
      # declaration (the declaration that never takes effect) and naming the
      # winning declaration it yields to.
      def duplicate_declaration_diagnostics(entries)
        winners = entries.to_h { |entry| [[entry.class_name, entry.method_name, entry.kind], entry] }
        entries.filter_map do |entry|
          winner = winners[[entry.class_name, entry.method_name, entry.kind]]
          next if winner.equal?(entry)

          build_diagnostic(
            path: entry.source_path,
            line: entry.source_line,
            column: 1,
            severity: :info,
            rule: "pre-eval.duplicate-declaration",
            message: "pre-eval duplicate declaration: " \
                     "#{entry.class_name}##{entry.method_name} " \
                     "(#{entry.kind}) is declared again at " \
                     "#{winner.source_path}:#{winner.source_line}. " \
                     "The last-listed declaration wins; this entry is shadowed."
          )
        end
      end
      private_class_method :duplicate_declaration_diagnostics

      # Turns each {PendingAlias} into the entry it publishes, walking the bindings in configuration-then-source
      # order as Ruby runs them. An alias binds to the body its old name has WHEN IT RUNS, so only a `def` or alias
      # earlier in that order may supply its return type: `alias to_m to_modint` after `def to_modint` answers what
      # `to_modint` does, while `alias_method :orig_succ, :succ` ahead of a patch's `def succ` is the method
      # Integer already had. An alias whose old name nothing earlier binds records that name as `alias_of`, for the
      # dispatcher to answer with the class's existing method (`alias old_plus +` on Integer), or with
      # `Dynamic[top]` when nothing knows the name: the alias is still published, since a call to it is not the
      # undefined method a dropped entry would report.
      #
      # Within one file the later binding of a name replaces the earlier, as at runtime: the alias-method-chain
      # idiom (`def foo`, `alias_method :foo_without_x, :foo`, `alias_method :foo, :foo_with_x`) leaves `foo` the
      # alias. Bindings of one name in DIFFERENT files are what `pre-eval.duplicate-declaration` reports, and the
      # registry keeps the last of those, as Ruby does.
      #
      # A {Visibility::Pending} (issue #1708) changes the visibility of the binding its name has when it runs, in the
      # file that bound it, so it is not a second declaration; a name no earlier patch binds on the class is one it
      # inherits, recorded in `overrides` ({Visibility.apply}). `module_function :x` also binds the public singleton
      # copy: an entry {.applied} yields for a bound name, or a `[class_name, name]` pair in `singleton_copies`
      # (issue #2108) for an inherited one, whose body the scan cannot name.
      #
      # `bound_defs` holds each key's def / alias-produced entry — the def identity a visibility change does not
      # move — and `copy_sources` each singleton key's `module_function` copy source, the pair
      # {Visibility.apply} reads to keep a repeated `module_function :x` from re-publicing a copy
      # `private_class_method` made private (issue #3056).
      def resolve_aliases(collected, overrides = {}, singleton_copies = Set.new)
        bound = {}
        homes = {}
        bound_defs = {}
        copy_sources = {}
        per_file = collected.group_by(&:source_path).values.map do |items|
          final = {}
          items.each do |item|
            if item.is_a?(Visibility::Pending)
              next Visibility.apply(item, bound, homes, overrides, singleton_copies, bound_defs, copy_sources) do |copy|
                bind(copy, bound, homes, final)
              end
            end
            next if copy_provenance_item?(item, bound, homes, final, copy_sources)

            entry = item.is_a?(PendingAlias) ? alias_entry(item, bound) : item
            entry = entry.entry if entry.is_a?(GuardedDef)
            key = [entry.class_name, entry.method_name, entry.kind]
            # A guarded def dropped here may still run (`method_defined?` ignores a private method), so the
            # copy it would rebind is no longer known to be unchanged.
            next copy_sources.delete([key[0], key[1], :singleton]) if item.is_a?(GuardedDef) && bound.key?(key)

            bind(entry, bound, homes, final)
            record_binding(key, entry, bound_defs, copy_sources)
          end
          final
        end
        per_file.flat_map(&:values)
      end
      private_class_method :resolve_aliases

      # The bookkeeping {resolve_aliases} keeps beside `bound`: `bound_defs` holds the def / alias
      # entry `key` binds — the def identity a visibility change does not move, which
      # {Visibility.apply}'s `module_function` re-copy check compares — and a singleton-side binding
      # clears the copy provenance, since a `def self.x` between two `module_function :x` calls makes
      # the next copy fresh (issue #3056).
      def record_binding(key, entry, bound_defs, copy_sources)
        bound_defs[key] = entry
        copy_sources.delete([entry.class_name, entry.method_name, :singleton]) if entry.kind == :singleton
      end
      private_class_method :record_binding

      # The two items that only move the `module_function` copy provenance {Visibility.apply}'s re-copy
      # check compares (issue #3056), handled here and answered true: a {SingletonCopy} binds the copy and
      # records which instance def entry it was made from, and an {Unread} statement forgets every record,
      # since it may have rebound any name.
      def copy_provenance_item?(item, bound, homes, final, copy_sources)
        case item
        when SingletonCopy
          bind(item.entry, bound, homes, final)
          copy_sources[[item.entry.class_name, item.entry.method_name, :singleton]] = item.def_entry
        when Unread then copy_sources.clear
        else return false
        end
        true
      end
      private_class_method :copy_provenance_item?

      def bind(entry, bound, homes, final)
        key = [entry.class_name, entry.method_name, entry.kind]
        bound[key] = entry
        homes[key] = final
        final.delete(key)
        final[key] = entry
      end
      private_class_method :bind

      def alias_entry(item, bound)
        target = bound[[item.class_name, item.old_name, item.kind]]
        ProjectPatchedMethods::Entry.new(
          class_name: item.class_name, method_name: item.new_name, kind: item.kind,
          source_path: item.source_path, source_line: item.source_line,
          return_type: target&.return_type, alias_of: target ? target.alias_of : item.old_name,
          visibility: target ? target.visibility : :public
        )
      end
      private_class_method :alias_entry

      def scan_file(path, entries, diagnostics, buffer = nil, census = Set.new, target_ruby = nil)
        physical = buffer ? buffer.resolve(path) : path
        parse_result =
          if physical == path
            Prism.parse_file(path, version: target_ruby)
          else
            Prism.parse(File.read(physical), filepath: path, version: target_ruby)
          end
        parse_errors = Analysis::ParseErrorFilter.errors(parse_result, target_ruby)
        unless parse_errors.empty?
          diagnostics << parse_error_diagnostic(path, parse_errors)
          return
        end

        walk_file(parse_result.value, path, entries)
        # Issue #1367 — the file's `global.*` write facts: a patch file may alias a special or give a class the
        # method a setter asks for, as any project file may.
        census.merge(GlobalWriteCensus.scan(parse_result.value))
      rescue StandardError => e
        diagnostics << build_diagnostic(
          path: path, line: 1, column: 1,
          severity: :warning,
          rule: "pre-eval.parse-error",
          message: "rigor: failed to read pre_eval entry #{path.inspect}: " \
                   "#{e.class}: #{e.message}. Pre-evaluation skipped for this file; " \
                   "the rest of the run proceeds."
        )
      end
      private_class_method :scan_file

      # Walks one parsed file with its definedness guards and `def` visibilities (issue #1708) in reach of
      # {record_def_node}.
      def walk_file(root, path, entries)
        TypingState.current.with_pair(GUARDED_DEFS, DefinednessGuard.defs(root).freeze,
                                      DEF_VISIBILITIES, Visibility.defs(root).freeze) do
          walk_node(root, [], false, path, entries)
        end
      end
      private_class_method :walk_file

      def parse_error_diagnostic(path, errors)
        first = errors.first
        line = first.respond_to?(:location) ? first.location&.start_line || 1 : 1
        build_diagnostic(
          path: path, line: line, column: 1,
          severity: :warning,
          rule: "pre-eval.parse-error",
          message: "rigor: pre_eval entry #{path.inspect} has a parse error " \
                   "(#{first&.message}). Pre-evaluation skipped for this file; " \
                   "the rest of the run proceeds."
        )
      end
      private_class_method :parse_error_diagnostic

      # Builds a diagnostic Hash-shape the runner translates to a `Rigor::Analysis::Diagnostic`. The
      # scanner intentionally does NOT depend on the analysis layer (it's a pre-pass); the runner
      # adapts at the call site.
      def build_diagnostic(path:, line:, column:, severity:, rule:, message:)
        { path: path, line: line, column: column, severity: severity, rule: rule, message: message }
      end
      private_class_method :build_diagnostic

      def walk_node(node, qualified_prefix, in_singleton_class, source_path, entries)
        return unless node.is_a?(Prism::Node)

        case node
        when Prism::ClassNode, Prism::ModuleNode
          descend_class_or_module(node, qualified_prefix, in_singleton_class, source_path, entries)
        when Prism::SingletonClassNode
          descend_singleton_class(node, qualified_prefix, source_path, entries)
        when Prism::DefNode
          record_def_node(node, qualified_prefix, in_singleton_class, source_path, entries)
        when Prism::AliasMethodNode, Prism::UndefNode
          record_keyword(node, qualified_prefix, in_singleton_class, source_path, entries)
        when Prism::CallNode
          record_call(node, qualified_prefix, in_singleton_class, source_path, entries)
          walk_children(node, qualified_prefix, in_singleton_class, source_path, entries)
        else
          walk_children(node, qualified_prefix, in_singleton_class, source_path, entries)
        end
      end
      private_class_method :walk_node

      # An `alias` with literal names binds as {record_alias} reads it; a computed-name `alias` or an `undef`
      # is {Unread}.
      def record_keyword(node, qualified_prefix, in_singleton_class, source_path, entries)
        names = node.is_a?(Prism::AliasMethodNode) ? Source::AliasNames.keyword_names(node) : nil
        entries << Unread.new(source_path: source_path) if names.nil?
        record_alias(node, names, qualified_prefix, in_singleton_class, source_path, entries)
      end
      private_class_method :record_keyword

      def record_call(node, qualified_prefix, in_singleton_class, source_path, entries)
        names = Source::AliasNames.alias_method_call_names(node)
        entries << Unread.new(source_path: source_path) if names.nil? && unread_call?(node)
        record_alias(node, names, qualified_prefix, in_singleton_class, source_path, entries)
        return unless TypingState.current[DEF_VISIBILITIES]&.[](node).equal?(Visibility::STATEMENT)

        pending = Visibility.pending(node, qualified_prefix, in_singleton_class, source_path)
        entries << pending if pending
        entries.concat(Mixins.pending(node, qualified_prefix, in_singleton_class))
      end
      private_class_method :record_call

      def unread_call?(node)
        return false if Visibility.call(node)

        !(MIXIN_CALLS.include?(node.name) && (node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)))
      end
      private_class_method :unread_call?

      def walk_children(node, qualified_prefix, in_singleton_class, source_path, entries)
        node.rigor_each_child do |child|
          walk_node(child, qualified_prefix, in_singleton_class, source_path, entries)
        end
      end
      private_class_method :walk_children

      def descend_class_or_module(node, qualified_prefix, in_singleton_class, source_path, entries)
        name = Source::ConstantPath.qualified_name_or_nil(node.constant_path)
        if name && node.body
          child_prefix = Source::ConstantPath.declaration_prefix(qualified_prefix, node.constant_path)
          walk_node(node.body, child_prefix, in_singleton_class, source_path, entries)
        else
          walk_children(node, qualified_prefix, in_singleton_class, source_path, entries)
        end
      end
      private_class_method :descend_class_or_module

      def descend_singleton_class(node, qualified_prefix, source_path, entries)
        if node.expression.is_a?(Prism::SelfNode) && node.body
          walk_node(node.body, qualified_prefix, true, source_path, entries)
        else
          walk_children(node, qualified_prefix, false, source_path, entries)
        end
      end
      private_class_method :descend_singleton_class

      def record_def_node(node, qualified_prefix, in_singleton_class, source_path, entries)
        return if qualified_prefix.empty?

        class_name = qualified_prefix.join("::")
        kind = node.receiver.is_a?(Prism::SelfNode) || in_singleton_class ? :singleton : :instance
        line = node.location&.start_line || 1
        return_type = Analysis::DependencySourceInference::ReturnTypeHeuristic.extract(node)
        entry = ProjectPatchedMethods::Entry.new(
          class_name: class_name, method_name: node.name, kind: kind,
          source_path: source_path, source_line: line,
          return_type: return_type
        )
        entry, *copies = Visibility.applied(entry, TypingState.current[DEF_VISIBILITIES]&.[](node) || :public)
        entries << (TypingState.current[GUARDED_DEFS]&.key?(node) ? GuardedDef.new(entry: entry) : entry)
        entries.concat(copies.map { |copy| SingletonCopy.new(entry: copy, def_entry: entry) })
      end
      private_class_method :record_def_node

      # `names` is the alias's `[new_name, old_name]`, or nil for a computed name or a call that is not an alias.
      # The side follows the body it is written in, as a `def`'s does: `alias` and `alias_method` inside
      # `class << self` both bind on the singleton.
      def record_alias(node, names, qualified_prefix, in_singleton_class, source_path, entries)
        return if names.nil? || qualified_prefix.empty?

        entries << PendingAlias.new(
          class_name: qualified_prefix.join("::"), new_name: names.first, old_name: names.last,
          kind: in_singleton_class ? :singleton : :instance,
          source_path: source_path, source_line: node.location&.start_line || 1
        )
      end
      private_class_method :record_alias
    end
  end
end
