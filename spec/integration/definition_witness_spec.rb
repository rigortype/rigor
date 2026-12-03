# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"
require "rigor/protection/discovery_seed"
require "rigor/language_server/project_context"
require "rigor/reflection/definition_sites"
require_relative "../support/ruby_run"
require_relative "../support/definition_witness_fixtures"
require_relative "../support/definer_site_invariant"

# ADR-119, amendment 2026-12-02 (#143 S0) — the owner-level witness of the candidate set. Each fixture is run in a
# child Ruby, in both worlds where it reads `ENV["Q"]`, and the owner Ruby reports is held against
# `Inference::DefinerResolution.candidate_set` read through `Reflection.method_definers`: the candidate owners
# contain it, or the set declines, or the fixture is one of the amendment's named residuals. Positions are the
# later slices' (`Reflection::DefinitionSites`); a definer discovery files under no owner is witnessed here only
# as "not closed".
RSpec.describe "definition witness (owner level)" do
  let(:project_dirs) { [] }

  after { project_dirs.each { |dir| FileUtils.rm_rf(dir) } }

  def project_scope(files)
    dir = Dir.mktmpdir("rigor-definition-witness-")
    project_dirs << dir
    paths = files.map { |name, source| File.join(dir, name).tap { |path| File.write(path, source) } }
    tables = Rigor::Protection::DiscoverySeed.discovery_tables(paths)
    base = Rigor::Scope.empty
    base.with_discovery(base.discovery.with(**tables))
  end

  # The same project through one fold, with the site reader over its bundles (#143 S2).
  def folded_project(files)
    dir = Dir.mktmpdir("rigor-definition-witness-")
    project_dirs << dir
    paths = files.map { |name, source| File.join(dir, name).tap { |path| File.write(path, source) } }
    bundles = Rigor::Protection::DiscoverySeed.bundles(paths: paths)
    fold = Rigor::Protection::DiscoverySeed.fold_for_buffer(paths: paths, bundles: bundles, buffer: nil)
    base = Rigor::Scope.empty
    [base.with_discovery(base.discovery.with(**fold.tables)), Rigor::Reflection::DefinitionSites.for_fold(fold)]
  end

  def worlds(fixture) = fixture.files.values.any? { |source| source.include?('ENV["Q"]') } ? [false, true] : [false]

  # The owner Ruby finds, by name: `#<Class:K>` is `K`'s singleton, spelled `K`.
  def ruby_owners(fixture)
    worlds(fixture).map do |world|
      program = "#{'ENV["Q"] = "1"' if world}\n#{fixture.files.values.join("\n")}\nputs(#{fixture.truth})\n"
      RubyRun.stdout(program, prelude: fixture.prelude).chomp.sub(/\A#<Class:([A-Z][\w:]*)>\z/, '\1')
    end
  end

  def definers(fixture)
    scope = project_scope(fixture.files)
    Rigor::Reflection.method_definers(fixture.klass, fixture.name, kind: fixture.side, scope: scope)
  end

  # Every name the set stands behind: the project candidates, and each external entry that declares the name or
  # that the project declares, under the name it resolves to.
  def candidate_names(definers, scope)
    set = definers.candidate_set
    externals = set.externals.flat_map do |entry, standing|
      standing == :unknown ? [] : [entry.declared_name(scope), *entry.candidates].compact
    end
    definers.targets.map(&:owner) + externals
  end

  def refuses?(set) = !set.incomplete.nil? || set.externals.any? { |_entry, standing| standing == :unknown }

  DefinitionWitnessFixtures::ALL.each do |fixture|
    describe fixture.id do
      let(:scope) { project_scope(fixture.files) }
      let(:definers) do
        Rigor::Reflection.method_definers(fixture.klass, fixture.name, kind: fixture.side, scope: scope)
      end
      let(:set) { definers.candidate_set }

      it "is #{fixture.expect} against Ruby's owner#{" (#{fixture.note})" if fixture.note}" do
        truth = ruby_owners(fixture) - ["none"]
        names = candidate_names(definers, scope)
        case fixture.expect
        when :contains
          expect(refuses?(set)).to be(false)
          expect(truth - names).to be_empty
        when :refuses then expect(refuses?(set)).to be(true)
        when :unowned
          expect(definers.unowned_def?).to be(true)
          expect(definers.closed?).to be(false)
        when :residual
          expect(refuses?(set)).to be(false)
          expect(truth).not_to be_empty
          expect(names & truth).to be_empty
        else raise "unknown expectation #{fixture.expect.inspect}"
        end
      end

      it "states its verdicts" do
        stated = { known: fixture.known, closed: fixture.closed, tainted: fixture.tainted }.compact
        actual = { known: definers.known?, closed: definers.closed?, tainted: set.tainted }.slice(*stated.keys)
        expect(actual).to eq(stated)
        expect(definers.closed? && !definers.known?).to be(false)
      end

      it "keeps `known` equal to the `:site` read's `Known` for every class, name and side" do
        expect(DefinerSiteInvariant.violations(scope)).to be_empty
      end

      # #143 S2 — the handle-aware test replaces the name test and may only add closed sets. On these fixtures it
      # adds none: every block `def` here either lands on the class asked about or is unattributed. The `:unowned`
      # fixtures are the ones Ruby's definer is such a `def` in, and the site reader names its site.
      it "states the same verdicts with the site reader, and names the `def` no owner holds" do
        folded, sites = folded_project(fixture.files)
        by_site = Rigor::Reflection.method_definers(fixture.klass, fixture.name, kind: fixture.side, scope: folded,
                                                                                 sites: sites)
        expect([by_site.known?, by_site.closed?, by_site.unowned_def?, by_site.targets.map(&:to_s)])
          .to eq([definers.known?, definers.closed?, definers.unowned_def?, definers.targets.map(&:to_s)])
        next unless fixture.expect == :unowned

        ownerless = sites.ownerless(fixture.name)
        blocks = sites.block_definers(fixture.klass, fixture.name, scope: folded)
        expect(ownerless.unattributed.size + blocks.size).to be >= 1
      end
    end
  end

  describe "the candidates as symbols" do
    def fixture(id) = DefinitionWitnessFixtures::ALL.find { |candidate| candidate.id == id }

    def targets(id) = definers(fixture(id)).targets.map(&:to_s)

    it "names the module, never the extender, for a `module_function` method reached through `extend`" do
      expect(targets("module_function_extender")).to eq(["Shell#shell_quote"])
      expect(targets("module_function_own")).to eq(["Shell.shell_quote"])
    end

    # The language server's seeded scope serves an unchanged file's `def` as a handle, whose nesting and identity
    # exist only inside a resolver run scope: the read installs one, so the fold copy on the extender is seen.
    it "names the module from a seeded scope whose defs are handles, with no run scope around the call" do
      fixture = fixture("module_function_extender")
      dir = Dir.mktmpdir("rigor-definition-witness-")
      project_dirs << dir
      fixture.files.each { |name, source| File.write(File.join(dir, name), source) }
      File.write(File.join(dir, ".rigor.yml"), "paths:\n  - .\n")
      configuration = Rigor::Configuration.load(File.join(dir, ".rigor.yml"))
      context = Rigor::LanguageServer::ProjectContext.new(configuration: configuration)
      path = File.join(dir, "b.rb")
      scope = context.seeded_scope_for(path: path, bytes: File.read(path))
      expect(scope.discovery.discovered_singleton_def_nodes.fetch("Thumb").fetch(:shell_quote))
        .to be_a(Rigor::Inference::DefHandle)
      expect(Rigor::Inference::DefNodeResolver.run_scope?).to be(false)
      definers = Rigor::Reflection.method_definers("Thumb", :shell_quote, kind: :singleton, scope: scope)
      expect([definers.targets.map(&:to_s), definers.known?]).to eq([["Shell#shell_quote"], true])
    end

    it "asks past a removal, so the next definer joins" do
      expect(targets("D8")).to eq(["C#greet", "Base#greet"])
    end

    it "lists every recording entry where an order mark stands for the name" do
      expect(targets("conditional_mixin")).to eq(["Q#greet", "Base#greet"])
    end

    it "lists the next entry behind a possible definer" do
      expect(targets("possible_def")).to eq(["C#greet", "Base#greet"])
    end

    it "reports the off-chain modules beside the hits under a hook, and only there" do
      expect(targets("h5")).to eq(["C#greet", "Installer::Overrides#greet"])
      expect(targets("override")).to eq(["C#greet"])
    end

    it "lists every recording entry where a fork does not settle" do
      expect(targets("unsettled_fork")).to eq(["Base#greet", "M#greet"])
    end

    it "leaves a module of the chain behind the hit, and a class, out of the off-chain modules" do
      expect(targets("hook_with_chain_module")).to eq(["C#greet", "Installer::Overrides#greet"])
    end

    it "does not report an object-extended module beside itself" do
      fixture = fixture("ty2_extend")
      definers = Rigor::Reflection.method_definers("Loud", :greet, kind: :instance, scope: project_scope(fixture.files))
      expect([definers.targets.map(&:to_s), definers.candidate_set.tainted]).to eq([["Loud#greet"], []])
    end

    it "reports them under a mark that says the set of mixins is unknown" do
      expect(targets("g1_project")).to eq(["Base#greet", "Loud#greet"])
    end

    it "reports an object-extended module that records the name" do
      expect(targets("ty2_extend")).to eq(["C#greet", "Loud#greet"])
    end

    it "keeps one owner for a key two files define" do
      expect(targets("two_files")).to eq(["C#greet"])
    end

    it "classifies the external entries that may answer" do
      ids = %w[external_declares external_unknown project_declared_concern r3a external_lacks
               open_order_external_declares]
      standings = ids.to_h do |id|
        [id, definers(fixture(id)).candidate_set.externals.map { |entry, standing| [entry.raw.to_s, standing] }]
      end
      expect(standings).to eq("external_declares" => [["Comparable", :declares]],
                              "external_unknown" => [["GemLoud", :unknown]],
                              "project_declared_concern" => [["Handling", :project_declared]],
                              "r3a" => [["GemMod", :project_declared]], "external_lacks" => [],
                              "open_order_external_declares" => [["Comparable", :declares]])
    end

    it "reports the implicit tail where no entry answers a name `Object` declares, and only there" do
      scope = project_scope(fixture("own_def").files)
      sets = %i[to_s nope greet].to_h do |name|
        set = Rigor::Reflection.method_definers("C", name, kind: :instance, scope: scope).candidate_set
        [name, [set.implicit_tail, set.declined]]
      end
      expect(sets).to eq(to_s: [true, :implicit_object], nope: [false, :absent], greet: [false, nil])
      own = project_scope("a.rb" => "class C; def to_s = 'c'; end\n")
      closing = Rigor::Reflection.method_definers("C", :to_s, kind: :instance, scope: own)
      expect(closing.candidate_set.implicit_tail).to be(false)
    end

    it "names why a set may miss a definer on the chain" do
      ids = %w[truncated_chain sf_hook_extend own_def stray_copy singleton_prepend_splat stray_copy_behind_the_read
               singleton_hook_behind_the_read]
      incomplete = ids.to_h do |id|
        set = definers(fixture(id)).candidate_set
        [id, id.end_with?("the_read") ? [set.incomplete, set.declined] : set.incomplete]
      end
      expect(incomplete).to eq("truncated_chain" => :chain_truncated, "sf_hook_extend" => :singleton_hook,
                               "own_def" => nil, "stray_copy" => :stray_copy, "singleton_prepend_splat" => nil,
                               "stray_copy_behind_the_read" => %i[stray_copy unsettled_marks],
                               "singleton_hook_behind_the_read" => %i[singleton_hook unsettled_marks])
    end

    it "stands behind a hit ahead of the cut on a truncated chain" do
      scope = project_scope(fixture("truncated_chain").files)
      near = Rigor::Reflection.method_definers("K101", :near, kind: :instance, scope: scope)
      expect([near.candidate_set.incomplete, near.known?, near.targets.map(&:to_s)]).to eq([nil, true, ["K101#near"]])
    end

    it "reaches the modules an object-extended module includes or prepends" do
      expect(targets("extended_module_includes")).to eq(["C#greet", "L0#greet"])
      expect(targets("extended_module_prepends")).to eq(["C#greet", "L0#greet"])
    end

    it "keeps to the first hit and the next behind a possible one where a fork settled" do
      expect(targets("settled_fork_behind_a_possible_def")).to eq(["C#greet", "Base#greet"])
    end

    it "leaves a superclass-edge external behind the last hit out, whatever the order" do
      expect(definers(fixture("open_order_superclass_external")).candidate_set.externals).to eq([])
    end

    it "tests the hook against the chain's end where no hit is certain" do
      set = definers(fixture("possible_singleton_def_under_a_hook")).candidate_set
      expect([set.hits.map(&:owner), set.incomplete]).to eq([["C"], :singleton_hook])
    end

    it "counts a module's instance side as off the chain where only its singleton is an entry" do
      expect(targets("module_singleton_under_its_own_hook")).to eq(["M.greet", "M#greet"])
      expect(targets("extended_module_singleton")).to eq(["L.greet", "L#greet"])
    end

    it "names a module once where it is both an unnamed mixin and object-extended" do
      expect(targets("hook_and_object_extension")).to eq(["C#greet", "Installer::Overrides#greet"])
    end

    # ADR-46 — the two table-wide reads and the range-row read depend on every file, so each files a name edge.
    it "files the name edges of its table-wide reads while a recording is active" do
      scope = project_scope(fixture("ty2_extend").files)
      record = Rigor::Analysis::DependencyRecorder.record_for("/consumer.rb") do
        Rigor::Reflection.method_definers("C", :greet, kind: :instance, scope: scope)
      end
      expect(record.missing).to include("mark:*", "defines:greet")
    end

    it "files `defines:<name>` for the range-row read alone, and `mark:*` for the object-extension read alone" do
      scope = project_scope(fixture("own_def").files)
      rows = Rigor::Analysis::DependencyRecorder.record_for("/consumer.rb") do
        Rigor::Reflection.send(:unowned_def?, scope, :greet)
      end
      set = Rigor::Analysis::DependencyRecorder.record_for("/consumer.rb") do
        Rigor::Inference::DefinerCandidates.send(:object_extended, scope, :other, [])
      end
      modules = Rigor::Analysis::DependencyRecorder.record_for("/consumer.rb") do
        Rigor::Inference::DefinerCandidates.send(:recording_modules, scope, :greet) { true }
      end
      expect([rows.missing.to_a, set.missing.to_a.sort, modules.missing.to_a])
        .to eq([["defines:greet"], ["defines:other", "mark:*"], ["defines:greet"]])
    end

    # The reviewed fixtures whose answer leaves Ruby's owner out. `closed` is true where a reader that edits would
    # be wrong as well. They are examples of classes, not the classes: `closed?` is bounded by what the tables
    # record, and a shape that leaves no fact is closed and wrong whether or not a fixture here shows it. The
    # pin makes a fixture entering or leaving either list a reviewed change.
    it "holds exactly the reviewed residuals" do
      residual = DefinitionWitnessFixtures::ALL.select { |candidate| candidate.expect == :residual }
      closed, listed = residual.partition { |candidate| definers(candidate).closed? }
      expect(closed.map(&:id)).to eq(%w[r3b mp extend_in_a_block extend_in_a_lambda extend_in_define_method
                                        extend_by_send extend_with_a_variable singleton_class_include
                                        prepend_in_an_iterator prepend_in_a_lambda prepend_through_const_get
                                        lexical_shadow removal_on_a_local removal_through_const_get
                                        removal_through_self_class attr_reader_on_a_local mixin_by_an_extended_macro
                                        absolute_mixin_in_a_namespace absolute_prepend_in_a_namespace
                                        external_hook_behind_the_hit])
      expect(listed.map(&:id)).to eq(%w[g1 extended_module_chain_cut extended_module_includes_external
                                        removal_by_send removal_on_the_constant removal_by_send_on_the_constant
                                        removal_of_a_constant_name removal_in_an_iterator removal_in_another_class
                                        define_method_in_an_iterator define_method_in_a_class_macro
                                        attr_reader_splat computed_alias_method def_delegators_splat
                                        singleton_define_method_in_an_iterator singleton_attr_reader_splat
                                        string_class_eval extend_at_top_level extend_in_a_class_body
                                        singleton_def_at_top_level delegate_in_a_class_body
                                        hook_from_a_string_class_eval hook_from_an_iterator
                                        included_hook_from_a_string_class_eval
                                        extended_module_defines_in_an_iterator extended_module_string_class_eval
                                        extended_module_hook macro_on_a_superclass macro_in_an_extended_module
                                        removal_by_an_extended_macro removal_on_an_alias_constant
                                        extend_on_a_self_scoped_constant singleton_class_attr_reader])
    end

    it "spells a symbol as ADR-46 does, normalises its members and is a value" do
      id = Rigor::Reflection::SymbolId.new(owner: :"A::B", name: "greet", side: :singleton)
      expect([id.to_s, id.owner, id.name, id.side]).to eq(["A::B.greet", "A::B", :greet, :singleton])
      same = Rigor::Reflection::SymbolId.new(owner: "A::B", name: :greet, side: :singleton)
      other = Rigor::Reflection::SymbolId.new(owner: "A::B", name: :greet, side: :instance)
      expect([id == same, id == other, { id => 1 }[same], other.to_s]).to eq([true, false, 1, "A::B#greet"])
      expect { Rigor::Reflection::SymbolId.new(owner: "A", name: :b, side: :both) }.to raise_error(ArgumentError)
    end

    it "raises on a kind that is neither side" do
      expect { Rigor::Reflection.method_definers("C", :greet, kind: :both, scope: Rigor::Scope.empty) }
        .to raise_error(ArgumentError, /unknown kind/)
    end

    it "says why the `:site` read is not known" do
      causes = %w[own_def conditional_mixin possible_def external_unknown truncated_chain unsettled_fork
                  stray_copy singleton_prepend_splat].to_h do |id|
        [id, definers(fixture(id)).candidate_set.declined]
      end
      expect(causes).to eq("own_def" => nil, "conditional_mixin" => :unsettled_marks, "possible_def" => :possible,
                           "external_unknown" => :external, "truncated_chain" => :chain_truncated,
                           "unsettled_fork" => :fork, "stray_copy" => :stray_copy,
                           "singleton_prepend_splat" => :unsettled_marks)
    end
  end
end
