# frozen_string_literal: true

require "spec_helper"
# `InlayHintProvider::Collector::COPYING_CALLS` (#3493) is a projection too, and `require "rigor"` leaves the language
# server out.
require "rigor/language_server"

# ADR-135 135-S1 (#3559) is neutral: every legacy selector list of the mutation seams became a projection of the
# object-effects table, and each must answer what its constant held before. The values are pinned in
# `spec/fixtures/object_effects/legacy_constants.yml`, taken from origin/master before the move; a projection that
# answers anything else changes what a seam reads, which is 135-S2's work, not this slice's.
RSpec.describe "the legacy selector lists as projections of the object-effects table (ADR-135 WD3)" do
  let(:legacy) { YAML.safe_load_file(File.expand_path("../../fixtures/object_effects/legacy_constants.yml", __dir__)) }

  def self.value_of(path)
    owner, _, name = path.rpartition("::")
    Object.const_get(owner).const_get(name)
  end

  # The fixture's spelling of a value: the collection's kind (Set, Array, Hash, Range) and, through `inspect`, the kind
  # of every member and key are part of what is pinned, so a Set of Strings where Symbols were fails.
  def self.spelled(value)
    case value
    when Set then { "set" => value.map(&:inspect).sort }
    when Array then { "array" => value.map(&:inspect) }
    when Hash then { "hash" => value.to_h { |key, item| [key.inspect, spelled(item)] } }
    when Range then { "range" => value.inspect }
    else raise ArgumentError, "no spelling for #{value.inspect}"
    end
  end

  it "has one projection for every pinned constant, and pins every projection's constant" do
    constants = Rigor::Effects::ObjectEffects::TABLE.projections.values.map { |spec| spec.fetch("constant") }
    expect(constants.tally.select { |_, count| count > 1 }).to eq({})
    expect(constants).to match_array(legacy.keys)
  end

  Rigor::Effects::ObjectEffects::TABLE.projections.each do |name, spec|
    describe spec.fetch("constant") do
      let(:value) { self.class.value_of(spec.fetch("constant")) }

      it "is the projection #{name}, not a copy of it" do
        expect(value).to equal(Rigor::Effects::ObjectEffects.projection(name))
      end

      it "answers what it held before the move" do
        expect(self.class.spelled(value)).to eq(legacy.fetch(spec.fetch("constant")))
      end

      it "is frozen and shareable across Ractors" do
        expect(Ractor.shareable?(value)).to be(true)
      end
    end
  end
end
