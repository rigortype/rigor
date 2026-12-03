# frozen_string_literal: true

module Rigor
  class Scope
    # ADR-134 WD3, slice S2 — the validator registry: every part of the **world** (what an uncached analysis
    # reads) and the validator that sees a change of it. It covers each {DiscoveryIndex} member and the parts that
    # are not one (the RBS environment, the plugin surface, …).
    #
    # The registry stands beside `DiscoveryIndex::MEMBER_CLASSES` and is not derived from it: that table says what
    # kind of fact a member holds (it calls the mixin lists `set_valued`), while a validator and a comparable are
    # about how a change is seen and compared. `spec/rigor/scope/world_registry_spec.rb` fails on a member no part
    # names, and requires every `carried` and `external` part to list the inputs its builder reads, each with an
    # example that edits that input and compares a warm run with a cold one (invariant I3; #3535 was a part whose
    # entry was present and wrong).
    #
    # Nothing reads the registry to decide a reuse yet: `World#moved` waits for gate G-A (ADR-134 decision 6). It
    # is what the read audit (`Rigor::ReadAudit`) reads to choose the members a view covers, and what the purity
    # harness reads to choose the parts it re-derives.
    module WorldRegistry
      # The validators (ADR-134 WD3's table), and what each means.
      VALIDATORS = {
        fold: "a pure function of the per-file seed bundles; re-derived from them and diffed",
        carried: "stored in the incremental snapshot and diffed entrywise",
        identity: "rebuilt whole; a change is a change of everything",
        external: "a file input whose every change moves a fingerprint part or a carried row",
        file_derived: "built for the analysed file inside its recording window; its builder's reads are the rows",
        file_local: "a function of the analysed file's own parse",
        run_state: "the run's own state, not a fact of the program; no cached answer may be a function of it"
      }.freeze

      # The validators whose part is checked by code the part must name (`by:`), and whose builder's inputs must
      # each have an example.
      INPUT_CHECKED = %i[carried external].freeze

      # One input a part's builder reads, and the example that edits it: `[spec file, example description]`.
      # `stale:` names the issue of an edit the validator is known not to see, which the example pins.
      Input = Data.define(:name, :example, :stale)

      # One part of the world.
      #
      # - `fills`: the {DiscoveryIndex} members the part fills (none for a part that is not a member's).
      # - `by`: the code that validates the part, as `"Constant#method"` or `"Constant.method"`. A `fold` part has
      #   none of its own; a `file_derived` part names its builder; `file_local` and `run_state` name nothing.
      # - `comparable`: `:exact` (order included) unless the part is listed `:unordered`.
      # - `inputs`: for a `carried` or `external` part, what its builder reads.
      Part = Data.define(:name, :validator, :fills, :by, :comparable, :inputs, :reason)

      def self.part(name, validator, reason, members: [], by: nil, comparable: :exact, inputs: [])
        Part.new(name: name, validator: validator, fills: members.freeze, by: by, comparable: comparable,
                 inputs: inputs.freeze, reason: reason)
      end
      private_class_method :part

      def self.input(name, spec, example, stale: nil)
        Input.new(name: name, example: [spec, example].freeze, stale: stale)
      end
      private_class_method :input

      PRE_EVAL_SPEC = "spec/rigor/analysis/pre_eval_publication_incremental_spec.rb"
      WORLD_SPEC = "spec/rigor/analysis/world_part_inputs_incremental_spec.rb"
      private_constant :PRE_EVAL_SPEC, :WORLD_SPEC

      PARTS = [
        # -- fold: the cross-file tables, each a function of the bundles alone -------------------------------
        part(:declarations, :fold, "the class and module names and where each is declared",
             members: %i[discovered_classes discovered_class_sources]),
        part(:def_slots, :fold, "each method's def node, its first-seen site and the nodes a possible definer contests",
             members: %i[discovered_def_nodes discovered_singleton_def_nodes discovered_def_sources
                         discovered_singleton_def_sources contested_discovered_def_nodes
                         contested_discovered_singleton_def_nodes]),
        part(:method_tables, :fold, "which names each class answers, their visibilities and parameter envelopes",
             members: %i[discovered_methods possible_discovered_methods discovered_method_visibilities
                         contested_discovered_method_visibilities discovered_parameter_envelopes
                         contested_discovered_parameter_envelopes]),
        part(:ancestry, :fold, "superclasses, the ordered mixin lists, the edges whose order is not a fact, and the " \
                               "cref each ancestor name resolves in",
             members: %i[discovered_superclasses discovered_includes discovered_prepends discovered_extends
                         unpositioned_mixins discovered_header_nestings]),
        part(:header_anchors, :fold, "the name the fold settled for each compact header; stored and compared whole " \
                                     "until the fold is diffed (slice F4)",
             members: %i[header_anchors], by: "Rigor::Analysis::HeaderAnchors#moved?"),
        part(:layouts, :fold, "the Data and Struct member layouts",
             members: %i[data_member_layouts struct_member_layouts]),
        part(:censuses, :fold, "the per-file def and block ranges, the refinements and the global-write census",
             members: %i[discovered_deferred_ranges possible_discovered_deferred_ranges discovered_refinements
                         discovered_global_write_census]),
        part(:literal_constants, :fold, "the literal constant table and the write census's projections of it",
             members: %i[in_source_constants published_constant_names constant_sources constant_writers
                         constant_shadowers]),

        # -- carried ---------------------------------------------------------------------------------------
        part(:pre_eval_publication, :carried, "the pre_eval: constants, typed against the project outside the fold",
             members: %i[in_source_constants published_constant_names],
             by: "Rigor::Analysis::PreEvalPublication#stale_readers",
             inputs: [
               input(:listed_file, WORLD_SPEC, "re-types the publication when a listed pre_eval: file is edited"),
               input(:project_method, PRE_EVAL_SPEC, "re-checks the reader when the method the constant is typed " \
                                                     "through changes its return (the issue)"),
               input(:project_constant, PRE_EVAL_SPEC,
                     "re-checks the reader of a pre_eval constant that reads a constant lib defines"),
               input(:unlisted_writer, WORLD_SPEC,
                     "retracts a pre_eval: constant when an unlisted file starts to assign it"),
               input(:parameter_inference, WORLD_SPEC,
                     "agrees with a cold run on a pre_eval: constant whose method stores an inferred parameter")
             ]),
        part(:parameter_inference, :carried, "the call-site parameter-inference table",
             members: %i[param_inferred_types],
             by: "Rigor::Analysis::IncrementalSession#param_seed_invalidation",
             inputs: [
               input(:call_site, WORLD_SPEC, "re-checks a def whose inferred parameter moves with another file's call"),
               input(:callee_file, WORLD_SPEC, "re-collects the table when the def's own file is edited")
             ]),

        # -- external --------------------------------------------------------------------------------------
        part(:dependency_source_index, :external,
             "the methods, refinements and constants of the gems under dependencies.source_inference",
             members: %i[discovered_refinements],
             by: "Rigor::Cache::IncrementalSnapshot.dependency_source_parts",
             inputs: [
               input(:gem_version, WORLD_SPEC, "drops the snapshot when a walked gem's version moves"),
               input(:gem_file_in_place, WORLD_SPEC, "keeps a stale answer for a path: gem edited in place",
                     stale: 3579)
             ]),
        part(:discovery_seed, :external,
             "the tables a caller supplies through discovery_seed: (the editor publish); the caller rebuilds them " \
             "per request and no snapshot is written under one",
             by: "Rigor::LanguageServer::ProjectContext#discovery_seed_for"),

        # -- identity --------------------------------------------------------------------------------------
        part(:rbs_environment, :identity, "the loaded signatures: core, stdlib, gems, the project's sig/",
             by: "Rigor::Cache::IncrementalSnapshot.fingerprint"),
        part(:plugin_surface, :identity, "the loaded plugins and their versions",
             by: "Rigor::Cache::IncrementalSnapshot.fingerprint"),
        part(:configuration, :identity, "the configuration's content",
             by: "Rigor::Cache::IncrementalSnapshot.fingerprint"),
        part(:synthesized_source_rbs, :identity, "the signatures synthesized from in-source annotations",
             by: "Rigor::Analysis::SourceRbsGate#verify"),

        # -- file_derived ----------------------------------------------------------------------------------
        part(:class_ivars, :file_derived, "the joined type of each ivar's writes, another file's writes included",
             members: %i[class_ivars],
             by: "Rigor::Inference::ScopeIndexer::ClassIvarIndex.build_class_ivar_index"),
        part(:class_cvars, :file_derived, "the joined type of each class variable's writes",
             members: %i[class_cvars],
             by: "Rigor::Inference::ScopeIndexer::ClassCvarCensus.build_class_cvar_index"),
        part(:program_globals, :file_derived, "the joined type of each global's writes, and its declared seed",
             members: %i[program_globals program_global_seeds],
             by: "Rigor::Inference::ScopeIndexer::ProgramGlobals.seed_program_globals"),
        part(:published_constant_marks, :file_derived, "the ivars, class variables and local aliases the file seeds " \
                                                       "from a published constant",
             members: %i[published_constant_ivars published_constant_cvars published_constant_alias_names],
             by: "Rigor::Inference::ScopeIndexer::PublishedConstantIvars.seed_published_constant_ivars"),

        # -- file_local ------------------------------------------------------------------------------------
        part(:syntactic, :file_local, "read off the analysed file's own tree",
             members: %i[declared_types discovered_def_nestings local_constant_names patched_line_readers
                         clears_last_status defines_case_equality in_effect_refinements implicit_self_evidence]),

        # -- run_state -------------------------------------------------------------------------------------
        part(:run_generation, :run_state, "the identity token of the current run", members: %i[run_generation])
      ].freeze

      # `{member => [Part]}`. A member may have a `fold` and a `carried` part (the constant table joins the literal
      # fold with the `pre_eval:` publication), or a `fold` and an `external` one (the refinements).
      BY_MEMBER = PARTS.each_with_object({}) do |part, table|
        part.fills.each { |member| (table[member] ||= []) << part }
      end.each_value(&:freeze).freeze

      def self.parts_for(member) = BY_MEMBER.fetch(member, [].freeze)

      # The members a recording view covers: every member with a part that is not read off the analysed file's own
      # parse and is not the run's state.
      def self.viewed_members
        BY_MEMBER.select { |_, parts| parts.any? { |part| !%i[file_local run_state].include?(part.validator) } }.keys
      end

      # The members whose every part is a pure fold of the bundles: what the purity harness re-derives.
      def self.fold_members
        BY_MEMBER.select { |_, parts| parts.any? { |part| part.validator == :fold } }.keys
      end

      # Every {DiscoveryIndex} member, as `MEMBER_CLASSES` lists them: the registry attaches to that table, whose own
      # spec fails on a member it leaves out.
      def self.index_members = DiscoveryIndex::MEMBER_CLASSES.each_value.flat_map(&:keys)

      # The findings of a registry over `members`, empty when it holds: a member no part names, a part naming a
      # member that does not exist, an unknown validator or comparable, a `carried`/`external` part with no `by:`,
      # and a `carried` part with no input.
      def self.findings(members: index_members, parts: PARTS)
        named = parts.flat_map(&:fills)
        findings = (members - named).map { |member| "#{member}: no world part names it" }
        findings.concat((named - members).uniq.map { |member| "#{member}: named by a part, not a member" })
        parts.each { |part| findings.concat(part_findings(part)) }
        findings
      end

      def self.part_findings(part)
        findings = []
        findings << "#{part.name}: unknown validator #{part.validator}" unless VALIDATORS.key?(part.validator)
        findings << "#{part.name}: unknown comparable #{part.comparable}" unless
          %i[exact unordered].include?(part.comparable)
        return findings unless INPUT_CHECKED.include?(part.validator)

        findings << "#{part.name}: a #{part.validator} part names no validator (by:)" if part.by.nil?
        findings << "#{part.name}: a carried part lists no input" if part.validator == :carried && part.inputs.empty?
        findings
      end
      private_class_method :part_findings
    end
  end
end
