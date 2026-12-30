# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

# ADR-134 I6 — the carry audit over a project that reaches a hit of every carrying cache under an ADR-46 recording:
# each hit is recomputed with its dependency reads withheld, and a read the consumer's accumulator or the window
# open around the hit lacks is a `MemoAudit::CarryMismatch`, reported as an internal analyzer error. A cache that
# stops carrying fails here, by its label.
#
# `a_caller.rb` asks each question at its top level, where no window is open, and then through a `Util` method,
# whose return the run-wide memo computes in a capture window: the second ask is a hit inside the window. The
# readers take the files in path order, so `b_caller.rb` is served the entries `a_caller.rb` computed.
RSpec.describe "MemoAudit's carry audit over the carrying caches", type: :runner do
  around do |example|
    Rigor::MemoAudit.enable!
    Dir.mktmpdir("rigor-carry-audit-") { |raw| Dir.chdir(File.realpath(raw)) { example.run } }
  ensure
    Rigor::MemoAudit.drain
    Rigor::MemoAudit.disable!
  end

  let(:project) do
    {
      "lib/base.rb" => <<~RUBY,
        class Root; end
        class Base < Root
          def fail_with(m) = raise(m)
          def self.build = new
          def each_item = yield(1)
        end
      RUBY
      "lib/media.rb" => "class Media < Base\nend\n",
      "lib/ubase.rb" => "class UBase\n  def helper(v) = v\nend\n",
      "lib/tops.rb" => "def top_helper = 1\n",
      "lib/bag.rb" => "class Bag < Hash\nend\n\nclass Box\n  include Comparable\n\n  def <=>(other) = 0\nend\n",
      # `Other#flag` makes `Shape#flag` a method the override gate asks about; `Coll#each_with_object` is
      # answered through `Enumerable`.
      "lib/shape.rb" => "class Shape\n  def flag = false\n\n  def desc = flag\n\n  def desc2 = flag\nend\n",
      "lib/other.rb" => <<~RUBY,
        class Other
          def flag = true
        end

        class Coll
          include Enumerable

          def each
            yield 1
          end
        end
      RUBY
      # `outer` and `outermost` reach `top`'s void-tail summary from two windows.
      "lib/voidy.rb" => <<~RUBY,
        class Voidy
          def leaf; end

          def mid
            leaf
          end

          def top
            mid
          end

          def outer
            top
          end

          def outermost
            outer
          end
        end
      RUBY
      "sig/voidy.rbs" => "class Voidy\n  def leaf: () -> void\nend\n",
      # A declared class asks its RBS definition where an iterator comes from.
      "sig/coll.rbs" => <<~RBS,
        class Coll
          include Enumerable[Integer]

          def each: () { (Integer) -> void } -> void
        end
      RBS
      # An interface parameter asks the project's source whether a String may answer `to_int`.
      "sig/pick.rbs" => <<~RBS,
        class Pick
          def on: (_ToInt) { (Integer) -> void } -> void | (String) { (String) -> void } -> void
        end
      RBS
      # `twice` and `thrice` each ask the fold grant of their own body, and both bodies resolve `sum`.
      "lib/point.rb" => <<~RUBY,
        Point = Struct.new(:x, :y) do
          def sum = x + y

          def twice = sum * 2

          def thrice = sum * 3
        end
      RUBY
      "lib/util.rb" => <<~RUBY,
        class Util < UBase
          def check(v)
            Media.new.fail_with("no") unless v
            v
          end

          def make = Media.build

          def walk
            Media.new.each_item { |x| x }
          end

          def first_helper(v) = helper(v)

          def second_helper(v) = helper(v)

          def sum = [1, 2].each { |x| x }

          def bag = [Bag.new.fetch(:k), Box.new.clamp(1, 2)]

          def voided = Voidy.new.top

          def coll = Coll.new.each_with_object([]) { |x, acc| acc << x }

          def pt = Point.new(1, 2).thrice

          def pt2 = Point.new(1, 2).twice

          def picked = Pick.new.on("a") { |x| x }

          def z1 = zork

          def z2 = zork

          def t1 = top_helper

          def t2 = top_helper
        end
      RUBY
      "lib/a_caller.rb" => <<~RUBY,
        Media.new.fail_with("warm") if ENV["Z"]
        Media.build
        Media.new.each_item { |x| x }
        [1, 2].each { |x| x }
        Bag.new.fetch(:k)
        Box.new.clamp(1, 2)
        v = Voidy.new.top
        Util.new.check([1, nil].sample).succ
        Util.new.make
        Util.new.walk
        Util.new.first_helper(1)
        Util.new.second_helper(1)
        Util.new.sum
        Util.new.bag
        Util.new.voided
        Voidy.new.outermost
        Util.new.z1
        Util.new.z2
        Util.new.t1
        Util.new.t2
        Coll.new.each_with_object([]) { |x, acc| acc << x }
        Util.new.coll
        Shape.new.desc
        Shape.new.desc2
        Point.new(1, 2).twice
        Util.new.pt
        Util.new.pt2
        Pick.new.on("a") { |x| x }
        Util.new.picked
      RUBY
      "lib/b_caller.rb" => <<~RUBY
        r = Util.new.check([1, nil].sample)
        r.succ
        Util.new.make
        Util.new.walk
        Util.new.second_helper(1)
        Util.new.sum
        Util.new.bag
        w = Voidy.new.top
        Util.new.voided
        Voidy.new.outermost
        Util.new.z2
        Util.new.t2
        Util.new.coll
        Shape.new.desc2
        Util.new.pt
        Util.new.pt2
        Pick.new.on("a") { |x| x }
        Util.new.picked
      RUBY
    }
  end

  # The carrying caches' audit labels (`docs/internal-spec/cache.md` § "Carrying caches"). The return memo has no
  # `MemoAudit.check` site; `spec/rigor/analysis/carrying_cache_incremental_spec.rb` holds it.
  let(:carrying_labels) do
    ["class graph user def", "class graph typing def", "class graph singleton def", "class graph self pure",
     "project method defines",
     "user class fallback defines name", "core stdlib ancestor dispatch", "mixin ancestor dispatch",
     "overridable method gate", "ancestry non-escaping", "void tail origin", "void tail walk",
     "source definers"]
  end

  # Memos that file their own stored edges at a hit instead of going through `CarryingCache`; the audit holds
  # them to the same rule.
  let(:hand_carried_labels) { ["recorded ancestor constant scopes", "singleton hook verdict"] }

  # Per label: the audited hits under a recording whose recomputation filed a dependency read, so the audit had
  # something to find missing.
  def audited_run
    filing = Hash.new(0)
    label = nil
    allow(Rigor::MemoAudit).to receive(:carried_recompute).and_wrap_original do |original, name, *rest, &block|
      label = name
      original.call(name, *rest, &block)
    end
    allow(Rigor::Analysis::DependencyRecorder).to receive(:lacking).and_wrap_original do |original, read_set|
      filing[label] += 1 unless read_set.nil? || read_set.equal?(Rigor::Analysis::DependencyRecorder::EMPTY_READ_SET)
      original.call(read_set)
    end
    project.each do |path, text|
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, text)
    end
    config = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge("paths" => ["lib"],
                                                                           "signature_paths" => ["sig"]))
    runner = Rigor::Analysis::Runner.new(configuration: config, cache_store: nil, record_dependencies: true)
    # The guard fails the example on a carry mismatch: the runner reports one as an internal analyzer error.
    [guarded_run(runner).diagnostics, filing]
  end

  it "audits a filing hit of every carrying cache and finds each one carried" do
    diagnostics, filing = audited_run

    expect(filing.select { |_, count| count.positive? }.keys).to include(*carrying_labels, *hand_carried_labels)
    expect(diagnostics.map(&:message).grep(/carry audit|internal analyzer error/)).to be_empty
  end

  # The void-tail walk cuts a cycle at the def it meets again. Evaluating `a`'s body asks `b`'s summary first, so
  # the walk enters `b`, `d`, `a` and is cut at `b`: `d` and `a` are computed in windows that saw the cycle only
  # from themselves to `b`, and `first.rb` and `second.rb` then ask `a` and `d`.
  context "with a tail-call cycle" do
    let(:project) do
      { "lib/cyc.rb" => "class Cyc\n  def a\n    b\n  end\n\n  def b\n    d\n  end\n\n  def d\n    a\n  end\nend\n",
        "lib/first.rb" => "x = Cyc.new.a\nputs x\n",
        "lib/second.rb" => "y = Cyc.new.d\nputs y\n" }
    end

    it "carries the whole cycle at a hit of any def on it" do
      diagnostics, filing = audited_run

      expect(filing["void tail origin"]).to be_positive
      expect(diagnostics.map(&:message).grep(/carry audit|internal analyzer error/)).to be_empty
    end
  end

  # `include Q if ...` marks `C`'s chain, so each arity read of `foo` asks whether `Q`'s closure can answer it. The
  # verdict's computation reads `Q`'s visibility slot for `foo` (`visibility:Q#foo`), which the edges the memo keeps
  # beside the verdict do not name; the second ask in `a.rb`, and `Util#go`'s inside its return-memo window, are hits.
  context "with a conditional mixin the arity read asks about" do
    let(:project) do
      { "lib/c.rb" => "class C\n  def foo(x) = x\n  include Q if ENV[\"X\"]\nend\n",
        "lib/q.rb" => "module Q\n  def bar = 1\nend\n",
        "lib/a.rb" => "C.new.foo\nC.new.foo(1, 2)\nUtil.new.go\n",
        "lib/util.rb" => "class Util\n  def go = C.new.foo(1, 2)\n\n  def go2 = C.new.foo(1, 2, 3)\nend\n" }
    end

    it "carries what the relevance verdict read" do
      diagnostics, filing = audited_run

      expect(filing["resolution chain relevance"]).to be_positive
      expect(diagnostics.map(&:message).grep(/carry audit|internal analyzer error/)).to be_empty
    end
  end
end
