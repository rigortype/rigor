# frozen_string_literal: true

require "digest"
require "fileutils"
require "open3"
require "tmpdir"

require "rigor/references"

# Issue #3566 (ADR-136 WD1 tiers 0–1, WD6 byte coverage) — a row for every place the checkout spells a name.
RSpec.describe Rigor::References::OccurrenceScan do
  let(:a4_root) { File.expand_path("../../fixtures/references/a4_ruby_outside_globs", __dir__) }

  def rows_by_path(result) = result.rows.group_by(&:path).transform_values { |rows| rows.map(&:shape) }

  describe "red-team fixture A4: Ruby outside the analysis globs" do
    let(:result) { described_class.new(a4_root).scan(:headline) }

    it "reads `exe/report` and the `Rakefile` as Ruby, so their calls are call rows" do
      expect(result.files.values_at("exe/report", "Rakefile")).to eq(%i[ruby ruby])
      expect(rows_by_path(result).values_at("exe/report",
                                            "Rakefile")).to eq([%i[call], %i[string_word symbol string_word call]])
    end

    it "counts the other text files that mention the name, and never the vendored one" do
      expect(result.files_of(:template) + result.files_of(:text))
        .to contain_exactly("app/views/report.html.erb", "README.md", "config/settings.yml")
      expect(result.files.keys).not_to include("vendor/gems/other.rb")
    end

    # Structural: every match yields one row by construction. The A4 count pins the number of matches, and the
    # examples above pin which rows they are.
    it "has one row per identifier-boundary match" do
      expect([result.rows.size, result.match_count]).to eq([10, 10])
    end
  end

  describe "byte coverage over this repository's own lib/ (WD6)" do
    # Names chosen to meet every arm: keywords (`end`, `then`, `nil?`, which shares `nil`'s stem), a name that is a
    # call, a local, a symbol and a word in strings and comments (`name`), and one-letter stems that meet regexp
    # flags and `%w[]` delimiters (`i`, `w`).
    %i[name end then nil? i w].each do |name|
      # Rows equal matches by construction; the check that matters is the empty `stray` list, since a match no arm
      # classifies becomes an `unclassified` row rather than a missing one.
      it "classifies every match of #{name} with exactly one row" do
        result = described_class.new(File.expand_path("../../../lib", __dir__)).scan(name)
        stray = result.rows.select { |row| %i[unclassified unparsed].include?(row.shape) }

        expect([result.spelled_rows.size, stray]).to eq([result.match_count, []])
        expect(result.match_count).to be > 50
      end
    end
  end

  describe "rows" do
    let(:root) { Dir.mktmpdir("rigor-references-scan") }

    after { FileUtils.rm_rf(root) }

    def write(rel, content)
      path = File.join(root, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.binwrite(path, content)
    end

    it "carries the path, the content digest, the token's byte range and no target" do
      write("a.rb", "x.label\n")
      row = described_class.new(root).scan(:label).rows.first

      expect(row.to_h).to eq(path: "a.rb", digest: Digest::SHA256.hexdigest("x.label\n"), range: 2...7, shape: :call,
                             verdict: nil, targets: [], reason: nil)
    end

    it "makes every match of a file Prism cannot parse `mention.unparsed`" do
      write("broken.rb", "def label(\nlabel\n")

      expect(described_class.new(root).scan(:label).rows.map(&:reason)).to eq(["mention.unparsed"] * 2)
    end

    it "makes a match two different claims cover `mention.unclassified`, and keeps a match one claim covers" do
      write("a.rb", "label\nlabel\n")
      claim = Rigor::References::ShapeWalk::Claim
      walk = instance_double(Rigor::References::ShapeWalk, unparsed?: false, super_claims: [], claims: [
                               claim.new(range: 0...5, shape: :call, verdict: nil, reason: nil),
                               claim.new(range: 0...5, shape: :local, verdict: :other_name, reason: nil),
                               claim.new(range: 6...11, shape: :call, verdict: nil, reason: nil)
                             ])
      allow(Rigor::References::ShapeWalk).to receive(:new).and_return(walk)

      expect(described_class.new(root).scan(:label).rows.map(&:shape)).to eq(%i[unclassified call])
    end

    it "covers a match only from a claim starting at most two bytes before it, the reach of `@@`" do
      write("a.rb", "xx@@label\n")
      claim = Rigor::References::ShapeWalk::Claim
      scan = lambda do |start|
        walk = instance_double(Rigor::References::ShapeWalk, unparsed?: false, super_claims: [], claims: [
                                 claim.new(range: start...9, shape: :cvar, verdict: :other_name, reason: nil)
                               ])
        allow(Rigor::References::ShapeWalk).to receive(:new).and_return(walk)
        described_class.new(root).scan(:label).rows.first.shape
      end

      expect([scan.call(2), scan.call(1)]).to eq(%i[cvar unclassified])
    end

    it "counts a Ruby file that holds a raw NUL byte, which loads" do
      write("a.rb", "def label = puts(\"called\")\nlabel\nX = \"a\x00b\"\n")
      result = described_class.new(root).scan(:label)

      expect([result.files, result.rows.map(&:shape), result.binary]).to eq([{ "a.rb" => :ruby }, %i[def call], []])
    end

    it "lists a skipped binary file that holds a match, and a path that is not UTF-8, for a consumer to refuse on" do
      write("blob.bin", "label\x00")
      write("other.bin", "nothing\x00")
      scan = described_class.new(root)
      corpus = scan.instance_variable_get(:@corpus)
      allow(corpus).to receive(:undecodable).and_return(["caf\xE9.rb".b])
      result = scan.scan(:label)

      expect([result.binary, result.unreadable, result.match_count]).to eq([%w[blob.bin], ["caf\xE9.rb".b], 0])
    end

    it "keeps a `super` row apart from the rows that cover a match" do
      write("a.rb", "def label = super\n")
      result = described_class.new(root).scan(:label)

      expect([result.rows.map(&:shape), result.spelled_rows.size, result.match_count]).to eq([%i[def super], 1, 1])
    end

    it "reads a sigiled word in a text file as another name, its range starting at the sigil" do
      write("notes.txt", "label and @label, @@label, $label\n")

      expect(described_class.new(root).scan(:label).rows.map { |row| [row.range, row.verdict] }).to eq(
        [[0...5, :unresolved], [10...16, :other_name], [18...25, :other_name], [27...33, :other_name]]
      )
    end

    it "gives `.rigor-effects.yml` its own reason, RBS no verdict, and skips a binary file" do
      write(".rigor-effects.yml", "Item#label: pure\n")
      write("sig/item.rbs", "class Item\n  def label: () -> String\nend\n")
      write("blob.bin", "label\x00label")

      expect(described_class.new(root).scan(:label).rows.map { |row| [row.path, row.shape, row.reason] }).to eq(
        [[".rigor-effects.yml", :text_word, "mention.rigor-config"], ["sig/item.rbs", :rbs_word, nil]]
      )
    end

    it "reads every file through one scan without writing a byte, a git checkout's index included" do
      _out, _err, status = Open3.capture3("git", "-C", root, "init", "-q")
      raise "git init failed" unless status.success?

      write("a.rb", "label\n")
      write(".gitignore", "ignored.rb\n")
      write("ignored.rb", "label\n")
      Open3.capture3("git", "-C", root, "add", "a.rb")
      snapshot = lambda do
        Dir.glob("**/*", File::FNM_DOTMATCH, base: root).sort.to_h do |rel|
          full = File.join(root, rel)
          [rel, File.file?(full) ? [File.mtime(full), Digest::SHA256.file(full).hexdigest] : :dir]
        end
      end
      before = snapshot.call
      result = described_class.new(root).scan(:label)

      expect([result.files.keys, snapshot.call]).to eq([%w[a.rb], before])
    end
  end
end
