# frozen_string_literal: true

require "spec_helper"

# ADR-139 gate EG1 (#3789): every field of Scope has a row in Scope::FieldPolicy, giving its class and the value it
# takes when an edge cannot prove what it holds. A field added to Scope#initialize without a row fails here.
RSpec.describe Rigor::Scope::FieldPolicy do
  let(:fields) { Rigor::Scope.instance_method(:initialize).parameters.map(&:last) }

  it "has a row for every field of Scope, and for nothing else" do
    expect(described_class::ROWS.keys.sort).to eq(fields.sort)
  end

  it "gives each row a class and the fail-closed value that class allows" do
    described_class::ROWS.each do |field, row|
      expect(row.keys).to eq(%i[class fail_closed]), field.to_s
      expect(row[:fail_closed]).to eq(described_class::FAIL_CLOSED.fetch(row[:class])), field.to_s
    end
  end

  it "floors the four variable tables to Dynamic[top]" do
    bindings = described_class::ROWS.select { |_, row| row[:class] == :binding }.keys
    expect(bindings).to eq(%i[locals ivars cvars globals])
  end
end
