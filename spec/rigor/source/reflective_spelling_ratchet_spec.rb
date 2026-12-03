# frozen_string_literal: true

# ADR-132 WD5 — the source ratchet. Where `lib/` writes a reflective spelling outside the seam
# (`lib/rigor/source/reflective_call.rb`), one row per site, at the counts it had when the seam landed (132-S0). The
# scan and what a row counts are `spec/support/reflective_spelling_scan.rb`.
#
# A count that differs in either direction fails, so a slice that ports a site lowers its row in the same change, and
# a new list of sender names outside the seam cannot land unnoticed. A site counts as ported only when its row here is
# gone and its column of `spec/rigor/inference/reflective_spelling_matrix_spec.rb` has no exception the view's answer
# would remove.
#
# A row whose second element is a reason is not a reflective recognition: a Hash key named `method`, a kind tag, a
# method of Rigor's own, or a type-level reading WD6 allowlists. It is a row of its own so that it cannot hide a real
# use in the same file. A `copy` / `node_new` row is a node minted outside the parser; WD5 allows them only at these
# callers.

require "spec_helper"
require_relative "../../support/reflective_spelling_scan"
require_relative "../../support/reflective_spelling_ratchet_rows"

RSpec.describe "reflective spellings outside the seam (ADR-132 WD5)" do
  def scanned = ReflectiveSpellingScan.scan(ReflectiveSpellingScan.lib_sources)

  def render(rows) = rows.map { |key, counts| "#{key.inspect} => #{counts}" }.join("\n")

  it "matches the pinned rows exactly, in both directions" do
    expected = ReflectiveSpellingRatchet::ROWS.transform_values(&:first)
    actual = scanned
    changed = (expected.keys | actual.keys).sort.filter_map do |key|
      next if expected[key] == actual[key]

      "#{key}: pinned #{expected[key].inspect}, scanned #{actual[key].inspect}"
    end
    expect(changed).to be_empty, <<~MSG
      A row moved. Lower it when a site moved onto Rigor::Source::ReflectiveCall; a new spelling outside the seam
      belongs in the seam instead. The scan now reads:

      #{changed.join("\n")}
    MSG
  end

  it "gives every row that is not a reflective recognition a reason" do
    reasons = ReflectiveSpellingRatchet::ROWS.values.map(&:last)
    expect(reasons.compact).to all(be_a(String).and(satisfy { !it.empty? }))
  end

  # The sum ADR-132 S1 lowers to zero outside the type-level allowlist.
  it "pins today's totals" do
    totals = Hash.new(0)
    ReflectiveSpellingRatchet::ROWS.each_value do |counts, reason|
      counts.each { |kind, count| totals[[kind, reason.nil?]] += count }
    end
    expect(totals[[:sender, true]]).to eq(139)
    expect(totals[[:reader, true]]).to eq(37)
    expect(totals[[:binder, true]]).to eq(2)
  end

  # A scan that read nothing, or a visitor that missed a kind, would pass the exact comparison above against an
  # empty table only; this pins that each kind is counted where it is written.
  it "counts each kind at its innermost def or constant" do
    sources = { "x.rb" => <<~RUBY }
      module M
        SENDS = %i[send __send__ public_send].freeze
        def m(o)
          o.method(:x).call(1)
          k = :bind
          ReflectiveCall::Spellings::DEFINERS.include?(k) && node.copy(name: :m) && Prism::CallNode.new
        end
        "public_method"
      end
    RUBY
    expect(ReflectiveSpellingScan.scan(sources)).to eq(
      "x.rb#SENDS" => { sender: 3 },
      "x.rb#m" => { binder: 1, copy: 1, invoker: 1, node_new: 1, role: 1 },
      "x.rb#<file>" => { reader: 1 }
    )
  end

  it "scans the whole lib tree but the seam" do
    sources = ReflectiveSpellingScan.lib_sources
    expect(sources.size).to be >= 400
    expect(sources).not_to have_key(ReflectiveSpellingScan::SEAM)
    expect(sources).to have_key("rigor/inference/return_barrier.rb")
  end
end
