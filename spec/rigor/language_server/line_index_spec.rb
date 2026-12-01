# frozen_string_literal: true

require "rigor/language_server"

# Issue #2795 — byte columns (Rigor's, Prism's) against UTF-16 code units (the LSP's). Every expected column below is
# counted by hand: ASCII is one byte and one unit, `あ` three bytes and one unit, `😀` four bytes and two units, the
# combining acute accent U+0301 two bytes and one unit, a tab one byte and one unit.
RSpec.describe Rigor::LanguageServer::LineIndex do
  describe "#character" do
    it "counts a BMP multibyte character as one unit" do
      # `s = "あ"; x` — `x` is at byte 11 (`s = "` 5, `あ` 3, `"; ` 3) and unit 9.
      expect(described_class.new(%(s = "あ"; x\n)).character(0, 11)).to eq(9)
    end

    it "counts an astral character as two units" do
      # `x = "あ😀".foo` — `foo` is at byte 14 (`x = "` 5, `あ` 3, `😀` 4, `".` 2) and unit 10 (5 + 1 + 2 + 2).
      expect(described_class.new(%(x = "あ😀".foo\n)).character(0, 14)).to eq(10)
    end

    it "counts a combining mark as its own unit" do
      # `"é"` spelled `e` + U+0301: `x` after `"é" + ` is at byte 8 (1 + 1 + 2 + 1 + 3) and unit 7.
      expect(described_class.new(%("e\u0301" + x\n)).character(0, 8)).to eq(7)
    end

    it "counts a tab as one unit" do
      # `\tあ x` — `x` is at byte 5 (1 + 3 + 1) and unit 3.
      expect(described_class.new("\tあ x\n").character(0, 5)).to eq(3)
    end

    it "converts a column on a later line against that line only" do
      # Line 1 is `  "😀" + y`: `y` is at byte 11 (2 + 1 + 4 + 1 + 3) and unit 9.
      expect(described_class.new(%(a = "あああ"\n  "😀" + y\n)).character(1, 11)).to eq(9)
    end

    it "keeps a CRLF terminator out of the line" do
      index = described_class.new("あ\r\nx\r\n")

      # Line 0's text is `あ`: its end is byte 3, unit 1, and a column on the `\r` clamps there.
      expect(index.character(0, 3)).to eq(1)
      expect(index.character(0, 4)).to eq(1)
      expect(index.character(1, 1)).to eq(1)
    end

    it "clamps a column past the end of its line to the line's end" do
      expect(described_class.new("あ😀\nnext\n").character(0, 99)).to eq(3)
    end

    it "clamps a column past the end of an ASCII line, before its CRLF" do
      expect(described_class.new("ab\r\ncd\r\n").character(0, 9)).to eq(2)
    end

    it "clamps a negative column to the line's start" do
      expect(described_class.new("あ\n").character(0, -4)).to eq(0)
    end

    it "leaves the column of a line the text does not have as it is" do
      expect(described_class.new("a\n").character(5, 7)).to eq(7)
    end

    it "rounds a byte column inside a character down to the character's start" do
      # Prism reports `invalid multibyte character` at byte 7 of `x = "あ".foo`, inside `あ` (bytes 5..7, unit 5).
      expect(described_class.new(%(x = "あ".foo\n)).character(0, 7)).to eq(5)
    end

    it "counts each byte that is not valid UTF-8 as one unit, without raising" do
      # `\xE3\x81` is a truncated `あ`: two invalid bytes, two units, then `x` at byte 2.
      expect(described_class.new("\xE3\x81x\n".b).character(0, 3)).to eq(3)
    end

    it "decodes a file read from disk in its declared encoding" do
      # In Shift_JIS `あ` is the two bytes 0x82 0xA0 and one unit: `x` after `あ ` is at byte 3 and unit 2.
      source = "# encoding: Shift_JIS\n\x82\xA0 x\n".b
      index = described_class.new(source, encoding: described_class.declared_encoding(source))

      expect(index.character(1, 3)).to eq(2)
    end

    it "reads a Shift_JIS-declared buffer the client sent as UTF-8 as UTF-8" do
      # The client's text is UTF-8 whatever the magic comment says, so `あ` stays three bytes and one unit.
      expect(described_class.new("# encoding: Shift_JIS\nあ x\n").character(1, 4)).to eq(2)
    end
  end

  describe ".declared_encoding" do
    it "is the encoding the magic comment declares, and UTF-8 without one" do
      expect(described_class.declared_encoding("# encoding: Shift_JIS\n".b)).to eq(Encoding::Shift_JIS)
      expect(described_class.declared_encoding("x = 1\n".b)).to eq(Encoding::UTF_8)
    end
  end

  describe "#byte_column" do
    it "is the inverse of #character on BMP, astral and combining text" do
      index = described_class.new(%(x = "あ😀".foo + "e\u0301"\n))

      # `foo` at unit 10 is byte 14; the combining mark at unit 18 is byte 22; the line's end at unit 20 is byte 25.
      expect(index.byte_column(0, 10)).to eq(14)
      expect(index.byte_column(0, 18)).to eq(22)
      expect(index.byte_column(0, 20)).to eq(25)
    end

    it "rounds a unit inside a surrogate pair down to the character's start" do
      # `😀` spans units 1..2 after `"`; unit 2 is its low half, so it addresses byte 1, where `😀` starts.
      expect(described_class.new(%("😀"\n)).byte_column(0, 2)).to eq(1)
    end

    it "clamps a unit past the end of the line, before a CRLF" do
      expect(described_class.new("あ\r\nx\r\n").byte_column(0, 9)).to eq(3)
    end

    it "clamps a unit past the end of an ASCII line" do
      expect(described_class.new("ab\ncd\n").byte_column(0, 9)).to eq(2)
    end

    it "leaves the character of a line the text does not have as it is" do
      expect(described_class.new("a\n").byte_column(5, 7)).to eq(7)
    end
  end

  describe "#offset" do
    it "is the byte offset into the text, or nil past the last line" do
      index = described_class.new("あ\n😀x\n")

      # Line 1 starts at byte 4; unit 2 is past `😀`, at byte 8.
      expect(index.offset(1, 2)).to eq(8)
      expect(index.offset(9, 0)).to be_nil
    end
  end

  describe "#position" do
    it "is the LSP position of a byte offset" do
      # Byte 8 is line 1 (from byte 4), byte column 4: after `😀`, unit 2.
      expect(described_class.new("あ\n😀x\n").position(8)).to eq(line: 1, character: 2)
    end
  end

  describe "#range" do
    it "converts a Prism location's start and end, on different lines" do
      source = %(f("あ",\n  "😀")\n)
      call = Prism.parse(source).value.statements.body.first

      # Starts at line 0 column 0; ends on line 1 after `  "😀")`: byte 9, unit 7.
      expect(described_class.new(source).range(call.location))
        .to eq(start: { line: 0, character: 0 }, end: { line: 1, character: 7 })
    end
  end
end
