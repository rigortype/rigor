# frozen_string_literal: true

# Issue #4307 — `data/core_overlay/csv_gaps.rbs` declares the three `CSV::Row` methods no rbs line does. This file
# lives under `spec/rigor/environment` because that is what CI's "RBS compatibility" job runs on each rbs line.
require "spec_helper"

RSpec.describe "CSV::Row overlay" do
  let(:loader) { Rigor::Environment::RbsLoader.new(libraries: %w[csv]) }

  it "declares to_ary, deconstruct and deconstruct_keys on CSV::Row" do
    methods = loader.instance_definition("CSV::Row")&.methods

    expect(methods&.keys).to include(:to_ary, :deconstruct, :deconstruct_keys, :fetch)
  end

  it "loads the overlay only with the csv library" do
    expect(Rigor::Environment::RbsLoader.new(libraries: []).class_known?("CSV::Row")).to be(false)
  end
end
