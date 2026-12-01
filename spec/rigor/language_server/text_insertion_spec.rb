# frozen_string_literal: true

require "rigor/language_server"

# Issue #2728 — the one insertion a writer's merge made, as the signature action's `TextEdit` carries it.
RSpec.describe Rigor::LanguageServer::TextInsertion do
  def apply(current, (offset, inserted)) = current.byteslice(0, offset) + inserted + current.byteslice(offset..)

  it "moves an insertion back to the start of its line when the text stays the same" do
    current = "class A\n  end\n".b
    updated = "class A\n  def x: () -> 1\n  end\n".b

    expect(described_class.insertion(current, updated)).to eq([8, "  def x: () -> 1\n"])
  end

  it "keeps an insertion where it is when moving it back would change the text" do
    current = "class Array\nend\n".b
    updated = "class Array[unchecked out E]\n  def tag: () -> :t\nend\n".b

    found = described_class.insertion(current, updated)
    expect(apply(current, found)).to eq(updated)
    expect(found.first).to eq(11)
  end

  # Issue #2795 — byte 11 of `あ\r\n  😀x` is after `😀` on line 1 (from byte 5): byte column 6, UTF-16 unit 4.
  it "positions an offset in UTF-16 code units on its own line" do
    expect(described_class.position("あ\r\n  😀x\n".b, 11, skip_bom: false)).to eq(line: 1, character: 4)
  end

  # Review of #3499 — byte 10 of `<BOM>class A\nend\n` is after `class A`. On disk the client does not show the BOM:
  # unit 7, and byte 3 is unit 0. In a client's buffer the BOM is its U+FEFF, one unit: 8 and 1.
  it "skips a leading BOM on line 0 of disk bytes, and counts it in a client's buffer" do
    bytes = "\xEF\xBB\xBFclass A\nend\n".b
    at = ->(offset, skip) { described_class.position(bytes, offset, skip_bom: skip) }

    expect([at.call(10, true), at.call(3, true)]).to eq([{ line: 0, character: 7 }, { line: 0, character: 0 }])
    expect([at.call(10, false), at.call(3, false)]).to eq([{ line: 0, character: 8 }, { line: 0, character: 1 }])
  end

  it "is nil when the text changed anywhere but one insertion" do
    expect(described_class.insertion("a\nb\n".b, "x\na\nb\ny\n".b)).to be_nil
  end
end
