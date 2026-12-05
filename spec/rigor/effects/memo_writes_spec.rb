# frozen_string_literal: true

require "rigor"
require "rigor/analysis/runner"

# ADR-103 WD20 (owner ruling 2026-12-05, #409) — a memoizing write to the receiver's own ivar is
# `mutate.self.memo`, and every envelope tolerates it, directly and through a call edge. Classified only when
# every write to that ivar in the method is the guarded memo write; anything else the method does still counts.
RSpec.describe "memoizing ivar writes under an effect envelope" do
  def fixture
    File.expand_path("../../integration/fixtures/effects/memo_writes", __dir__)
  end

  let(:result) do
    config = Rigor::Configuration.new("paths" => ["lib"], "signature_paths" => ["sig"])
    Dir.chdir(fixture) do
      runner = Rigor::Analysis::Runner.new(configuration: config, cache_store: nil)
      diagnostics = guarded_run(runner, ["lib"]).diagnostics
      [runner.effect_table, diagnostics.select { |d| d.rule == "effect.envelope-exceeded" }]
    end
  end

  def proven(key) = result.first["MemoWrites::#{key}"].proven.to_a

  it "labels each memo spelling mutate.self.memo, and a plain write mutate.self" do
    expect(proven("Person#full_name")).to eq(["mutate.self.memo"])
    expect(proven("Person#guarded_unless")).to eq(["mutate.self.memo"])
    expect(proven("Profile#display_name")).to eq(["mutate.self.memo"])
    expect(proven("Person#touch")).to eq(["mutate.self"])
  end

  it "keeps mutate.self when the ivar also has an unguarded write in the method" do
    expect(proven("Person#reset_too")).to include("mutate.self")
  end

  it "keeps whatever the memoized expression does" do
    expect(proven("Person#lazy")).to eq(%w[io.fs.read mutate.self.memo])
    expect(proven("Person#cached_tags")).to eq(%w[mutate.instance mutate.self.memo])
  end

  it "leaves a memoizing %a{pure} method silent, directly and through a call edge" do
    silent = result.last.map(&:method_name)

    expect(silent).not_to include("full_name", "label", "guarded_unless")
  end

  it "still reports a plain ivar write, an argument the memo mutates, and a memo with a second write" do
    rows = result.last.map { |d| [d.method_name, d.message[/performs (\S+)/, 1]] }

    expect(rows).to include(%w[touch mutate.self], %w[cached_tags mutate.instance], %w[reset_too mutate.self])
  end

  # The memoized object changed in the same method, a second write through `instance_variable_set`, and a one-shot
  # flag are all state changes, and still report.
  it "reports memoize-then-mutate, a reflective second write and a one-shot flag" do
    reported = result.last.map(&:method_name)

    expect(reported).to include("push_paren", "push_local", "push_bare", "index_paren", "reflective_reset", "close!")
    expect(proven("Person#close!")).to eq(["mutate.self"])
  end

  it "keeps reporting the shapes that never were memo writes" do
    reported = result.last.map(&:method_name)

    expect(reported).to include("push_after", "index_or", "reset_after", "counter", "shared")
  end

  # A memo write whose value is only returned, or read by a non-mutating call, is still a memo write.
  it "tolerates a memo returned from an endless def, by `return`, or read through `freeze`" do
    expect(proven("Person#endless_memo")).to eq(["mutate.self.memo"])
    expect(proven("Person#returned_memo")).to eq(["mutate.self.memo"])
    expect(proven("Person#frozen_memo")).to eq(["mutate.self.memo"])
  end

  # A method that mutates what a memoized accessor returned changes the receiver's own state: the memo tolerance
  # does not cross the edge into a method that mutates a receiver of unknown owner. A plain read through a memo
  # (`label`) is still tolerated.
  it "reports mutation of a memoized accessor's result in another method" do
    expect(result.last.map(&:method_name)).to include("subscribe", "store")
    expect(proven("Person#subscribe")).to include("mutate.self")
    expect(proven("Person#label")).to eq(["mutate.self.memo"])
  end

  # A memo write inside a value-producing `if`, `begin`, block or `case`, beside a mutation of a receiver of unknown
  # owner in the same method: the method's own memo label reads `mutate.self`, and the message names the write.
  it "reports a memo filled in a branch or block and mutated in the same method" do
    rows = result.last.select { |d| %w[branch_memo begin_memo block_memo case_memo].include?(d.method_name) }

    expect(rows.map(&:method_name)).to contain_exactly("branch_memo", "begin_memo", "block_memo", "case_memo")
    expect(rows.map { |d| d.message[/performs (\S+ \([^)]*\))/, 1] }.uniq).to eq(["mutate.self (ivar-write)"])
    expect(proven("Person#branch_memo")).to include("mutate.self")
  end

  it "reports nothing beyond the rows these examples name" do
    expect(result.last.map(&:method_name)).to contain_exactly(
      "touch", "cached_tags", "reset_too", "push_paren", "push_local", "push_bare", "index_paren", "reflective_reset",
      "close!", "subscribe", "store", "branch_memo", "begin_memo", "block_memo", "case_memo",
      "push_after", "index_or", "reset_after", "counter", "shared"
    )
  end
end
