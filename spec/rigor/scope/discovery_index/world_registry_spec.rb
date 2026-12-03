# frozen_string_literal: true

require "spec_helper"
require "rigor/language_server"
require "rigor/analysis/incremental_session"
require "rigor/analysis/source_rbs_gate"

# ADR-134 invariant I3 (slice S2) — the validator registry: every part of the world names its validator, and a
# `carried` or `external` part lists each input its builder reads beside an example that edits that input. #3535 was
# an entry that was present and wrong, which a spec checking only names cannot see; the examples are the check.
RSpec.describe Rigor::Scope::DiscoveryIndex::WorldRegistry do
  let(:index) { Rigor::Scope::DiscoveryIndex }
  let(:root) { File.expand_path("../../../..", __dir__) }

  # `"Constant#method"` / `"Constant.method"` as `[constant, whether it is an instance method, method name]`.
  def resolve(reference)
    owner, separator, name = reference.partition(/[#.](?=[a-z_]+[?!]?\z)/)
    [Object.const_get(owner), separator == "#", name.to_sym]
  end

  describe "the registry" do
    it "holds for the index as it is" do
      expect(described_class.findings).to eq([])
      expect(described_class.index_members).to match_array(index.members)
    end

    it "fails on a member no part names" do
      expect(described_class.findings(members: index.members + [:discovered_new_table]))
        .to eq(["discovered_new_table: no world part names it"])
    end

    it "fails on each member of a part that is taken away" do
      without = described_class::PARTS.reject { |part| part.name == :layouts }

      expect(described_class.findings(parts: without))
        .to eq(["data_member_layouts: no world part names it", "struct_member_layouts: no world part names it"])
    end

    it "fails on a part naming a member the index does not have" do
      expect(described_class.findings(members: index.members - [:header_anchors]))
        .to eq(["header_anchors: named by a part, not a member"])
    end

    it "fails on a carried or external part with no validator, and on a carried part with no input" do
      part = described_class::Part.new(name: :stored, validator: :carried, fills: [].freeze, by: nil,
                                       comparable: :sorted, inputs: [].freeze, reason: "a spec's")

      expect(described_class.findings(members: [], parts: [part]))
        .to eq(["stored: unknown comparable sorted", "stored: a carried part names no validator (by:)",
                "stored: a carried part lists no input"])
    end

    it "names each part once and gives every part a reason" do
      names = described_class::PARTS.map(&:name)

      expect(names.uniq).to eq(names)
      expect(described_class::PARTS.map(&:reason)).to all(match(/\S/))
    end

    # The comparable is the registry's own attribute: `MEMBER_CLASSES` calls the mixin lists `set_valued`, and
    # their order decides which def wins.
    it "compares the mixin lists exactly, whatever MEMBER_CLASSES calls them" do
      mixins = %i[discovered_includes discovered_prepends discovered_extends]

      expect(index::MEMBER_CLASSES.fetch(:set_valued).keys).to include(*mixins)
      expect(mixins.flat_map { |member| described_class.parts_for(member) }.map(&:comparable).uniq).to eq([:exact])
    end

    it "lets a member have a fold part and a part that is not one" do
      expect(described_class.parts_for(:in_source_constants).map(&:validator)).to eq(%i[fold carried])
      expect(described_class.parts_for(:discovered_refinements).map(&:validator)).to eq(%i[fold external])
    end
  end

  describe "the members a view covers" do
    it "leaves out what is read off the analysed file's own parse, and the run's state" do
      local = described_class::PARTS.select { |part| %i[file_local run_state].include?(part.validator) }

      expect(described_class.viewed_members & local.flat_map(&:fills)).to eq([])
      expect(described_class.viewed_members.size + local.sum { |part| part.fills.size }).to eq(index.members.size)
    end

    it "takes the fold members from the fold parts" do
      expect(described_class.fold_members).to include(:discovered_def_nodes, :header_anchors, :in_source_constants)
      expect(described_class.fold_members).not_to include(:class_ivars, :param_inferred_types, :declared_types)
    end
  end

  describe "the validators the parts name" do
    described_class::PARTS.reject { |part| part.by.nil? }.each do |part|
      it "resolves #{part.by} for #{part.name}" do
        owner, instance, name = resolve(part.by)
        methods = instance ? owner.instance_methods + owner.private_instance_methods : owner.methods(true)
        methods += owner.private_methods unless instance

        expect(methods).to include(name)
      end
    end

    it "names code for every part that is neither a plain fold, file-local nor run state" do
      unnamed = described_class::PARTS.select { |part| part.by.nil? }.map(&:validator).uniq

      expect(unnamed).to match_array(%i[fold file_local run_state])
    end
  end

  # I3: an input is listed with the example that edits it. The examples themselves prime a snapshot, edit the input
  # in a fresh session and compare with a cold run.
  describe "the inputs of the carried and external parts" do
    let(:inputs) { described_class::PARTS.flat_map { |part| part.inputs.map { |input| [part, input] } } }

    described_class::PARTS.flat_map { |part| part.inputs.map { |input| [part, input] } }.each do |part, input|
      it "has an example that edits #{part.name}'s #{input.name}" do
        file, description = input.example
        source = File.read(File.join(root, file))

        expect(source).to include("it #{description.inspect} do")
        expect(source).to include("cold_run(")
        expect(source).to include("##{input.stale}") unless input.stale.nil?
      end
    end

    it "lists at least one input for every carried part and every external part with a snapshot" do
      checked = described_class::PARTS.select { |part| described_class::INPUT_CHECKED.include?(part.validator) }

      expect(checked.select { |part| part.inputs.empty? }.map(&:name)).to eq([:discovery_seed])
      expect(inputs.size).to be >= 9
    end

    it "marks only the path: gem edit as a known stale answer" do
      expect(inputs.reject { |_, input| input.stale.nil? }.map { |part, input| [part.name, input.name, input.stale] })
        .to eq([[:dependency_source_index, :gem_file_in_place, 3579]])
    end
  end
end
