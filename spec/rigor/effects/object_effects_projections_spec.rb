# frozen_string_literal: true

require "spec_helper"

# ADR-135 135-S1 (#3559) is neutral: every legacy selector list of the mutation seams became a projection of the
# object-effects table, and each must answer what its constant held before. The values are pinned in
# `spec/fixtures/object_effects/legacy_constants.yml`, taken from origin/master before the move; a projection that
# answers anything else changes what a seam reads, which is 135-S2's work, not this slice's.
RSpec.describe "the legacy selector lists as projections of the object-effects table (ADR-135 WD3)" do
  table = Rigor::Effects::ObjectEffects::TABLE
  legacy = YAML.safe_load_file(File.expand_path("../../fixtures/object_effects/legacy_constants.yml", __dir__))

  def self.value_of(path)
    owner, _, name = path.rpartition("::")
    Object.const_get(owner).const_get(name)
  end

  # The fixture's spelling of a value: the kind (Set, Array, Hash, Range) is part of what is pinned.
  def self.spelled(value)
    case value
    when Set then { "set" => value.map(&:to_s).sort }
    when Array then { "array" => value.map { |item| item.is_a?(Symbol) ? item.to_s : item } }
    when Hash then { "hash" => value.to_h { |key, item| [key.to_s, spelled(item)] } }
    when Range then { "range" => value.inspect }
    else raise ArgumentError, "no spelling for #{value.inspect}"
    end
  end

  it "has one projection for every pinned constant, and pins every projection's constant" do
    constants = table.projections.values.map { |spec| spec.fetch("constant") }
    expect(constants.tally.select { |_, count| count > 1 }).to eq({})
    expect(constants).to match_array(legacy.keys)
  end

  table.projections.each do |name, spec|
    constant = spec.fetch("constant")

    describe constant do
      it "is the projection #{name}, not a copy of it" do
        expect(self.class.value_of(constant)).to equal(Rigor::Effects::ObjectEffects.projection(name))
      end

      it "answers what it held before the move" do
        expect(self.class.spelled(self.class.value_of(constant))).to eq(legacy.fetch(constant))
      end

      it "is frozen and shareable across Ractors" do
        expect(Ractor.shareable?(self.class.value_of(constant))).to be(true)
      end
    end
  end
end
