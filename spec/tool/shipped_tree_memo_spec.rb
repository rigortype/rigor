# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

# The spec-only `ShippedTreeMemo` (spec/support/shipped_tree_memo.rb) may reuse what it read only from a tree no
# example writes to, and must hand an environment build what the gem itself would read.
RSpec.describe ShippedTreeMemo do
  def rows(dir)
    loader = RBS::EnvironmentLoader.new(core_root: nil)
    loader.add(path: Pathname(dir))
    loader.enum_for(:each_signature).map do |source, path, buffer, declarations, directives|
      [source, path, buffer.name, buffer.content, declarations, directives]
    end
  end

  def without_memo
    saved = ENV.fetch("RIGOR_SPEC_NO_ENV_MEMO", nil)
    ENV["RIGOR_SPEC_NO_ENV_MEMO"] = "1"
    yield
  ensure
    ENV["RIGOR_SPEC_NO_ENV_MEMO"] = saved
  end

  let(:shipped) { File.join(described_class::REPO_ROOT, "data", "core_overlay") }

  it "answers the rows the gem reads, buffer names included" do
    own = without_memo { rows(shipped) }

    expect(own).not_to be_empty
    expect(rows(shipped)).to eq(own)
    expect(rows(shipped).map { |row| row[2].class }).to eq(own.map { |row| row[2].class })
  end

  it "parses a shipped directory once" do
    skip "the memo is off" unless described_class.enabled?
    rows(shipped)
    allow(RBS::Parser).to receive(:parse_signature).and_call_original
    rows(shipped)

    expect(RBS::Parser).not_to have_received(:parse_signature)
  end

  it "re-reads a directory outside the shipped roots" do
    Dir.mktmpdir("shipped-tree-memo-") do |dir|
      file = File.join(dir, "box.rbs")
      File.write(file, "class Box\nend\n")
      first = rows(dir).map { |row| row[3] }
      File.write(file, "class Crate\nend\n")

      expect([first, rows(dir).map { |row| row[3] }]).to eq([["class Box\nend\n"], ["class Crate\nend\n"]])
    end
  end

  it "digests an engine root other than this checkout every time" do
    Dir.mktmpdir("shipped-tree-memo-") do |root|
      FileUtils.mkdir_p(File.join(root, "lib"))
      file = File.join(root, "lib", "engine.rb")
      File.write(file, "A = 1\n")
      first = Rigor::Cache::EngineSource.digest_tree(root)
      File.write(file, "A = 2\n")

      expect(Rigor::Cache::EngineSource.digest_tree(root)).not_to eq(first)
    end
  end
end
