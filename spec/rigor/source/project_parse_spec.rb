# frozen_string_literal: true

require "spec_helper"

# Issue #4123 — the parse of project source for a reader that holds no configuration.
RSpec.describe Rigor::Source::ProjectParse do
  # Ruby 3.4 removed the block in an index write, so its error tells which version the parse was given: every Prism's
  # default is newer than 3.3.
  let(:source) { "def fill(list, &blk) = list[0, &blk] = 1\n" }

  def errors(result) = result.errors.map(&:type)

  it "parses for the installed target, and for Prism's default outside one" do
    expect(errors(described_class.parse(source))).to eq([:unexpected_index_block])
    described_class.with_target("3.3") do
      expect(errors(described_class.parse(source))).to be_empty
      expect(errors(described_class.parse_lex(source))).to be_empty
      expect(errors(described_class.parse(source, version: "3.4"))).to eq([:unexpected_index_block])
    end
    expect(described_class.target_ruby).to be_nil
  end

  it "parses a file for the installed target" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "a.rb")
      File.write(path, source)
      expect(errors(described_class.parse_file(path))).to eq([:unexpected_index_block])
      expect(errors(described_class.with_target("3.3") { described_class.parse_file(path) })).to be_empty
    end
  end

  it "restores the enclosing target, also when the block raises" do
    described_class.with_target("3.3") do
      expect { described_class.with_target("3.4") { raise "boom" } }.to raise_error("boom")
      expect(described_class.target_ruby).to eq("3.3")
    end
  end

  it "reads the target inside an Enumerator's fiber" do
    described_class.with_target("3.3") do
      expect(Enumerator.new { |out| out << described_class.target_ruby }.next).to eq("3.3")
    end
  end

  it "falls back to Prism's default for a version the loaded Prism does not know" do
    described_class.with_target("1.8") do
      expect(described_class.target_ruby).to be_nil
      expect(described_class.parse("1").errors).to be_empty
    end
  end

  it "names the parser and the target in the cache identity" do
    expect(described_class.with_target("3.3") { described_class.cache_identity }).to eq("#{Prism::VERSION}:3.3")
  end

  it "gives an unversioned error filter the target the parse read" do
    skip "prism 1.x reports no dynamic constant assignment here" if Prism::VERSION.start_with?("1.")

    memo = "def memo\n  LIMIT ||= 1\nend\n"
    clean = lambda do |target|
      described_class.with_target(target) { Rigor::Analysis::ParseErrorFilter.clean?(described_class.parse(memo)) }
    end
    expect([clean.call("4.0"), clean.call("4.1")]).to eq([true, false])
  end
end
