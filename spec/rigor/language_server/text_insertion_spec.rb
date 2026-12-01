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

  it "is nil when the text changed anywhere but one insertion" do
    expect(described_class.insertion("a\nb\n".b, "x\na\nb\ny\n".b)).to be_nil
  end
end
