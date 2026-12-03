# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"
require "rigor/read_audit/report"

# ADR-134 slice S2 — which files contribute to an entry of the fold world: the files whose own fold holds it, and
# the files whose removal moves it.
RSpec.describe Rigor::ReadAudit::Contributors do
  let(:tmp) { File.realpath(Dir.mktmpdir("rigor-contributors-")) }
  let(:all) { Rigor::Scope::DiscoveryView::ALL }
  let(:paths) do
    { "helper.rb" => "module Helper\n  def build = 1\nend\n",
      "base.rb" => "class Base\n  extend Helper\n\n  def call = 1\nend\n",
      "more.rb" => "class Base\n  def more = 2\nend\n" }.map do |name, body|
      File.write(name, body)
      name
    end
  end

  around { |example| Dir.chdir(tmp) { example.run } }

  after { FileUtils.remove_entry(tmp) }

  it "names the file whose own fold holds the entry" do
    contributors = described_class.build(paths)

    expect(contributors.of(:discovered_def_nodes, "Base", :call)).to eq(Set["base.rb"])
    expect(contributors.of(:discovered_def_nodes, "Base", :more)).to eq(Set["more.rb"])
    expect(contributors.of(:discovered_def_nodes, "Base", :absent)).to eq(Set[])
  end

  it "names every file under the key for a row with no inner key, and for a bucket's enumeration" do
    contributors = described_class.build(paths)

    expect(contributors.of(:discovered_def_nodes, "Base", nil)).to eq(Set["base.rb", "more.rb"])
    expect(contributors.of(:discovered_def_nodes, "Base", all)).to eq(Set["base.rb", "more.rb"])
  end

  it "names every file of the member for a whole-table read and for the emptiness row" do
    contributors = described_class.build(paths)

    expect(contributors.of(:discovered_def_nodes, all, nil)).to eq(Set["helper.rb", "base.rb", "more.rb"])
    expect(contributors.of(:discovered_def_nodes, Rigor::Scope::DiscoveryView::EMPTY, nil).size).to eq(3)
    expect(contributors.of(:data_member_layouts, all, nil)).to eq(Set[])
  end

  # A run's discovery may fold more files than the caller names: the bundles it folded are the project.
  it "builds from the bundles a run folded, over every file they hold" do
    bundles = Rigor::ReadAudit::FoldWorld.bundles(paths)
    contributors = described_class.from_bundles(bundles)

    expect(contributors.of(:discovered_def_nodes, all, nil)).to eq(Set["helper.rb", "base.rb", "more.rb"])
    expect(described_class.from_bundles(bundles.slice("base.rb")).of(:discovered_def_nodes, all, nil))
      .to eq(Set["base.rb"])
  end

  # The extend fold: `Base.build` exists because `helper.rb` defines `Helper#build`, a key `helper.rb` never names.
  # Only folding the project without the file shows it.
  it "names a file that moves an entry under a key it never names, by leaving it out" do
    derived = [:discovered_singleton_def_nodes, "Base", :build]

    expect(described_class.build(paths).of(*derived)).to eq(Set["helper.rb", "base.rb"])
    expect(described_class.build(paths, leave_one_out: false).of(*derived)).to eq(Set[])
  end
end
