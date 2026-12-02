# frozen_string_literal: true

# ADR-132 WD5 — the spelling matrix, pinned at the answers each site gave when the seam landed (132-S0).
#
# Rows are spellings of one call (`ReflectiveSpellingMatrix::ROWS`, each at four receivers), columns are the sites in
# `lib/` that recognise a reflective spelling themselves (`spec/support/reflective_spelling_matrix/columns/`). Each
# cell is "same as the direct call at the same receiver" or a declared exception in
# `spec/support/reflective_spelling_matrix/pins.rb`, which names the ADR-132 slice or decision, or the issue, that
# owns the difference. A pure slice adds no exception; a behaviour slice removes the ones it fixes. The digest pins
# every answer, so a cell that moves from one divergent answer to another fails too.
#
# Regenerate the pins after a deliberate move with
# `bundle exec ruby -Ilib tool/reflective_spelling_matrix_pins.rb`, which keeps every reason already
# written.

require "spec_helper"
require_relative "../../support/reflective_spelling_matrix"
require_relative "../../support/reflective_spelling_ratchet_rows"
Dir[File.join(__dir__, "../../support/reflective_spelling_matrix/columns/*.rb")].each { |path| require path }
require_relative "../../support/reflective_spelling_matrix/pins"
require_relative "../../support/reflective_spelling_matrix/observed_elsewhere"

RSpec.describe "the reflective spelling matrix (ADR-132 WD5)" do
  def render(answers)
    ReflectiveSpellingMatrix::ROWS.keys.map do |row|
      cells = ReflectiveSpellingMatrix::RECEIVERS.map { |receiver| answers["#{row}@#{receiver.id}"].inspect }
      "#{row}: #{cells.join(' | ')}"
    end.join("\n")
  end

  ReflectiveSpellingMatrix.columns.each do |column|
    describe column.site do
      let(:pin) { ReflectiveSpellingMatrix::PINS.fetch(column.site) }
      let(:answers) { ReflectiveSpellingMatrix.answers(column) }

      it "answers each spelling as pinned" do
        expect(ReflectiveSpellingMatrix.digest(answers)).to eq(pin.fetch(:digest)), <<~MSG
          #{column.site} answers differently (#{ReflectiveSpellingMatrix::RECEIVERS.map(&:id).join(' | ')}):

          #{render(answers)}
        MSG
      end

      it "differs from the direct call only where an exception is declared" do
        declared = pin.fetch(:exceptions).transform_values(&:first)
        expect(ReflectiveSpellingMatrix.divergences(answers)).to eq(declared), render(answers)
      end

      # The positive control: a column whose direct call answers as an unrelated call does at every receiver
      # observes nothing, and every cell would agree with it vacuously.
      it "tells the direct call from an unrelated one" do
        direct = ReflectiveSpellingMatrix::RECEIVERS.map { answers["direct@#{it.id}"] }
        expect(direct).not_to eq(ReflectiveSpellingMatrix.control_answers(column))
      end
    end
  end

  it "gives every exception a reason" do
    reasons = ReflectiveSpellingMatrix::PINS.values.flat_map { |pin| pin.fetch(:exceptions).values.map(&:last) }
    expect(reasons).to all(be_a(String).and(satisfy { !it.empty? && it != "TODO" }))
  end

  it "pins exactly the declared columns" do
    expect(ReflectiveSpellingMatrix::PINS.keys).to match_array(ReflectiveSpellingMatrix.columns.map(&:site))
  end

  # Every site the source ratchet counts as a recognition has a column, or is listed as observed by another column
  # with the reason. WD5: a site counts as ported only when its ratchet row is gone and its column has no exception
  # the view's answer would remove, so a site with no column could not be ported.
  it "has a column for every recognising row of the source ratchet" do
    recognising = ReflectiveSpellingRatchet::ROWS.filter_map { |key, (_counts, reason)| key if reason.nil? }
    covered = ReflectiveSpellingMatrix.columns.map(&:site) + ReflectiveSpellingMatrix::OBSERVED_ELSEWHERE.keys
    expect(recognising - covered).to eq([])
    expect(ReflectiveSpellingMatrix::OBSERVED_ELSEWHERE.keys - recognising).to eq([])
  end
end
