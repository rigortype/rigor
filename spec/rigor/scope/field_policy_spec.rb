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
      expect(row.keys).to eq(%i[class fail_closed]), field.to_s
      expect(row[:fail_closed]).to eq(described_class::FAIL_CLOSED.fetch(row[:class])), field.to_s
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
