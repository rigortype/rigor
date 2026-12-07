# frozen_string_literal: true

# The pure parts of `tool/inline_reader_diff.rb` (ADR-141 WD6): reading the synthesizer's return contract, the
# per-file comparison over rendered RBS, the notice kinds and the summary. The fact normalisation itself is gated by
# `spec/integration/plugins/rbs_inline_reader_differential_spec.rb`, which shares it; nothing here runs a reader.

require "fileutils"
require "spec_helper"
require "tmpdir"

require_relative "../../tool/inline_reader_diff"

RSpec.describe "tool/inline_reader_diff.rb" do
  def reading(outcome) = InlineReaderDiff.reading(outcome)

  describe ".reading" do
    it "reads each return shape of the synthesizer" do
      expect(reading(nil)).to have_attributes(text: nil, notices: [], error: nil, contributes?: false)
      expect(reading("class A\nend\n")).to have_attributes(notices: [], error: nil, contributes?: true)
      expect(reading([:error, "boom"])).to have_attributes(error: "boom", contributes?: false)
      expect(reading([:ok, "", ["dropped"]])).to have_attributes(notices: ["dropped"], contributes?: false)
    end
  end

  describe ".compare" do
    let(:gem_text) { "class A\n  def size: () -> Integer\n  def name: () -> String\nend\n" }

    it "reports nothing new or missing when both readers render the same facts in other spellings" do
      spaced = "class A\n\n  def name: () -> String\n\n  def size: () -> Integer\nend\n"
      row = InlineReaderDiff.compare("a.rb", gem: reading(gem_text), builtin: reading(spaced))

      expect(row).to include(gem: true, builtin: true, builtin_new: [], gem_only: [], errors: {})
    end

    it "separates a fact the built-in declares otherwise from one it only dropped" do
      builtin = "class A\n  def size: () -> String\nend\n"
      row = InlineReaderDiff.compare("a.rb", gem: reading(gem_text), builtin: reading([:ok, builtin, ["n"]]))

      expect(row[:builtin_new]).to eq([["A", "def", "size", "() -> String", "public", []]])
      expect(row[:gem_only]).to eq([["A", "def", "name", "() -> String", "public", []],
                                    ["A", "def", "size", "() -> Integer", "public", []]])
      expect(row[:notices]).to eq(["n"])
    end

    it "does not count a built-in fact the gem's covers (an annotation left out) as new" do
      gem = "class A\n  %a{pure} def size: () -> Integer\nend\n"
      row = InlineReaderDiff.compare("a.rb", gem: reading(gem),
                                             builtin: reading("class A\n  def size: () -> Integer\nend\n"))

      expect(row[:builtin_new]).to eq([])
      expect(row[:gem_only]).to eq([["A", "def", "size", "() -> Integer", "public", ["pure"]]])
    end

    it "keeps each reader's error, and an unparseable rendering as one" do
      row = InlineReaderDiff.compare("a.rb", gem: reading([:error, "gem broke"]), builtin: reading("class ("))

      expect(row[:errors]).to include(gem: "gem broke", builtin: start_with("rendered RBS does not normalise"))
      expect(row[:builtin]).to be(true)
    end
  end

  describe "InlineReaderDiff::Facts.facts" do
    it "reads an alias and an interface, which a project renders and the fixture corpus does not" do
      text = "interface _Named\n  def name: () -> String\nend\n" \
             "class A\n  alias label name\n  alias self.make self.build\nend\n"

      expect(InlineReaderDiff::Facts.facts(text)).to eq(
        [["", "class", "A", "", "public", []], ["", "interface", "_Named", "", "public", []],
         ["A", "alias", "label", "name", "public", []], ["A", "alias.self", "make", "build", "public", []],
         ["_Named", "def", "name", "() -> String", "public", []]]
      )
    end
  end

  describe ".notice_kind" do
    it "folds line numbers and quoted text, and keeps the first sentence" do
      one = "the inline-RBS annotation on line 3 (`#: Foo`) was not read by the built-in inline-RBS reader " \
            "(bad) and was DROPPED. Fix the annotation."
      two = "the inline-RBS annotation on line 40 (`#: Bar`) was not read by the built-in inline-RBS reader " \
            "(bad) and was DROPPED. Fix it."

      expect(InlineReaderDiff.notice_kind(one)).to eq(InlineReaderDiff.notice_kind(two))
      expect(InlineReaderDiff.notice_kind(one)).not_to include("Fix", "3", "Foo")
    end
  end

  describe ".summary" do
    it "counts contributions on each side, differences and notices by kind" do
      rows = [
        { gem: true, builtin: true, builtin_new: [], gem_only: [], notices: [], gem_notices: [], errors: {} },
        { gem: false, builtin: true, builtin_new: [%w[A def x T public]], gem_only: [], notices: ["on line 1 x"],
          gem_notices: [], errors: {} },
        { gem: true, builtin: false, builtin_new: [], gem_only: [%w[A def y T public]], notices: ["on line 9 x"],
          gem_notices: [], errors: { builtin: "e" } }
      ]

      expect(InlineReaderDiff.summary(rows, files: 10)).to include(
        files: 10, gem_contributes: 2, builtin_contributes: 2, builtin_only: 1, gem_only: 1,
        files_with_builtin_new_facts: 1, builtin_new_facts: 1, files_with_gem_only_facts: 1, gem_only_facts: 1,
        builtin_notices: { "on line N x" => 2 }, builtin_errors: 1, gem_errors: 0
      )
    end
  end

  describe ".ruby_files" do
    it "lists `.rb` files outside vendored, cache and VCS directories" do
      Dir.mktmpdir do |dir|
        %w[lib/a.rb vendor/bundle/b.rb .git/c.rb lib/tmp/d.rb README.md].each do |rel|
          FileUtils.mkdir_p(File.dirname(File.join(dir, rel)))
          File.write(File.join(dir, rel), "")
        end

        expect(InlineReaderDiff.ruby_files(dir)).to eq(["lib/a.rb"])
      end
    end
  end
end
