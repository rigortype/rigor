# frozen_string_literal: true

require "json"
require "spec_helper"
require "rigor/json_text"

RSpec.describe Rigor::JsonText do
  it "renders a document JSON accepts as JSON does" do
    document = { "a" => [:b, 1, nil], "é" => 1.5 }

    expect(described_class.generate(document)).to eq(JSON.generate(document))
    expect(described_class.pretty(document)).to eq(JSON.pretty_generate(document))
  end

  it "keeps two different invalid names different, as keys and as values" do
    document = { "a\xFE" => ["\xFF".b.to_sym, 1], "a\xFF" => nil }

    expect(JSON.parse(described_class.generate(document))).to eq({ 'a\xFE' => ['\xFF', 1], 'a\xFF' => nil })
  end

  it "still refuses what JSON refuses for another reason" do
    expect { described_class.generate([Float::NAN]) }.to raise_error(JSON::GeneratorError)
  end
end
