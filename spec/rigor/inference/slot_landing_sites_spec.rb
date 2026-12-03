# frozen_string_literal: true

require "spec_helper"
require_relative "../../support/slot_landing_sites"

# 3487-G1 (#3571), ADR-116 WD15 — the sites table (spec/fixtures/oracle_rows/slot_landing_sites.yml). Every place in
# the engine that computes where positional values land has a row there and an adapter in
# spec/support/slot_landing_sites.rb, which compares the site with `Inference::SlotLanding`. The slot oracle holds
# that kernel to CRuby, so a row's state is the site's agreement with CRuby (Q7 of the design record).
#
# A `sound` row fails when its site disagrees. A `stale(#N)` row fails when its site stops disagreeing, or when the
# number of shapes it gets wrong moves: the PR that makes the site ask the kernel flips the row.
# `SLOT_ORACLE_REPORT=1` prints the table.
RSpec.describe "the slot landing sites table" do
  # The report is the PR's evidence, printed once after the adapters have run; it reads no example state.
  after(:context) { SlotLandingSites.print_report if ENV["SLOT_ORACLE_REPORT"] } # rubocop:disable RSpec/BeforeAfterAll

  let(:landing) { Rigor::Inference::SlotLanding }
  let(:absent) { Rigor::Inference::SlotLanding::ABSENT }
  let(:combinator) { Rigor::Type::Combinator }
  let(:string) { combinator.nominal_of("String") }

  it "has an adapter for every row and a row for every adapter" do
    harness = SlotLandingSites.harness

    expect(harness.fetch("rows").map { |row| row.fetch("id") }).to match_array(SlotLandingSites::ADAPTERS.keys)
    expect(harness.fetch("not_driven")).to all(include("site" => String, "reason" => String))
  end

  SlotLandingSites.harness.fetch("rows").each do |row|
    it "holds #{row.fetch('site')} at #{row.fetch('state')}" do
      shapes, disagreements, unanswered = SlotLandingSites.run(row.fetch("id"))
      stale = row.fetch("parsed_state").kind == :stale
      measured = { "shapes" => shapes, "disagrees" => disagreements.size, "unanswered" => unanswered }
      pinned = { "shapes" => row.fetch("shapes"), "disagrees" => row.fetch("disagrees", 0),
                 "unanswered" => row.fetch("unanswered", 0) }

      expect(measured).to eq(pinned), "first disagreements: #{disagreements.first(3).inspect}"
      expect(disagreements.empty?).to be(!stale)
      expect(row.key?("disagrees") && row.key?("witness")).to be(stale)
    end
  end

  # The stale rows' witnesses, as their issues spell them: the site's answer today beside the kernel's. The PR that
  # fixes a site deletes its witness with the row's pins.
  describe "the witnesses" do
    it "#3533: a block's trailing positional after a rest reads the value after the head" do
      integer, symbol = %w[Integer Symbol].map { |name| combinator.nominal_of(name) }

      expect(SlotLandingSites.bound("a, *r, z", [integer, string, symbol])[:z]).to eq(string)
      expect(landing.fixed(3, 1, 0, true, 1, strict: false)).to eq([[0, 2], 1...2])
    end

    it "#3533: a spread tuple fills an optional before the trailing positional" do
      bindings = SlotLandingSites.bound("a, b = 9, c", [combinator.tuple_of(combinator.nominal_of("Integer"), string)])

      expect([bindings[:b], combinator.untyped?(bindings[:c])]).to eq([string, true])
      expect(landing.fixed(2, 1, 1, false, 1, strict: false)).to eq([[0, absent, 1], nil])
    end

    it "#3532: an optional type variable binds the argument a trailing positional receives" do
      method_type = RBS::Parser.parse_method_type("[T] (?T, Integer) -> T?")
      argument = combinator.constant_of(1)
      bindings = SlotLandingSites::TYPE_VAR_BINDING.send(:arg_type_var_bindings, method_type, {}, [argument])

      expect(bindings).to eq(T: argument)
      expect(landing.fixed(1, 0, 1, false, 1, strict: true)).to eq([[absent, 0], nil])
    end

    it "#3532: an optional `singleton(T)` binds the class a trailing positional receives" do
      method_type = RBS::Parser.parse_method_type("[T] (?singleton(T), Integer) -> T?")
      bindings = SlotLandingSites::TYPE_VAR_BINDING.send(
        :singleton_bindings, method_type, method_type.type, [combinator.singleton_of("String")], [:T], {}, nil
      )

      expect(bindings).to eq(T: string)
    end
  end
end
