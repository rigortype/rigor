# frozen_string_literal: true

require "spec_helper"
# `InlayHintProvider::Collector::COPYING_CALLS` (#3493) is a projection too, and `require "rigor"` leaves the language
# server out.
require "rigor/language_server"

# ADR-135 135-S1 (#3559) is neutral: every legacy selector list of the mutation seams became a projection of the
# object-effects table, and each must answer what its constant held before. The values are pinned in
# `spec/fixtures/object_effects/legacy_constants.yml`, taken from origin/master before the move. 135-S2 (#3719) moves
# some of them where the legacy list diverged from the table; `spec/fixtures/object_effects/corrections.yml` records
# each move, and a projection that answers anything but its legacy value with its corrections applied fails.
RSpec.describe "the legacy selector lists as projections of the object-effects table (ADR-135 WD3)" do
  def self.fixture(name) = YAML.safe_load_file(File.expand_path("../../fixtures/object_effects/#{name}", __dir__))

  let(:legacy) { self.class.fixture("legacy_constants.yml") }
  let(:corrections) { self.class.fixture("corrections.yml") }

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

  # `spelled` with one correction applied: its `new:` value, or its `added` and `removed` members at its key path.
  def self.corrected(spelled, correction)
    return correction.fetch("new") if correction.key?("new")

    at = Array(correction["at"])
    return corrected_members(spelled, correction) if at.empty?

    inner = { "at" => at.drop(1) }.merge(correction.slice("added", "removed"))
    nested = spelled.fetch("hash")
    { "hash" => nested.merge(at.first => corrected(nested.fetch(at.first), inner)) }
  end

  def self.corrected_members(spelled, correction)
    kind, members = spelled.first
    members = members - Array(correction["removed"]) + Array(correction["added"])
    { kind => kind == "set" ? members.sort : members }
  end

  # The members a correction moves, read off the value it is applied to: an added member already there, or a removed
  # one not there, is a correction that moves nothing.
  def self.idle_moves(spelled, correction)
    Array(correction["at"]).each { |key| spelled = spelled.fetch("hash").fetch(key) }
    members = spelled.first.last
    (Array(correction["added"]) & members) + (Array(correction["removed"]) - members)
  end

  def expected(constant)
    Array(corrections[constant]).reduce(legacy[constant]) do |value, correction|
      self.class.corrected(value, correction)
    end
  end

  it "has one projection for every pinned or added constant, and pins every projection's constant" do
    constants = Rigor::Effects::ObjectEffects::TABLE.projections.values.map { |spec| spec.fetch("constant") }
    added = corrections.select { |_, list| list.any? { |correction| correction.key?("new") } }.keys
    expect(constants.tally.select { |_, count| count > 1 }).to eq({})
    expect(constants).to match_array(legacy.keys | added)
  end

  it "records each correction with its issue and reason, and each moves what it says it moves" do
    idle = corrections.flat_map do |constant, list|
      value = legacy[constant]
      list.flat_map do |correction|
        expect(correction).to include("issue", "why")
        moves = correction.key?("new") ? [] : self.class.idle_moves(value, correction)
        value = self.class.corrected(value, correction)
        moves.map { |member| "#{constant}: #{member}" }
      end
    end
    expect(idle).to eq([])
  end

  Rigor::Effects::ObjectEffects::TABLE.projections.each do |name, spec|
    describe spec.fetch("constant") do
      let(:value) { self.class.value_of(spec.fetch("constant")) }

      it "is the projection #{name}, not a copy of it" do
        expect(value).to equal(Rigor::Effects::ObjectEffects.projection(name))
      end

      it "answers what it held before the move, with its 135-S2 corrections" do
        expect(self.class.spelled(value)).to eq(expected(spec.fetch("constant")))
      end

      it "is frozen and shareable across Ractors" do
        expect(Ractor.shareable?(value)).to be(true)
      end
    end
  end
end
