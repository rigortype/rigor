# frozen_string_literal: true

require "spec_helper"

RSpec.describe Rigor::Type::HashShape do
  let(:int_nominal) { Rigor::Type::Combinator.nominal_of(Integer) }
  let(:str_nominal) { Rigor::Type::Combinator.nominal_of(String) }

  describe "construction" do
    it "carries the pairs in insertion order" do
      shape = described_class.new(a: int_nominal, b: str_nominal)
      expect(shape.pairs.keys).to eq(%i[a b])
      expect(shape.pairs[:a]).to equal(int_nominal)
      expect(shape.pairs[:b]).to equal(str_nominal)
      expect(shape.required_keys).to match_array(%i[a b])
      expect(shape.optional_keys).to be_empty
      expect(shape).to be_closed
    end

    it "accepts String keys" do
      shape = described_class.new("a" => int_nominal)
      expect(shape.pairs).to eq({ "a" => int_nominal })
    end

    it "rejects non-Hash inputs" do
      expect { described_class.new(:not_a_hash) }
        .to raise_error(ArgumentError, /pairs must be a Hash/)
    end

    it "accepts value-pinned scalar keys (Integer, Float, true, false, nil)" do
      shape = described_class.new(1 => int_nominal, 1.0 => str_nominal,
                                  true => int_nominal, false => int_nominal, nil => str_nominal)
      expect(shape.pairs.keys).to eq([1, 1.0, true, false, nil])
    end

    it "keeps Integer and Float keys distinct under Hash eql? semantics" do
      shape = described_class.new(1 => int_nominal, 1.0 => str_nominal)
      expect(shape.pairs[1]).to equal(int_nominal)
      expect(shape.pairs[1.0]).to equal(str_nominal)
    end

    it "rejects keys outside the scalar-literal set" do
      expect { described_class.new([1] => int_nominal) }
        .to raise_error(ArgumentError, /HashShape keys must be one of/)
    end

    it "classifies optional and read-only keys" do
      shape = described_class.new(
        { a: int_nominal, b: str_nominal },
        optional_keys: [:b],
        read_only_keys: [:a],
        extra_keys: :open
      )
      expect(shape.required_key?(:a)).to be(true)
      expect(shape.optional_key?(:b)).to be(true)
      expect(shape.read_only_key?(:a)).to be(true)
      expect(shape).to be_open
    end

    it "treats unmentioned keys as optional when only required_keys is supplied" do
      shape = described_class.new({ a: int_nominal, b: str_nominal }, required_keys: [:a])
      expect(shape.required_keys).to eq([:a])
      expect(shape.optional_keys).to eq([:b])
    end

    it "rejects invalid policy fields" do
      expect { described_class.new({ a: int_nominal }, optional_keys: [:missing]) }
        .to raise_error(ArgumentError, /optional_keys contains keys not present/)
      expect { described_class.new({ a: int_nominal }, extra_keys: :typed) }
        .to raise_error(ArgumentError, /extra_keys must be :open or :closed/)
    end

    it "rejects unknown policy keywords, listing each one" do
      expect { described_class.new({ a: int_nominal }, bogus: [:x], other: [:y]) }
        .to raise_error(ArgumentError, /unknown keywords: :bogus, :other/)
    end

    it "rejects a key list containing duplicates, naming the field" do
      expect { described_class.new({ a: int_nominal }, required_keys: %i[a a]) }
        .to raise_error(ArgumentError, /required_keys must not contain duplicate keys/)
    end

    it "rejects required_keys and optional_keys that overlap, naming the offenders" do
      expect { described_class.new({ a: int_nominal, b: str_nominal }, required_keys: [:a], optional_keys: [:a]) }
        .to raise_error(ArgumentError, /required_keys and optional_keys overlap: \[:a\]/)
    end

    it "rejects a shape with keys classified as neither required nor optional" do
      expect do
        described_class.new({ a: int_nominal, b: str_nominal, c: int_nominal }, required_keys: [:a],
                                                                                optional_keys: [:b])
      end.to raise_error(ArgumentError, /must be classified as required or optional: \[:c\]/)
    end

    it "freezes the pairs hash" do
      shape = described_class.new(a: int_nominal)
      expect(shape.pairs).to be_frozen
    end

    it "freezes the carrier itself" do
      expect(described_class.new({})).to be_frozen
    end
  end

  describe "describe and erase_to_rbs" do
    it "renders the empty shape as {}" do
      shape = described_class.new({})
      expect(shape.describe).to eq("{}")
    end

    it "renders symbol-keyed shapes in RBS record syntax" do
      shape = described_class.new(a: int_nominal, b: str_nominal)
      expect(shape.describe).to eq("{ a: Integer, b: String }")
      expect(shape.erase_to_rbs).to eq("{ a: Integer, b: String }")
    end

    it "renders optional and read-only entries" do
      shape = described_class.new(
        { a: int_nominal, b: str_nominal },
        optional_keys: [:b],
        read_only_keys: [:a]
      )
      expect(shape.describe).to eq("{ readonly a: Integer, ?b: String }")
      expect(shape.erase_to_rbs).to eq("{ a: Integer, ?b: String }")
    end

    it "marks open shapes and erases them to generic Hash bounds" do
      shape = described_class.new({ a: int_nominal, b: str_nominal }, extra_keys: :open)
      expect(shape.describe).to eq("{ a: Integer, b: String, ... }")
      expect(shape.erase_to_rbs).to eq("Hash[top, top]")
    end

    it "marks an empty open shape, which is not the empty hash" do
      shape = described_class.new({}, extra_keys: :open)
      expect(shape.describe).to eq("{ ... }")
      expect(shape.erase_to_rbs).to eq("Hash[top, top]")
    end

    # `describe` spells a key as RBS does (#2235): `"a": T` is a Symbol key in Ruby, so a String key that
    # rendered that way read the same as a Symbol key in a key-kind mismatch message.
    it "renders a String key in describe as the quoted String with a fat arrow" do
      shape = described_class.new("a" => int_nominal, "a-b" => str_nominal)
      expect(shape.describe).to eq("{ \"a\" => Integer, \"a-b\" => String }")
    end

    it "renders an identifier Symbol key in describe bare with a colon" do
      shape = described_class.new(a: int_nominal, if: str_nominal)
      expect(shape.describe).to eq("{ a: Integer, if: String }")
    end

    it "renders a non-identifier Symbol key in describe as the quoted Symbol with a fat arrow" do
      shape = described_class.new("a-b": int_nominal)
      expect(shape.describe).to eq("{ :\"a-b\" => Integer }")
    end

    it "keeps the String and the Symbol spelling of the same text apart in describe, optional keys included" do
      shape = described_class.new({ "a-b" => int_nominal, "a-b": int_nominal }, optional_keys: ["a-b", :"a-b"])
      expect(shape.describe).to eq("{ ?\"a-b\" => Integer, ?:\"a-b\" => Integer }")
    end

    it "erases empty closed shapes to an empty RBS record" do
      empty = described_class.new({})
      expect(empty.erase_to_rbs).to eq("{}")
    end

    it "erases string-keyed shapes to generic Hash bounds" do
      string_keyed = described_class.new("a" => int_nominal)
      expect(string_keyed.erase_to_rbs).to eq("Hash[String, Integer]")
    end

    it "renders non-(Symbol|String) scalar keys in hashrocket form" do
      shape = described_class.new(1 => int_nominal, 1.0 => str_nominal, nil => int_nominal)
      expect(shape.describe).to eq("{ 1 => Integer, 1.0 => String, nil => Integer }")
    end

    it "erases numeric-keyed shapes to generic Hash bounds, never an invalid record" do
      shape = described_class.new(1 => int_nominal, 1.0 => str_nominal)
      rbs = shape.erase_to_rbs
      expect(rbs).to eq("Hash[Float | Integer, Integer | String]")
      expect { RBS::Parser.parse_type(rbs) }.not_to raise_error
    end

    it "erases true/false/nil-keyed shapes with the literal key bound" do
      shape = described_class.new(true => int_nominal, nil => str_nominal)
      rbs = shape.erase_to_rbs
      expect(rbs).to eq("Hash[nil | true, Integer | String]")
      expect { RBS::Parser.parse_type(rbs) }.not_to raise_error
    end

    it "erases a non-identifier Symbol key with the quoted Symbol fat-arrow form so RBS parses it" do
      # A hyphenated Symbol key (e.g. Mastodon's html_attributes `:"data-contrast"`) is invalid as a
      # bare RBS record key and also invalid quoted-with-colon. `"key" => T` parses, but as the String
      # key (#2176); the Symbol key is `:"key" => T`.
      shape = described_class.new(lang: int_nominal, "data-contrast": str_nominal)
      rbs = shape.erase_to_rbs
      expect(rbs).to eq("{ lang: Integer, :\"data-contrast\" => String }")
      expect { RBS::Parser.parse_type(rbs) }.not_to raise_error
      expect(RBS::Parser.parse_type(rbs).fields.keys).to eq(%i[lang data-contrast])
      expect({ lang: 1, "data-contrast": "s" }.keys).to eq(%i[lang data-contrast])
    end

    it "erases an optional non-identifier Symbol key with a leading `?`, read back as the same Symbol" do
      shape = described_class.new({ "data-x": int_nominal, if: int_nominal }, optional_keys: [:"data-x"])
      rbs = shape.erase_to_rbs
      expect(rbs).to eq("{ ?:\"data-x\" => Integer, if: Integer }")
      parsed = RBS::Parser.parse_type(rbs)
      expect(parsed.optional_fields.keys).to eq([:"data-x"])
      expect(parsed.fields.keys).to eq([:if])
    end

    # `String#inspect` escapes `#{` as `\#{`, and what it escapes depends on the locale (#4246).
    it "spells a Symbol key that holds `\#{` or non-ASCII text so that RBS reads the same key back" do
      [:"\#{x}", :"é 😀"].each do |key|
        rbs = described_class.new(key => int_nominal).erase_to_rbs
        expect(RBS::Parser.parse_type(rbs).fields.keys).to eq([key])
      end
      expect(described_class.new("a#b": int_nominal).erase_to_rbs).to eq("{ :\"a#b\" => Integer }")
    end
  end

  describe "structural equality" do
    it "is equal across independent constructions of the same pairs" do
      a = described_class.new(a: int_nominal, b: str_nominal)
      b = described_class.new(a: int_nominal, b: str_nominal)
      expect(a).to eq(b)
      expect(a.hash).to eq(b.hash)
    end

    it "is equal regardless of insertion order (Hash#== semantics)" do
      a = described_class.new(a: int_nominal, b: str_nominal)
      b = described_class.new(b: str_nominal, a: int_nominal)
      expect(a).to eq(b)
    end

    it "is not equal when entries differ" do
      a = described_class.new(a: int_nominal)
      b = described_class.new(a: str_nominal)
      expect(a).not_to eq(b)
    end

    it "includes policy fields" do
      closed = described_class.new(a: int_nominal)
      open = described_class.new({ a: int_nominal }, extra_keys: :open)
      expect(closed).not_to eq(open)
    end
  end

  describe "lattice probes" do
    let(:shape) { described_class.new(a: int_nominal) }

    it "answers top/bot/dynamic with Trinary.no" do
      expect(shape.top).to eq(Rigor::Trinary.no)
      expect(shape.bot).to eq(Rigor::Trinary.no)
      expect(shape.dynamic).to eq(Rigor::Trinary.no)
    end
  end

  describe "Combinator.hash_shape_of" do
    it "constructs from a Hash literal" do
      shape = Rigor::Type::Combinator.hash_shape_of(a: int_nominal)
      expect(shape).to be_a(described_class)
      expect(shape.pairs[:a]).to equal(int_nominal)
    end
  end
end
