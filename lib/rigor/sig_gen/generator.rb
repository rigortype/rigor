# frozen_string_literal: true

require "prism"
require_relative "../analysis/parse_error_filter"

require_relative "../source/block_parameter"
require_relative "../analysis/path_expansion"
require_relative "../configuration"
require_relative "../environment"
require_relative "../run_scoped_slots"
require_relative "../project_environment"
require_relative "../scope"
require_relative "../reflection"
require_relative "../type"
require_relative "../inference/reflective_ivar_write"
require_relative "../source/constant_path"
require_relative "../source/literals"
require_relative "../source/node_children"
require_relative "../inference/def_return_typer"
require_relative "../inference/scope_indexer"
require_relative "../inference/project_seed_tables"
require_relative "../inference/module_function_state"
require_relative "bot_proposal_guard"
require_relative "../inference/rbs_type_translator"
require_relative "alias_index"
require_relative "meta_class_shape"
require_relative "rbs_validity"
require_relative "classification"
require_relative "effect_annotation"
require_relative "declaration_equivalence"
require_relative "inferred_return"
require_relative "inline_declarations"
require_relative "layout_index"
require_relative "method_candidate"
require_relative "platform_guarded_files"
require_relative "type_name_qualification"
require_relative "utf8_names"
require_relative "writer"
require_relative "../rooted_glob"
require_relative "../source/project_parse"
require_relative "../source/utf8_text"

