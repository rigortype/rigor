# frozen_string_literal: true

require "rigor"
require "rigor/analysis/runner"
require "tmpdir"

# Issue #4431 — the collector keeps the first record of a call site, and the pre-passes that type what a file writes to
# instance, class and global variables and to constants run before the main evaluation, with no local bound. When they
# made that record, a call on a local in a written value was recorded on an unknown receiver and the main evaluation's
# record was dropped.
RSpec.describe "an effect summary over a call whose value is written" do
  def summary(source, key)
    data = { "paths" => ["lib"], "parallel" => { "workers" => 0 }, "effects" => {} }
    configuration = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge(data))
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        Dir.mkdir("lib")
        File.write("lib/loader.rb", source)
        runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil)
        guarded_run(runner, ["lib"])
        found = runner.effect_table[key]
        [found.proven.to_a, found.exhaustive?]
      end
    end
  end

  def summary_of_write(write)
    summary("class Loader\ndef load(path)\nio = File.new(path)\n#{write}\nend\nend\n", "Loader#load")
  end

  {
    "an instance variable" => ["@a = io.read", "writes-this"],
    "an instance variable, by ||=" => ["@a ||= io.read", "writes-this.memo"],
    "an instance variable, in a multiple assignment" => ["@a, b = io.read, 1\nb", nil],
    "a class variable" => ["@@a = io.read", "writes-global"],
    "a global" => ["$loader_a = io.read", "writes-global"]
  }.each do |target, (write, write_label)|
    it "reads the class of a local receiver when the value goes to #{target}" do
      expected = ["io.files", "io.files.read", *write_label].sort

      expect(summary_of_write(write)).to eq([expected, true])
    end
  end

  it "reads the class of a local receiver when the value goes to a constant" do
    source = "class Loader\ndefine_method(:load) do |path|\nio = File.new(path)\nA = io.read\nend\nend\n"

    expect(summary(source, "Loader#load").first).to include("io.files.read")
  end

  # The evaluation does not enter a branch whose condition it folds, so the pre-pass's record is the only one there.
  {
    "a class variable" => "@@a = File.new(path).read if OFF",
    "a global" => "$loader_a = File.new(path).read if OFF"
  }.each do |target, write|
    it "keeps the effects of a value written to #{target} in a branch the evaluation folds away" do
      source = "class Loader\nOFF = false\ndef load(path)\n#{write}\n1\nend\nend\n"

      expect(summary(source, "Loader#load")).to eq([%w[io.files io.files.read writes-global], true])
    end
  end

  it "keeps the effects of a value written to a constant in a branch the evaluation folds away" do
    source = "class Loader\nOFF = false\ndefine_method(:load) do |path|\nA = File.new(path).read if OFF\n1\nend\nend\n"

    expect(summary(source, "Loader#load").first).to include("io.files.read")
  end
end
