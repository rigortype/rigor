# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"

# ADR-46 slice 1 — the cross-file dependency recorder. Verifies that analysing a file records the OTHER files its
# inference read from; `Incremental.invert` builds the `dependents` index from these records and the body tier
# re-analyses only the affected closure.
RSpec.describe Rigor::Analysis::DependencyRecorder do
  def run_recording(dir)
    configuration = Rigor::Configuration.new("paths" => [dir])
    runner = Rigor::Analysis::Runner.new(
      configuration: configuration, cache_store: nil, record_dependencies: true
    )
    guarded_run(runner)
    runner
  end

  it "records the defining file as a dependency of the calling file" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "model.rb"), <<~RUBY)
        class Widget
          def price
            100
          end
        end
      RUBY
      File.write(File.join(dir, "caller.rb"), "Widget.new.price\n")

      runner = run_recording(dir)
      record = runner.file_dependencies[File.join(dir, "caller.rb")]

      expect(record).not_to be_nil
      # caller.rb's inference resolved Widget#price through to its body in model.rb, so model.rb is a recorded
      # dependency.
      expect(record.sources).to include(File.join(dir, "model.rb"))
      # A file does not depend on itself.
      expect(record.sources).not_to include(File.join(dir, "caller.rb"))
    end
  end

  it "records the superclass-defining file as a dependency (ADR-46 slice 1)" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "base.rb"), <<~RUBY)
        class Base
          def greet
            "hi"
          end
        end
      RUBY
      File.write(File.join(dir, "child.rb"), <<~RUBY)
        class Child < Base
          def call_greet
            greet
          end
        end
      RUBY

      runner = run_recording(dir)
      record = runner.file_dependencies[File.join(dir, "child.rb")]

      # Resolving Child's `greet` walks the superclass chain through `superclass_of(Child)` and reads Base#greet's body
      # — both edges attribute to base.rb.
      expect(record.sources).to include(File.join(dir, "base.rb"))
    end
  end

  it "records a mixed-in module's file as a dependency (ADR-46 slice 1)" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "mixin.rb"), <<~RUBY)
        module Greeter
          def greet
            "hi"
          end
        end
      RUBY
      File.write(File.join(dir, "host.rb"), <<~RUBY)
        class Host
          include Greeter
          def call_greet
            greet
          end
        end
      RUBY

      runner = run_recording(dir)
      record = runner.file_dependencies[File.join(dir, "host.rb")]

      # Resolving `greet` against the include chain reads `includes_of(Host)` and Greeter#greet's body — both attribute
      # to mixin.rb.
      expect(record.sources).to include(File.join(dir, "mixin.rb"))
    end
  end

  it "records every reopening file of a class whose ancestry is read (ADR-46 slice 1)" do
    Dir.mktmpdir do |dir|
      # `Account` is declared empty in one file and reopened with its superclass in another. A consumer that resolves an
      # inherited method depends on BOTH files — removing the superclass in the reopening must re-check the consumer, so
      # `superclass_of(Account)` records the full declaring-file set, not just the first declaration.
      File.write(File.join(dir, "account_decl.rb"), "class Account\nend\n")
      File.write(File.join(dir, "account_super.rb"), <<~RUBY)
        class Base
          def role
            "member"
          end
        end
        class Account < Base
        end
      RUBY
      File.write(File.join(dir, "consumer.rb"), <<~RUBY)
        class Account
          def whoami
            role
          end
        end
      RUBY

      runner = run_recording(dir)
      record = runner.file_dependencies[File.join(dir, "consumer.rb")]

      # The reopening that carries the superclass edge is a recorded source.
      expect(record.sources).to include(File.join(dir, "account_super.rb"))
      # And the empty earlier declaration, surfaced by the class-source set.
      expect(record.sources).to include(File.join(dir, "account_decl.rb"))
    end
  end

  it "inverts recorded sources into a dependents index (ADR-46 §2)" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "model.rb"), <<~RUBY)
        class Widget
          def price
            100
          end
        end
      RUBY
      File.write(File.join(dir, "caller.rb"), "Widget.new.price\n")

      runner = run_recording(dir)
      dependents = runner.file_dependents

      # An edit to model.rb must re-check caller.rb (it read Widget#price's body from there), so caller.rb is a
      # dependent of model.rb.
      expect(dependents[File.join(dir, "model.rb")]).to include(File.join(dir, "caller.rb"))
      # A file no one reads from has no dependents entry (nil, not a mutable default — the frozen index dropped its
      # default proc).
      expect(dependents[File.join(dir, "caller.rb")]).to be_nil
    end
  end

  it "records a negative edge for an unresolved cross-class method call" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "model.rb"), "class Widget\nend\n")
      File.write(File.join(dir, "caller.rb"), "Widget.new.price\n")

      runner = run_recording(dir)
      record = runner.file_dependencies[File.join(dir, "caller.rb")]

      expect(record.missing).to include("method:Widget#price")
    end
  end

  # ADR-46 slice 4 — symbol-granularity tracking.
  it "records method-call deps in symbol_sources (not ancestry_sources)" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "model.rb"), <<~RUBY)
        class Widget
          def price
            100
          end
        end
      RUBY
      File.write(File.join(dir, "caller.rb"), "Widget.new.price\n")

      runner = run_recording(dir)
      record = runner.file_dependencies[File.join(dir, "caller.rb")]

      model = File.join(dir, "model.rb")
      expect(record.symbol_sources[model]).to include("Widget#price")
      expect(record.ancestry_sources).not_to include(model)
    end
  end

  it "records superclass-of reads in ancestry_sources (file-level)" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "base.rb"), <<~RUBY)
        class Base
          def greet
            "hi"
          end
        end
      RUBY
      File.write(File.join(dir, "child.rb"), <<~RUBY)
        class Child < Base
          def call_greet
            greet
          end
        end
      RUBY

      runner = run_recording(dir)
      record = runner.file_dependencies[File.join(dir, "child.rb")]

      base = File.join(dir, "base.rb")
      # The superclass ancestry read is file-level; the method body read is symbol-level.
      expect(record.ancestry_sources).to include(base)
      expect(record.symbol_sources[base]).to include("Base#greet")
    end
  end

  it "records runner#symbol_fingerprints keyed by path and symbol" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "model.rb"), <<~RUBY)
        class Widget
          def price
            100
          end
        end
      RUBY
      File.write(File.join(dir, "caller.rb"), "Widget.new.price\n")

      runner = run_recording(dir)
      fps = runner.symbol_fingerprints

      model = File.join(dir, "model.rb")
      expect(fps[model]).to be_a(Hash)
      expect(fps[model].keys).to include("Widget#price")
      expect(fps[model]["Widget#price"]).to be_a(String).and have_attributes(length: 64)
    end
  end

  # ADR-57 / ADR-84 return-memo recording-soundness pin — the recorder must capture a callee's TRANSITIVE
  # (deep) reads for EVERY consumer, not just the shallow consumer→callee edge. `infer_user_method_return`
  # records the deep edge only as a side effect of evaluating the callee body, and the return memo serves
  # prior results without re-running it. Since ADR-84 WD2 made the bucket run-scoped, c2.rb's infer of
  # `Mid#relay` HITS the entry c1.rb's analysis stored, and soundness rests on cache-and-replay: the entry
  # carries the read-set captured during c1.rb's body walk, and the hit replays it into c2.rb's accumulator
  # — so deep.rb (which `relay`'s body reads through `Deep.new.leaf`) is recorded for both consumers. If a
  # cross-file hit ever stops replaying, this example breaks — c2.rb would inherit c1.rb's computed return
  # and never see deep.rb.
  it "records a callee's transitive deep-read file for every consumer under recording" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "deep.rb"), "class Deep\n  def leaf\n    1\n  end\nend\n")
      File.write(File.join(dir, "mid.rb"), <<~RUBY)
        class Mid
          def relay
            Deep.new.leaf
          end
        end
      RUBY
      File.write(File.join(dir, "c1.rb"), "Mid.new.relay\n")
      File.write(File.join(dir, "c2.rb"), "Mid.new.relay\n")

      runner = run_recording(dir)

      deep = File.join(dir, "deep.rb")
      %w[c1.rb c2.rb].each do |consumer|
        record = runner.file_dependencies[File.join(dir, consumer)]
        # The consumer transitively reads Deep#leaf through Mid#relay's body — deep.rb is a recorded source
        # even for the second consumer, whose Mid#relay return the memo could otherwise serve from a hit.
        expect(record.sources).to include(deep), "#{consumer} should depend on deep.rb (transitive deep edge)"
      end
      # And it inverts: an edit to deep.rb must re-check both consumers.
      expect(runner.file_dependents[deep]).to include(File.join(dir, "c1.rb"), File.join(dir, "c2.rb"))
    end
  end

  it "records nothing when dependency recording is off (the default)" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "model.rb"), "class Widget\n  def price\n    1\n  end\nend\n")
      File.write(File.join(dir, "caller.rb"), "Widget.new.price\n")

      configuration = Rigor::Configuration.new("paths" => [dir])
      runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil)
      guarded_run(runner)

      expect(runner.file_dependencies).to be_empty
    end
  end

  # ADR-84 WD2 — the observe-and-forward capture / replay seam the return memo's cache-and-replay uses.
  describe ".capture / .replay" do
    let(:recorder) { described_class }

    it "captures reads without disturbing the active consumer's record (observe-and-forward)" do
      read_set = nil
      record = recorder.record_for("/app/consumer.rb") do
        recorder.read_site("/app/other.rb:3", "Other#used_before")
        _, read_set = recorder.capture do
          recorder.read_site("/app/dep.rb:10", "Dep#leaf")
          recorder.read_missing(:method, "Ghost#gone")
          :computed
        end
        recorder.read_site("/app/late.rb:1", "Late#after")
      end

      # Forwarding: everything (before / during / after the window) landed on the consumer's record.
      expect(record.sources).to include("/app/other.rb", "/app/dep.rb", "/app/late.rb")
      expect(record.missing).to include("method:Ghost#gone")
      # Observing: the capture holds exactly the window's events.
      expect(read_set.reads).to eq(Set[["/app/dep.rb", "Dep#leaf"]])
      expect(read_set.missing).to eq(Set["method:Ghost#gone"])
    end

    it "captures the capturing consumer's own self-reads (they are cross-file for a replay target)" do
      read_set = nil
      record = recorder.record_for("/app/mid.rb") do
        _, read_set = recorder.capture do
          recorder.read_site("/app/mid.rb:5", "Mid#sibling")
        end
      end

      # The self-read is filtered from mid.rb's own record, per read_site's contract...
      expect(record.sources).not_to include("/app/mid.rb")
      # ...but the capture keeps it: replayed under another consumer it is a genuine cross-file edge.
      expect(read_set.reads).to eq(Set[["/app/mid.rb", "Mid#sibling"]])
    end

    it "replays a read-set into another consumer with the self-read filter re-applied" do
      read_set = nil
      recorder.record_for("/app/mid.rb") do
        _, read_set = recorder.capture do
          recorder.read_site("/app/mid.rb:5", "Mid#sibling")
          recorder.read_site("/app/deep.rb:2", "Deep#leaf")
          recorder.read_site("/app/other.rb:8")
          recorder.read_missing(:class, "Ghost")
        end
      end

      record = recorder.record_for("/app/consumer.rb") { recorder.replay(read_set) }
      expect(record.sources).to contain_exactly("/app/mid.rb", "/app/deep.rb", "/app/other.rb")
      expect(record.symbol_sources["/app/deep.rb"]).to include("Deep#leaf")
      expect(record.symbol_sources["/app/mid.rb"]).to include("Mid#sibling")
      expect(record.ancestry_sources).to include("/app/other.rb")
      expect(record.missing).to include("class:Ghost")

      # Replaying into the read-set's ORIGIN consumer re-applies the self-read filter.
      own = recorder.record_for("/app/mid.rb") { recorder.replay(read_set) }
      expect(own.sources).to contain_exactly("/app/deep.rb", "/app/other.rb")
    end

    it "keeps nested captures transitive: the outer window sees inner events and replayed sets" do
      inner_set = nil
      outer_set = nil
      recorder.record_for("/app/consumer.rb") do
        _, outer_set = recorder.capture do
          _, inner_set = recorder.capture do
            recorder.read_site("/app/deep.rb:2", "Deep#leaf")
          end
          # A memo hit inside the outer window replays a stored set — the outer capture must absorb it,
          # or the outer entry's read-set would drop the nested callee's edges.
          recorder.replay(recorder::ReadSet.new(reads: Set[["/app/stored.rb", "Stored#edge"]].freeze,
                                                missing: Set["method:Stored#missing"].freeze))
        end
      end

      expect(inner_set.reads).to eq(Set[["/app/deep.rb", "Deep#leaf"]])
      expect(outer_set.reads).to include(["/app/deep.rb", "Deep#leaf"], ["/app/stored.rb", "Stored#edge"])
      expect(outer_set.missing).to include("method:Stored#missing")
    end

    it "keeps each window's insertion order when an inner window re-reads what the outer one holds" do
      inner_set = nil
      outer_set = nil
      recorder.record_for("/app/consumer.rb") do
        _, outer_set = recorder.capture do
          recorder.read_site("/app/a.rb:1", "A#a")
          _, inner_set = recorder.capture do
            recorder.read_site("/app/b.rb:1", "B#b")
            recorder.read_site("/app/a.rb:9", "A#a")
            recorder.read_missing(:method, "Ghost#gone")
          end
          recorder.read_site("/app/d.rb:1")
        end
      end

      expect(inner_set.reads.to_a).to eq([["/app/b.rb", "B#b"], ["/app/a.rb", "A#a"]])
      expect(outer_set.reads.to_a).to eq([["/app/a.rb", "A#a"], ["/app/b.rb", "B#b"], ["/app/d.rb", nil]])
      expect(outer_set.missing.to_a).to eq(["method:Ghost#gone"])
    end

    it "fills a window opened after the same read set was already replayed into an outer one" do
      stored = recorder::ReadSet.new(reads: Set[["/app/stored.rb", "Stored#edge"], ["/app/base.rb", nil]].freeze,
                                     missing: Set["method:Stored#missing"].freeze)
      inner_set = nil
      outer_set = nil
      record = recorder.record_for("/app/consumer.rb") do
        _, outer_set = recorder.capture do
          recorder.replay(stored)
          _, inner_set = recorder.capture { recorder.replay(stored) }
          recorder.replay(stored)
        end
      end

      [inner_set, outer_set].each do |set|
        expect(set.reads).to eq(stored.reads)
        expect(set.missing).to eq(stored.missing)
      end
      once = recorder.record_for("/app/consumer.rb") { recorder.replay(stored) }
      expect(record).to eq(once)
    end

    it "finishes a replay that raised part-way when the same read set is replayed again" do
      stored = recorder::ReadSet.new(reads: Set[["/app/one.rb", "One#a"], ["/app/two.rb", "Two#b"]].freeze,
                                     missing: Set.new.freeze)
      calls = 0
      %i[accumulate_read tee_read].each do |name|
        allow(recorder).to receive(name).and_wrap_original do |original, *args|
          calls += 1
          raise "interrupted" if calls == 2

          original.call(*args)
        end
      end
      # The window's tee raises on its second pair...
      window = nil
      recorder.record_for("/app/consumer.rb") do
        _, window = recorder.capture do
          expect { recorder.replay(stored) }.to raise_error("interrupted")
          recorder.replay(stored)
        end
      end
      # ...and, in a fresh consumer with no window open, the accumulator's pass does.
      calls = 0
      record = recorder.record_for("/app/consumer.rb") do
        expect { recorder.replay(stored) }.to raise_error("interrupted")
        recorder.replay(stored)
      end

      expect(window.reads).to eq(stored.reads)
      expect(record.sources).to contain_exactly("/app/one.rb", "/app/two.rb")
    end

    it "closes a window that saw nothing into the shared empty read set" do
      empty = nil
      withheld = nil
      recorder.record_for("/app/consumer.rb") do
        _, empty = recorder.capture { :nothing }
        _, withheld = recorder.withhold { :nothing }
      end

      expect(empty).to be(recorder::EMPTY_READ_SET)
      expect(withheld).to be(recorder::EMPTY_READ_SET)
      expect(Ractor.shareable?(empty)).to be(true)
    end

    it "replays a window that saw another consumer's reads into the consumer outside it" do
      window = nil
      record = recorder.record_for("/app/outer.rb") do
        _, window = recorder.capture do
          recorder.record_for("/app/inner.rb") { recorder.read_site("/app/dep.rb:1", "Dep#x") }
        end
        recorder.replay(window)
      end

      expect(window.reads).to eq(Set[["/app/dep.rb", "Dep#x"]])
      expect(record.symbol_sources["/app/dep.rb"]).to contain_exactly("Dep#x")
    end

    it "replays into a withheld window a read set the consumer already holds" do
      stored = recorder::ReadSet.new(reads: Set[["/app/stored.rb", "Stored#edge"]].freeze,
                                     missing: Set["class:Ghost"].freeze)
      withheld = nil
      recorder.record_for("/app/consumer.rb") do
        recorder.capture do
          recorder.replay(stored)
          _, withheld = recorder.withhold { recorder.replay(stored) }
        end
      end

      expect(withheld.reads).to eq(stored.reads)
      expect(withheld.missing).to eq(stored.missing)
    end
  end

  # #1590 — a resolution chain's filing is skipped only where every target the filing would reach already holds it.
  # ADR-134 WD6 / I9 (#3200) — a plugin boundary row is an input of what a window computed, as an edge is: the
  # window's read set carries it, and a replay hands it to the consumer the set is served to.
  describe "plugin boundary rows in a capture window" do
    let(:recorder) { described_class }
    let(:tmpdir) { Dir.mktmpdir("rigor-recorder-boundary-spec-") }
    let(:boundary) do
      Rigor::Plugin::IoBoundary.new(policy: Rigor::Plugin::TrustPolicy.new(allowed_read_roots: [tmpdir]),
                                    plugin_id: "demo")
    end

    after { FileUtils.rm_rf(tmpdir) }

    def data(name)
      File.join(tmpdir, name).tap { |path| File.write(path, name) }
    end

    def names(rows) = rows.map { |row| File.basename(row.path) }

    # Two probes of one path record equal presence rows; a content row carries its recording instant.
    it "closes every window open around a read into a read set carrying its row once" do
      inner_set = nil
      outer_set = nil
      sink = []
      Rigor::Plugin::IoBoundary.attributing(sink) do
        recorder.record_for("/app/first.rb") do
          _, outer_set = recorder.capture do
            _, inner_set = recorder.capture { boundary.read_file(data("inner.txt")) }
            2.times { boundary.file?(data("outer.txt")) }
          end
        end
      end

      expect(names(inner_set.boundary)).to eq(%w[inner.txt])
      expect(names(outer_set.boundary)).to eq(%w[inner.txt outer.txt])
      expect(outer_set.boundary).to eq(sink.uniq)
      expect(outer_set.boundary).to be_frozen
      expect(inner_set.reads).to be_empty
      expect(inner_set).not_to be(recorder::EMPTY_READ_SET)
    end

    it "files the row with no sink installed, and keeps a set without one equal to an edge-only set" do
      set = nil
      recorder.record_for("/app/first.rb") { _, set = recorder.capture { boundary.read_file(data("read.txt")) } }

      expect(names(set.boundary)).to eq(%w[read.txt])
      expect(recorder::ReadSet.new(reads: Set[], missing: Set[]).boundary).to be(recorder::EMPTY_BOUNDARY)
    end

    # The rows held after a hit are the rows a recompute would hold (I9).
    it "hands a replayed set's rows to the sink of the consumer it serves, once per sink" do
      stored = nil
      first = []
      Rigor::Plugin::IoBoundary.attributing(first) do
        recorder.record_for("/app/first.rb") do
          _, stored = recorder.capture { boundary.read_file(data("read.txt")) }
        end
      end
      second = []
      Rigor::Plugin::IoBoundary.attributing(second) do
        recorder.record_for("/app/second.rb") { 3.times { recorder.replay(stored) } }
      end
      third = []
      Rigor::Plugin::IoBoundary.attributing(third) { recorder.record_for("/app/third.rb") { recorder.replay(stored) } }

      expect(second).to eq(first)
      expect(third).to eq(first)
    end

    # The accumulator's marks are per sink: a sink is not installed for an accumulator's extent.
    it "hands the rows over to a sink installed after the consumer's accumulator took the set" do
      stored = nil
      recorder.record_for("/app/first.rb") { _, stored = recorder.capture { boundary.read_file(data("read.txt")) } }
      early = []
      late = []
      Rigor::Plugin::IoBoundary.attributing(early) do
        recorder.record_for("/app/second.rb") do
          recorder.replay(stored)
          Rigor::Plugin::IoBoundary.attributing(late) { recorder.replay(stored) }
        end
      end

      expect(early).to eq(stored.boundary)
      expect(late).to eq(stored.boundary)
    end

    # The sink is a thread's and an accumulator a fiber's: a hit on a fiber that records nothing still serves the
    # consumer whose sink is installed. The same holds for a sink installed with no `record_for`.
    it "hands a replayed set's rows to the sink from a fiber that installed no accumulator" do
      stored = nil
      recorder.record_for("/app/first.rb") { _, stored = recorder.capture { boundary.read_file(data("read.txt")) } }
      inside_fiber = []
      Rigor::Plugin::IoBoundary.attributing(inside_fiber) do
        recorder.record_for("/app/second.rb") { Enumerator.new { |y| y << recorder.replay(stored) }.next }
      end
      unrecorded = []
      Rigor::Plugin::IoBoundary.attributing(unrecorded) { recorder.replay(stored) }

      expect(inside_fiber).to eq(stored.boundary)
      expect(unrecorded).to eq(stored.boundary)
    end

    it "files a replayed set's rows into every window open around the replay" do
      stored = nil
      recorder.record_for("/app/first.rb") { _, stored = recorder.capture { boundary.read_file(data("read.txt")) } }
      inner_set = nil
      outer_set = nil
      recorder.record_for("/app/second.rb") do
        _, outer_set = recorder.capture do
          _, inner_set = recorder.capture { recorder.replay(stored) }
        end
      end

      expect(inner_set.boundary).to eq(stored.boundary)
      expect(outer_set.boundary).to eq(stored.boundary)
    end

    it "does not withhold a plugin read from the windows around a withheld one" do
      outer_set = nil
      withheld = nil
      recorder.record_for("/app/first.rb") do
        _, outer_set = recorder.capture do
          _, withheld = recorder.withhold do
            recorder.read_site("/app/dep.rb:1", "Dep#x")
            boundary.read_file(data("read.txt"))
          end
        end
      end

      expect(names(outer_set.boundary)).to eq(%w[read.txt])
      expect(outer_set.reads).to be_empty # the control: the edge is withheld
      expect(names(withheld.boundary)).to eq(%w[read.txt])
    end

    # ADR-134 WD5 — a carrying cache keeps an answer whose window saw a boundary row, with the row, and a hit
    # hands the row to the window open around it. (`RbsDispatch`'s recording-mode memos kept only an answer whose
    # window stayed empty, and computed any other again.)
    it "stores an answer whose window saw a boundary row in a carrying cache, and files the row again on a hit" do
      cache = Rigor::Analysis::CarryingCache
      memo = {}
      computed = 0
      read = lambda do
        cache.fetch(memo, :read, "boundary spec") { (computed += 1) && boundary.read_file(data("read.txt")) }
      end
      window = nil
      recorder.record_for("/app/first.rb") { read.call }
      recorder.record_for("/app/second.rb") { _, window = recorder.capture { read.call } }

      expect(computed).to eq(1)
      expect(memo.except(cache::READ_SETS).keys).to eq([:read])
      expect(names(window.boundary)).to eq(%w[read.txt])
    end

    it "files a read made inside an Enumerator into the windows of the fiber that installed the sink" do
      set = nil
      Rigor::Plugin::IoBoundary.attributing([]) do
        recorder.record_for("/app/first.rb") do
          _, set = recorder.capture { Enumerator.new { |y| y << boundary.read_file(data("read.txt")) }.next }
        end
      end

      expect(names(set.boundary)).to eq(%w[read.txt])
    end
  end

  describe ".file_chain_once" do
    let(:recorder) { described_class }
    let(:chain) { Object.new }
    let(:discovery) { Object.new }

    def filing(chain, start, discovery, calls)
      recorder.file_chain_once(chain, start, discovery) do
        calls << start
        recorder.read_site("/app/chain.rb:1")
      end
    end

    it "files a chain from one start once per consumer, and again from another start, chain or index" do
      calls = []
      record = recorder.record_for("/app/consumer.rb") do
        2.times { filing(chain, 2, discovery, calls) }
        filing(chain, nil, discovery, calls)
        filing(chain, nil, discovery, calls)
        filing(Object.new, 2, discovery, calls)
        filing(chain, 2, Object.new, calls)
      end

      expect(calls).to eq([2, nil, 2, 2])
      expect(record.sources).to eq(Set["/app/chain.rb"])
    end

    it "files it again for the next consumer" do
      calls = []
      2.times { recorder.record_for("/app/consumer.rb") { filing(chain, 0, discovery, calls) } }

      expect(calls).to eq([0, 0])
    end

    it "files it again into a capture opened after the consumer filed it, so the read set carries it" do
      calls = []
      read_set = nil
      recorder.record_for("/app/consumer.rb") do
        filing(chain, 0, discovery, calls)
        _, read_set = recorder.capture do
          filing(chain, 0, discovery, calls)
          recorder.capture { filing(chain, 0, discovery, calls) }
        end
        filing(chain, 0, discovery, calls)
      end

      expect(calls).to eq([0, 0, 0])
      expect(read_set.reads).to eq(Set[["/app/chain.rb", nil]])
    end

    it "files it again under withhold, whose read set the caller may replay or drop" do
      calls = []
      withheld = nil
      recorder.record_for("/app/consumer.rb") do
        filing(chain, 0, discovery, calls)
        _, withheld = recorder.withhold { filing(chain, 0, discovery, calls) }
      end

      expect(calls).to eq([0, 0])
      expect(withheld.reads).to eq(Set[["/app/chain.rb", nil]])
    end

    it "does not run the filing when nothing on this thread is recording" do
      calls = []
      recorder.file_chain_once(chain, 0, discovery) { calls << 0 }

      expect(calls).to be_empty
    end
  end

  describe ".read_site" do
    it "reads the path up to the site's first colon" do
      record = described_class.record_for("/app/consumer.rb") do
        described_class.read_site("/app/lined.rb:3:7")
        described_class.read_site("/app/unlined.rb")
        described_class.read_site("")
      end

      expect(record.sources.to_a).to eq(["/app/lined.rb", "/app/unlined.rb"])
    end
  end

  describe ".read_last_segment" do
    it "keys the edge on the segment `split(\"::\").last` answers" do
      names = ["Foo", "::Foo", "A::B::C", "::A::B", "A:B", "A::B:C", "", "::", "A::", "A:::B", "::::A",
               "Ünï::Näme", "Ünï"]
      names.each do |name|
        segment = name.delete_prefix("::").split("::").last
        record = described_class.record_for("/app/consumer.rb") { described_class.read_last_segment(:class, name) }
        expect(record.missing.to_a).to eq(segment ? ["class:#{segment}"] : []), name.inspect
      end
    end
  end
end
