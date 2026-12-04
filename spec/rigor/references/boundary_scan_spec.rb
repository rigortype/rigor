# frozen_string_literal: true

require "rigor/references/boundary_scan"

# Issue #3566 (ADR-136 WD6) — the independent byte count the walk is checked against.
RSpec.describe Rigor::References::BoundaryScan do
  def matched(bytes, stem) = described_class.matches(bytes, stem).map { |from, to| bytes.b.byteslice(from, to - from) }

  describe ".stem" do
    it "drops one `?`, `!` or `=` suffix" do
      expect(%i[label label? label! label=].map { |name| described_class.stem(name) }).to all(eq("label"))
    end

    it "is a binary string, so a multibyte name compares by bytes" do
      expect(described_class.stem(:名前).encoding).to eq(Encoding::BINARY)
    end

    it "refuses an operator name, which has no identifier stem" do
      expect { described_class.stem(:<=>) }.to raise_error(ArgumentError, /not a method identifier/)
    end
  end

  describe ".matches" do
    it "matches the stem as a whole identifier and not inside a longer one" do
      source = "label labels relabel label_text _label label2 label"

      expect(described_class.matches(source, "label")).to eq([[0, 5], [46, 51]])
    end

    it "matches before a `?`, `!` or `=` suffix, which are not identifier bytes" do
      expect(matched("label? label! label= x", "label").size).to eq(3)
    end

    it "matches after an `@`, `@@` or `$` sigil, which are not identifier bytes" do
      expect(described_class.matches("@label @@label $label", "label")).to eq([[1, 6], [9, 14], [16, 21]])
    end

    it "treats every byte of 0x80 or above as an identifier byte, on either side" do
      expect(described_class.matches("labelé élabel label", "label")).to eq([[16, 21]])
    end

    it "does not match a stem whose neighbour is a Shift_JIS byte" do
      source = "\x83label label".b

      expect(described_class.matches(source, "label")).to eq([[7, 12]])
    end

    it "answers nothing for a file without the stem" do
      expect(described_class.matches("nothing here", "label")).to eq([])
    end
  end
end
