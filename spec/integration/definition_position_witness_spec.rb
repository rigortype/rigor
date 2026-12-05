# frozen_string_literal: true

require "spec_helper"
require "rigor/protection/discovery_seed"
require "rigor/reflection/definition_sites"
require_relative "../support/definition_witness_fixtures"
require_relative "../support/definition_position_witness"

# #143 S3 (issue #3563) — the position-level witness of `textDocument/definition`. Each fixture of the owner-level
# witness (`definition_witness_spec.rb`) is asked end to end: a self call of its method, in a `def` of its class,
# through `LanguageServer::DefinitionProvider`; a child Ruby loads the same files and reports where it finds the
# method. The answer holds every location Ruby reports, or it is `null`, or the fixture is a reviewed residual.
#
# The truth is per mechanism. A `def` has the location Ruby reports. An `attr_*`, a `define_method`, an alias, a
# delegator and a `Struct` member are member sites, which no slice reads yet: each answers `null`, and the table of
# refusals below pins the reason.
RSpec.describe "definition witness (position level)" do
  # #143 S4 fix round 1 — the fixtures whose class, or an entry ahead of the first hit, removes or defines under no
  # literal name (the dynamic mark): the set's list may miss what that code defines (`define_method_in_an_iterator`
  # answered `Base#greet` alone where Ruby runs the block), so the answer refuses.
  let(:dynamic_through_the_hit) do
    %w[removal_by_send removal_on_the_constant removal_by_send_on_the_constant removal_of_a_constant_name
       removal_in_an_iterator removal_in_another_class define_method_in_an_iterator attr_reader_splat
       computed_alias_method def_delegators_splat singleton_define_method_in_an_iterator singleton_attr_reader_splat
       string_class_eval]
  end

  # #143 S4 fix round 2 — the fixtures whose project mixes a module into an object no constant names (a hook's
  # `base.include`, `x.extend(M)`, `send(:extend, …)`, `singleton_class.include`) or mixes in a module no source
  # declares (`include(*MODS)` through a local): any class's chain may hold it, so a self call refuses
  # (`DefinitionProvider::Corpus#wild?`).
  let(:wild_corpus) do
    %w[h4 h4_named h5 hook_with_chain_module hook_on_declared_external h6 h7 h7b h7b_class_eval
       singleton_prepend_splat ty2_extend A_hook_prepend B_hook_class_eval_prepend E_nonconst_include
       F_hook_include G_hook_include_behind extended_module_includes extended_module_prepends
       extended_module_chain_cut extended_module_includes_external extend_in_a_block extend_in_a_lambda
       extend_in_define_method extend_by_send extend_with_a_variable singleton_class_include
       prepend_in_an_iterator prepend_in_a_lambda prepend_through_const_get hook_by_singleton_alias
       extended_module_singleton hook_and_object_extension hook_from_an_iterator hook_defined_on_the_constant
       extended_module_defines_in_an_iterator extended_module_string_class_eval extended_module_hook
       hook_defined_on_the_module_by_name external_hook_behind_the_hit concern_block_included_in_an_iterator
       concern_block_included_through_const_get concern_block_included_on_a_local
       concern_block_included_by_a_helper
       C_splat_prepend E2_nonconst_include_alone]
  end

  let(:witness) { DefinitionPositionWitness }

  # The fixtures whose answer is `null`, with the reason. A fixture leaving this table answers, and one entering
  # it stops answering: both are reviewed changes.
  let(:refusals) do
    {
      site_unrecoverable: %w[possible_def attr_reader literal_define_method alias def_then_attr def_then_alias
                             def_then_define_method conditional_defs r3d D3_alias_then_def D9
                             real_conditional_singleton_defs dynamic_surface_behind_a_possible_hit
                             singleton_attr_reader settled_fork_behind_a_possible_def off_chain_attr_reader
                             attr_reader_on_a_local singleton_class_attr_reader define_method_in_a_class_macro
                             delegate_in_a_class_body macro_on_a_superclass macro_in_an_extended_module
                             g1_project g1] + dynamic_through_the_hit,
      rbs_site_unavailable: %w[external_declares open_order_external_declares mp],
      external_unknown: %w[external_unknown open_order_external r3a r3c r3e r3f r3g r3i],
      stray_copy: %w[stray_copy stray_copy_behind_the_read],
      singleton_hook: %w[singleton_hook_behind_the_read sf_hook_extend possible_singleton_def_under_a_hook],
      chain_truncated: %w[truncated_chain],
      unknown_self: wild_corpus
    }.flat_map { |reason, ids| ids.map { |id| [id, reason] } }.to_h
  end

  # The owner-level residuals that refuse at position level: Ruby's definer is one the member reader or the RBS
  # reader will name, so until then there is no answer to be wrong. #143 S4: a class macro that names the method on
  # an entry ahead of the first hit refuses too (`Reflection::DefinitionAnswer::Overrides.macro_ahead?`), and so does
  # an entry up to the first hit that carries the dynamic mark (`Overrides.dynamic_through?`).
  let(:refused_residuals) do
    %w[mp attr_reader_on_a_local singleton_class_attr_reader define_method_in_a_class_macro delegate_in_a_class_body
       macro_on_a_superclass macro_in_an_extended_module g1] + dynamic_through_the_hit + wild_corpus
  end

  # The owner-level residuals whose set carries a taint and whose answer is therefore a list that holds Ruby's
  # location: under a taint every project entry of the chain that records the name joins, and every project module
  # off the chain that does (the maintainer's ruling of 2026-12-04 on #3662).
  let(:listed_residuals) do
    %w[extended_module_chain_cut extend_at_top_level extend_in_a_class_body hook_from_a_string_class_eval
       hook_from_an_iterator included_hook_from_a_string_class_eval extended_module_hook removal_by_an_extended_macro
       removal_on_an_alias_constant extend_on_a_self_scoped_constant singleton_def_at_top_level] - wild_corpus
  end

  DefinitionWitnessFixtures::ALL.each do |fixture|
    describe fixture.id do
      let(:answer) { witness.answer(fixture) }

      it "answers every location Ruby reports, or null#{" (#{fixture.note})" if fixture.note}" do
        verdict = witness.verdict(answer, witness.ruby_locations(fixture))
        residual = fixture.expect == :residual && !(refused_residuals + listed_residuals).include?(fixture.id)
        expected = refusals.key?(fixture.id) ? :refused : :holds
        expect(verdict).to eq(residual ? :wrong : expected)
        expect(answer.size).to be > 1 if listed_residuals.include?(fixture.id)
        expect(answer).to eq(refusals.fetch(fixture.id)) if verdict == :refused
      end

      # The probe is only a way to put a cursor in the class: the question it asks is the fixture's.
      it "is asked through a probe that leaves the candidate set as it was" do
        sets = [true, false].map do |probe|
          witness.project(fixture, probe: probe) do |dir, _context|
            paths = fixture.files.keys.map { |name| File.join(dir, name) }
            base = Rigor::Scope.empty
            scope = base.with_discovery(base.discovery.with(**Rigor::Protection::DiscoverySeed.discovery_tables(paths)))
            definers = Rigor::Reflection.method_definers(fixture.klass, fixture.name, kind: fixture.side, scope: scope)
            [definers.targets.map(&:to_s), definers.closed?, definers.candidate_set.to_h.except(:hits, :externals)]
          end
        end
        expect(sets.fetch(0)).to eq(sets.fetch(1))
      end
    end
  end

  def fixture(id) = DefinitionWitnessFixtures::ALL.find { |candidate| candidate.id == id }

  # `es` — in an instance `def` of a module that extends itself `self` is the module or an includer's instance, so
  # the answer is both sides': Ruby finds `def self.helper` through the module and `def helper` through an includer.
  it "answers both sides for a self call in an instance def of a module that extends itself" do
    through_the_module = fixture("extend_self")
    through_an_includer = through_the_module.with(side: :instance, truth: "ES.instance_method(:helper).owner")
    expect(witness.answer(through_an_includer)).to eq([["a.rb", 3], ["a.rb", 4]])
    expect(witness.ruby_locations(through_the_module)).to eq([["a.rb", 4]])
    expect(witness.ruby_locations(through_an_includer)).to eq([["a.rb", 3]])
  end

  it "lists the def discovery files under no owner beside the class's own" do
    expect(witness.answer(fixture("h1"))).to eq([["a.rb", 2], ["b.rb", 2]])
  end

  # #3606 — an `include` the mixin walk does not record leaves the includer's chain without the concern, so a
  # concern block's `def` joins whichever module holds it.
  it "lists a concern block's def beside the class's own, whether or not a chain holds the concern" do
    expect(witness.answer(fixture("h3"))).to eq([["a.rb", 4], ["a.rb", 7]])
    # #143 S4 fix round 2: `k.include(Blk)` on a local makes the project's mixins unknown, so it refuses.
    expect(witness.answer(fixture("concern_block_included_on_a_local"))).to eq(:unknown_self)
  end

  it "lists the next definer behind a removal, and both files of a key two files define" do
    expect(witness.answer(fixture("D8"))).to eq([["a.rb", 1], ["a.rb", 3]])
    expect(witness.answer(fixture("two_files"))).to eq([["a.rb", 1], ["b.rb", 1]])
  end
end
