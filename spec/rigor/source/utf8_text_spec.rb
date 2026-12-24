# frozen_string_literal: true

require "spec_helper"

RSpec.describe Rigor::Source::Utf8Text do
  describe ".of" do
    it "returns valid UTF-8 text itself" do
      text = "café"
      expect(described_class.of(text)).to equal(text)
    end

    {
      "a transcodable name" => ["caf\xE9".dup.force_encoding("ISO-8859-1"), "café"],
      "a Shift_JIS name" => ["\x83\x41".dup.force_encoding("Shift_JIS"), "ア"],
      "invalid UTF-8" => ["a\xFFb", 'a\xFFb'],
      "an invalid us-ascii byte" => ["a\xB1".dup.force_encoding("US-ASCII"), 'a\xB1'],
      "binary text that is not UTF-8" => ["\xE9".b, '\xE9'],
      "binary text that is UTF-8" => ["é".b, "é"],
      "a character UTF-8 does not have" => ["\x81".dup.force_encoding("Windows-1252"), '\x81'],
      "an encoding with no converter" => ["a\x81\xA1".dup.force_encoding("Emacs-Mule"), 'a\x81\xA1']
    }.each do |label, (text, expected)|
      it "spells #{label}" do
        expect(described_class.of(text)).to eq(expected)
        expect(described_class.of(text).encoding).to eq(Encoding::UTF_8)
      end
    end
  end

  describe ".deep" do
    it "keeps two different names different as Hash keys" do
      expect(described_class.deep({ "a\xFE" => [:x, 1], "a\xFF" => nil })).to eq({ 'a\xFE' => [:x, 1], 'a\xFF' => nil })
    end
  end
end
