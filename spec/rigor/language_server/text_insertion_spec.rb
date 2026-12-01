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
    expect(described_class.position("あ\r\n  😀x\n".b, 11)).to eq(line: 1, character: 4)
  end

  # Review of #3499 — the bytes are the file on disk, whose leading BOM the client does not show: byte 10 of
  # `<BOM>class A\nend\n` is after `class A`, unit 7, and byte 3 is unit 0.
  it "skips a leading BOM on line 0" do
    bytes = "\xEF\xBB\xBFclass A\nend\n".b

    expect([described_class.position(bytes, 10), described_class.position(bytes, 3)])
      .to eq([{ line: 0, character: 7 }, { line: 0, character: 0 }])
  end

  it "is nil when the text changed anywhere but one insertion" do
    expect(described_class.insertion("a\nb\n".b, "x\na\nb\ny\n".b)).to be_nil
  end
end
