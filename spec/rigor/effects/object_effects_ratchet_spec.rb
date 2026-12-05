# frozen_string_literal: true

# ADR-135 I3 — the source ratchet. Where `lib/` spells a list of selectors the object-effects table rows, outside the
# table's reader (`lib/rigor/effects/object_effects.rb`), one row per site, at the counts it had when 135-S1 (#3559)
# made every legacy mutator, reader and self-returner list a projection of the table. The scan and what a row counts
# are `spec/support/object_effects_ratchet_scan.rb`.
#
# A count that differs in either direction fails, so a slice that moves a list into the table lowers its row in the
# same change, and a new list of mutator, reader or sender names outside the table cannot land unnoticed (the horizon
# note's "do not start" item 8). A row without a reason is a selector list still outside the table; their total only
# goes down, to zero at v0.6.

require "spec_helper"
require_relative "../../support/object_effects_ratchet_scan"
require_relative "../../support/object_effects_ratchet_rows"

RSpec.describe "selector lists outside the object-effects table (ADR-135 I3)" do
  def vocabulary = ObjectEffectsRatchetScan.vocabulary(Rigor::Effects::ObjectEffects::TABLE)

  def scanned = ObjectEffectsRatchetScan.scan(ObjectEffectsRatchetScan.lib_sources, vocabulary)

  it "matches the pinned rows exactly, in both directions" do
    expected = ObjectEffectsRatchet::ROWS.transform_values(&:first)
    actual = scanned
    changed = (expected.keys | actual.keys).sort.filter_map do |key|
      next if expected[key] == actual[key]

      "#{key}: pinned #{expected[key].inspect}, scanned #{actual[key].inspect}"
    end
    expect(changed).to be_empty, <<~MSG
      A row moved. Lower it when a list became a projection of data/effects/object_effects.yml; a new list of
      selectors belongs in the table instead. The scan now reads:

      #{changed.join("\n")}
    MSG
  end

  it "gives every row that is not a list of the table's a reason" do
    reasons = ObjectEffectsRatchet::ROWS.values.map(&:last)
    expect(reasons.compact).to all(be_a(String).and(satisfy { !it.empty? }))
  end

  # The figure 135-S1 left (22 lists in 20 files), lowered as each slice moves a list into the table: the selector
  # lists still outside it. It only goes down.
  it "pins the lists still outside the table" do
    outside = ObjectEffectsRatchet::ROWS.select { |_, (_, reason)| reason.nil? }
    expect(outside.values.sum(&:first)).to eq(21)
    expect(outside.keys.map { it.split("#").first }.uniq.size).to eq(19)
  end

  # A scan that read nothing, or a visitor that missed a form, would pass the exact comparison above against an empty
  # table only; this pins each form at its innermost site, and that one selector is no list.
  it "counts each form of list once, at its innermost def or constant" do
    sources = { "x.rb" => <<~RUBY }
      module M
        ADDERS = %i[push << size].freeze
        NESTED = { "Array" => %i[pop shift] }.freeze
        ONE = %i[push frobnicate].freeze
        def m(x)
          Set[:clear, :fill].include?(x) || { push: 1, pop: 2 }[x]
        end
        def n(x)
          case x
          when :push, :pop then 1
          when :clear then 2
          end
        end
        %w[push pop]
      end
    RUBY
    expect(ObjectEffectsRatchetScan.scan(sources, %w[push << size pop shift clear fill].to_set)).to eq(
      "x.rb#ADDERS" => 1, "x.rb#NESTED" => 1, "x.rb#m" => 2, "x.rb#n" => 1
    )
  end

  it "scans the whole lib tree but the table's reader, with the table's selectors but the capitalised ones" do
    sources = ObjectEffectsRatchetScan.lib_sources
    expect(sources.size).to be >= 400
    expect(sources).not_to have_key(ObjectEffectsRatchetScan::TABLE)
    expect(sources).to have_key("rigor/inference/mutation_widening.rb")
    expect(vocabulary).to include("<<", "each", "tap")
    expect(vocabulary).not_to include("Array")
  end
end
