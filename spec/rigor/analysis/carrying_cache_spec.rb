# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"

# ADR-134 WD5 / I6 — the carrying cache: a hit leaves the consumer's accumulator and every open capture window
# holding what its miss filed.
RSpec.describe Rigor::Analysis::CarryingCache do
  let(:recorder) { Rigor::Analysis::DependencyRecorder }
  let(:computed) { Hash.new(0) }

  # A computation that files a method edge and a name-keyed entry of its own, like a definer lookup.
  def answer(table, key)
    described_class.fetch(table, key, "carrying spec") do
      computed[key] += 1
      recorder.read_site("/app/#{key}.rb:1", "Dep##{key}")
      recorder.read_missing(:method, key)
      :"#{key}_value"
    end
  end

  def edges(read_set) = [read_set.reads.to_a, read_set.missing.to_a]

  it "computes once and serves the value, with nothing recording" do
    table = {}

    expect([answer(table, :a), answer(table, :a)]).to eq(%i[a_value a_value])
    expect(computed).to eq(a: 1)
    expect(table).to eq(a: :a_value) # no read-set table until a recording stores
  end

  it "files the miss's edges into a window opened around a later hit" do
    table = {}
    window = nil
    fresh = nil
    recorder.record_for("/app/reader.rb") do
      answer(table, :a)
      _, window = recorder.capture { answer(table, :a) }
      _, fresh = recorder.capture { answer({}, :a) }
    end

    expect(edges(window)).to eq([[["/app/a.rb", "Dep#a"]], ["method:a"]])
    expect(edges(window)).to eq(edges(fresh))
    expect(computed).to eq(a: 2) # the hit computed nothing; `fresh` is the recompute it is compared with
  end

  it "files the miss's edges for another consumer that hits the entry" do
    table = {}
    recorder.record_for("/app/first.rb") { answer(table, :a) }
    second = recorder.record_for("/app/second.rb") { answer(table, :a) }

    expect(second.symbol_sources).to eq("/app/a.rb" => Set["Dep#a"])
    expect(second.missing).to eq(Set["method:a"])
    expect(computed).to eq(a: 1)
  end

  it "drops a read of the hitting consumer's own file, and keeps it in the window" do
    table = {}
    window = nil
    recorder.record_for("/app/first.rb") { answer(table, :a) }
    own = recorder.record_for("/app/a.rb") { _, window = recorder.capture { answer(table, :a) } }

    expect(own.sources).to be_empty
    expect(window.reads.to_a).to eq([["/app/a.rb", "Dep#a"]])
  end

  it "computes an entry stored with nothing recording again under a recording, once" do
    table = {}
    answer(table, :a)
    record = recorder.record_for("/app/reader.rb") { [answer(table, :a), answer(table, :a)] }

    expect(record.symbol_sources).to eq("/app/a.rb" => Set["Dep#a"])
    expect(computed).to eq(a: 2)
  end

  it "serves an entry a recording stored to a caller that records nothing" do
    table = {}
    recorder.record_for("/app/reader.rb") { answer(table, :a) }

    expect(answer(table, :a)).to eq(:a_value)
    expect(computed).to eq(a: 1)
  end

  it "carries the edges of a cache its computation hit" do
    inner = {}
    outer = {}
    nested = lambda do
      described_class.fetch(outer, :o, "carrying spec") do
        computed[:o] += 1
        answer(inner, :a)
      end
    end
    recorder.record_for("/app/first.rb") do
      answer(inner, :a)
      nested.call # computed around a hit of `inner`
    end
    second = recorder.record_for("/app/second.rb") { nested.call }

    expect(second.symbol_sources).to eq("/app/a.rb" => Set["Dep#a"])
    expect(computed).to eq(a: 1, o: 1)
  end

  # `forget` drops the read set too: an entry stored again with nothing recording would otherwise be served to a
  # recording caller with the read set of the computation that was forgotten.
  it "computes a forgotten entry again, and drops its read set with it" do
    table = {}
    recorder.record_for("/app/first.rb") { answer(table, :a) }
    described_class.forget(table, :a)
    answer(table, :a)
    second = recorder.record_for("/app/second.rb") { answer(table, :a) }

    expect(second.symbol_sources).to eq("/app/a.rb" => Set["Dep#a"])
    expect(computed).to eq(a: 3)
  end

  it "keeps the read sets of an identity-keyed table by identity" do
    table = {}.compare_by_identity
    key = +"k"
    recorder.record_for("/app/reader.rb") { described_class.fetch(table, key, "carrying spec") { :value } }

    expect(table[described_class::READ_SETS]).to be_compare_by_identity
    expect(table[described_class::READ_SETS].key?(+"k")).to be(false)
  end

  it "stores nothing, and closes its window, when the computation raises" do
    table = {}
    depth = nil
    recorder.record_for("/app/reader.rb") do
      expect { described_class.fetch(table, :a, "carrying spec") { raise ArgumentError } }.to raise_error(ArgumentError)
      _, outer = recorder.capture { recorder.read_site("/app/x.rb:1") }
      depth = outer.reads.size
    end

    expect(table.key?(:a)).to be(false)
    expect(depth).to eq(1)
  end

  # An accumulator is a fiber's: a computation on a fiber that installed none is watched by nothing, whatever
  # the thread's other fibers record, so its entry gets no read set, and an empty one would say it filed nothing.
  it "answers no read set for a computation on a fiber that records nothing" do
    inside = nil
    outside = nil
    recorder.record_for("/app/reader.rb") do
      inside = Enumerator.new { |yielder| yielder << recorder.carry { :value } }.next
      outside = recorder.carry { :value }
    end

    expect(inside).to eq([:value, nil])
    expect(outside).to eq([:value, recorder::EMPTY_READ_SET])
    expect(outside.last).to equal(recorder::EMPTY_READ_SET)
  end

  describe ".hit? and .keep" do
    it "answer a hit only for an entry that may be served, and keep what a recording computed with its read set" do
      table = {}
      described_class.keep(table, :plain) { :value }
      window = nil
      recorder.record_for("/app/reader.rb") do
        expect(described_class.hit?(table, :plain)).to be(false) # stored with nothing recording
        expect(described_class.hit?(table, :absent)).to be(false)
        described_class.keep(table, :plain) do
          recorder.read_site("/app/dep.rb:1")
          :value
        end
        _, window = recorder.capture { expect(described_class.hit?(table, :plain)).to be(true) }
      end

      expect(table[:plain]).to eq(:value)
      expect(window.reads.to_a).to eq([["/app/dep.rb", nil]])
    end
  end

  # I6 "for every hit order": a program of consumers, capture windows, withheld windows and asks, generated per
  # seed, runs once through carrying caches and once with every answer computed. Each consumer's record and each
  # window's read set must agree, in filing order. Cache `n`'s computation files its own edge and asks the caches
  # in `children[n]`, so an entry is computed around hits and misses of others in every order the programs reach.
  describe "every hit order" do
    let(:children) { { 0 => [1, 2], 1 => [3], 2 => [3, 4], 3 => [], 4 => [3], 5 => [0, 4] } }
    let(:paths) { (0..5).map { |n| "/app/dep#{n}.rb" } }

    def program(random, depth = 0)
      Array.new(random.rand(2..5)) do
        kind = depth < 3 ? random.rand(6) : 5
        case kind
        when 0 then [:window, program(random, depth + 1)]
        when 1 then [:withhold, random.rand(2).zero?, program(random, depth + 1)]
        when 2 then [:consumer, (paths + ["/app/reader.rb"]).sample(random: random), program(random, depth + 1)]
        else [:ask, random.rand(6)]
        end
      end
    end

    def ask(tables, node)
      compute = lambda do
        recorder.read_site("#{paths[node]}:1", "Dep##{node}")
        recorder.read_name(:method, "m#{node}")
        children.fetch(node).each { |child| ask(tables, child) }
        node
      end
      tables ? described_class.fetch(tables[node], node, "carrying spec", &compute) : compute.call
    end

    def run(steps, tables, log)
      steps.each do |kind, *rest|
        case kind
        when :ask then ask(tables, rest[0])
        when :window then log << [:window, edges(recorder.capture { run(rest[0], tables, log) }.last)]
        when :consumer then log << [:consumer, rest[0], recorded(recorder.record_for(rest[0]) do
          run(rest[1], tables, log)
        end)]
        when :withhold
          withheld = recorder.withhold { run(rest[1], tables, log) }.last
          recorder.replay(withheld) if rest[0]
        end
      end
    end

    def recorded(record)
      [record.sources.to_a, record.symbol_sources.map { |path, symbols| [path, symbols.to_a] },
       record.missing.to_a]
    end

    def outcome(steps, carrying:)
      log = []
      tables = Hash.new { |hash, node| hash[node] = {} } if carrying
      # Asked once with nothing recording first, in half the programs' terms: an entry with no read set.
      run(steps, tables, log)
      log
    end

    it "records what computing every answer records, for each consumer and each window" do
      200.times do |seed|
        random = Random.new(seed)
        steps = [[:ask, random.rand(6)]] + [[:consumer, "/app/reader.rb", program(random)]] + program(random)
        carried = outcome(steps, carrying: true)
        bare = outcome(steps, carrying: false)

        expect(carried).to eq(bare), "seed #{seed}: #{steps.inspect}"
      end
    end
  end

  # The gate that finds a cache that does not carry: with the memo audit on, a hit under a recording recomputes
  # with its reads withheld and compares them with what the hit left behind.
  describe "the carry audit (MemoAudit.check under a recording)" do
    around do |example|
      Rigor::MemoAudit.enable!
      example.run
    ensure
      Rigor::MemoAudit.drain
      Rigor::MemoAudit.disable!
    end

    def plain_memo(table, key)
      compute = lambda do
        recorder.read_site("/app/#{key}.rb:1", "Dep##{key}")
        :value
      end
      return Rigor::MemoAudit.check("plain spec memo", table[key], key, &compute) if table.key?(key)

      table[key] = compute.call
    end

    it "reports a hit that leaves a window without an edge its computation files" do
      table = {}
      recorder.record_for("/app/reader.rb") do
        plain_memo(table, :a)
        recorder.capture { plain_memo(table, :a) }
      end

      mismatches = Rigor::MemoAudit.drain
      expect(mismatches.map(&:class)).to eq([Rigor::MemoAudit::CarryMismatch])
      expect(mismatches.first.message).to include("plain spec memo", "/app/a.rb", "ADR-134 I6")
    end

    it "reports a hit that leaves a window without a name-keyed entry its computation files" do
      table = {}
      named = lambda do
        compute = -> { recorder.read_missing(:method, :a) }
        next Rigor::MemoAudit.check("plain spec memo", table[:a], :a, &compute) if table.key?(:a)

        table[:a] = compute.call
      end
      recorder.record_for("/app/reader.rb") do
        named.call
        recorder.capture { named.call }
      end

      expect(Rigor::MemoAudit.drain.map(&:message)).to contain_exactly(include("method:a"))
    end

    it "reports a hit that leaves another consumer without the edge" do
      table = {}
      recorder.record_for("/app/first.rb") { plain_memo(table, :a) }
      recorder.record_for("/app/second.rb") { plain_memo(table, :a) }

      expect(Rigor::MemoAudit.drain.map(&:class)).to eq([Rigor::MemoAudit::CarryMismatch])
    end

    it "reports nothing for a hit of the same consumer with no window open, or with nothing recording" do
      table = {}
      recorder.record_for("/app/reader.rb") { 2.times { plain_memo(table, :a) } }
      plain_memo(table, :a)

      expect(Rigor::MemoAudit.drain).to be_empty
    end

    it "reports nothing for a carrying cache, in a window and for another consumer" do
      table = {}
      recorder.record_for("/app/first.rb") do
        answer(table, :a)
        recorder.capture { answer(table, :a) }
      end
      recorder.record_for("/app/second.rb") { answer(table, :a) }

      expect(Rigor::MemoAudit.drain).to be_empty
    end

    it "leaves the recomputation's own reads out of the recording" do
      table = { a: :value } # a hit whose computation would file an edge the entry never carried
      record = recorder.record_for("/app/reader.rb") { plain_memo(table, :a) }

      expect(record.sources).to be_empty
      expect(Rigor::MemoAudit.drain.size).to eq(1)
    end

    # ADR-129 WD1 — `fetch`'s miss is the key audit's: a computation that reads a Frame the key does not carry is a
    # `KeyMismatch` named by the cache's label. The yield-value Frame stands in for any.
    it "runs a fetch miss under the key audit of its label" do
      typer = Rigor::Inference::ExpressionTyper
      value = Rigor::Type::Combinator.constant_of(1)
      answer = typer.with_yield_value_type(value) do
        described_class.fetch({}, :k, "carrying spec") { typer.current_yield_value_type }
      end

      expect(answer).to eq(value)
      expect(Rigor::MemoAudit.drain.grep(Rigor::MemoAudit::KeyMismatch).map(&:message))
        .to eq(["key audit: the carrying spec miss read the Frame yield_value_type, which its key does not carry"])
    end
  end
end
