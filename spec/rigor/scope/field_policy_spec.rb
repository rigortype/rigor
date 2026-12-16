# frozen_string_literal: true

require "spec_helper"
require "open3"

# ADR-139 gate EG1 (#3789): every field of Scope has a row in Scope::FieldPolicy, giving its class and the value it
# takes when an edge cannot prove what it holds. A field added to Scope#initialize without a row fails here, and so
# does a changed row: the expected table below is the ADR's (WD1), and a reclassification amends both.
RSpec.describe Rigor::Scope::FieldPolicy do
  let(:fields) { Rigor::Scope.instance_method(:initialize).parameters.map(&:last) }

  let(:expected) do
    {
      locals: %i[binding dynamic_top], ivars: %i[binding dynamic_top], cvars: %i[binding dynamic_top],
      globals: %i[binding dynamic_top],
      fact_store: %i[fact absent], indexed_narrowings: %i[fact absent], method_chain_narrowings: %i[fact absent],
      constant_narrowings: %i[fact absent], bot_guard_classes: %i[fact absent],
      struct_fold_safe_locals: %i[fact absent],
      declaration_sourced: %i[mark own_join], published_constant_sourced: %i[mark own_join],
      repeated_or_writes: %i[mark own_join], optimistic_locals: %i[mark own_join], optimistic_ivars: %i[mark own_join],
      local_origins: %i[mark own_join], ivar_origins: %i[mark own_join], guard_records: %i[mark own_join],
      construction_facts: %i[mark own_join],
      self_type: %i[frame entry], source_path: %i[frame entry], lexical_nesting: %i[frame entry],
      singleton_class_body: %i[frame entry], opaque_block_self: %i[frame entry], block_self_unknown: %i[frame entry],
      match_frame: %i[frame entry], declared_refinements: %i[frame entry],
      dynamic_origins: %i[side_table shared], void_origins: %i[side_table shared],
      plugin_typed_calls: %i[side_table shared], optimistic_origins: %i[side_table shared],
      environment: %i[environment entry], discovery: %i[environment entry]
    }.freeze
  end

  it "has a row for every field of Scope, and for nothing else" do
    expect(described_class::ROWS.keys.sort).to eq(fields.sort)
  end

  it "holds the ADR's class and fail-closed value for every field" do
    actual = described_class::ROWS.transform_values { |row| [row.fetch(:class), row.fetch(:fail_closed)] }
    expect(actual).to eq(expected)
  end

  it "gives each row the fail-closed value its class allows, and nothing else" do
    described_class::ROWS.each do |field, row|
      expect(row.keys).to eq(%i[class fail_closed run_point deferred_entry reason]), field.to_s
      expect(row[:fail_closed]).to eq(described_class::FAIL_CLOSED.fetch(row[:class])), field.to_s
    end
  end

  # ADR-138 gate G2 (#3779, slice R3): every row says what the field does at a run point and at a deferred entry, and
  # why. The expected cells are the behaviour R3 landed on; a behaviour slice that changes one amends both.
  describe "the run-point and deferred-entry columns (ADR-138 G2)" do
    let(:expected_cells) do
      changed = %i[locals ivars globals constant_narrowings guard_records]
      kept = (fields - changed).to_h { |field| [field, %i[keep keep]] }
      kept.merge(
        locals: %i[keep restore], ivars: %i[restore restore], globals: %i[restore reset],
        constant_narrowings: %i[restore restore], guard_records: %i[reset reset]
      )
    end

    it "gives every row a policy from ADR-138's set in both columns" do
      expect(described_class::RUN_POINT_POLICIES).to eq(%i[keep restore floor reset])
      described_class::ROWS.each do |field, row|
        expect(described_class::RUN_POINT_POLICIES).to include(row.fetch(:run_point)), field.to_s
        expect(described_class::RUN_POINT_POLICIES).to include(row.fetch(:deferred_entry)), field.to_s
      end
    end

    it "gives every row a reason" do
      described_class::ROWS.each do |field, row|
        expect(row.fetch(:reason)).to be_a(String).and(match(/\S/)), field.to_s
      end
    end

    it "holds the policy each field has today" do
      actual = described_class::ROWS.transform_values { |row| [row.fetch(:run_point), row.fetch(:deferred_entry)] }
      expect(actual).to eq(expected_cells)
    end

    # The rows say what `Scope#forget_guard_narrowings`, the run-point restore, does: it moves exactly the fields
    # whose `run_point` is not `keep`.
    it "matches the fields the run-point restore rebuilds" do
      guarded = Rigor::Scope.empty
                            .with_guarded_global(:$g, Rigor::Type::Combinator.nominal_of("String"),
                                                 Rigor::Type::Combinator.constant_of(nil))
      restored = guarded.forget_guard_narrowings
      moved = fields.reject do |field|
        restored.instance_variable_get(:"@#{field}").equal?(guarded.instance_variable_get(:"@#{field}"))
      end
      not_kept = described_class::ROWS.reject { |_, row| row.fetch(:run_point) == :keep }.keys
      expect(moved - not_kept).to eq([])
      expect(moved).to include(:globals, :guard_records)
    end
  end

  # EG1 at load: `scope.rb` calls `check!` with Scope#initialize's fields.
  describe ".check!" do
    it "passes for Scope's own fields" do
      expect(described_class.check!(fields)).to be_nil
    end

    it "raises for a field without a row" do
      expect { described_class.check!(fields + [:new_field]) }.to raise_error(ArgumentError, /new_field/)
    end

    it "raises for a row naming no field" do
      expect { described_class.check!(fields - [:locals]) }.to raise_error(ArgumentError, /locals/)
    end

    it "runs when scope.rb loads" do
      script = 'require "rigor/scope/field_policy"; m = Rigor::Scope::FieldPolicy; m.send(:remove_const, :ROWS); ' \
               'm.const_set(:ROWS, {}.freeze); require "rigor/scope"'
      lib = File.expand_path("../../../lib", __dir__)
      _out, err, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", script, stdin_data: "")
      expect(status.success?).to be(false)
      expect(err).to include("fields without a row")
    end
  end
end