module Rigor
  module SigGen
    # Core generator for `rigor sig-gen` (ADR-14 slice 1 — MVP).
    #
    # Walks every `.rb` file under the input paths, builds a per-node scope index via
    # {Rigor::Inference::ScopeIndexer}, finds every `Prism::DefNode` whose enclosing class is nameable, types the
    # body's last expression to derive an inferred return, looks up the project's existing RBS declaration (if
    # any), and emits one {MethodCandidate} per def.
    #
    # The scope, as it stands after the slices that widened the MVP:
    # - Instance and singleton methods inside a nameable `class` / `module` body are considered. A top-level `def`
    #   has no class to declare under and is only reported (`sig.skipped.top-level-def`, #1676); a DSL-block `def`
    #   has no nameable receiver and is not a candidate.
    # - Parameter types are `untyped` per ADR-14 § "Robustness principle compliance" clause 2 unless
    #   `--params=observed` supplies call-site observations; the parameter LIST always mirrors the def's runtime
    #   shape (required / optional / rest / trailing / keyword / keyword-rest / forwarding / block). Issue #778
    #   retired the slice-1 gate that skipped every shape beyond required positionals as
    #   `sig.skipped.complex-shape`: the body typer binds every parameter to `untyped` when no RBS declares the
    #   method, so the inferred return is the same clause-1 answer for every shape, and the renderer the
    #   `initialize` stub already used spells them all.
    # - A `Dynamic[top]` inferred return becomes `sig.skipped.untyped-return` — emitting `untyped` would obscure
    #   rather than help.
    # - Tighter-return detection compares the RBS-erased spellings only when the existing declared return
    #   strictly accepts the inferred one (acceptance check under the engine's current `:gradual` mode; ADR-14
    #   reserves the eventual `:strict` mode).
    # - A declared `void` return is never compared as a value type. It is the author's statement that the
    #   return is not part of the contract, which no inference can synthesize, so the method classifies
    #   `equivalent` carrying `void` itself as the declared spelling (#836; see {#declares_void?}).
    # - A declared `untyped` return (the RBS `Bases::Any` spelling, including the one ADR-93 synthesizes for
    #   a parameter-only inline `# @rbs` annotation) is the ABSENCE of a return statement, not the author's
    #   word about it — the opposite of `void`. It is treated like no declaration at all: the inferred return
    #   is proposed as `tighter-return`, carrying `untyped` as the declared spelling so `--diff` still shows a
    #   declaration existed (#995; see {#declared_untyped?}). A value literal the body proves (Integer, String,
    #   Symbol) is widened to its class there unless the `untyped` is only the inline reader's synthesis (#1489).
    # - A `tighter-return` over the class's own declaration replaces the return and nothing else: the rest of
    #   the line is the declaration's, spelled as written, so `--overwrite` never changes which calls the
    #   signature accepts. A declaration with more than one overload, or one spelled as an `alias`, is left
    #   alone (#1436; see {#tighter_return_line}).
    # - A proposal that erases to an RBS literal never tightens an existing declaration: the declared type is
    #   the author's abstraction over the body and the literal is what it hides (#837; see
    #   {#pins_literal_over_declaration?}). A method with no declaration is unaffected — clause 1 still emits
    #   the strictest carrier the body proves.
    class Generator # rubocop:disable Metrics/ClassLength
      # Methods the generator rendered into RBS that `rbs` itself rejects. Populated by {#build_candidate}; each
      # one is a Rigor rendering DEFECT, not a property of the user's code, so the CLI reports them as such.
      UnrenderableMethod = Data.define(:path, :class_name, :method_name, :rbs, :error)

      # @return empty on a healthy run; read after {#run}.
      attr_reader :unrenderable, :unresolvable_superclasses

      # #2728 — which method each `def` of a walked file defines, as the run classified it: `{ path => { def node's
      # start offset => [class_name, kind, method_name] } }`, read after {#run}. The language server's "write the
      # inferred signature" action finds the candidate for the `def` under the cursor through it, so the class name
      # and kind are the generator's own, never a second reading of the nesting.
      attr_reader :definition_slots

      # @param paths — files / directories to scan.
      # @param observations —
      #   ADR-14 slice 3 — per-target-method arg-tuple observations
      #   produced by {ObservationCollector}. An empty Hash (the default)
      #   means "no observations available; emit `untyped` for every
      #   parameter position" per ADR-5 clause 2.
      # @param target_writer — the {Writer} a `--write` or `--check` run hands the candidates to. When given, a
      #   class counts as written for a subclass only if that writer accepts its target file (#2461); nil (print,
      #   diff, JSON) counts every class with a candidate the writer is sure to write.
      # @param overwrite — `--overwrite`: a member declared inline whose `sig/` copy disagrees is proposed as an
      #   `inline-overwrite` of the whole member instead of refused (ADR-112 WD4).
      # @param environment — a prebuilt {ProjectEnvironment.build} result for these `paths`, so a caller that runs the
      #   generator repeatedly (the language server, #2728) does not rebuild the RBS universe per run. Nil builds it.
      # @param project_tables — prebuilt discovery tables equal to {#project_tables}' own (the configured paths' and
      #   `paths`' {Inference::ProjectSeedTables}), for the same reason. Nil builds them.
      def initialize(configuration:, paths:, observations: {}, include_private: false, effect_annotator: nil, # rubocop:disable Metrics/ParameterLists
                     overwrite: false, target_writer: nil, environment: nil, project_tables: nil)
        @configuration = configuration
        @prebuilt_environment = environment
        @prebuilt_project_tables = project_tables
        @definition_slots = {}
        @target_writer = target_writer
        @overwrite = overwrite
        @paths = paths
        @observations = normalize_observations(observations)
        @include_private = include_private
        # ADR-103 WD9 — `nil` when the project's `effects:` opt-in is off, which is what keeps an
        # effects-off run byte-identical to one from before the annotation slot was filled.
        @effect_annotator = effect_annotator
        # Per-file scratch state. `analyse_file` resets each one to a fresh container for every file walked so
        # candidates from one file don't leak into another; initialising empty here gives downstream consumers
        # (`build_candidate`, `method_def_prefix`) a never-nil invariant without per-call-site defensive guards.
        @namespace_kinds = {}
        @module_function_methods = Set.new.compare_by_identity
        @uncertain_module_function_defs = Set.new.compare_by_identity
        @class_shells = Set.new
        @class_superclasses = {}
        @meta_layouts = {}
        # Issue #1763 — the walked file's tree, and its refine-call query, built only when a `refine` call is walked.
        @walk_root = nil
        @in_effect_refinements = nil
        # Whole-run, NOT per-file: a rendering defect is reported once at the end of the run.
        @unrenderable = []
        # Issue #735 — whole-run too: `{ class name => the superclass token that resolves nowhere }`.
        @unresolvable_superclasses = {}
        # Issue #722 — whole-run: `{ class name => the lexical nesting its header is written in }`.
        @superclass_nestings = {}
        # Issue #2437 — whole-run: every class a walked file declares with a `class` keyword or a `Data.define` /
        # `Struct.new` layout, so the report can tell a project superclass this run did not write from one nothing
        # declares.
        @source_classes = Set.new
      end

      # How the report names an unresolvable superclass token ({#unresolvable_superclasses}). It is a project
      # superclass when it names a class the walked source declares and this run wrote nothing for, whose own chain
      # would close if the project's classes were written:
      # each step a source class, ending at no superclass or at one the RBS environment knows (#2437). What is
      # missing is then the project's own declaration, not a gem's RBS. `class ApplicationRecord <
      # ActiveRecord::Base` with no RBS for the gem is not such a class: writing it would not help.
      #
      # Returns `[:project, token]` for such a class. Otherwise `[:external, root]`, where `root` is the first token
      # on the chain that is not a source class: `User < ApplicationRecord` reports `ActiveRecord::Base`, the class
      # whose RBS is missing, rather than the project class between them.
      def unresolvable_superclass_report(token)
        name = bare_superclass_name(token)
        root = token
        seen = {}
        while @source_classes.include?(name) && !seen[name]
          seen[name] = true
          nesting, superclass = @superclass_nestings[name]
          return [:project, token] if superclass.nil?

          root = resolve_superclass_token(superclass, nesting, @source_classes, name)
          name = bare_superclass_name(root)
          return [:project, token] if Reflection.rbs_class_known?(name, environment: @environment)
        end
        [:external, root]
      end

      # Lifts legacy plain-`Array[Type]` observation entries into {ObservedCall} carriers. Specs from the
      # slice-3 generation predate the carrier and pass observations as `{ [class, method] => [[type1, type2],
      # ...] }`; the wrapper keeps those passing while internal code always sees the new shape.
      def normalize_observations(map)
        return map if map.empty?

        map.transform_values { |entries| entries.map { |entry| ObservedCall.from(entry) } }
      end

      def run = Source::ProjectParse.with_target(@configuration.target_ruby) { generate }

      def generate
        resolved = resolve_paths(@paths)
        @resolved_paths = resolved
        # Issue #3035 — the scanned files Ruby loads only through a platform-conditional require; their
        # candidates are demoted in {#demote_platform_guarded}.
        @platform_guarded_files = PlatformGuardedFiles.call(
          resolved, ruby_version: @configuration.target_ruby
        )
        @environment = @prebuilt_environment || build_environment(resolved)
        # ADR-84 WD2, as `Runner#run_analysis` mints it for `check` (#2300): one return-memo bucket for the whole
        # run. Without it the memo keys on each file's merged `discovered_def_nodes`, a new table per file, so a
        # callee reached from two files was re-inferred in each. A fresh token per run keeps a second run in one
        # process from reading the first's entries, and the bucket is released with the other run-scoped slots
        # when the run ends ({RunScopedSlots}), so a finished run holds none of it.
        @run_generation = Object.new.freeze
        # Both read the files as they are now, so a second `run` of one generator re-reads them.
        @project_tables = @prebuilt_project_tables
        @file_base_scope = nil
        # #2461 — which `sig/` targets the writer will write to, read from the files as they are now.
        @writable_targets = {}
        # ADR-130 WD5 — with interface dispatch off, so a return read through a `Rigor::Plugin` interface member
        # (`_FactStore#publish: ... -> nil`) is not written into RBS a plugin author never wrote against the
        # interface: the output is the output of erasure.
        candidates = Inference::MethodDispatcher::RbsDispatch.without_interface_dispatch do
          resolved.flat_map { |path| analyse_file(path, @environment) }
        end
        finalize_candidates(demote_candidates(candidates))
      ensure
        RunScopedSlots.release
      end
      private :generate

      private

      # The demotion cascade, outermost last. Spellings resolve again after the chain
      # shelter so a shell's superclass token names the emitted class (round-2 F-A);
      # the first cascade runs before the override demotion can unwrite a file.
      def demote_candidates(candidates)
        shelter_withheld_classes(
          demote_platform_guarded(
            demote_overridden_base_methods(
              demote_bot_proposals(
                demote_unresolvable_superclasses(
                  resolve_superclass_spellings(
                    shelter_core_chain_shells(
                      demote_generic_reopenings(demote_inline_generic_classes(resolve_superclass_spellings(candidates)))
                    )
                  )
                )
              )
            )
          )
        )
      end

      # Again after the override demotion: a demoted method can leave its file with nothing to write, and a class
      # shell riding on that file then declares nothing a subclass elsewhere could rest on. The shelter runs
      # again here so a chain shell follows its declaring file's written-ness (round-2 F-B), and spellings
      # resolve again after it so a re-homed shell's superclass token names the emitted class (F-A).
      def finalize_candidates(demoted)
        annotate_effects(stamp_generic_reopenings(
                           demote_unresolvable_superclasses(
                             withhold_non_utf8_classes(
                               resolve_superclass_spellings(shelter_core_chain_shells(demoted))
                             )
                           )
                         ))
      end

      # Runs after the shell shelters, which add shells from the run-wide tables, and before the last superclass
      # demotion, which skips the subclasses of a class withheld here.
      def withhold_non_utf8_classes(candidates)
        Utf8Names.withhold(candidates) { |candidate| demoted_candidate(candidate, :non_utf8_name) }
      end

      # ADR-103 WD9 — the annotation-emission slot ADR-14 reserved, run LAST so a candidate a later
      # demotion turns into a skip never carries an annotation it will not print. Only emittable rows are
      # asked: an annotation is a claim attached to a line, and a row that produces no line makes none.
      def annotate_effects(candidates)
        return candidates if @effect_annotator.nil?

        candidates.map do |candidate|
          next candidate unless Classification::EMITTABLE.include?(candidate.classification)

          annotations, reason = @effect_annotator.annotate(
            class_name: candidate.class_name, method_name: candidate.method_name, kind: candidate.kind,
            path: candidate.path
          )
          reason.nil? && annotations.empty? ? candidate : candidate.with_effect_annotation(annotations, reason)
        end
      end

      # ADR-112 WD4 — nothing is written that would open a class an inline declaration makes generic (`# @rbs
      # generic T`), or a namespace nested in one, in a file the project's `sig/` does not already declare it in;
      # nor into a `sig/` declaration of the class whose type parameters are named otherwise (`class Box[U]`
      # beside an inline `Box[T]`, which rbs accepts), where a copied `-> T` would name a parameter nothing binds.
      #
      # The writer spells a class header without type parameters, and rbs rejects a class whose declarations
      # disagree on them (`GenericParameterMismatchError`): the class, and every class whose signature mentions
      # it, fails its definition build and reads `Dynamic[top]` — while `rigor check` still exits 0. Skipping
      # costs the generic class its `sig/` members; the inline declaration still binds when the source is
      # analysed. A class `sig/` already declares is written into that declaration, whose parameters are the
      # project's own.
      def demote_inline_generic_classes(candidates)
        generic = inline_declarations.generic_classes
        return candidates if generic.empty?

        layout = LayoutIndex.new(signature_paths: @configuration.signature_paths)
        candidates.map do |candidate|
          next candidate unless Classification::EMITTABLE.include?(candidate.classification)
          next candidate unless unsafe_for_generic?(candidate.class_name, generic, layout)

          demoted_candidate(candidate, :inline_generic_class)
        end
      end

      def unsafe_for_generic?(class_name, generic, layout)
        return false if class_name.nil?

        file = layout.file_for(class_name)
        return opens_generic_class?(class_name, generic) if file.nil?

        generic.key?(class_name) && signature_type_params(file, class_name) != generic.fetch(class_name)
      end

      # The type parameter names `file` declares `class_name` with; nil when it cannot be read, which counts as
      # a mismatch — writing into a declaration whose parameters are unknown is the unsafe direction.
      def signature_type_params(file, class_name)
        @signature_type_params ||= {}
        @signature_type_params.fetch([file, class_name]) do
          @signature_type_params[[file, class_name]] = read_signature_type_params(file, class_name)
        end
      end

      def read_signature_type_params(file, class_name)
        _buffer, _directives, decls = ::RBS::Parser.parse_signature(File.read(file))
        find_declaration(decls, [], class_name)&.type_params&.map(&:name)
      rescue StandardError
        nil
      end

      def find_declaration(decls, prefix, class_name)
        decls.each do |decl|
          next unless decl.is_a?(::RBS::AST::Declarations::Class) || decl.is_a?(::RBS::AST::Declarations::Module)

          path = ::Rigor::Environment::RbsLoader.declared_class_path(decl, prefix)
          return decl if path.join("::") == class_name

          found = find_declaration(decl.members, path, class_name)
          return found if found
        end
        nil
      end

      def opens_generic_class?(class_name, generic)
        segments = class_name.split("::")
        (1..segments.size).any? { |n| generic.key?(segments.first(n).join("::")) }
      end

      # Issue #2436 — a class the loaded RBS declares generic (`Array`, `Hash`, a gem's or the project's own) is
      # reopened with that declaration's type parameters copied onto the header ({#stamp_generic_reopenings}),
      # which is exact only while every parameter is plain. A bound or a default is a type spelled relative to the
      # declaring file's namespace, and copying it under another nesting can resolve it to a different class, so
      # rbs would reject the header as it rejects a parameterless one (`GenericParameterMismatchError`): the class,
      # and every class whose signature mentions it, fails its definition build. A method of such a class, or of
      # one nested in it, is skipped instead — unless `sig/` already declares the class, whose own header the
      # writer then writes into ({#demote_inline_generic_classes}' rule).
      def demote_generic_reopenings(candidates)
        loader = @environment&.rbs_loader
        return candidates if loader.nil?

        layout = nil
        candidates.map do |candidate|
          next candidate unless Classification::EMITTABLE.include?(candidate.classification)
          next candidate unless namespace_prefixes(candidate.class_name).any? { |name| bounded_generic?(loader, name) }

          layout ||= LayoutIndex.new(signature_paths: @configuration.signature_paths)
          next candidate if layout.file_for(candidate.class_name)

          demoted_candidate(candidate, :generic_reopening)
        end
      end

      # The other half of {#demote_generic_reopenings}: every emittable candidate carries the header spelling of
      # each generic class the run may open a header for — its own class, the classes it is nested in, and the
      # file's class shells and theirs — so the writer and `--print` spell the same header. Method bodies keep
      # `untyped` for element types; nothing here names `E` in a member.
      #
      # Issue #2580 — a skipped candidate is stamped too, and its class counts towards the map: the writer
      # repairs a parameterless header an earlier run wrote into the file a candidate routes to, and a file whose
      # every proposal is already declared (or untyped) would otherwise keep a header rbs rejects.
      def stamp_generic_reopenings(candidates)
        loader = @environment&.rbs_loader
        return candidates if loader.nil?

        spelled = header_type_params(candidates.flat_map { |c| [c.class_name, *c.class_shells] }.compact)
        return candidates if spelled.empty?

        candidates.map { |candidate| candidate.with_class_type_params(spelled) }
      end

      # #2603 — the header spelling {#header_type_params} gives `class_name` alone, or nil when the loaded RBS does
      # not declare it generic with plain parameters only. The writer asks it for a bare header in a `sig/` file no
      # candidate of the run routes to. Nil before {#run} has built the environment.
      def generic_header_spelling(class_name)
        loader = @environment&.rbs_loader
        return nil if loader.nil?

        params = loader.class_declaration_type_params(class_name)
        "[#{params.join(', ')}]" if !params.empty? && params.all? { |p| plain_type_param?(p) }
      end
      public :generic_header_spelling

      # `{ class name => "[unchecked out E]" }` for every name in `names`, or a namespace it is nested in, whose
      # loaded declaration is generic with plain parameters only.
      def header_type_params(names)
        names.uniq.flat_map { |name| namespace_prefixes(name) }.uniq.each_with_object({}) do |name, acc|
          spelling = generic_header_spelling(name)
          acc[name] = spelling if spelling
        end.freeze
      end

      def namespace_prefixes(class_name)
        return [] if class_name.nil?

        segments = class_name.split("::")
        (1..segments.size).map { |n| segments.first(n).join("::") }
      end

      def bounded_generic?(loader, name)
        params = loader.class_declaration_type_params(name)
        !params.empty? && !params.all? { |param| plain_type_param?(param) }
      end

      # A name, a variance and `unchecked`, and nothing that spells a type: no upper or lower bound, no default.
      def plain_type_param?(param)
        %i[upper_bound lower_bound default_type].none? do |reader|
          param.respond_to?(reader) && param.public_send(reader)
        end
      end

      # Issue #744 — a base class's method is NOT emitted when a project subclass overrides it and the
      # override is not emitted itself.
      #
      # RBS resolves an undeclared subclass method through its ancestors, so a precise return written for
      # the base becomes the subclass's answer. redmine's `FieldFormat::Base#target_class` honestly returns
      # `nil`; `RecordList#target_class` overrides it with a real lookup that sig-gen could not type, and
      # the emitted `def target_class: () -> nil` then produced four `undefined method … for nil` on the
      # subclass's own working code, plus a `def.return-type-mismatch` telling the user their correct
      # override was wrong.
      #
      # Emitting nothing puts both classes back on source inference, which answers correctly for each. The
      # base keeps its signature whenever nothing overrides the method, and whenever the override IS
      # emitted with a type of its own — the declaration is only dangerous when it is the only one.
      #
      # Whether an inherited declaration SHOULD outrank a class's own source `def` is a separate question
      # (#744 half 2) and is not decided here: this pass only stops sig-gen manufacturing the conflict.
      def demote_overridden_base_methods(candidates)
        superclasses = candidates.each_with_object({}) do |candidate, acc|
          (candidate.class_superclasses || {}).each { |name, sup| acc[name] = bare_superclass_name(sup) }
        end
        return candidates if superclasses.empty?

        overridden = unsigned_override_ancestors(candidates, superclasses)
        return candidates if overridden.empty?

        candidates.map do |candidate|
          next candidate unless Classification::EMITTABLE.include?(candidate.classification)
          next candidate unless overridden.include?([candidate.class_name, candidate.method_name])

          demoted_candidate(candidate, :overridden_by_unsigned_subclass)
        end
      end

      # Issue #3029 — an emittable `-> bot` proposal for an overridden, abstract or template method is skipped
      # ({BotProposalGuard}). It runs before {#demote_overridden_base_methods}, so a subclass's `bot` override this
      # skips counts there as an override that is not emitted, and its parent's declaration is held back too.
      def demote_bot_proposals(candidates)
        candidates.map do |candidate|
          next candidate unless Classification::EMITTABLE.include?(candidate.classification)
          next candidate if candidate.classification == Classification::INLINE_OVERWRITE
          next candidate unless candidate.inferred_return.is_a?(Type::Bot)

          reason = bot_proposal_guard.reason_for(candidate)
          reason ? demoted_candidate(candidate, reason) : candidate
        end
      end

      # The reasons that withhold a member because of what its class's subclasses or callees do, not because the class
      # itself cannot be declared. `:platform_guarded` counts too (#3035): a class whose every proposal the guard
      # withheld — the raising-stub shape — still needs its shell on a subclass's file, or the subclass's own
      # declaration reads `unresolvable-superclass` against a class this platform does load.
      WITHHELD_FOR_OVERRIDES = %i[overridden_bot abstract_method template_method overridden_by_unsigned_subclass
                                  platform_guarded].freeze
      private_constant :WITHHELD_FOR_OVERRIDES

      # Issue #3029 — a class whose members {#demote_bot_proposals} or {#demote_overridden_base_methods} withheld,
      # leaving it nothing to emit, is still declared, as a class shell, so its subclasses keep their proposals.
      # Without it an all-abstract base has nothing to write, {#demote_unresolvable_superclasses} finds no
      # declaration for it, and every subclass proposal is skipped as `unresolvable-superclass`. The shell rides on
      # each file that declares one of its subclasses, so it reaches disk wherever a subclass's members do. The writer
      # spells its header with the run's recorded superclass and namespace kinds. A class the file already declares
      # makes the shell a no-op, and one the loaded RBS declares gets none ({#wholly_withheld_classes}). A class whose
      # own superclass chain is unresolvable is already skipped as `unresolvable-superclass` when this pass runs, so
      # it is never withheld here and gets no shell.
      def shelter_withheld_classes(candidates)
        withheld = wholly_withheld_classes(candidates)
        return candidates if withheld.empty?

        shells_by_path = withheld_shell_paths(candidates, withheld)
        candidates.map do |candidate|
          extra = shells_by_path.fetch(candidate.path, nil)
          next candidate if extra.nil?

          shells = (candidate.class_shells + extra.to_a).uniq
          shells.size == candidate.class_shells.size ? candidate : candidate.with_class_shells(shells)
        end
      end

      # The classes to shelter: a withheld member and nothing to emit, and no declaration in the loaded RBS (`sig/`,
      # the collection, gems). A declared class needs no shell for its subclasses' headers to resolve, and a shell
      # spelling the source's superclass could contradict the declaration's (`RBS::SuperclassMismatchError`).
      def wholly_withheld_classes(candidates)
        by_class = candidates.select(&:class_name).group_by(&:class_name)
        by_class.each_with_object(Set.new) do |(name, rows), acc|
          next unless rows.any? { |c| WITHHELD_FOR_OVERRIDES.include?(c.skip_reason) }
          next if rows.any? { |c| Classification::EMITTABLE.include?(c.classification) }
          next if class_known?(name)

          acc << name
        end
      end

      # `{ path => Set[class name] }`: the files each withheld class's shell rides on, which are the files of every
      # candidate whose class descends from it, however far down.
      def withheld_shell_paths(candidates, withheld)
        superclasses = candidates.each_with_object({}) do |candidate, acc|
          (candidate.class_superclasses || {}).each { |name, sup| acc[name] = bare_superclass_name(sup) }
        end
        candidates.each_with_object(Hash.new { |h, k| h[k] = Set.new }) do |candidate, acc|
          next if candidate.class_name.nil?

          each_ancestor(candidate.class_name, superclasses) do |ancestor|
            acc[candidate.path] << ancestor if withheld.include?(ancestor)
          end
        end
      end

      # Issue #3496 — {#register_core_subclass_shell} shelters a DIRECT subclass of a core class, so
      # `class MyHash < Hash` is declared beside the methods returning it. A subclass of THAT subclass
      # (`class SubHash < MyHash`) got no shell: its declaring candidate's snapshot holds only the direct
      # shell, and a method returning `SubHash` then writes a type name no declaration resolves
      # (`RBS::NoTypeFoundError` under `rbs validate`). Every undeclared project class whose recorded
      # superclass chain reaches a core class through project classes — two or more links up — gets a
      # shell here, riding on the candidates of the file that declares it (or, when that file produced
      # none, on every candidate, so the declaration still reaches disk). The walk reads the whole-run
      # `@superclass_nestings`, so file order does not matter; a link whose token the nesting shadows or
      # that no recorded declaration continues ends the chain without shells, as the direct rule declines.
      def shelter_core_chain_shells(candidates)
        shells = core_chain_shell_names
        return candidates if shells.empty?

        by_path = core_shell_paths_by_path(candidates, shells)
        candidates.map do |candidate|
          extra = by_path.fetch(candidate.path, nil)
          next candidate if extra.nil?

          sheltered_candidate(candidate, extra.to_a)
        end
      end

      # `candidate` carrying the sheltered chain `shells` and each shell's own superclass spelling
      # (issue #3496 review — a shell on a file that never declared the class otherwise writes bare,
      # losing the ancestry the shell exists to record).
      def sheltered_candidate(candidate, shells)
        merged_shells = (candidate.class_shells + shells).uniq
        # Only spellings the candidate lacks: its own were already resolved against the nestings
        # ({#resolve_superclass_spellings}), and the raw recorded token would un-resolve them.
        merged_supers = candidate.class_superclasses.merge(shell_superclass_spellings(candidate, shells))
        return candidate if merged_shells.size == candidate.class_shells.size &&
                            merged_supers == candidate.class_superclasses

        candidate.with_class_shells(merged_shells).with_class_superclasses(merged_supers)
      end

      def shell_superclass_spellings(candidate, shells)
        shells.filter_map do |name|
          spelling = @superclass_nestings[name]&.last
          [name, spelling] if spelling && !candidate.class_superclasses.key?(name)
        end.to_h
      end

      # `{ shell name => [candidate paths] }`: the files whose WRITTEN candidates declare the class
      # (issue #3496 review — a declaring file whose candidates are all skipped or already declared
      # is never written, so a shell riding only there declares nothing where the use is written).
      def shell_declaring_paths(candidates, shells)
        candidates.each_with_object({}) do |candidate, declaring|
          next unless written?(candidate)

          shells.each do |name|
            next unless candidate.class_name == name || (candidate.class_superclasses || {}).key?(name)

            (declaring[name] ||= []) << candidate.path
          end
        end
      end

      # `{ path => Set[shell name] }`: each shell rides on its declaring files, or on every candidate
      # when the declaring file produced none.
      def core_shell_paths_by_path(candidates, shells)
        declaring = shell_declaring_paths(candidates, shells)
        shells.each_with_object(Hash.new { |h, k| h[k] = Set.new }) do |name, by_path|
          paths = declaring[name]
          if paths.nil? || paths.empty?
            # The fallback serves candidates that REFERENCE the class (a return type), never ones
            # resting on it as a superclass: sheltering there would fabricate the declaration the
            # cascade demotes a subclass for lacking (#3496 review).
            candidates.each do |candidate|
              next unless written?(candidate)
              next if superclass_chain_includes?(candidate.class_name, name)

              by_path[candidate.path] << name
            end
          else
            paths.uniq.each { |path| by_path[path] << name }
          end
        end
      end

      # The undeclared project classes whose superclass chain reaches a core or stdlib class.
      def core_chain_shell_names
        loader = @environment&.rbs_loader
        return [] if loader.nil?

        @superclass_nestings.keys.each_with_object(Set.new) do |name, acc|
          next if class_known?(name)

          acc.merge(core_chain_from(name, loader))
        end.to_a
      end

      # `name` and every project ancestor up to the core link, or [] when the chain ends anywhere else
      # (an unrecorded superclass, a loop, or #735's unresolvable tail).
      def core_chain_from(name, loader)
        chain = []
        seen = {}
        current = name
        while (entry = @superclass_nestings[current]) && !seen[current]
          seen[current] = true
          prefix, spelling = entry
          chain << current unless class_known?(current)
          return chain if core_superclass_token?(loader, spelling, prefix)

          parent = resolve_superclass_link(bare_superclass_name(spelling), spelling, prefix, current)
          # Round-2 F-C — a mid-chain link only a committed signature declares ends the
          # project walk but not the chain: the classes collected so far still shell
          # against the known parent.
          unless @superclass_nestings.key?(parent)
            return chain if class_known?(parent)

            return []
          end

          current = parent
        end
        []
      end

      # The qualified name a superclass token written at `prefix` resolves to, as Ruby resolves it:
      # innermost enclosing namespace first (a link the nestings or the declared classes know),
      # then outward, then the bare token. A rooted token resolves as written.
      def resolve_superclass_link(bare, spelling, prefix, full = nil)
        return bare if spelling.start_with?("::")

        prefix.size.downto(1) do |n|
          candidate = (prefix.first(n) + [bare]).join("::")
          # Round-2 F-D — the class being opened is not yet a candidate for its own
          # superclass token (#2579): `class B < B` inside `module C` means `A::B`.
          next if candidate == full

          return candidate if @superclass_nestings.key?(candidate) || declared_constant?(candidate)
        end
        bare
      end

      # Whether `target` is on `class_name`'s recorded superclass chain (itself included).
      def superclass_chain_includes?(class_name, target)
        seen = {}
        current = class_name
        while current && !seen[current]
          return true if current == target

          seen[current] = true
          entry = @superclass_nestings[current]
          break if entry.nil?

          prefix, spelling = entry
          current = resolve_superclass_link(bare_superclass_name(spelling), spelling, prefix, current)
        end
        false
      end

      # Whether a recorded superclass token names a core or stdlib class at `prefix` — the direct
      # rule's test ({#register_core_subclass_shell}), factored for the chain walk: a rooted token
      # cannot be shadowed, an unrooted one is the project's when the nesting declares the name.
      def core_superclass_token?(loader, spelling, prefix)
        bare = bare_superclass_name(spelling)
        return false unless loader.core_or_stdlib_class?(bare)
        return true if spelling.start_with?("::")

        namespaces = TypeNameQualification.enclosing_namespaces(prefix.join("::"))
        !TypeNameQualification.shadowed?(bare.split("::").first, namespaces, method(:declared_constant?))
      end

      # `[class name, method name]` pairs an UNSIGNED override shadows: for every candidate that will not
      # be emitted, every ancestor of its class paired with its method name.
      def unsigned_override_ancestors(candidates, superclasses)
        candidates.each_with_object(Set.new) do |candidate, acc|
          next if Classification::EMITTABLE.include?(candidate.classification)
          next if candidate.class_name.nil?

          each_ancestor(candidate.class_name, superclasses) { |name| acc << [name, candidate.method_name] }
        end
      end

      def each_ancestor(class_name, superclasses)
        seen = {}
        current = class_name
        while (parent = superclasses[current]) && !seen[parent]
          seen[parent] = true
          yield parent
          current = parent
        end
      end

      def demoted_candidate(candidate, reason)
        MethodCandidate.new(
          path: candidate.path, class_name: candidate.class_name, method_name: candidate.method_name,
          kind: candidate.kind, classification: Classification::SKIPPED, skip_reason: reason,
          inferred_return: candidate.inferred_return, declared_return_rbs: candidate.declared_return_rbs,
          namespace_kinds: candidate.namespace_kinds, class_shells: candidate.class_shells,
          class_superclasses: candidate.class_superclasses
        )
      end

      # Issue #3035 — a file Ruby loads only under a `RUBY_ENGINE` / `RUBY_PLATFORM` / `defined?(…)`
      # require guard is not an ordinary definition for the platform sig-gen cannot pick:
      # `stackprof/truffleruby.rb`'s raising `StackProf.run` stub proposed `-> bot` against the C
      # extension's real signature. {PlatformGuardedFiles} names those files; a candidate from one is
      # demoted when another file also provides the method — the guarded proposal would compete with
      # or duplicate the definition this platform actually loads — or when its inferred return is
      # `bot`, the shape a raising stub takes and never a contract worth writing from a file the
      # current engine may never read. It runs after every demotion — LAST of them — so an earlier
      # pass still sees the guarded candidate as emittable: a platform-conditional override is no
      # "unsigned subclass" ({#demote_overridden_base_methods}), {BotProposalGuard} still reads its
      # `bot` on the discovery tables, and demoting the base for a file this platform never loads
      # would withhold a declaration the guarded file cannot shadow here. It runs BEFORE
      # {#shelter_withheld_classes}, which must see the final emittable set: a class left with
      # nothing to emit only because this pass withheld its last member still needs its shell.
      def demote_platform_guarded(candidates)
        guarded = @platform_guarded_files
        return candidates if guarded.nil? || guarded.empty?

        providers = method_providers(candidates)
        candidates.map do |candidate|
          next candidate unless platform_guarded_demote?(candidate, guarded, providers)

          demoted_candidate(candidate, :platform_guarded)
        end
      end

      # `[class_name, kind, method_name]` → the expanded paths of every candidate providing it, the
      # guarded file's own included — "another definition also provides" is the `!= own` test.
      def method_providers(candidates)
        candidates.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |candidate, acc|
          next if candidate.class_name.nil?

          acc[[candidate.class_name, candidate.kind, candidate.method_name]] <<
            File.expand_path(candidate.path)
        end
      end

      def platform_guarded_demote?(candidate, guarded, providers)
        return false unless Classification::EMITTABLE.include?(candidate.classification)
        return false if candidate.class_name.nil?

        own = File.expand_path(candidate.path)
        return false unless guarded.include?(own)

        slot = [candidate.class_name, candidate.kind, candidate.method_name]
        candidate.inferred_return&.erase_to_rbs == "bot" || providers[slot].any? { |path| path != own }
      end

      # Issue #722 — resolves each recorded superclass token to the class Ruby means by it, and rewrites the
      # emitted spelling when the two differ.
      #
      # `record_superclass` kept the source token verbatim on the reasoning that "RBS resolves it relative to
      # the emitted namespace, matching Ruby's lexical scope". That holds only while the emitted namespace
      # equals the source nesting, and sig-gen FLATTENS: `module Admin; class Record2 < Record` is written
      # out as the compact `class Admin::Record2 < Record`, and RBS resolves a compact header's superclass at
      # the TOP level (verified against the rbs gem), so the emitted token silently re-points at `::Record`
      # where the program means `Admin::Record`. The checker resolves the same declaration correctly, so the
      # generated sidecar contradicted the analyzer that wrote it.
      #
      # Candidate order is Ruby's own for the superclass expression: the header's nesting innermost-first,
      # then the bare name — the reading `Scope#ancestor_name_candidates` owns for the analyzer's class
      # graph. The question here is about the EMITTED tree, so the "is this a class" test is this run's
      # declarations plus the RBS environment rather than the discovery tables; keep the two orders in step.
      def resolve_superclass_spellings(candidates)
        return candidates if @superclass_nestings.empty?

        # Every shell counts here, written or not: the question is which class Ruby means by the token, and the
        # source declares `Lib::Error` whether or not its file is written. Whether the resolved superclass reaches
        # disk is {#demote_unresolvable_superclasses}'s question. Counting only written shells would leave `Error`
        # unresolved, and a top-level `Error` some signature declares would then take it (#2454).
        known = candidates.each_with_object(Set.new) do |candidate, acc|
          acc << candidate.class_name if candidate.class_name
          acc.merge(candidate.class_shells || [])
        end
        rewrites = superclass_rewrites(known)
        return candidates if rewrites.empty?

        candidates.map do |candidate|
          overlap = rewrites.slice(*candidate.class_superclasses.keys)
          next candidate if overlap.empty?

          rebuild_with_superclasses(candidate, candidate.class_superclasses.merge(overlap))
        end
      end

      def superclass_rewrites(known)
        @superclass_nestings.each_with_object({}) do |(full, (nesting, token)), acc|
          next if token.nil? || nesting.empty?

          resolved = resolve_superclass_token(token, nesting, known, full)
          acc[full] = resolved if resolved && resolved != token
        end
      end

      # The first candidate spelling that names a class this run declares or the RBS environment knows, or
      # the token itself when none does — an unresolvable superclass is #735's business, not this pass's.
      #
      # `full` is the class whose header carries the token. Ruby evaluates the superclass expression before the
      # new constant exists, so the innermost candidate `full` itself (`module A; module C; class B < B`, where
      # `A::C::B` is the class being opened) is not yet a candidate: the lookup falls through to `A::B` (#2579).
      def resolve_superclass_token(token, nesting, known, full)
        # A rooted token (`::Hash`) already names one class; the nesting must not capture it (#2459).
        return token if token.start_with?("::")

        base = token.sub(/\[.*\]\z/, "")
        nesting.length.downto(1) do |i|
          candidate = "#{nesting[0, i].join('::')}::#{base}"
          next if candidate == full

          # The arguments {#record_superclass} computed belong to the top-level class of the bare name, so they are
          # computed again for the class the token resolves to: `Hash` inside a `module Foo` declaring a plain
          # `Foo::Hash` takes none (#2459).
          return generic_superclass_spelling(candidate) if known.include?(candidate) ||
                                                           Reflection.rbs_class_known?(candidate,
                                                                                       environment: @environment)
        end
        token
      end

      def rebuild_with_superclasses(candidate, superclasses)
        MethodCandidate.new(
          path: candidate.path, class_name: candidate.class_name, method_name: candidate.method_name,
          kind: candidate.kind, classification: candidate.classification,
          inferred_return: candidate.inferred_return, declared_return_rbs: candidate.declared_return_rbs,
          rbs: candidate.rbs, skip_reason: candidate.skip_reason,
          namespace_kinds: candidate.namespace_kinds, class_shells: candidate.class_shells,
          class_superclasses: superclasses, declared_rbs: candidate.declared_rbs,
          declared_annotations: candidate.declared_annotations
        )
      end

      # Issue #735 — a generated declaration whose superclass chain does not terminate in a class the RBS
      # environment knows is DROPPED rather than emitted.
      #
      # `record_superclass` is right that a subclass declaration must carry its superclass: without it the
      # sidecar misrepresents the class and dispatch degrades. But emitting one the environment cannot
      # resolve is worse than either — `RBS::NoSuperclassFoundError` collapses the class, so every call into
      # it reads `Dynamic[top]` and the whole declaration is a liability. On redmine, `class Principal <
      # ApplicationRecord` (nothing declares `ApplicationRecord`, and nothing could: the chain ends at
      # `ActiveRecord::Base`, which no RBS in the environment carries) collapsed 98 classes on the very next
      # run. A chain that LOOPS is dropped for the same reason, and is the shape that made an
      # `AncestorBuilder` walk recurse until `SystemStackError` (#609).
      #
      # Dropping is the conservative end: no declaration leaves the class exactly as it was before sig-gen
      # ran — source discovery and the plugins still type it. Emitting the class with the superclass merely
      # OMITTED would be the harmful middle: the class becomes RBS-known with only the emitted methods, so
      # every inherited call fires `call.undefined-method`.
      #
      # Demoting a class can leave a file with nothing to write, which takes the class shells riding on it off the
      # emitted set, so the pass repeats until no further class becomes unresolvable. The emitted set only shrinks,
      # so the unresolvable set only grows and the loop ends.
      def demote_unresolvable_superclasses(candidates)
        superclasses = candidates.each_with_object({}) do |candidate, acc|
          (candidate.class_superclasses || {}).each { |name, sup| acc[name] = sup }
        end
        current = candidates
        unresolvable = {}
        loop do
          found = unresolvable_superclass_roots(superclasses, declared_by_run(current))
          return current if found.size == unresolvable.size

          unresolvable = found
          current = candidates.map do |candidate|
            owner = unresolvable_for(candidate.class_name, unresolvable)
            candidate = record_unresolvable_superclass(candidate, owner) if owner
            drop_unresolvable_shells(candidate, unresolvable)
          end
        end
      end

      # Issue #2715 — a nested declaration's class shell rides on a surviving sibling's candidate (`class QueryColumn`
      # beside `class Query < BaseRecord` wrapping `class QueryError`), so demoting the container's own candidates
      # leaves the shell, and the writer renders the container around it with the unresolvable superclass: the next
      # `check` fails `RBS::NoSuperclassFoundError`. A shell inside a demoted class goes with it, like a demoted
      # class's own members, and a demoted candidate sheds them too: a shell left on one would still count as emitted
      # ({#declared_by_run}), so a written subclass of the dropped nested class would fail its build.
      # Writing the container bare instead would make it RBS-known without its ancestry, which
      # a later run (or a path-subset run) would take for a resolvable superclass of its subclasses.
      def drop_unresolvable_shells(candidate, unresolvable)
        shells = (candidate.class_shells || []).to_a
        kept = shells.reject do |name|
          owner = unresolvable_for(name, unresolvable)
          @unresolvable_superclasses[owner.first] ||= owner.last if owner
          owner
        end
        kept.size == shells.size ? candidate : candidate.with_class_shells(kept)
      end

      def unresolvable_superclass_roots(superclasses, emitted)
        superclasses.each_with_object({}) do |(name, _sup), acc|
          root = unresolved_superclass_root(name, superclasses, emitted)
          acc[name] = root if root
        end
      end

      # Everything this run puts on disk, superclass or not: a chain that reaches `class Record` — emitted here, with
      # no superclass of its own — terminates in a class the next run WILL know. Only what the writer is sure to
      # write counts, because a subclass written against a class nothing declares fails its build
      # (`RBS::NoSuperclassFoundError`) on the next run:
      #
      # - a class with a candidate the writer is sure to write ({#written?}). A class whose every method is skipped
      #   is not written, so it does not count (#2437); a class shell on it would close it instead (#2438);
      # - a class shell on a file with such a candidate: a shell on a file whose every method is skipped, already
      #   declared by `sig/`, or a tighter return the writer will not apply never reaches disk (#2454);
      # - the wrapper namespaces of either, which the writer renders around them with their recorded superclasses.
      #
      # Counting too few only demotes a subclass, the output before #2454 (ADR-5).
      def declared_by_run(candidates)
        written = candidates.select { |candidate| written?(candidate) }
        written_paths = written.to_set(&:path)
        declared = Set.new
        written.each { |candidate| declared << candidate.class_name if candidate.class_name }
        candidates.each do |candidate|
          declared.merge(candidate.class_shells || []) if written_paths.include?(candidate.path)
        end
        declared.flat_map { |name| wrapper_names(name) }.to_set | declared
      end

      # `A::B::C` is written inside `A` and `A::B`.
      def wrapper_names(name)
        segments = name.split("::")
        (1...segments.size).map { |n| segments.first(n).join("::") }
      end

      # Whether the writer will put `candidate` on disk: a candidate it is sure to write ({Writer.writes?}), and,
      # when the run writes or compares files (`--write`, `--check`), aimed at a target that writer will write to
      # (#2461). Print, diff and JSON runs have no writer: where a file would go depends on the working directory
      # the writer takes its sig root from, and their output must not.
      def written?(candidate)
        return false unless Writer.writes?(candidate)
        return true if @target_writer.nil?

        target = @target_writer.path_mapper.target_for(candidate.path, class_name: candidate.class_name,
                                                                       method_name: candidate.method_name,
                                                                       kind: candidate.rbs_kind)
        @writable_targets[target] = @target_writer.accepts_target?(target) unless @writable_targets.key?(target)
        @writable_targets[target]
      end

      # A nested class or module goes with its wrapper. `WikiPage::Webhookable`'s declaration is emitted
      # INSIDE `class WikiPage < ApplicationRecord`, so keeping the inner one while dropping the outer emits
      # the unresolvable header anyway — the wrapper is not a candidate of its own and carries no methods,
      # so nothing else would have demoted it.
      def unresolvable_for(class_name, unresolvable)
        return nil if class_name.nil?
        return [class_name, unresolvable[class_name]] if unresolvable.key?(class_name)

        unresolvable.each do |name, root|
          return [name, root] if class_name.start_with?("#{name}::")
        end
        nil
      end

      # The first superclass token on `name`'s recorded chain that neither the RBS environment knows nor this
      # run emits, or nil when the chain terminates in a known class. A chain that revisits a class returns
      # that class's own superclass token — a cycle resolves nowhere.
      def unresolved_superclass_root(name, superclasses, emitted, seen = {})
        superclass = superclasses[name]
        return nil if superclass.nil?
        return superclass if seen[name]

        seen[name] = true
        # The recorded spelling may carry the type arguments {#generic_superclass_spelling} added, and a rooted
        # token its `::` (#2459); the resolvability question is about the class, so it is asked of the bare name.
        base = bare_superclass_name(superclass)
        return nil if Reflection.rbs_class_known?(base, environment: @environment)
        return superclass unless emitted.include?(base)

        unresolved_superclass_root(base, superclasses, emitted, seen)
      end

      def record_unresolvable_superclass(candidate, owner)
        class_name, root = owner
        @unresolvable_superclasses[class_name] ||= root
        MethodCandidate.new(
          path: candidate.path, class_name: candidate.class_name, method_name: candidate.method_name,
          kind: candidate.kind, classification: Classification::SKIPPED,
          skip_reason: :unresolvable_superclass, inferred_return: candidate.inferred_return,
          declared_return_rbs: candidate.declared_return_rbs,
          namespace_kinds: candidate.namespace_kinds, class_shells: candidate.class_shells,
          class_superclasses: candidate.class_superclasses
        )
      end

      # Issue #821 — the SAME type universe `rigor check` analyses against: the project's `sig/`, the plugins,
      # the bundle's per-gem signatures and the `rbs collection`. Built with two keywords only, the generator
      # could not see a gem-declared superclass, and the skip guard above (`record_unresolvable_superclass`)
      # then declined to emit every class descending from one — every Rails model, on a project whose
      # collection was installed and whose `check` read it.
      def build_environment(source_files = [])
        ProjectEnvironment.build(configuration: @configuration, source_files: source_files)
      end

      def resolve_paths(args)
        args.flat_map do |arg|
          # Issue #3486 (review) — a locale-tagged argument names its file only once re-tagged
          # UTF-8; without this the command resolved zero files and exited 0 over no candidates.
          arg = Analysis::PathExpansion.normalize_path_encoding(arg)
          if File.directory?(arg)
            RootedGlob.glob(arg, "**/*.rb")
          elsif File.file?(arg) && arg.end_with?(".rb")
            [arg]
          else
            []
          end
        end.uniq
      end

      # #1154 / #2300 — the project's discovery tables, built once per run over the configured project paths as well
      # as the files sig-gen reads, so a run over one file reads what a `check` of it reads. Every file is indexed
      # over them ({#file_base_scope}): a helper, an ancestor or a constant another file defines resolves as it does
      # under `check` instead of reading ABSENT. The declared-parameter ivar credit reads them whole
      # ({#ivar_writer_scope}).
      def project_tables
        @project_tables ||= Inference::ProjectSeedTables.for_paths(
          ((@resolved_paths || []) + resolve_paths(Array(@configuration.paths))).uniq { |path| File.expand_path(path) }
        )
      end

      # The member layouts stay per-file. sig-gen writes a value class for every `Data.define` / `Struct.new` layout
      # the indexed scope carries ({#collect_meta_layouts}), so a seeded layout would re-emit every value class of the
      # project in every file.
      PER_FILE_TABLES = %i[data_member_layouts struct_member_layouts].freeze
      private_constant :PER_FILE_TABLES

      # #1154 — the declared-parameter ivar credit must see the ivar writers in other files (an ancestor, another
      # object's `instance_variable_set`, a reopening) as `rigor check` does.
      def ivar_writer_scope(base_scope)
        base_scope.with_discovery(base_scope.discovery.with(**project_tables))
      end

      # #1406 — sig-gen keeps the census's own answer: a declared ivar type read back would echo the declaration.
      # #2489 — `base_scope` names the file, so the class-ivar census joins the writes another file's reopening and
      # the class's ancestors make ({Inference::ScopeIndexer::IvarContributions}), as `rigor check`'s does.
      def index_file(root, base_scope)
        Inference::ScopeIndexer.index(
          root, default_scope: base_scope, ivar_writer_scope: ivar_writer_scope(base_scope), declared_ivar_types: false
        )
      end

      # The scope each file is indexed under: the project's tables less the per-file ones ({#project_tables}), and the
      # run's return-memo token (see {#run}), which {#ivar_writer_scope} inherits, so every reading of a callee shares
      # one memo bucket. Built once per run.
      def file_base_scope(environment)
        @file_base_scope ||= begin
          base = Scope.empty(environment: environment)
          tables = project_tables.except(*PER_FILE_TABLES)
          tables = tables.merge(run_generation: @run_generation) if @run_generation
          signed = @include_private ? :all : :default
          base.with_discovery(base.discovery.with(**tables, signed_returns: signed))
        end
      end

      def analyse_file(path, environment)
        source = File.read(path)
        parse_result = Prism.parse(source, filepath: path, version: @configuration.target_ruby)
        return [] unless Analysis::ParseErrorFilter.clean?(parse_result, @configuration.target_ruby)

        scope_index = index_file(parse_result.value, file_base_scope(environment).with_source_path(path))

        reset_file_maps
        @meta_layouts = collect_meta_layouts(scope_index)
        register_meta_classes
        defs = collect_method_definitions(parse_result.value, scope_index)
        definers = definer_table(parse_result.value, defs)
        defs = live_definitions(path, defs, definers)
        # Candidate construction freezes the per-file maps above (see {#build_candidate}), so every registration
        # pass has to be finished before the first `build_candidate` call. Meta members lead the RETURNED order —
        # a value class's members and constructors read first, ahead of the methods its block body defines.
        meta_candidates = live_meta_candidates(path, scope_index, definers)
        candidates_from_defs = defs.filter_map do |def_node, class_name, kind|
          # An analyzer bug typing one def's body must cost only that def's candidate, never the whole
          # `rigor sig-gen` run. The `check` path recovers each *file* this way (worker_session.rb); sig-gen
          # recovers per-def so the rest of the file's candidates still emit.

          classify_collected_def(path, def_node, class_name, kind, scope_index)
        rescue StandardError
          nil
        end
        obs_ivar_map = build_observed_ivar_map(parse_result.value)
        meta_candidates + candidates_from_defs +
          collect_attr_candidates(parse_result.value, path, scope_index, obs_ivar_map, definers)
      end

      # See {#definition_slots}. Returns `defs`.
      def record_definition_slots(path, defs)
        @definition_slots[path] = defs.to_h do |def_node, class_name, kind|
          [def_node.location.start_offset, [class_name, kind, def_node.name]]
        end
        defs
      end

      # Ruby keeps the LAST definition of a name: a `def x` followed by `attr_reader :x` (or the reverse) defines
      # `x` once, and a second `def x` after a `module_function` reset replaces only the instance method. Writing
      # one entry per definition gave RBS a duplicate method definition (#2008, #2023), so every definer of a
      # `(class, kind, name)` slot is recorded with its source offset, and only the last one in a file is written.
      # A module function defines two slots, its singleton copy and its instance method. A `Data.define` or
      # `Struct.new` member is defined before any body that could redefine it, so it ranks first.
      #
      # Only a definer whose statement certainly runs can be last: a direct statement of a `class`, `module` or
      # `class << self` body, of a `Data.define` / `Struct.new` block or of the file ({#walk_statements} records
      # them), or a `def` passed to `private`, `public` or `protected` in such a statement ({#walk_statements}, #2254).
      # One under a condition, in a block or a lambda, or after an uncertain `module_function` reset may not run, as
      # far as this reading tells. A slot such a definer could
      # still take over from the last certain one is contested, and nothing is written for it.
      #
      # @return the definers of each slot as `[offset, certain]` pairs, keyed by `[class_name, kind, method_name]`.
      MEMBER_OFFSET = -1
      private_constant :MEMBER_OFFSET

      def definer_table(root, defs)
        certain = @certain_definers
        table = Hash.new { |h, k| h[k] = [] }
        record_def_definers(defs, certain, table)
        meta_member_slots.each { |slot| table[slot] << [MEMBER_OFFSET, true] }
        ctx = AttrWalkContext.new(definers: [])
        walk_attr_calls(root, [], false, ctx)
        ctx.definers.each do |slot, call_node|
          table[slot] << [call_node.location.start_offset, certain.include?(call_node)]
        end
        table
      end

      def record_def_definers(defs, certain, table)
        defs.each do |def_node, class_name, kind|
          next if class_name.nil?

          definer_slots(def_node, class_name, kind).each do |slot, possible_only|
            table[slot] << [def_node.location.start_offset, !possible_only && certain.include?(def_node)]
          end
        end
      end

      def live_meta_candidates(path, scope_index, table)
        collect_meta_member_candidates(path, scope_index).select do |c|
          live_definer?(table, [c.class_name, c.kind, c.method_name], MEMBER_OFFSET)
        end
      end

      # `[slot, possible_only]` pairs. A `def` after an uncertain `module_function` reset may or may not install a
      # singleton copy, so it is a possible definer of that slot only.
      def definer_slots(def_node, class_name, kind)
        slots = [[[class_name, kind, def_node.name], false]]
        if @module_function_methods.include?(def_node)
          slots << [[class_name, :singleton, def_node.name], false]
        elsif @uncertain_module_function_defs.include?(def_node)
          slots << [[class_name, :singleton, def_node.name], true]
        end
        slots
      end

      def meta_member_slots
        @meta_layouts.flat_map do |class_name, layout|
          MetaClassShape.of(kind: layout.kind, members: layout.member_names, keyword_init: layout.keyword_init)
                        .member_decls.map { |member| [class_name, member.kind, member.method_name] }
        end
      end

      # Whether the definer at `offset` is the one Ruby keeps for `slot`. A slot with a single definer keeps it,
      # certain or not, as before.
      def live_definer?(table, slot, offset)
        entries = table.fetch(slot, [])
        return true if entries.size <= 1

        last_certain = entries.select { |_, certain| certain }.map(&:first).max
        return false if last_certain.nil?
        return false if entries.any? { |entry_offset, certain| !certain && entry_offset > last_certain }

        offset == last_certain
      end

      # The `defs` whose definition Ruby keeps. A module function whose instance method a later definition
      # replaced keeps only its singleton copy (`M.label` still returns the first body), so it is written as
      # `def self.label`. One whose singleton copy was replaced keeps only a private instance method, which
      # sig-gen does not write, so it is dropped.
      # The kept list is recorded as the file's {#definition_slots}.
      def live_definitions(path, defs, table)
        live_defs = defs.filter_map do |def_node, class_name, kind|
          next [def_node, class_name, kind] if class_name.nil?

          slots = definer_slots(def_node, class_name, kind).reject(&:last).map(&:first)
          live = slots.select { |slot| live_definer?(table, slot, def_node.location.start_offset) }
          next [def_node, class_name, kind] if live.size == slots.size
          next nil unless live == [[class_name, :singleton, def_node.name]]

          [def_node, class_name, :singleton]
        end
        record_definition_slots(path, live_defs)
      end

      # The per-file scratch state {#analyse_file} starts each file with.
      def reset_file_maps
        @namespace_kinds = {}
        @module_function_methods = Set.new.compare_by_identity
        @uncertain_module_function_defs = Set.new.compare_by_identity
        @class_shells = Set.new
        @class_superclasses = {}
      end

      # Walks the AST collecting `(def_node, class_name, kind)` tuples for every `def` Rigor can re-type. Slice 1
      # covered instance `def foo` methods inside a nameable `class` / `module` body. Slice 4 extends this to
      # singleton-side methods via `def self.foo` and `class << self; def foo; end`. A plain top-level `def` is
      # collected with a nil class and reported as skipped (#1676); DSL-block defs still degrade silently (no
      # nameable receiver).
      #
      # ADR-14 gap-#3 follow-up tracks two extra pieces during the same walk so the Writer can emit kind-correct
      # RBS without guessing:
      #
      # - `@namespace_kinds[qualified_name]` records whether each segment came from `class Foo` (`:class`) or
      #   `module Foo` (`:module`). Used by the writer's `wrap_in_modules` step to emit the right keyword for
      #   each intermediate segment AND the leaf.
      # - `@module_function_methods` records the `def` nodes a `module_function` (no args) call preceded inside
      #   a module body. The renderer emits `def self?.name` for these, the RBS spelling that matches the dual
      #   instance + singleton dispatch the runtime produces. It is keyed by node, not by name: a later `def` of
      #   the same name after a reset is an ordinary method (#2023).
      def collect_method_definitions(root, scope_index)
        @declared_types = scope_index[root].declared_types
        @walk_root = root
        @in_effect_refinements = nil
        out = []
        @block_depth = 0
        @hook_blocks = {}.compare_by_identity
        @hook_block_prefixes = []
        @certain_bodies = Set.new.compare_by_identity
        @certain_definers = Set.new.compare_by_identity
        mark_certain_body(root.statements)
        walk_defs(root, [], false, false, out)
        out
      end

      def walk_defs(node, prefix, in_singleton_class, module_function_active, out)
        return unless node.is_a?(Prism::Node)

        case node
        when Prism::ClassNode, Prism::ModuleNode
          return if descend_into_namespace?(node, prefix, out)
        when Prism::SingletonClassNode
          # `class << M` inside `module M` opens the same singleton as `class << self` (#3155).
          if node.body && (node.expression.is_a?(Prism::SelfNode) ||
                           Inference::ScopeIndexer.def_receiver_targets_lexical_self?(node.expression, prefix))
            mark_certain_body(node.body)
            walk_defs(node.body, prefix, true, false, out)
            return
          end
        when Prism::DefNode
          collect_def_node(node, prefix, in_singleton_class, module_function_active, out)
          return
        when Prism::ConstantWriteNode
          body = meta_block_body(node, prefix)
          if body
            mark_certain_body(body)
            walk_defs(body, prefix + [node.name.to_s], false, false, out)
            return
          end
        when Prism::StatementsNode
          walk_statements(node, prefix, in_singleton_class, module_function_active, out)
          return
        end

        walk_def_children(node, prefix, in_singleton_class, module_function_active, out)
      end

      # #1676 — a block body is a DSL scope, not the file's top level, so a `def` inside one is not reported
      # as a top-level def. Neither is a `def` in `class << obj` (a non-`self` singleton body reaches here,
      # the `self` one returns above): it defines a singleton method on `obj`, not a private `Object` method.
      def walk_def_children(node, prefix, in_singleton_class, module_function_active, out)
        return if refine_block_call?(node)
        # #2259 — a `def` in `class_methods do … end` (ActiveSupport::Concern) defines a method of the including class's
        # singleton, not of this module. Omitted, not written class-side: no precedent places it on the singleton.
        return if class_methods_block?(node)

        in_block = node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode) ||
                   node.is_a?(Prism::SingletonClassNode)
        @block_depth += 1 if in_block
        hook_block = @hook_blocks.key?(node)
        @hook_block_prefixes.push(prefix) if hook_block
        node.rigor_each_child do |child|
          walk_defs(child, prefix, in_singleton_class, module_function_active, out)
        end
        @hook_block_prefixes.pop if hook_block
        @block_depth -= 1 if in_block
      end

      # Issue #3015 — the `included do … end` / `prepended do … end` statements of a body that runs `extend
      # ActiveSupport::Concern`: Ruby runs the block in the includer's class body, so a `def self.x` or `class << self`
      # def there is the includer's singleton method, not the module's, and {#collect_def_node} leaves it out.
      def mark_hook_blocks(namespace_node, prefix)
        body = namespace_node.body
        return unless namespace_node.is_a?(Prism::ModuleNode) && Inference::ScopeIndexer.concern_body?(body, prefix)

        body.body.each do |statement|
          next unless statement.is_a?(Prism::CallNode) && statement.receiver.nil? &&
                      %i[included prepended].include?(statement.name) && statement.block.is_a?(Prism::BlockNode)

          @hook_blocks[statement] = true
        end
      end

      # [#722](https://github.com/rigortype/rigor/issues/722) residue 3 — the qualified name is built by
      # `Source::ConstantPath.declaration_prefix`, the same reader the engine's declaration walks use, so a
      # ROOTED header re-anchors here too. Appending the rendered name to the enclosing prefix wrote
      # `class ::Foo` inside `module MyApp` out as `MyApp::Foo` — sig-gen's own copy of #708, and the one
      # copy that persists its answer into a file the user keeps.
      #
      # `prefix` stays the nesting the header is WRITTEN in for {#record_superclass}: `::` re-anchors the
      # declaration, not the superclass expression beside it, which Ruby still evaluates in the enclosing cref.
      def descend_into_namespace?(node, prefix, out)
        # Issue #1518 — a `class self::X` / `module self::X` the indexer declined (`self` is opaque, as under
        # `REGISTRY.first.class_eval`) names no class, so its body must not be written out under the lexical
        # `X`. The indexer's identity table is the single source of that decision.
        return true if declined_self_header?(node)

        child_prefix = Source::ConstantPath.declaration_prefix(prefix, node.constant_path)
        return false unless child_prefix

        full = child_prefix.join("::")
        @namespace_kinds[full] = node.is_a?(Prism::ClassNode) ? :class : :module
        @source_classes << full if node.is_a?(Prism::ClassNode)
        record_superclass(node, full, prefix)
        walk_namespace_body(node, child_prefix, out)
        true
      end

      # Issue #1763 — a `def` (or an `attr_*`) in a `refine X do … end` block defines a method of the refinement
      # module, not of the namespace the block is written in, and RBS has no declaration for a refinement, so both
      # walks skip the whole block: writing `def shout: () -> String` under the enclosing module declared a method
      # that module does not have. Statement and value position alike, since the walks descend every child. The
      # skip is silent, as for a top-level `def`: a `sig.skipped.*` row would name the enclosing class, the very
      # misattribution this avoids. A `refine` call the engine reads as a class's own method (`Class` undefines
      # `refine`, #1689) walks as any other block, as the engine treats it.
      def refine_block_call?(node)
        return false unless node.is_a?(Prism::CallNode) && Inference::ScopeIndexer.refine_call?(node)

        @in_effect_refinements ||= Inference::InEffectRefinements.new(@walk_root)
        !@in_effect_refinements.class_body_refine?(node)
      end

      # A block call whose members are not this class body's: a `refine` block (#1763), and a `class_methods` block
      # (#2259), whose members belong to the including class's singleton.
      def skipped_block_call?(node)
        refine_block_call?(node) || class_methods_block?(node)
      end

      def class_methods_block?(node)
        node.is_a?(Prism::CallNode) && node.receiver.nil? && node.name == :class_methods &&
          node.block.is_a?(Prism::BlockNode)
      end

      def declined_self_header?(node)
        path = node.constant_path
        path.is_a?(Prism::ConstantPathNode) && path.parent.is_a?(Prism::SelfNode) &&
          !@declared_types.key?(path)
      end

      # ADR-14: a generated subclass declaration MUST carry its superclass, or the sidecar `sig/` misrepresents
      # the class (inherited members vanish → receiver dispatch degrades to `Dynamic`) and, worse, a nested
      # reference to an inherited type re-declares the class as a bare namespace on the RBS side and can
      # collapse the whole env (the 2026-07-04 redmine `GitAdapter < AbstractAdapter` crash). Only a plain
      # constant superclass is emittable: `class X < Foo` / `class X < Foo::Bar` yields the source token verbatim
      # (RBS resolves it relative to the emitted namespace, matching Ruby's lexical scope). A computed
      # superclass (`Class.new`, any other `CallNode`) is left unrecorded — a `Data.define` / `Struct.new` one is
      # already carried by {#register_meta_classes}, and the rest are un-representable, where guessing would
      # misfold.
      def record_superclass(node, full, prefix)
        return unless node.is_a?(Prism::ClassNode)

        superclass = qualified_constant_path(node.superclass)
        return if superclass.nil?

        # Issue #722 — the nesting the header is WRITTEN in, kept whole-run (not per-file scratch) because
        # the name it resolves to may be a class another file declares. Resolved once every file has been
        # walked, in {#resolve_superclass_spellings}.
        spelling = generic_superclass_spelling(superclass)
        # Issue #2579 — a token that names the class being opened (`class A::B < A::B`, or a top-level `class B < B`
        # with nothing else of that name) would write a self-superclass, which RBS rejects as a recursive ancestor.
        # No superclass is safer than that, so the declaration is written without one.
        return if bare_superclass_name(spelling) == full

        # The token rides along because `@class_superclasses` is per-FILE scratch, reset before the next
        # file, while this table is whole-run.
        @superclass_nestings[full] = [prefix.dup, spelling]
        @class_superclasses[full] = spelling
        register_core_subclass_shell(full, prefix, superclass)
      end

      # Issue #2224 — a subclass of a core or stdlib class got a declaration only when it had a method of its own to
      # emit, so after `class MyHash < Hash; end` a method returning one was written `-> MyHash` against a class no
      # signature declared, and `rbs validate` failed with `NoTypeFoundError`. As a class shell it is declared
      # `class MyHash < ::Hash[untyped, untyped]` beside the file's other declarations. A class the RBS environment
      # already declares (the project's `sig/`, an earlier run) is left to that declaration, and a superclass the
      # header's nesting shadows is not core's: `Hash` inside a `module Foo` that declares `Foo::Hash` is the project's.
      # A rooted `::Hash` names core's class whatever the nesting declares, so the shadow cannot capture it (#2459).
      def register_core_subclass_shell(full, prefix, superclass)
        return if class_known?(full)

        bare = bare_superclass_name(superclass)
        return unless @environment&.rbs_loader&.core_or_stdlib_class?(bare)

        unless superclass.start_with?("::")
          namespaces = TypeNameQualification.enclosing_namespaces(prefix.join("::"))
          return if TypeNameQualification.shadowed?(bare.split("::").first, namespaces, method(:declared_constant?))
        end

        @class_shells << full
      end

      # The class a recorded superclass token names, as the fully qualified key every class-name set and the RBS
      # loader use: the type arguments {#generic_superclass_spelling} added and a rooted token's `::` both dropped.
      def bare_superclass_name(token)
        token.sub(/\[.*\]\z/, "").delete_prefix("::")
      end

      # Issue #735 — a GENERIC superclass has to be written with its arguments. `class Entries < Array`
      # yields `RBS::InvalidTypeApplicationError: ::Array expects parameters [unchecked out E], but given
      # args []`, which fails the build for that class exactly as an unresolvable superclass does — redmine
      # subclasses `Array` five times. The element type is not something this pass can infer, so it is
      # `untyped`: the subclass's OWN methods are what sig-gen is here to record, and `Array[untyped]` keeps
      # the inherited surface resolving instead of collapsing the class.
      def generic_superclass_spelling(superclass)
        loader = @environment&.rbs_loader
        return superclass if loader.nil?

        arity = loader.class_type_param_names(bare_superclass_name(superclass)).size
        return superclass if arity.zero?

        "#{superclass}[#{(['untyped'] * arity).join(', ')}]"
      rescue StandardError
        superclass
      end

      # The ADR-48 member layouts for this file, in one table keyed by qualified class name. Reading the engine's
      # own tables instead of re-recognising `Data.define` / `Struct.new` here is what keeps sig-gen's view of a
      # value class from drifting from the analyser's: the walker that populates them ({Inference::ScopeIndexer})
      # already covers the constant-assigned form (`Point = Data.define(:x, :y)`), the named-subclass form
      # (`class Point < Data.define(:x, :y)`), a `::Data` receiver, and the `keyword_init:` flag. sig-gen's earlier
      # private recogniser covered none of the last three and was the reason #227's output was wrong rather than
      # merely thin.
      MetaLayout = Data.define(:kind, :member_names, :keyword_init)
      private_constant :MetaLayout

      def collect_meta_layouts(scope_index)
        scope = scope_index.each_value.first
        return {} if scope.nil?

        layouts = {}
        scope.data_member_layouts.each do |name, members|
          layouts[name] = MetaLayout.new(kind: :data, member_names: members, keyword_init: false)
        end
        scope.struct_member_layouts.each do |name, layout|
          layouts[name] = MetaLayout.new(kind: :struct, member_names: layout[:members],
                                         keyword_init: layout[:keyword_init])
        end
        layouts
      end

      # ADR-14 gap-#3 (e): a `Const = Data.define(...)` / `Const = Struct.new(...)` assignment declares a class the
      # source never spells with a `class` keyword — the runtime stamps an anonymous class at the rvalue and binds
      # it to `Const` — so the generated RBS needs an explicit `class Const` of its own. Without it, references to
      # `Const` in a return type fail to resolve under Steep (the canonical case is
      # `GemResolver::Resolved | GemResolver::Unresolvable`, where `Unresolvable = Data.define(:gem_name, :reason)`).
      #
      # Every layout-carrying class therefore gets the `class` keyword in `@namespace_kinds` (so the leaf wins over
      # the intermediate-segment `module` default), its `::Data` / `::Struct[untyped]` ancestry, and a `@class_shells`
      # entry so the writer declares it even when every member candidate is suppressed as already-declared. The
      # named-subclass form is registered too: its `class` keyword is not in question, but its computed superclass
      # is exactly what {#record_superclass} refuses to guess at.
      def register_meta_classes
        @meta_layouts.each do |class_name, layout|
          @namespace_kinds[class_name] = :class
          @class_shells << class_name
          @source_classes << class_name
          @class_superclasses[class_name] = MetaClassShape::SUPERCLASSES.fetch(layout.kind)
          # Issue #3496 (review) — the whole-run nestings too, or a plain subclass of the meta class
          # (`class Sub < MyData`) has no recorded link the chain walk can follow to `::Data`.
          @superclass_nestings[class_name] ||=
            [class_name.split("::")[0..-2], MetaClassShape::SUPERCLASSES.fetch(layout.kind)]
        end
      end

      # The `do ... end` body of a `Const = Data.define(...) do ... end` assignment, when `Const` carries a layout.
      # Defs inside that block bind on `Const`, NOT on the enclosing namespace — the runtime `class_eval`s the block
      # into the anonymous class it just stamped. Attributing them to the enclosing namespace is what made sig-gen
      # report `VoidOrigin#label` against `Rigor::Inference` and then, because a method-bearing leaf defaults to the
      # `class` keyword, redeclare that module as a class (#227).
      def meta_block_body(node, prefix)
        return nil unless node.value.is_a?(Prism::CallNode)
        return nil unless @meta_layouts.key?((prefix + [node.name.to_s]).join("::"))

        block = node.value.block
        block.body if block.is_a?(Prism::BlockNode)
      end

      # Module / class bodies are walked through the `walk_statements` path so `module_function` (no-args)
      # encountered as one statement applies to every subsequent sibling def in the same body. The directive is
      # module-scoped semantically — classes inherit `module_function` via `Module`'s ancestor chain but don't
      # honour it the same way at runtime, so tracking is only meaningful inside `ModuleNode` bodies. Generator
      # emits `def self?.name` for the marked defs.
      def walk_namespace_body(namespace_node, prefix, out)
        return if namespace_node.body.nil?

        mark_certain_body(namespace_node.body)
        mark_hook_blocks(namespace_node, prefix)
        walk_defs(namespace_node.body, prefix, false, false, out)
      end

      # A body whose direct statements certainly run when it does ({#definer_table}): its statement list unless the
      # body has a `rescue` clause, and its `ensure` clause. A `rescue` or `else` clause may not run.
      def mark_certain_body(body)
        return @certain_bodies << body unless body.is_a?(Prism::BeginNode)

        # With a `rescue`, a statement before a definer can raise and skip it, so the main list is not certain.
        @certain_bodies << body.statements if body.statements && body.rescue_clause.nil?
        @certain_bodies << body.ensure_clause.statements if body.ensure_clause&.statements
      end

      # The directive's reach is {Inference::ModuleFunctionState.each_sig_gen_statement}.
      def walk_statements(stmts_node, prefix, in_singleton_class, module_function_active, out)
        certain_body = @certain_bodies.include?(stmts_node)
        Inference::ModuleFunctionState.each_sig_gen_statement(stmts_node.body,
                                                              module_function_active) do |stmt, active|
          if certain_body
            @certain_definers << stmt
            # A `begin … end` statement's body (and `ensure`) runs whenever the statement does.
            mark_certain_body(stmt) if stmt.is_a?(Prism::BeginNode)
            # A `def` passed to a visibility call (`private def x`, #2254) runs with its statement.
            @certain_definers.merge(Inference::ModuleFunctionState.visibility_call_defs(stmt))
          end
          walk_defs(stmt, prefix, in_singleton_class, active, out)
        end
      end

      def collect_def_node(node, prefix, in_singleton_class, module_function_active, out)
        if prefix.empty?
          # #1676 — a plain top-level `def` defines a private `Object` method. It is surfaced as a skipped
          # candidate (no class to write it under) rather than dropped; `def self.x` and block-body defs stay
          # unreported.
          out << [node, nil, :instance] if node.receiver.nil? && !in_singleton_class && @block_depth.zero?
          return
        end

        # `def Foo.x` inside `module Foo` is `def self.x` (#2950), and a def on another object's singleton is no method
        # of this class (#3155); the rule is the one check indexes defs by.
        kind = Inference::ScopeIndexer.def_side(node, prefix, in_singleton_class)
        return if kind.nil?
        return if kind == :singleton && @hook_block_prefixes.last == prefix

        class_name = prefix.join("::")
        if Inference::ModuleFunctionState.sig_gen_module_function?(module_function_active, kind)
          @module_function_methods << node
        elsif Inference::ModuleFunctionState.sig_gen_uncertain?(module_function_active, kind)
          @uncertain_module_function_defs << node
        end
        out << [node, class_name, kind]
      end

      # Wraps `MethodCandidate.new` so every candidate carries the per-file `@namespace_kinds` map AND the
      # `@class_shells` set — the Writer's nested-syntax emission consults both to pick `module` vs `class` for
      # each segment and to emit empty `Const = Data.define(...)` declarations.
      #
      # It is also where every rendered line is PARSED before it can leave the generator (see
      # {SigGen::RbsValidity}). This is the one construction point all candidates pass through, so guarding it
      # covers every mode — `--print`, `--diff`, `--write`, and the MCP surface — rather than each emit site
      # separately. A line `rbs` rejects demotes the candidate to `:skipped` instead of being emitted: a
      # signature we cannot parse is worse than no signature, because it takes the whole FILE down with it
      # (the consumer quarantines it, so every other type in that file vanishes too).
      def build_candidate(**fields)
        fields = demote_non_utf8(fields) || demote_unrenderable(fields)
        MethodCandidate.new(
          namespace_kinds: @namespace_kinds,
          class_shells: @class_shells.to_a,
          class_superclasses: @class_superclasses,
          **fields
        )
      end

      # An `.rbs` file is UTF-8, so a line that holds a name in another encoding cannot be written: its raw bytes would
      # make the whole file unreadable (#4222). Nil when the line can be. {Utf8Names} is the same rule for the
      # class around it.
      def demote_non_utf8(fields)
        return nil if fields[:rbs].nil? || Source::Utf8Text.utf8?(fields[:rbs])

        fields.merge(classification: Classification::SKIPPED, skip_reason: :non_utf8_name, rbs: nil)
      end

      def demote_unrenderable(fields)
        error = RbsValidity.method_line_error(fields[:rbs])
        return fields if error.nil?

        @unrenderable << UnrenderableMethod.new(
          path: fields[:path], class_name: fields[:class_name],
          method_name: fields[:method_name], rbs: fields[:rbs], error: error
        )
        fields.merge(
          classification: Classification::SKIPPED, skip_reason: :unrenderable_rbs, rbs: nil
        )
      end

      # Returns "def self." (kind: :singleton), "def self?." (instance method declared inside a
      # `module_function` region — both instance + singleton dispatch at runtime), or "def " (plain instance).
      def method_def_prefix(def_node, kind)
        return "def self." if kind == :singleton
        return "def self?." if @module_function_methods.include?(def_node)

        "def "
      end

      # Slice-4 follow-up surfaced by the Rigor self-dogfood: most `lib/rigor/cli/*` files have a small public
      # surface (`run`) and many private helpers. Emitting the private helpers into a `sig/` file is noise —
      # private methods are implementation details, not part of the type contract downstream consumers (Steep,
      # IDE, gem users) read. The default now skips private and protected methods; the `:include_private` flag
      # restores the slice-4 behaviour for callers that want every method.
      #
      # A module function renders as `def self?.name`, which RBS reads as a public singleton method and a private
      # instance method, so a `private` written before the `module_function` toggle does not exclude it (#1968).
      def visibility_excludes?(def_node, class_name, kind, scope_index)
        return false if kind == :singleton
        return false if @include_private
        return false if @module_function_methods.include?(def_node)

        scope = scope_index[def_node] || scope_index.each_value.first
        return false if scope.nil?

        visibility = scope.discovered_method_visibility(class_name, def_node.name)
        %i[private protected].include?(visibility)
      end

      # Ruby's `initialize` return value is never meaningful; the conventional RBS spelling is `() -> void`. The
      # body-typing path types the last expression (often an ivar assignment whose rvalue happens to be `[]` /
      # `{}`), which produces nonsense return types.
      #
      # Skipping `initialize` entirely is correct ONLY for default constructors — the
      # `Object#initialize: () -> void` RBS fallback then covers the lookup. When the class has a non-trivial
      # `initialize(argv:, ...)` (i.e. any parameter), partial-class sigs trip Steep's method-parameter-mismatch
      # check: Steep sees the runtime `def initialize(...)` and compares against the inherited
      # `Object#initialize: () -> void`. The mismatch surfaces a `Ruby::MethodParameterMismatch` warning even
      # when `rigor check` itself is clean.
      #
      # A default constructor is skipped (`classify_def` returns nil for it); a non-trivial one is not, and
      # {#initialize_stub_candidate} emits a permissive `(<param shape>) -> void` stub matching the runtime
      # parameter list.
      def initialize_excludes?(def_node, kind)
        return false unless kind == :instance
        return false unless def_node.name == :initialize

        # Default constructor with no params — skip; the Object#initialize RBS fallback covers it.
        params = def_node.parameters
        params.nil? || trivial_initialize_params?(params)
      end

      def trivial_initialize_params?(params)
        return true unless params.is_a?(Prism::ParametersNode)

        params.requireds.empty? && params.optionals.empty? &&
          params.rest.nil? && params.keywords.empty? &&
          params.keyword_rest.nil? && Source::BlockParameter.of(params).nil?
      end

      def non_trivial_initialize?(def_node, kind)
        kind == :instance && def_node.name == :initialize && !trivial_initialize_params?(def_node.parameters)
      end

      # Emits `def initialize: (<shape>) -> void`. The return is always `void` because Ruby's `initialize`
      # return value is never meaningful. The parameter list mirrors the runtime shape through the same
      # {#render_param_list} every other def renders with.
      #
      # When `--params=observed` populates `@observations` for `[class_name, :initialize]` (via the
      # `ObservationCollector`'s `.new` → `:initialize` routing), positional and keyword arg types come from the
      # per-position / per-keyword union of observed types; otherwise every position keeps `untyped` per ADR-5
      # clause 2.
      #
      # Issue #1436 — a constructor the class's own `sig/` already declares is `equivalent`, like any other
      # declared member, unless the stub clears an `untyped` the declaration still carries: that is the
      # `--params=observed` upgrade `--overwrite` applies ({Writer.fewer_untyped?}, the writer's own test).
      # Without observations the stub is all `untyped` and never qualifies, so it is never listed as new.
      def initialize_stub_candidate(path, def_node, class_name, scope)
        params = def_node.parameters
        rbs = "def initialize: (#{render_param_list(params, class_name, :initialize)})" \
              "#{block_signature_suffix(params)} -> void"
        method_def = lookup_existing_method(class_name, :initialize, :instance, scope&.environment, scope)
        member = signature_member(method_def, class_name)
        if member && !Writer.fewer_untyped?(rbs, member.location&.source.to_s)
          declared = declares_void?(method_def) ? VOID_RETURN_RBS : build_declared_return(method_def)&.erase_to_rbs
          return equivalent(path, def_node, class_name, :instance, Type::Combinator.untyped, declared)
        end

        build_candidate(
          path: path, class_name: class_name, method_name: :initialize,
          kind: :instance, classification: Classification::NEW_METHOD,
          inferred_return: Type::Combinator.untyped, rbs: rbs
        )
      end

      # The RBS parameter list of a def, mirroring its runtime shape position by position: `untyped` per
      # required positional, `?untyped` per optional, `*untyped` for a rest, one `untyped` per trailing
      # positional after the rest, `name: untyped` / `?name: untyped` per keyword, `**untyped` for a keyword
      # rest, and `*untyped, **untyped` for `...` forwarding (its block half is {#block_signature_suffix}'s).
      # `**nil` declares that no keywords are accepted, which RBS cannot spell, so it renders nothing.
      #
      # Per ADR-5 clause 2 every position is `untyped` unless `--params=observed` supplied call-site
      # observations, in which case each leading positional and each keyword carries the union of the types the
      # arity-compatible observations passed there ({#arity_matched_observations}). The rest, the trailing
      # positionals and the keyword rest stay `untyped`: an observation does not say which of its arguments the
      # splat absorbed. Before #778 only `initialize` rendered through this path and every other def with a
      # shape beyond required positionals was skipped as `sig.skipped.complex-shape`.
      def render_param_list(params, class_name, method_name)
        return "" unless params.is_a?(Prism::ParametersNode)

        observations = arity_matched_observations(class_name, method_name, params)
        parts = []
        params.requireds.each_index { |i| parts << positional_type(observations, i, "", class_name) }
        offset = params.requireds.size
        params.optionals.each_index { |i| parts << positional_type(observations, offset + i, "?", class_name) }
        parts << "*untyped" if params.rest
        parts.concat(Array.new(params.posts.size, "untyped"))
        params.keywords.each { |kw| parts << render_keyword_param(kw, observations, class_name) }
        parts.concat(keyword_rest_parts(params))
        parts.join(", ")
      end

      def keyword_rest_parts(params)
        case params.keyword_rest
        when Prism::ForwardingParameterNode
          # `...` forwards positionals as well as keywords; a rest already rendered covers the former.
          params.rest ? ["**untyped"] : ["*untyped", "**untyped"]
        when Prism::KeywordRestParameterNode then ["**untyped"]
        else []
        end
      end

      # The RBS block suffix for a `def` that takes a `&block` parameter, e.g. ` ?{ (*untyped) -> untyped }`.
      # A block belongs AFTER the parameter parens in RBS (`(params) ?{ block } -> ret`), not inside them —
      # emitting it as a comma-joined member produced `(**untyped, ?{ (?) -> void })`, which RBS rejects
      # (`optional keyword argument type is expected`) and which then collapsed the whole env build. sig-gen
      # never observes the block's own signature, so it is rendered maximally lenient (ADR-5): an optional
      # block (`?{`, since a `&block` need not be passed) taking `*untyped` and returning `untyped`. `...`
      # forwards a block too and gets the same suffix. Returns "" when the method takes no block.
      def block_signature_suffix(params)
        return "" unless params.is_a?(Prism::ParametersNode)
        return "" unless Source::BlockParameter.of(params) || params.keyword_rest.is_a?(Prism::ForwardingParameterNode)

        " ?{ (*untyped) -> untyped }"
      end

      # Observations under `[class_name, method_name]` whose positional arity the def accepts: at least its
      # required count (leading plus trailing), and, unless a rest or `...` absorbs the surplus, at most
      # required plus optional. An arity outside that window describes a different overload the signature
      # cannot express, so it says nothing about these positions. #778 widened the window for ordinary defs
      # from the exact required count — `def optional(text = "x")` called as `optional` AND as `optional("y")`
      # now credits both call sites.
      def arity_matched_observations(class_name, method_name, params)
        return [] if @observations.empty?

        list = @observations[[class_name, method_name]] || []
        min = params.requireds.size + params.posts.size
        max = unbounded_positionals?(params) ? Float::INFINITY : min + params.optionals.size
        list.select { |obs| obs.positional.size.between?(min, max) }
      end

      def unbounded_positionals?(params)
        !params.rest.nil? || params.keyword_rest.is_a?(Prism::ForwardingParameterNode)
      end

      # A bare union is a valid positional type in RBS (`(String | Integer, ?String | Integer)`), so unlike the
      # return position it is not parenthesised.
      def positional_type(observations, index, prefix, owner = nil)
        types = observations.filter_map { |obs| obs.positional[index] }
        "#{prefix}#{union_erase(widen_observed_params(types), owner: owner)}"
      end

      def render_keyword_param(keyword, observations, owner = nil)
        optional_marker = keyword.is_a?(Prism::OptionalKeywordParameterNode) ? "?" : ""
        types = observations.filter_map { |obs| obs.keyword[keyword.name] }
        rendered = types.empty? ? "untyped" : paren_wrap_union(union_erase(widen_observed_params(types), owner: owner))
        "#{optional_marker}#{keyword.name}: #{rendered}"
      end

      # #2254 — an observed argument is one call's value, so a literal (`"hello"`) proposes its class (`String`), as
      # {#widen_value_literals} does for a return. Widening always: a parameter the body only compares against a
      # literal (a discriminant) is widened too, which loses precision and never adds a false positive.
      def widen_observed_params(types)
        types.map { |type| widen_value_literals(type) }
      end

      # Issue #2459 — a ROOTED path (`::Hash`, `::A::B`) keeps its leading `::`: it names exactly one class, and the
      # passes after {#record_superclass} must not re-resolve it against the header's nesting, where a project
      # `Foo::Hash` would capture it. Every pass that compares the token against class names strips the anchor.
      def qualified_constant_path(constant_path)
        case constant_path
        when Prism::ConstantReadNode
          constant_path.name.to_s
        when Prism::ConstantPathNode
          name = constant_path.name&.to_s
          return nil if name.nil?
          return "::#{name}" if constant_path.parent.nil?

          parent = qualified_constant_path(constant_path.parent)
          parent ? "#{parent}::#{name}" : name
        end
      end

      # #1676 — a top-level `def` is collected with no class; it is reported, never typed.
      def classify_collected_def(path, def_node, class_name, kind, scope_index)
        return skipped(path, def_node, class_name, kind, :top_level_def) if class_name.nil?
        if @uncertain_module_function_defs.include?(def_node)
          return skipped(path, def_node, class_name, kind, :uncertain_module_function)
        end

        classify_def(path, def_node, class_name, kind, scope_index)
      end

      def classify_def(path, def_node, class_name, kind, scope_index)
        return nil if visibility_excludes?(def_node, class_name, kind, scope_index)
        return nil if initialize_excludes?(def_node, kind)

        inline_skip = inline_skip_reason(path, class_name, def_node.name, kind)
        return skipped(path, def_node, class_name, kind, inline_skip) if inline_skip

        inline = inline_declarations.lookup(path, class_name, def_node.name, kind)
        return inline_def_candidate(path, def_node, class_name, kind, scope_index, inline) if inline&.declared?

        if non_trivial_initialize?(def_node, kind)
          return initialize_stub_candidate(path, def_node, class_name, scope_index[def_node])
        end

        inferred = infer_return_type(def_node, scope_index)
        return skipped(path, def_node, class_name, kind, :untyped_return) if inferred.nil? || dynamic_top?(inferred)

        inferred = widen_if_overridden(inferred, def_node, class_name, kind, scope_index)
        environment = scope_index[def_node]&.environment
        method_def = lookup_existing_method(class_name, def_node.name, kind, environment, scope_index[def_node])

        if method_def.nil?
          new_method_candidate(path, def_node, class_name, kind, inferred)
        else
          compare_against_declared(path, def_node, class_name, kind, inferred, method_def)
        end
      end

      # #3777 — a literal return (`-> false`, `-> 1`, `-> [1, :a]`) of an overridden method is only the default the
      # overrides replace, and a `sig/` line spelling it would make every call fold to it, so each literal is widened
      # to its class ({#widen_value_literals}: `false` to `bool`, `1` to `Integer`). Overridden is either reading:
      # the engine's, which declines the same fold at a self-call ({Inference::ExpressionTyper#degrade_if_overridable},
      # its predicate asked here so the two cannot drift) and counts a related class's or module's own `def`; or
      # {BotProposalGuard#overridden?}, #3029's, which also counts `define_method`, a prepended module, a module
      # included later and an extending class's singleton method. Widening more is the safe direction (ADR-5). A
      # literal with no RBS literal spelling (a `Float`, a `Regexp`) already erases to its class; `nil` has none to
      # widen to and stays.
      def widen_if_overridden(inferred, def_node, class_name, kind, scope_index)
        typer = Inference::ExpressionTyper.new(scope: scope_index[def_node] || scope_index.each_value.first)
        overridden = typer.overridden_value_return?(inferred, class_name, def_node.name, kind) ||
                     bot_proposal_guard.overridden?(class_name, def_node.name, kind)
        overridden ? widen_value_literals(inferred) : inferred
      end

      # #3029's reading of which methods the analysed code overrides, built once per run over {#project_tables}.
      def bot_proposal_guard
        @bot_proposal_guard ||= BotProposalGuard.new(project_tables)
      end

      # ADR-112 WD4 — the inline declarations of every analysed file, read once per run. See
      # {InlineDeclarations} for why the synthesized text rather than the environment.
      def inline_declarations
        @inline_declarations ||= InlineDeclarations.build(@environment, whole_project: whole_project_environment?)
      end

      # The environment this run built reads exactly the project's files, every file of the configured paths and no
      # other, so it holds each inline declaration a wildcard `use` can import. Not when the run reads a file outside
      # them (its neighbours there are unread), which includes every file when the configured paths name none (the
      # project lives where `paths:` does not look), nor for a prebuilt environment.
      def whole_project_environment?
        return false if @prebuilt_environment

        configured = resolve_paths(Array(@configuration.paths)).to_set { |path| File.expand_path(path) }
        (@resolved_paths || []).to_set { |path| File.expand_path(path) } == configured
      end

      # Why an inline-declared member is skipped, or nil: the inline reader dropped what the author wrote on it
      # (ADR-141 WD3), or the project keeps every inline-declared member out of `sig/` (ADR-112 WD4).
      def inline_skip_reason(path, class_name, method_name, kind)
        return :inline_not_read if inline_declarations.not_read?(path, class_name, method_name, kind)
        return :inline_import_unresolved if inline_declarations.import_unresolved?(path, class_name, method_name, kind)

        :inline_declared if skip_inline_declared? && inline_declarations.lookup(path, class_name, method_name, kind)
      end

      def skip_inline_declared?
        @configuration.sig_gen_inline_declared == :skip
      end

      # ADR-112 WD4 — a `def` the author declared inline is written from that declaration, as rbs-inline reads it,
      # not from what the body infers: `rigor check` reads the `sig/` member beside the inline one (ADR-112 WD5),
      # so a line built from inference (`untyped` parameters, a return the body happens to prove) would override
      # or contradict the contract the author wrote beside the code.
      #
      # The one inferred part is a return the author left unwritten (`# @rbs name: String`, no `return:`) —
      # ADR-107's mixed provenance, parameters authored and return generated — filled from the body; a body that
      # types as `untyped` there is skipped exactly as an undeclared one is. `initialize` returns `void` by
      # definition, whatever its last expression is.
      def inline_def_candidate(path, def_node, class_name, kind, scope_index, inline)
        types = inline.method_types
        return_defaulted = inline.return_inferred
        if return_defaulted && initialize_def?(def_node, kind)
          void = ::RBS::Types::Bases::Void.new(location: nil)
          types = types.map { |mt| defaulted_return?(mt) ? with_return_type(mt, void) : mt }
          return_defaulted = false
        end

        scope = scope_index[def_node]
        method_def = lookup_existing_method(class_name, def_node.name, kind, scope&.environment, scope)
        head = "#{method_def_prefix(def_node, kind)}#{def_node.name}: "
        if return_defaulted
          return mixed_provenance_candidate(path, def_node, class_name, kind, scope_index, inline, method_def, head)
        end

        inline_candidate(path, class_name, def_node.name, kind, head + types.join(" | "), inline, method_def)
      end

      # A parameter-only annotation (`# @rbs name: String`, no `return:`): parameters authored, return inferred.
      # Only the authored half is weighed against `sig/`. When the parameters differ the method is refused, even
      # under `--overwrite` — the body is typed under the parameters the environment binds, which are `sig/`'s
      # once it declares the member, so a return inferred for the new line would describe parameters about to
      # change. When they match, the return is an ordinary inferred proposal: {#compare_against_declared}
      # leaves a declared `void`, a deliberately wider type and a declined literal alone, and proposes a
      # strictly narrower return as `tighter-return`, spelled with the authored parameters.
      def mixed_provenance_candidate(path, def_node, class_name, kind, scope_index, inline, method_def, head) # rubocop:disable Metrics/ParameterLists
        types = inline.method_types
        existing = signature_member(method_def, class_name)
        if existing && parameters_differ?(existing, types, def_node.name, class_name)
          return skipped(path, def_node, class_name, kind, :inline_differs)
        end

        inferred, overloads = inferred_overloads(def_node, scope_index, class_name, types)
        return skipped(path, def_node, class_name, kind, :untyped_return) if inferred.nil?

        rbs = head + overloads.join(" | ")
        if existing && annotations_present?(existing, inline) && existing_types(existing, def_node.name)
          return compare_against_declared(path, def_node, class_name, kind, inferred, method_def, rendered: rbs)
        end

        inline_candidate(path, class_name, def_node.name, kind, rbs, inline, method_def, inferred)
      end

      # `[inferred return, overload strings]`, or `[nil, nil]` when the body types as `untyped`.
      def inferred_overloads(def_node, scope_index, class_name, types)
        inferred = infer_return_type(def_node, scope_index)
        return [nil, nil] if inferred.nil? || dynamic_top?(inferred)

        [inferred, with_defaulted_return(types, paren_wrap_union(elaborated_rbs(inferred, owner: class_name)))]
      end

      # Whether a `sig/` member's overloads, returns aside, differ from the inline declaration's. Such a member is
      # refused even under `--overwrite` when the inline return is to be inferred (see {#inline_def_candidate});
      # deleting the `sig/` member lets the next run infer it under the inline parameters.
      def parameters_differ?(existing, types, method_name, class_name)
        written = existing_types(existing, method_name)
        return false if written.nil?

        !equivalence(class_name).same_parameters?(written, types)
      end

      def initialize_def?(def_node, kind)
        kind == :instance && def_node.name == :initialize
      end

      def defaulted_return?(method_type)
        method_type.type.return_type.is_a?(::RBS::Types::Bases::Any)
      end

      def with_return_type(method_type, return_type)
        method_type.update(type: method_type.type.with_return_type(return_type))
      end

      # A class name no project declares, standing in for the inferred return while `RBS::MethodType#to_s` spells
      # the rest of an overload, so the return itself keeps sig-gen's own spelling (`[Float, String]`, a folded
      # alias) rather than being re-spelled through a parse.
      INFERRED_RETURN_PLACEHOLDER = "Rigor__SigGenInferredReturn"
      private_constant :INFERRED_RETURN_PLACEHOLDER

      # Each overload whose return rbs-inline defaulted to `untyped` takes `returned` (already spelled for a
      # return position); the rest stay as written.
      def with_defaulted_return(method_types, returned)
        method_types.map do |method_type|
          defaulted_return?(method_type) ? spell_with_return(method_type, returned) : method_type.to_s
        end
      end

      # One overload spelled with `returned` (already spelled for a return position) as its return.
      def spell_with_return(method_type, returned)
        placeholder = ::RBS::Parser.parse_type(INFERRED_RETURN_PLACEHOLDER)
        with_return_type(method_type, placeholder).to_s.sub(/-> #{INFERRED_RETURN_PLACEHOLDER}\z/o, "-> #{returned}")
      end

      # Classifies an inline-declared member's `rbs` line against what `sig/` already says for it (ADR-112 WD4, as
      # decided on #1422):
      #
      # - nothing on this class itself (or only the inline declaration) — `new-method`;
      # - the same types, and every annotation the author wrote inline — `equivalent`;
      # - anything else — the two declarations disagree, and neither is presumed right. Without `--overwrite`
      #   the member is REFUSED (`sig.skipped.inline-differs`): nothing is written, and `--write` / `--check`
      #   exit 1 until a person reconciles them. With `--overwrite` it is `inline-overwrite`, which replaces the
      #   whole `sig/` member with the inline line — never a mix of the two, whose slots (and type variables)
      #   need not correspond.
      def inline_candidate(path, class_name, method_name, kind, rbs, inline, method_def, inferred = nil) # rubocop:disable Metrics/ParameterLists
        fields = { path: path, class_name: class_name, method_name: method_name, kind: kind,
                   inferred_return: inferred }
        existing = signature_member(method_def, class_name)
        if existing.nil?
          build_candidate(**fields, classification: Classification::NEW_METHOD, rbs: rbs,
                                    declared_annotations: inline.annotation_lines)
        elsif current_copy?(existing, rbs, inline, method_name, class_name)
          build_candidate(**fields, classification: Classification::EQUIVALENT)
        elsif @overwrite
          # An `attr_*` member is replaced in its own spelling, by the inline attribute's.
          line = attr_member?(existing) && inline.attr_line ? inline.attr_line : rbs
          build_candidate(**fields, classification: Classification::INLINE_OVERWRITE, rbs: line,
                                    declared_annotations: inline.annotation_lines,
                                    declared_rbs: squish(existing.location&.source))
        else
          build_candidate(**fields, classification: Classification::SKIPPED, skip_reason: :inline_differs)
        end
      end

      # The member a project `.rbs` declares for `class_name` itself — not an ancestor's, and not the inline
      # declaration, whose buffer is the synthesizer's `virtual:` one. An `overloading?` member (`def x: … |
      # ...`) is not a counterpart either: it adds overloads to the inline declaration rather than restating
      # it, and sig-gen leaves it alone.
      def signature_member(method_def, class_name)
        return nil if method_def.nil?

        method_def.defs.filter_map do |type_def|
          next unless type_def.defined_in.to_s.delete_prefix("::") == class_name

          member = type_def.member
          next if member.respond_to?(:overloading?) && member.overloading?

          member unless member.location&.buffer&.name.to_s.start_with?("virtual:")
        end.first
      end

      # The two declarations are compared as types ({DeclarationEquivalence}): parameter names, union spelling
      # and a leading `::` that resolves to the same constant do not count; overload order does. The copy must
      # also carry every annotation the author wrote inline. A `sig/` member whose text is unavailable is left
      # as it is rather than refused for good.
      def current_copy?(member, rbs, inline, method_name, class_name)
        written = existing_types(member, method_name)
        mine = member_types(rbs)
        return true if written.nil? || mine.nil?

        equivalence(class_name).same?(written, mine) && annotations_present?(member, inline)
      end

      def annotations_present?(member, inline)
        (inline.annotations - member.annotations.map { |annotation| annotation.string.to_s.strip }).empty?
      end

      def attr_member?(member)
        member.is_a?(::RBS::AST::Members::AttrReader) || member.is_a?(::RBS::AST::Members::AttrWriter) ||
          member.is_a?(::RBS::AST::Members::AttrAccessor)
      end

      # The overloads a `sig/` member declares for `method_name`: a `def`'s, parsed from its own text; an
      # attribute's reader (`() -> T`) or writer (`(T) -> T`), from its type.
      def existing_types(member, method_name)
        return member_types(member.location&.source) if member.is_a?(::RBS::AST::Members::MethodDefinition)
        return nil unless attr_member?(member)

        shape = method_name.to_s.end_with?("=") ? "(#{member.type}) -> #{member.type}" : "() -> #{member.type}"
        [::RBS::Parser.parse_method_type(shape)]
      rescue ::RBS::BaseError
        nil
      end

      def equivalence(class_name)
        @equivalence ||= {}
        @equivalence[class_name] ||= DeclarationEquivalence.new(resolve: type_name_resolver(class_name))
      end

      # A type name as written, resolved the way RBS resolves it inside `class_name`'s declaration: an absolute
      # `::Foo` is `Foo`; a relative `Foo` is the innermost `…::Foo` the environment knows, so inside `module NS`
      # it is `NS::Foo` when `NS` declares one, and `::Foo` only when it does not.
      def type_name_resolver(class_name)
        nesting = class_name.split("::")
        lambda do |name|
          next name.delete_prefix("::") if name.start_with?("::")

          nesting.size.downto(1).map { |n| (nesting.first(n) + [name]).join("::") }
                 .find { |candidate| class_known?(candidate) } || name
        end
      end

      def class_known?(name)
        @class_known ||= {}
        @class_known.fetch(name) { @class_known[name] = Reflection.rbs_class_known?(name, environment: @environment) }
      end

      # A member line's overloads, parsed with type names unresolved so the two sides compare as written.
      def member_types(source)
        member_overloads(source)&.map(&:method_type)
      end

      # The same, with each overload's own annotations (`%a{pure} (Integer) -> String`).
      def member_overloads(source)
        return nil if source.nil?

        _buffer, _directives, decls = ::RBS::Parser.parse_signature("class Rigor__SigGenProbe\n#{source}\nend\n")
        parsed = decls.first&.members&.first
        parsed.is_a?(::RBS::AST::Members::MethodDefinition) ? parsed.overloads : nil
      rescue ::RBS::BaseError
        nil
      end

      def squish(text)
        text.to_s.gsub(/\s+/, " ").strip
      end

      # Mirrors the `def.return-type-mismatch` rule's body-type extraction: type the implicit-return expression
      # under the scope the indexer associated with the body. The parameter bindings (typed `untyped` per the
      # indexer's default) come from `with_local` inside `StatementEvaluator`; the result is the carrier the
      # body proves *given an untyped argument tuple*.
      #
      # Post-dogfood enhancement: walk the body's AST for explicit `return X` statements and union their value
      # types with the implicit-return expression's type. The earlier MVP only typed the implicit-return path,
      # which routinely produced single-branch artefacts like `parse_options: () -> nil` (the actual runtime
      # return is `options | nil`) or `find: () -> V` (actually `V | nil` via `return nil unless ...`). The walk
      # includes a `return` inside an ordinary block, which exits the method, and excludes the
      # {Rigor::Inference::ReturnBarrier} bodies — nested `def`, lambda, `define_method` — whose returns belong to a
      # different method (issue #1382). Delegates to {Rigor::Inference::DefReturnTyper} — the same body-typing +
      # explicit-return-union the `rigor annotate` def-line annotator uses.
      def infer_return_type(def_node, scope_index)
        InferredReturn.infer(def_node, scope_index)
      end

      # {InferredReturn.absorb_empty_literals}, kept here for the specs that probe it through the generator.
      def absorb_empty_literals(type) = InferredReturn.absorb_empty_literals(type)

      def dynamic_top?(type)
        return true if type.is_a?(Type::Dynamic)
        return true if type.respond_to?(:top?) && type.top?.yes?

        # Post-dogfood: when explicit-return union absorbs Dynamic and the carrier ends up as a Union
        # containing `Dynamic[top]`, the Bug-1 erasure rule renders it as `untyped`. Emitting
        # `def m: () -> untyped` is the `sig.skipped.untyped-return` case — obscures rather than helps — so the
        # skip check considers the erased form too.
        type.respond_to?(:erase_to_rbs) && type.erase_to_rbs == "untyped"
      end

      def lookup_existing_method(class_name, method_name, kind, environment, scope)
        return nil if environment.nil?

        if kind == :singleton
          Reflection.singleton_method_definition(class_name, method_name, scope: scope, environment: environment)
        else
          Reflection.instance_method_definition(class_name, method_name, scope: scope, environment: environment)
        end
      end

      def new_method_candidate(path, def_node, class_name, kind, inferred)
        build_candidate(
          path: path,
          class_name: class_name,
          method_name: def_node.name,
          kind: kind,
          classification: Classification::NEW_METHOD,
          inferred_return: inferred,
          rbs: render_rbs_line(def_node, inferred, class_name, kind)
        )
      end

      # The RBS spelling carried for a `void`-declared method, so `--diff` shows the author's own word rather
      # than the `top` the translator would erase it to.
      VOID_RETURN_RBS = "void"
      private_constant :VOID_RETURN_RBS

      # @param rendered — the line a proposal is spelled as when it is not the ordinary inferred one: a
      #   parameter-only inline annotation keeps its authored parameters ({#mixed_provenance_candidate}).
      def compare_against_declared(path, def_node, class_name, kind, inferred, method_def, rendered: nil)
        return equivalent(path, def_node, class_name, kind, inferred, VOID_RETURN_RBS) if declares_void?(method_def)

        declared = build_declared_return(method_def)
        if declared_untyped?(declared, method_def)
          return declared_untyped_candidate(path, def_node, class_name, kind, inferred, method_def, rendered: rendered)
        end

        declared_rbs = declared&.erase_to_rbs
        inferred_rbs = inferred.erase_to_rbs

        if declared.nil? || declared_rbs == inferred_rbs
          return equivalent(path, def_node, class_name, kind, inferred, declared_rbs)
        end

        unless tighter?(declared, inferred) && !literal_decline?(inferred, def_node, declared)
          return equivalent(path, def_node, class_name, kind, inferred, declared_rbs)
        end

        tighter_return_candidate(path, def_node, class_name, kind, inferred, method_def, declared_rbs, rendered)
      end

      # Both tightening branches end here. The proposal is the declaration with its return replaced
      # ({#tighter_return_line}); when there is no single declared overload to replace it in, the method is
      # `equivalent` — the declaration stands, as it does for any narrowing the generator declines. `declared_rbs`
      # carries the class's own declaration so `--diff` and `--check` show the line the proposal replaces.
      def tighter_return_candidate(path, def_node, class_name, kind, inferred, method_def, declared_return, rendered) # rubocop:disable Metrics/ParameterLists
        line = rendered || tighter_return_line(def_node, method_def, class_name, kind, inferred)
        return equivalent(path, def_node, class_name, kind, inferred, declared_return) if line.nil?

        build_candidate(
          path: path,
          class_name: class_name,
          method_name: def_node.name,
          kind: kind,
          classification: Classification::TIGHTER_RETURN,
          inferred_return: inferred,
          declared_return_rbs: declared_return,
          declared_rbs: declared_line(method_def, class_name),
          rbs: line
        )
      end

      # Issue #1436 — a `tighter-return` changes the return and only the return. It used to be rendered like a
      # new method, from the `def`'s runtime shape: every parameter `untyped`, `(?)` spelled out as
      # `(*untyped)`, names and block types dropped. Under `--overwrite` that replaced a declared `(Integer x)`
      # with `(untyped)` — a change to which calls the signature accepts, made by a proposal that claims to be
      # about the return. The class's own declaration is kept whole instead: its visibility, the overload's
      # annotations, type parameters, parameters and block, with only the return replaced.
      #
      # Two shapes are declined (`nil`):
      # - several overloads. The body is typed once, so the inferred return covers every overload together and
      #   says nothing about which overload returns what: collapsing them into one line would drop the
      #   overloads, and giving each the joint return would widen the overloads the author wrote narrower.
      # - a name the class's own `sig/` spells as an `alias`. Its parameters are the aliased method's, and a
      #   proposal would read as a rewrite of that method's line rather than of the alias. An alias only an
      #   ancestor declares takes the override path below, like any other ancestor declaration.
      # A method this class does not declare is not declined: when only an ancestor declares it, the proposal is a
      # new override on this class, rendered from the `def`'s own shape like any new method. The ancestor's
      # parameters describe the ancestor's `def`, not this one, which may take other arguments (ADR-14 clause 2).
      def tighter_return_line(def_node, method_def, class_name, kind, inferred)
        member = signature_member(method_def, class_name)
        return render_rbs_line(def_node, inferred, class_name, kind) if member.nil?
        return nil if method_def.alias_of

        overload = sole_declared_overload(member, method_def, def_node.name)
        return nil if overload.nil?

        returned = paren_wrap_union(elaborated_rbs(inferred, owner: class_name))
        annotations = overload.annotations.map { |a| "#{a.location&.source || "%a{#{a.string}}"} " }.join
        visibility = member.respond_to?(:visibility) && member.visibility ? "#{member.visibility} " : ""
        "#{visibility}#{method_def_prefix(def_node, kind)}#{def_node.name}: " \
          "#{annotations}#{spell_with_return(overload.method_type, returned)}"
      end

      # The one overload the class's own `sig/` member declares, parsed from its text with its annotations so it
      # keeps the spelling the author wrote (`Integer`, not the resolved `::Integer`). An attribute declares one
      # implicitly and carries no overload annotations.
      def sole_declared_overload(member, method_def, method_name)
        return nil unless method_def.method_types.size == 1

        overloads =
          if member.is_a?(::RBS::AST::Members::MethodDefinition)
            member_overloads(member.location&.source)
          else
            existing_types(member, method_name)&.map do |method_type|
              ::RBS::AST::Members::MethodDefinition::Overload.new(method_type: method_type, annotations: [])
            end
          end
        overloads&.size == 1 ? overloads.first : nil
      end

      # The class's own declaration, as the `-` line of `--diff` and `--check` shows it. A method only an
      # ancestor declares has none: the proposal adds an override rather than replacing a line.
      def declared_line(method_def, class_name)
        source = signature_member(method_def, class_name)&.location&.source
        source && squish(source)
      end

      # Issue #836 — a declared `void` is return INTENT, never a wide value type waiting to be narrowed, so it
      # is not compared against the body at all.
      #
      # `void` says the return value is not part of the method's contract. No synthesis can produce it: a type
      # built from a body is always the type of the body's last expression, so `void` exists only on the
      # CHECKING side, against a declaration the author wrote. That puts it in the same position ADR-107 gives
      # a parameter type — authored intent inference cannot derive — and proposing the body's value for it is
      # a category error rather than a false positive to tune.
      #
      # Mechanically the misreading came from the translator: `docs/type-specification/special-types.md`
      # § `void` records that the engine maps RBS `void` to `top`, `Type::Top` accepts everything, so
      # {#tighter?} answered "yes" for every `void`-declared method whose body happens to return a typed
      # value. Seven of the fifteen tighter-returns in Rigor's own `sig/` were this shape, and the ADR-107 G3
      # provenance gate inherited the misclassification with them.
      #
      # ANY overload declaring `void` is enough. One proposal is rendered for the whole method, so an overload
      # set that mixes `void` with a value return still has an author saying "not part of the contract" about
      # the return sig-gen would rewrite.
      def declares_void?(method_def)
        method_def.method_types.any? { |mt| mt.type.return_type.is_a?(RBS::Types::Bases::Void) }
      end

      # Issue #995 — a declared `untyped` (RBS `Bases::Any`, translated by
      # {Inference::RbsTypeTranslator} to `Type::Dynamic`) says nothing at all, unlike `void` (#836), which is
      # the author's word that the value is not part of the contract. `tighter?`'s acceptance check cannot
      # tell the two apart — `untyped` accepts and is accepted by everything, so its backward check, which
      # exists to refuse a declaration that carries real information the inferred form would narrow, also
      # refused this one — and the candidate fell into `equivalent`: neither emitted nor counted among the
      # skips. ADR-93's inline `# @rbs param: Type` annotation (no return clause) synthesizes exactly this
      # spelling for every method it documents, so the silent drop hit the parameter-annotated, return-bare
      # shape ADR-14 exists to help.
      #
      # The translation alone cannot say the author wrote `untyped`: an interface return (`-> _Taker[1]`,
      # `-> _ToS`) also translates to `Dynamic`, and reading it as an absent declaration replaced it with an
      # unrelated nominal under `--overwrite` (#2178). So every overload's return must be `untyped` as written.
      def declared_untyped?(declared, method_def)
        declared.is_a?(Type::Dynamic) &&
          method_def.method_types.all? { |mt| mt.type.return_type.is_a?(RBS::Types::Bases::Any) }
      end

      # Proposed without {#tighter?}: a declared `untyped` return carries no information to weigh it against, the
      # same position a method with no declaration at all is in. Over a declaration the author wrote, though, a
      # VALUE literal the body proves (`-> 1`, `-> "x"`, `-> :k`) is an implementation detail the `untyped` was
      # abstracting over, so it is widened to its class (`1 | 2` to `Integer`, `"S" | nil` to `(String | nil)`; #1489).
      # `true` and `false` widen to `bool` (#1891): a predicate's base `-> true` made every subclass override
      # returning `false` a `def.override-return-widened`. A return that is only `nil` has no such widening — it is
      # the shape of a template method a subclass fills in — so it is declined and the `untyped` stays. `nil` in a
      # union (`T?`) and a computed `Float` are honest types and stay. An `untyped` that is only the inline reader's
      # synthesis ({#synthesized_declaration?}) is no word of the author's and keeps the strictest carrier.
      # `declared_return_rbs` carries `"untyped"` so the `[tighter, was: untyped]` print tag says a declaration
      # existed.
      def declared_untyped_candidate(path, def_node, class_name, kind, inferred, method_def, rendered: nil)
        unless synthesized_declaration?(method_def)
          return equivalent(path, def_node, class_name, kind, inferred, "untyped") if bare_nil?(inferred)

          widened = widen_value_literals(inferred)
          unless widened.equal?(inferred)
            # A `rendered` line was spelled from the unwidened type; there is nothing to rebuild it from.
            return equivalent(path, def_node, class_name, kind, inferred, "untyped") if rendered

            inferred = widened
          end
        end

        tighter_return_candidate(path, def_node, class_name, kind, inferred, method_def, "untyped", rendered)
      end

      VALUE_LITERAL_CLASSES = [Integer, String, Symbol].freeze
      private_constant :VALUE_LITERAL_CLASSES

      # Core generics whose RBS parameters are all `out` or `unchecked out`, so a widened argument is a supertype of
      # the body's type. An invariant or `in` parameter (a user `class Sink[in T]`) is not widened: `Sink[Integer]`
      # is no supertype of `Sink[1]` there.
      COVARIANT_CARRIERS = %w[Array Hash Set Range Enumerator].freeze
      private_constant :COVARIANT_CARRIERS

      # The same object back when nothing needed widening. A literal nested in a tuple element, a record or hash
      # value, or a covariant generic argument (`[1, "a"]`, `{ a: 1 }`, `Hash[String, 1]`) widens the same way, while
      # the carrier's shape and a record's keys stay: a subclass override returning `[2, "b"]` is no widening of
      # `[Integer, String]`. A nested `nil` is an honest member there, as in a top-level union.
      def widen_value_literals(type)
        case type
        when Type::Constant
          return widen_boolean_literal if [true, false].include?(type.value)
          return type unless VALUE_LITERAL_CLASSES.any? { |klass| type.value.instance_of?(klass) }

          Type::Combinator.nominal_of(type.value.class.name)
        when Type::Union then widen_members(type.members, type) { |members| Type::Combinator.union(*members) }
        when Type::Tuple then widen_members(type.elements, type) { |elements| Type::Combinator.tuple_of(*elements) }
        when Type::HashShape then widen_hash_shape_values(type)
        when Type::Nominal
          return type unless COVARIANT_CARRIERS.include?(type.class_name)

          widen_members(type.type_args, type) do |args|
            Type::Combinator.nominal_of(type.class_name, type_args: args)
          end
        else
          type
        end
      end

      def widen_members(members, type)
        widened = members.map { |member| widen_value_literals(member) }
        widened.each_with_index.all? { |m, i| m.equal?(members[i]) } ? type : yield(widened)
      end

      def widen_hash_shape_values(shape)
        widen_members(shape.pairs.values, shape) do |values|
          Type::HashShape.new(
            shape.pairs.keys.zip(values).to_h,
            required_keys: shape.required_keys, optional_keys: shape.optional_keys,
            read_only_keys: shape.read_only_keys, extra_keys: shape.extra_keys
          )
        end
      end

      def widen_boolean_literal
        Type::Combinator.union(Type::Combinator.constant_of(true), Type::Combinator.constant_of(false))
      end

      def bare_nil?(type)
        type.is_a?(Type::Constant) && type.value.nil?
      end

      # A declaration only the inline reader's synthesis (a `virtual:` buffer) supplies — ADR-93 gives every `def` an
      # `untyped` member, annotated or not — is no word of the author's about the return, so it keeps the proposal
      # a method with no declaration at all gets: the strictest carrier the body proves.
      def synthesized_declaration?(method_def)
        method_def.defs.all? { |type_def| type_def.member.location&.buffer&.name.to_s.start_with?("virtual:") }
      end

      def build_declared_return(method_def)
        translated = method_def.method_types.filter_map { |mt| translate_method_type_return(mt) }
        return nil if translated.empty?

        translated.size == 1 ? translated.first : Type::Combinator.union(*translated)
      end

      # `alias_expander:` matters here as much as it does at any dispatch site (see
      # {Inference::RbsTypeTranslator}'s own doc comment): without it, a declared return spelled as a
      # project alias (`Type::t`, `Environment::ordering`, `Inference::closure_classification`) degrades
      # to `Dynamic[Top]` exactly like a bare `untyped` would, and {#declared_untyped?} cannot tell an
      # author's meaningful alias apart from an absent declaration. That collapsed a well-typed, already
      # exact declaration into a spurious {#declared_untyped_candidate} the moment #995 made "declared
      # untyped" a proposable position — the ADR-107 G3 gate caught it on this repo's own `sig/` tree
      # (`Environment#class_ordering`'s `-> ordering` and every `-> Type::t` return in `type.rbs` /
      # `inference.rbs` / `scope.rbs`).
      def translate_method_type_return(method_type)
        Inference::RbsTypeTranslator.translate(
          method_type.type.return_type,
          self_type: nil, instance_type: nil, type_vars: {}, alias_expander: @environment&.rbs_loader
        )
      rescue StandardError
        nil
      end

      # ADR-14 § "What 'more precise' means". The MVP uses the engine's gradual-mode acceptance — `:strict` is
      # reserved by `Inference::Acceptance` and lands in a follow-up. The "different spelling" guard ensures we
      # never classify a same-string round-trip as tighter.
      #
      # The `loses_declared_union_member?` guard added after the Rigor self-dogfood pass refuses to classify as
      # tighter-return when the declared form is a top-level Union and the inferred form collapses one or more
      # of its declared members. The body-typing path in slice 1 only inspects the implicit-return expression,
      # so methods with `return nil unless ...` / boolean `false | true` shapes / `Float | Integer` numeric
      # alternates routinely look "tighter" while actually dropping reachable branches. Treating those as
      # equivalent matches the project rule that an inferred tightening contradicting an existing RBS member set
      # is suspected incomplete inference until proven otherwise.
      def tighter?(declared, inferred)
        return false if inferred.is_a?(Type::Dynamic)
        return false if loses_declared_lenience?(declared, inferred)

        forward = declared.accepts(inferred)
        return false unless forward.yes?

        backward = inferred.accepts(declared)
        !backward.yes?
      end

      # Composite guard: refuse to classify as tighter-return when the declared RBS expresses lenience that the
      # inferred form removes. Three cases all signal incomplete inference rather than precision gain:
      #
      # 1. Top-level union losing one or more declared members. `return nil unless ...` paths, two-valued
      #    booleans, `Float | Integer` numeric alternates.
      # 2. Generic collection narrowed to a fixed shape. `Array[T]` → `Tuple[T, ...]`, `Hash[K, V]` →
      #    HashShape — the body's last expression was a literal whose specific shape is not the method's
      #    contract.
      # 3. `untyped` type-arg replaced by a concrete form. Declared `Hash[String, untyped]` carries the author's
      #    intentional value-type lenience; the inference's narrower Union should not override it.
      def loses_declared_lenience?(declared, inferred)
        loses_declared_union_member?(declared, inferred) ||
          narrows_collection_to_shape?(declared, inferred) ||
          replaces_untyped_type_arg?(declared, inferred)
      end

      def loses_declared_union_member?(declared, inferred)
        return false unless declared.is_a?(Type::Union)

        inferred_members = inferred.is_a?(Type::Union) ? inferred.members : [inferred]
        declared.members.any? do |declared_member|
          inferred_members.none? { |im| structurally_covers?(im, declared_member) }
        end
      end

      def structurally_covers?(inferred_member, declared_member)
        return true if inferred_member == declared_member
        return true if nominal_subclass_of?(inferred_member, declared_member)

        result = inferred_member.accepts(declared_member)
        result.respond_to?(:yes?) && result.yes?
      end

      # Issue #2914 — a proposed member that is a subclass of the declared one keeps that member: declared
      # `Prism::Node?` against an inferred `Prism::DefNode?` narrows what a caller receives without dropping a
      # branch the caller could observe, unlike a lost `nil` or a lost alternate. Only a bare nominal pair whose
      # ordering the analyzer's class data decides (`Environment#class_ordering`, RBS hierarchy included) is
      # read this way; a generic pair or an `:unknown` ordering stays uncovered, so the guard still declines.
      def nominal_subclass_of?(inferred_member, declared_member)
        return false unless inferred_member.is_a?(Type::Nominal) && declared_member.is_a?(Type::Nominal)
        return false unless inferred_member.type_args.empty? && declared_member.type_args.empty?

        @environment&.class_ordering(inferred_member.class_name, declared_member.class_name) == :subclass
      end

      GENERIC_COLLECTION_CLASSES = %w[
        Array Hash Set Range Enumerable Enumerator Enumerator::Lazy
      ].freeze
      private_constant :GENERIC_COLLECTION_CLASSES

      def narrows_collection_to_shape?(declared, inferred)
        return false unless declared.is_a?(Type::Nominal)
        return false unless GENERIC_COLLECTION_CLASSES.include?(declared.class_name)

        inferred.is_a?(Type::Tuple) || inferred.is_a?(Type::HashShape)
      end

      # The two reasons a `Type::Constant` the body proves is not the method's contract. Both say the same
      # thing from opposite ends: the precision is real about this body and says nothing about the promise
      # the method makes to its callers.
      def literal_decline?(inferred, def_node, declared)
        computed_literal_tightening?(inferred, def_node) || pins_literal_over_declaration?(inferred, declared)
      end

      # Issue #837 — a proposal that erases to an RBS LITERAL type never tightens an existing declaration.
      #
      # `Type::Top#describe` really does return `"top"`, but `describe` is the surface every `Rigor::Type::*`
      # class implements and every one of them declares `String`. The declared nominal is the author's
      # abstraction over the body, and the literal is the implementation detail that abstraction deliberately
      # hides — the same reading #836 gave a declared `void`. ADR-107 § Decision puts both on the intent
      # side: no synthesis produces an abstraction, because a type built from a body is always the type of
      # the body's last expression, so the choice to be wider than the body only ever exists in a declaration
      # someone wrote.
      #
      # The generator already answered this way whenever the declaration happened to be a UNION.
      # `Configuration.discover` declares `String?` against a body proving `".rigor.dist.yml" |
      # ".rigor.yml" | nil` and {#loses_declared_union_member?} refuses it, because no literal covers the
      # declared `String`. Whether the author wrote `String` or `String?` is not a decision about literals,
      # so the two shapes now answer alike.
      #
      # Scoped by the ERASURE, not by the carrier. `Type::Constant` also carries values RBS has no literal
      # spelling for (`Float`, `Regexp`, `Set`, `Pathname`, `Date`, …) and those erase to the class name, so
      # `def pi: () -> Numeric` against a body of `3.14` still proposes the ordinary nominal `Float`. A union
      # is refused when ANY member is a literal: a mixed `("a" | Float)` pins `"a"` just as a bare one does.
      # A literal nested inside a shape carrier (`[1, 2]`, a `HashShape` value) is a different question,
      # already answered for the collection declarations that matter by {#narrows_collection_to_shape?}.
      #
      # A literal the declaration itself spells is not pinned over it (#2914): declared `Prism::Node?` against
      # a proposed `Prism::DefNode?` carries the same `nil` member the author wrote, so only the narrowed
      # nominal arm is new. A literal the declaration does not spell is refused as before.
      def pins_literal_over_declaration?(inferred, declared)
        members = inferred.is_a?(Type::Union) ? inferred.members : [inferred]
        declared_members = declared.is_a?(Type::Union) ? declared.members : [declared]
        members.any? { |member| rbs_literal?(member) && !declared_members.include?(member) }
      end

      # `Type::Constant#erase_to_rbs` spells the values RBS writes as literal types (`true` / `false` /
      # `nil`, an Integer, a Symbol, a String) as that literal and every other carrier as a nominal. Asking
      # which of the two branches it took keeps the list of literal-spellable classes from forking a second
      # copy into this file. A Range's and a Set's nominal carries a type argument (`Range[Integer]`, #1891;
      # `Set[untyped]`, #2177), so they are excluded by class rather than by comparing the erasure with the class
      # name: like a Float each is a nominal, not a pinned literal. A String an `.rbs` file cannot spell is one (#4232).
      def rbs_literal?(type)
        type.is_a?(Type::Constant) && !type.value.is_a?(Range) && !type.value.is_a?(::Set) &&
          (type.value.is_a?(String) || type.value.is_a?(Symbol) || type.erase_to_rbs != type.value.class.name)
      end

      # Heuristic added after the third-round self-dogfood: `FallbackTracer#size` body is `@events.size`, where
      # `@events` is initialised to `[]` and never assigned again at the class-ivar pre-pass level. The
      # `Type::Tuple[]` (size 0) folds `.size` to `Constant<0>` — the carrier knows the empty-tuple cardinality
      # exactly. But the runtime contract is `Integer` because callers add events through other methods. The
      # signal is "the body's last expression is NOT a directly-authored literal but the inferred type IS a
      # Constant"; in that case the precision came from inference over an internal computation, not the
      # author's contract, so refuse to tighten.
      #
      # Since #837 the literal-ERASING half of this is refused whichever expression produced it. What stays
      # this guard's own is the `Constant` that erases to a class name: `def average = @total / 2.0` folds to
      # `Constant<2.5>` and would propose the perfectly ordinary `Float`, which is still the fold's answer
      # about one body rather than the method's contract.
      def computed_literal_tightening?(inferred, def_node)
        return false unless inferred.is_a?(Type::Constant)

        last = Inference::DefReturnTyper.body_last_expression(def_node.body)
        !direct_literal_node?(last)
      end

      DIRECT_LITERAL_NODE_TYPES = [
        Prism::IntegerNode, Prism::FloatNode, Prism::StringNode, Prism::SymbolNode,
        Prism::TrueNode, Prism::FalseNode, Prism::NilNode
      ].freeze
      private_constant :DIRECT_LITERAL_NODE_TYPES

      def direct_literal_node?(node)
        DIRECT_LITERAL_NODE_TYPES.any? { |klass| node.is_a?(klass) }
      end

      def replaces_untyped_type_arg?(declared, inferred)
        return false unless declared.is_a?(Type::Nominal) && inferred.is_a?(Type::Nominal)
        return false unless declared.class_name == inferred.class_name
        return false unless declared.type_args.size == inferred.type_args.size

        declared.type_args.zip(inferred.type_args).any? do |d_arg, i_arg|
          d_arg.is_a?(Type::Dynamic) && !i_arg.is_a?(Type::Dynamic)
        end
      end

      def equivalent(path, def_node, class_name, kind, inferred, declared_rbs)
        build_candidate(
          path: path,
          class_name: class_name,
          method_name: def_node.name,
          kind: kind,
          classification: Classification::EQUIVALENT,
          inferred_return: inferred,
          declared_return_rbs: declared_rbs
        )
      end

      def skipped(path, def_node, class_name, kind, reason)
        build_candidate(
          path: path,
          class_name: class_name,
          method_name: def_node.name,
          kind: kind,
          classification: Classification::SKIPPED,
          skip_reason: reason
        )
      end

      def render_rbs_line(def_node, inferred, class_name, kind)
        params = def_node.parameters
        head = "(#{render_param_list(params, class_name, def_node.name)})#{block_signature_suffix(params)}"
        prefix = method_def_prefix(def_node, kind)
        "#{prefix}#{def_node.name}: #{head} -> #{paren_wrap_union(elaborated_rbs(inferred, owner: class_name))}"
      end

      # Routes the inferred carrier through {TypeElaborator} so bare generic nominals (`Array` / `Hash` / `Set`
      # / `Range` / `Enumerable`) get their `untyped` type parameters filled in before erasing to RBS. The
      # elaborator consults the class's RBS-declared type-parameter list via
      # `Reflection.class_type_param_names`.
      # `owner:` is the class or module the rendered member belongs to. {AliasIndex} needs it to judge whether
      # a matching alias is one this reader would expect to see; a call site that cannot supply it renders the
      # type unfolded, which is the same output as before #1002.
      #
      # Issue #2230 — qualified last, after the alias fold has matched the unqualified spelling it keys on, so a core
      # name a namespace of the owner shadows (`Set` inside a `module Foo` that declares `Foo::Set`) is written `::Set`.
      def elaborated_rbs(type, owner: nil)
        folded = alias_index.fold(TypeElaborator.elaborate(type, environment: @environment).erase_to_rbs, owner)
        captured = owner_type_param_names(owner)
        TypeNameQualification.qualify(folded, owner) { |name| captured.include?(name) || declared_constant?(name) }
      end

      # Issue #2436 — inside `class Array[unchecked out E]` a bare `E` names the type variable, not a class `::E`,
      # so a class whose spelling equals one of the owner's declared type-parameter names is anchored. The names
      # come as `"Array::E"`, the form {TypeNameQualification.qualify} asks about for the owner's own namespace;
      # a namespace the owner is nested in does not bind its parameters inside the owner's declaration.
      def owner_type_param_names(owner)
        loader = owner && @environment&.rbs_loader
        return Set.new if loader.nil?

        @owner_type_param_names ||= {}
        @owner_type_param_names.fetch(owner) do
          @owner_type_param_names[owner] = loader.class_declaration_type_params(owner).to_set do |p|
            "#{owner}::#{p.name}"
          end
        end
      end

      # Whether a type name written as `name` resolves to a constant the run can see: one the RBS environment
      # declares, or a class or module the project's source declares, whether or not `sig/` has caught up with it.
      def declared_constant?(name)
        class_known?(name) || Reflection.discovered_class?(name, scope: file_base_scope(@environment))
      end

      # Issue #1002 — the reverse of {#translate_method_type_return}'s `alias_expander:`. Folding happens here,
      # at the single seam every rendered type passes through (`render_rbs_line`, `union_erase` for parameter
      # and ivar positions, the attr path), so `--print`, `--diff`, `--write` and `--format=json` cannot drift
      # from one another: they all read the `rbs` string a candidate was built with. Deliberately NOT in
      # {Type::Union#erase_to_rbs} — that carrier method is the type model's RBS surface, shared with
      # diagnostics, `rigor type-of` and the engine's own comparisons, and none of those should start naming a
      # project alias. Sig-gen's rendering preference is a CLI concern and stays on the CLI side.
      def alias_index
        @alias_index ||= AliasIndex.build(
          environment: @environment,
          signature_paths: project_signature_paths,
          excluded_paths: plugin_signature_paths
        )
      end

      # The project's OWN signature paths, resolved exactly as `Environment.for_project` resolves its
      # `resolved_paths` — the configured list, or `<root>/sig` when the project configured none. The
      # loader's `signature_paths` is NOT the same list: it also carries plugin signature paths, gem `sig/`
      # directories discovered under the project's bundle, the `rbs collection` tree and Rigor's own gem
      # overlays, none of which declare vocabulary this project chose.
      def project_signature_paths
        configured = @configuration.signature_paths
        return configured unless configured.nil?

        default = Pathname(Dir.pwd) / "sig"
        default.directory? ? [default] : []
      end

      # A loaded plugin's own signature directory is the plugin's vocabulary, not the project's, whether the
      # plugin tier contributed it or the project wired it into `signature_paths:` itself (#697).
      def plugin_signature_paths
        @environment&.plugin_registry&.signature_paths || []
      rescue StandardError
        []
      end

      def paren_wrap_union(rendered) = InferredReturn.paren_wrap_union(rendered)

      def union_erase(types, owner: nil)
        return "untyped" if types.empty?
        return elaborated_rbs(types.first, owner: owner) if types.size == 1

        # `Type::Combinator.union` dedupes by structural type equality. The carrier-level `erase_to_rbs` now
        # absorbs `untyped` members and dedupes the post-erase strings (`String | String` → `String` for
        # distinct `Constant<"Alice">` / `Constant<"Bob">` envelopes), so the sig-gen layer only needs to
        # elaborate bare generics before erasing.
        elaborated_rbs(Type::Combinator.union(*types), owner: owner)
      end

      # ADR-14 slice 4 — `attr_reader` / `attr_writer` / `attr_accessor` recognition. Each Symbol-named entry in
      # the call's argument list yields one or two {MethodCandidate}s whose inferred return type is the
      # corresponding instance-variable's accumulated type from `Scope#class_ivars_for(class_name)`.
      # `attr_reader` adds one reader candidate; `attr_writer` adds one `name=`-method writer candidate;
      # `attr_accessor` adds both.
      ATTR_METHOD_NAMES = %i[attr_reader attr_writer attr_accessor].freeze
      private_constant :ATTR_METHOD_NAMES

      ATTR_KINDS = {
        attr_reader: [:reader],
        attr_writer: [:writer],
        attr_accessor: %i[reader writer]
      }.freeze
      Ractor.make_shareable(ATTR_KINDS)
      private_constant :ATTR_KINDS

      # Per-file context the attr_* walker threads through its recursive descent. Keeps parameter lists in
      # check. `obs_ivar_map` carries the observation-derived fallback types built by
      # {#build_observed_ivar_map}; it is empty when sig-gen is invoked without `--params=observed`.
      # `definer_table` is {#definer_table}'s map, which drops an attribute another definer replaces. A context
      # with `definers` only records each attribute's slot and call node for that map, and builds nothing.
      AttrWalkContext = Struct.new(:path, :scope_index, :obs_ivar_map, :out, :definer_table, :definers,
                                   keyword_init: true)
      private_constant :AttrWalkContext

      def collect_attr_candidates(root, path, scope_index, obs_ivar_map = {}, definer_table = {})
        @lookup_ivars = Set.new
        collect_lookup_ivar_writes(root, scope_index)
        ctx = AttrWalkContext.new(path: path, scope_index: scope_index,
                                  obs_ivar_map: obs_ivar_map, out: [], definer_table: definer_table)
        walk_attr_calls(root, [], false, ctx)
        ctx.out
      end

      def walk_attr_calls(node, prefix, in_singleton_class, ctx)
        return unless node.is_a?(Prism::Node)

        case node
        when Prism::ClassNode, Prism::ModuleNode
          child_prefix = Source::ConstantPath.declaration_prefix(prefix, node.constant_path)
          if child_prefix
            walk_attr_calls(node.body, child_prefix, false, ctx) if node.body
            return
          end
        when Prism::SingletonClassNode
          walk_attr_calls(node.body, prefix, true, ctx) if node.body
          return
        when Prism::DefNode
          # Skip method bodies — attr_* there would refer to whatever the method is doing dynamically, not a
          # class-level declaration.
          return
        when Prism::ConstantWriteNode
          body = meta_block_body(node, prefix)
          if body
            walk_attr_calls(body, prefix + [node.name.to_s], false, ctx)
            return
          end
        when Prism::CallNode
          return if skipped_block_call?(node)

          collect_attr_call(node, prefix, in_singleton_class, ctx)
        end

        node.rigor_each_child { |child| walk_attr_calls(child, prefix, in_singleton_class, ctx) }
      end

      def collect_attr_call(call_node, prefix, in_singleton_class, ctx)
        return unless ATTR_METHOD_NAMES.include?(call_node.name)
        return if prefix.empty?
        return if in_singleton_class

        class_name = prefix.join("::")
        symbol_names = extract_symbol_arguments(call_node)
        return if symbol_names.empty?
        return record_attr_definers(call_node, class_name, symbol_names, ctx) if ctx.definers

        ivar_lookup = ivar_type_lookup(ctx.scope_index, class_name, ctx.obs_ivar_map)
        offset = call_node.location.start_offset
        symbol_names.each do |attr_name|
          ivar_type = with_lookup_nil(ivar_lookup.call(attr_name), class_name, attr_name)
          candidates = build_attr_candidates(call_node.name, class_name, attr_name, ivar_type, ctx)
          ctx.out.concat(candidates.select do |c|
            live_definer?(ctx.definer_table, [class_name, :instance, c.method_name], offset)
          end)
        end
      end

      # #2197 — an attribute whose ivar an instance method assigns from an optimistic lookup (`@x = h[k]`) reads
      # `nil` on a miss, as such a return does ({Inference::DefReturnTyper.optimistic_value?}), so the written
      # reader keeps the `nil` the engine's nil-free reading of the lookup drops.
      def with_lookup_nil(type, class_name, attr_name)
        return type if type.nil? || !@lookup_ivars.include?([class_name, :"@#{attr_name}"])

        Type::Combinator.union(type, Type::Combinator.constant_of(nil))
      end

      LOOKUP_IVAR_WRITES = [
        Prism::InstanceVariableWriteNode, Prism::InstanceVariableOrWriteNode, Prism::InstanceVariableAndWriteNode
      ].freeze
      private_constant :LOOKUP_IVAR_WRITES

      # Records `[class_name, ivar]` for each ivar an instance `def` assigns an optimistic lookup to. The class
      # prefixes come from {#collect_other_ivar_writes}' walk, whose own result is not needed here.
      def collect_lookup_ivar_writes(root, scope_index)
        collect_other_ivar_writes(root, [], false, Hash.new { |h, k| h[k] = Set.new }) do |def_node, prefix|
          next if def_node.receiver || prefix.empty?

          scan_lookup_ivar_writes(def_node.body, prefix, scope_index)
        end
      end

      def scan_lookup_ivar_writes(node, prefix, scope_index)
        return unless node.is_a?(Prism::Node)

        record_lookup_ivar_write(node, prefix, scope_index)
        node.rigor_each_child { |child| scan_lookup_ivar_writes(child, prefix, scope_index) }
      end

      def record_lookup_ivar_write(node, prefix, scope_index)
        return unless LOOKUP_IVAR_WRITES.any? { |klass| node.is_a?(klass) }

        scope = scope_index[node.value] || scope_index[node]
        return if scope.nil? || !Inference::DefReturnTyper.optimistic_value?(
          node.value, scope, Inference::DefReturnTyper::LookupContext.new(scope_index, {}.compare_by_identity)
        )

        @lookup_ivars << [prefix.join("::"), node.name]
      end

      def record_attr_definers(call_node, class_name, symbol_names, ctx)
        symbol_names.each do |attr_name|
          ATTR_KINDS.fetch(call_node.name).each do |variant|
            method_name = variant == :writer ? :"#{attr_name}=" : attr_name
            ctx.definers << [[class_name, :instance, method_name], call_node]
          end
        end
      end

      def extract_symbol_arguments(call_node)
        Source::Literals.symbol_arguments(call_node)
      end

      # Returns a closure that looks up `:@<attr_name>` in the class-ivar accumulator carried by the first scope
      # the indexer associated with this file. The accumulator is populated by
      # `ScopeIndexer::ClassIvarIndex.build_class_ivar_index` before any statement evaluation runs, so the lookup
      # works even when attr_* declarations come before the corresponding ivar writes lexically.
      #
      # When `obs_ivar_map` is non-empty (i.e. `--params=observed` was used), it acts as a fallback: if the ivar
      # pre-pass resolved the type to `nil` or `Dynamic[top]` — typically because `@ivar = param` inside
      # `initialize` typed the param as `untyped` — the observation-derived type is substituted. This lets
      # `attr_reader :name` emit a concrete type when `ClassName.new("alice")` call sites are visible to the
      # observation scan. {#build_observed_ivar_map} leaves out an ivar anything else writes, so a writer-backed
      # field is skipped (issue #1410).
      def ivar_type_lookup(scope_index, class_name, obs_ivar_map = {})
        any_scope = scope_index.each_value.first
        return ->(_) {} if any_scope.nil?

        ivars     = any_scope.class_ivars_for(class_name)
        obs_ivars = obs_ivar_map[class_name] || {}
        lambda do |attr_name|
          type = ivars[:"@#{attr_name}"]
          type.nil? || dynamic_top?(type) ? obs_ivars[attr_name] : type
        end
      end

      # Records the observation-derived types of ivars assigned directly from `def initialize` parameters, keyed
      # by class name and then attribute name. Only populated when `@observations` is
      # non-empty (i.e. `--params=observed` was supplied). Matches the pattern `@ivar_name = param_name` where
      # `param_name` is a required / optional positional or keyword parameter of `initialize`.
      #
      # Issue #1410: the observed arguments describe the field only while those `@ivar = param_name` writes are
      # all that writes it. An `attr_writer` / `attr_accessor`, a write in another instance method or block, or
      # any other write in `initialize` lets the field hold values the observation never saw, so such an ivar is
      # left out and its accessor is skipped as `untyped_return`, as a hand-written setter is.
      def build_observed_ivar_map(root)
        return {} if @observations.empty?

        result = {}
        collect_init_ivar_obs(root, [], result)
        other_writes = Hash.new { |h, k| h[k] = Set.new }
        collect_other_ivar_writes(root, [], false, other_writes)
        result.to_h do |class_name, map|
          others = other_writes[class_name]
          [class_name, others.include?(ANY_IVAR) ? {} : map.reject { |attr_name, _| others.include?(:"@#{attr_name}") }]
        end
      end

      IVAR_WRITE_NODES = [
        Prism::InstanceVariableWriteNode, Prism::InstanceVariableOperatorWriteNode,
        Prism::InstanceVariableOrWriteNode, Prism::InstanceVariableAndWriteNode, Prism::InstanceVariableTargetNode
      ].freeze
      ANY_IVAR = :*
      private_constant :IVAR_WRITE_NODES, :ANY_IVAR

      # Records into `other_writes[class_name]` every instance ivar a class writes other than through an
      # `initialize`'s `@ivar = param_name`: the ivars an implicit-self `attr_writer` / `attr_accessor` names,
      # and every write inside an instance `def` or a block, an `instance_variable_set` on `self` included
      # ({#written_ivar}). `def self.x`, a `class << self` body and a bare class-body write set the class
      # object's ivars and do not count.
      #
      # `on_def`, when given, is called with each instance `def` reached and its class prefix, so another
      # per-class reading of instance-method ivar writes shares this walk ({#collect_lookup_ivar_writes}).
      def collect_other_ivar_writes(node, prefix, in_block, other_writes, &on_def)
        return unless node.is_a?(Prism::Node)

        case node
        when Prism::ClassNode, Prism::ModuleNode
          child_prefix = Source::ConstantPath.declaration_prefix(prefix, node.constant_path)
          return collect_other_ivar_writes(node.body, child_prefix, false, other_writes, &on_def) if child_prefix
        when Prism::SingletonClassNode then return
        when Prism::DefNode
          on_def&.call(node, prefix)
          return record_def_ivar_writes(node, prefix, other_writes)
        when Prism::BlockNode, Prism::LambdaNode then in_block = true
        end
        record_class_level_write(node, prefix, in_block, other_writes) unless prefix.empty?

        node.rigor_each_child { |child| collect_other_ivar_writes(child, prefix, in_block, other_writes, &on_def) }
      end

      # The ivars an `attr_writer` / `attr_accessor` on `self` names, or the ivar a write in a block sets.
      def record_class_level_write(node, prefix, in_block, other_writes)
        writes = other_writes[prefix.join("::")]
        attr_writer_names(node).each { |name| writes << :"@#{name}" }
        name = written_ivar(node) if in_block
        writes << name if name
      end

      ATTR_WRITER_DECLARATIONS = %i[attr_writer attr_accessor].freeze
      SEND_NAMES = %i[send public_send __send__].freeze
      private_constant :ATTR_WRITER_DECLARATIONS, :SEND_NAMES

      # The literal names `attr_writer :x` / `attr_accessor :x` declares when called on `self`, implicitly or as
      # `self.`, or through `send` / `public_send` / `__send__` with the declaration's name as a literal first
      # argument (`send(:attr_writer, :x)`). Any other call declares none this check sees.
      def attr_writer_names(node)
        return [] unless node.is_a?(Prism::CallNode) && (node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode))

        names = Source::Literals.symbol_arguments(node)
        return names if ATTR_WRITER_DECLARATIONS.include?(node.name)
        return [] unless SEND_NAMES.include?(node.name)

        ATTR_WRITER_DECLARATIONS.include?(Source::Literals.symbol_arg(node, 0)) ? names.drop(1) : []
      end

      # Every ivar write in an instance `def` counts, except, in `initialize`, the `@ivar = param_name` write
      # {#scan_ivar_param_assignments} keys the observation on.
      def record_def_ivar_writes(def_node, prefix, other_writes)
        return if def_node.body.nil? || def_node.receiver || prefix.empty?

        credited = Set.new.compare_by_identity
        if def_node.name == :initialize && def_node.parameters
          params = build_init_param_index(def_node.parameters).keys.to_set
          scan_ivar_param_assignments(def_node.body, params, {}, credited)
        end
        each_node(def_node.body) do |node|
          name = written_ivar(node)
          other_writes[prefix.join("::")] << name if name && !credited.include?(node)
        end
      end

      # The ivar `node` writes: a write node's name, an `instance_variable_set` on `self`'s literal name, or
      # `ANY_IVAR` for one whose name the analysis cannot read ({Inference::ReflectiveIvarWrite}).
      def written_ivar(node)
        return node.name if IVAR_WRITE_NODES.any? { |klass| node.is_a?(klass) }
        return nil unless Inference::ReflectiveIvarWrite.self_write?(node)

        Inference::ReflectiveIvarWrite.literal_name(node) || ANY_IVAR
      end

      def each_node(node, &)
        return unless node.is_a?(Prism::Node)

        yield node
        node.rigor_each_child { |child| each_node(child, &) }
      end

      def collect_init_ivar_obs(node, prefix, result)
        return unless node.is_a?(Prism::Node)

        case node
        when Prism::ClassNode, Prism::ModuleNode
          child_prefix = Source::ConstantPath.declaration_prefix(prefix, node.constant_path)
          if child_prefix
            collect_init_ivar_obs(node.body, child_prefix, result) if node.body
            return
          end
        when Prism::DefNode
          if node.name == :initialize && !prefix.empty?
            class_name = prefix.join("::")
            map = ivar_obs_from_initialize(class_name, node)
            result[class_name] = (result[class_name] || {}).merge(map) unless map.empty?
          end
          return
        end

        node.rigor_each_child { |c| collect_init_ivar_obs(c, prefix, result) }
      end

      # Derives the observation-derived attribute types of a single `def initialize`, matching `@ivar = param_name`
      # assignments against the available `[class_name, :initialize]` observations.
      def ivar_obs_from_initialize(class_name, def_node)
        obs_list = @observations[[class_name, :initialize]]
        return {} if obs_list.nil? || obs_list.empty?
        return {} if def_node.body.nil? || def_node.parameters.nil?

        param_index = build_init_param_index(def_node.parameters)
        return {} if param_index.empty?

        ivar_to_param = {}
        scan_ivar_param_assignments(def_node.body, param_index.keys.to_set, ivar_to_param)
        build_ivar_obs_type_map(ivar_to_param, param_index, obs_list)
      end

      # Maps `{ ivar_name => param_name }` to attribute types by looking up each param's observation types and
      # unioning them.
      def build_ivar_obs_type_map(ivar_to_param, param_index, obs_list)
        ivar_to_param.filter_map do |ivar_name, param_name|
          types = collect_param_obs_types(obs_list, param_name, param_index[param_name])
          next if types.empty?

          attr_name = ivar_name.to_s.delete_prefix("@").to_sym
          [attr_name, types.reduce { |acc, t| Type::Combinator.union(acc, t) }]
        end.to_h
      end

      # Collect observed argument types for a single parameter across all call-site observations. Returns an
      # array of Type objects (may be empty).
      def collect_param_obs_types(obs_list, param_name, param_info)
        case param_info[:kind]
        when :positional then obs_list.filter_map { |obs| obs.positional[param_info[:index]] }
        when :keyword    then obs_list.filter_map { |obs| obs.keyword[param_name] }
        else []
        end
      end

      # Map param_name_sym → { kind: :positional, index: N } or { kind: :keyword } for required / optional
      # positionals and required / optional keywords of a ParametersNode.
      def build_init_param_index(parameters)
        index  = {}
        offset = 0

        (parameters.requireds || []).each_with_index do |p, i|
          index[p.name] = { kind: :positional, index: offset + i } if p.respond_to?(:name)
        end
        offset += parameters.requireds&.size || 0

        (parameters.optionals || []).each_with_index do |p, i|
          index[p.name] = { kind: :positional, index: offset + i } if p.respond_to?(:name)
        end

        (parameters.keywords || []).each do |kw|
          index[kw.name] = { kind: :keyword } if kw.respond_to?(:name)
        end

        index
      end

      # Walk a def body for direct `@ivar = local_var` assignments where `local_var` is one of the listed
      # parameter names. Records ivar_name (Symbol with `@` prefix) → param_name. Does not recurse into nested
      # defs / classes / modules. A read counts only when it reaches the method's own parameter: its
      # `LocalVariableReadNode#depth` equals the number of blocks / lambdas between it and the method, so a
      # block parameter of the same name (`each { |count| @count = count }`) is not the constructor argument
      # (#1410). `credited`, when given, collects every write node the result is keyed on.
      def scan_ivar_param_assignments(node, param_names, result, credited = nil, scopes = 0)
        return unless node.is_a?(Prism::Node)

        ivar, param = param_assignment(node, param_names, scopes)
        if ivar
          result[ivar] ||= param
          credited << node if credited && result[ivar] == param
        end

        return if node.is_a?(Prism::DefNode) ||
                  node.is_a?(Prism::ClassNode) ||
                  node.is_a?(Prism::ModuleNode)

        scopes += 1 if node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode)
        node.rigor_each_child { |c| scan_ivar_param_assignments(c, param_names, result, credited, scopes) }
      end

      # `[ivar, param]` for `@ivar = param` whose read reaches the method's own parameter `param`, else nil.
      def param_assignment(node, param_names, scopes)
        return nil unless node.is_a?(Prism::InstanceVariableWriteNode)

        read = node.value
        return nil unless read.is_a?(Prism::LocalVariableReadNode) && read.depth == scopes
        return nil unless param_names.include?(read.name)

        [node.name, read.name]
      end

      def build_attr_candidates(call_name, class_name, attr_name, ivar_type, ctx)
        ATTR_KINDS.fetch(call_name).flat_map do |variant|
          method_name = variant == :writer ? :"#{attr_name}=" : attr_name
          candidate = build_attr_candidate(class_name, method_name, variant, ivar_type, ctx)
          candidate ? [candidate] : []
        end
      end

      def build_attr_candidate(class_name, method_name, variant, ivar_type, ctx)
        inline_skip = inline_skip_reason(ctx.path, class_name, method_name, :instance)
        return attr_skipped(ctx.path, class_name, method_name, inline_skip) if inline_skip

        inline = inline_declarations.lookup(ctx.path, class_name, method_name, :instance)
        return inline_attr_candidate(class_name, method_name, inline, ctx) if inline&.declared?

        if ivar_type.nil? || dynamic_top?(ivar_type)
          return attr_skipped(ctx.path, class_name, method_name, :untyped_return)
        end

        scope = ctx.scope_index.each_value.first
        environment = scope&.environment
        method_def = lookup_existing_method(class_name, method_name, :instance, environment, scope)
        if method_def.nil?
          attr_new_candidate(ctx.path, class_name, method_name, variant, ivar_type)
        else
          attr_compare_against_declared(ctx.path, class_name, method_name, variant, ivar_type, method_def)
        end
      end

      # ADR-112 WD4 — an attribute typed inline (`attr_reader :name #: String`) is written from that type, in
      # the long `def` form the rest of the attr path uses.
      def inline_attr_candidate(class_name, method_name, inline, ctx)
        scope = ctx.scope_index.each_value.first
        method_def = lookup_existing_method(class_name, method_name, :instance, scope&.environment, scope)
        rbs = "def #{method_name}: #{inline.method_types.join(' | ')}"
        inline_candidate(ctx.path, class_name, method_name, :instance, rbs, inline, method_def)
      end

      def attr_new_candidate(path, class_name, method_name, variant, ivar_type)
        build_candidate(
          path: path,
          class_name: class_name,
          method_name: method_name,
          kind: :instance,
          classification: Classification::NEW_METHOD,
          inferred_return: ivar_type,
          rbs: render_attr_rbs_line(method_name, variant, ivar_type, class_name)
        )
      end

      def attr_compare_against_declared(path, class_name, method_name, variant, ivar_type, method_def)
        declared = build_declared_return(method_def)
        declared_rbs = declared&.erase_to_rbs
        inferred_rbs = ivar_type.erase_to_rbs

        if declared.nil? || declared_rbs == inferred_rbs || !tighter?(declared, ivar_type)
          return attr_equivalent(path, class_name, method_name, ivar_type, declared_rbs)
        end

        build_candidate(
          path: path, class_name: class_name, method_name: method_name,
          kind: :instance, classification: Classification::TIGHTER_RETURN,
          inferred_return: ivar_type, declared_return_rbs: declared_rbs,
          rbs: render_attr_rbs_line(method_name, variant, ivar_type, class_name)
        )
      end

      def attr_equivalent(path, class_name, method_name, ivar_type, declared_rbs)
        build_candidate(
          path: path, class_name: class_name, method_name: method_name,
          kind: :instance, classification: Classification::EQUIVALENT,
          inferred_return: ivar_type, declared_return_rbs: declared_rbs
        )
      end

      def attr_skipped(path, class_name, method_name, reason)
        build_candidate(
          path: path, class_name: class_name, method_name: method_name,
          kind: :instance, classification: Classification::SKIPPED, skip_reason: reason
        )
      end

      # Slice 4 emits attr_* in the long-form `def` spelling so the existing writer's `MethodDefinition`-based
      # merge path applies without extra wiring. Users who prefer the idiomatic `attr_reader name: Type` short
      # form can normalise post-emit; the writer-side member detection (slice 2) treats existing `attr_*`
      # declarations as user-authored so a paired source-side `attr_reader` never produces a duplicate `def`
      # insertion.
      def render_attr_rbs_line(method_name, variant, ivar_type, owner = nil)
        erased = elaborated_rbs(ivar_type, owner: owner)
        wrapped = paren_wrap_union(erased)
        case variant
        when :reader then "def #{method_name}: () -> #{wrapped}"
        when :writer then "def #{method_name}: (#{erased}) -> #{wrapped}"
        end
      end

      # One candidate per member accessor and constructor {MetaClassShape} renders for each layout-carrying class.
      # These are the members no `def` or `attr_*` in the source declares, so nothing else in sig-gen can find them —
      # and once `register_meta_classes` has declared the class, an undeclared member reads as a missing one.
      def collect_meta_member_candidates(path, scope_index)
        return [] if @meta_layouts.empty?

        scope = scope_index.each_value.first
        environment = scope&.environment
        @meta_layouts.flat_map do |class_name, layout|
          types = meta_member_types(class_name, layout.member_names)
          shape = MetaClassShape.of(
            kind: layout.kind, members: layout.member_names, keyword_init: layout.keyword_init,
            member_types: types.transform_values { |type| paren_wrap_union(union_erase([type], owner: class_name)) }
          )
          shape.member_decls.filter_map do |member|
            meta_member_candidate(path, class_name, member, types, scope, environment)
          end
        end
      end

      def meta_member_candidate(path, class_name, member, types, scope, environment)
        existing = lookup_existing_method(class_name, member.method_name, member.kind, environment, scope)
        return nil if declared_on_class_itself?(existing, class_name)

        build_candidate(
          path: path, class_name: class_name, method_name: member.method_name, kind: member.kind,
          classification: Classification::NEW_METHOD,
          inferred_return: types[member.source_member] || Type::Combinator.untyped,
          rbs: member.rbs
        )
      end

      # Whether an RBS declaration found for a member is the user's own, i.e. sits on this very class. Inheritance
      # is the whole point of the distinction: `::Data.new: () -> bot` and `::Struct.new`'s factory both answer the
      # `.new` lookup for every value class, and deferring to them is what leaves the arity false positive in place.
      def declared_on_class_itself?(method_def, class_name)
        return false if method_def.nil?
        return false unless method_def.respond_to?(:defined_in)

        method_def.defined_in.to_s.delete_prefix("::") == class_name
      end

      # `--params=observed` member types. {ObservationCollector} routes `Point.new(...)` call sites to
      # `[class_name, :initialize]`, so a keyword call site names its member directly, while a positional one is
      # matched by index — and only from call sites whose arity covers the whole member list, so a one-argument
      # `Point.new(attrs)` shim cannot type member 0 as `Hash`. Empty without `--params=observed`.
      def meta_member_types(class_name, members)
        observations = @observations[[class_name, :initialize]] || []
        return {} if observations.empty?

        full_arity = observations.select { |obs| obs.positional.size == members.size }
        members.each_with_index.to_h do |member, index|
          observed = observations.filter_map { |obs| obs.keyword[member] } +
                     full_arity.filter_map { |obs| obs.positional[index] }
          [member, observed.empty? ? nil : Type::Combinator.union(*observed)]
        end.compact
      end
    end
  end
end
