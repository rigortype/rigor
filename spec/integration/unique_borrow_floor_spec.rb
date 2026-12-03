# frozen_string_literal: true

# Issue #3534 — a callee's body is typed with each parameter at its argument's precise type, which holds only while
# the parameter is the body's one route to the object. `twice(a, a)` hands it a second route and
# `with_block(a) { a << "s" }` a block holding one, so the body read `x.last` as the `1` the caller wrote although Ruby
# answers the `"s"` the other route appended: `call.undefined-method` on correct code. An argument another slot of the
# same call may reach is bound at its gradual floor (`AliasMutationFloor.shared_slots`).
#
# Every program an example calls silent runs under CRuby to its end, and every line an example expects a report on
# raises `NoMethodError` there (witnessed 2026-12-03, Ruby 4.0.5).
require "spec_helper"

RSpec.describe "an argument another slot of the call may reach floors in the callee (#3534)", type: :runner do
  let(:callees) do
    <<~RUBY
      def twice(x, y)
        y << "s"
        x.last
      end

      def one(x) = x.last

      def with_block(x)
        yield
        x.last
      end

      def with_proc(x, &blk)
        blk.call("s")
        x.last
      end

      def run_then_last(x, callable)
        callable.call
        x.last
      end

      def kw(x:, y:)
        y << "s"
        x.last
      end

      def mixed(x, y: nil)
        y << "s"
        x.last
      end

      def with_yield(x)
        yield x.size
        x.last
      end

      def into_first(x, holder)
        holder.first << "s"
        x.last
      end

      def mixed_read(y, x: nil)
        y << "s"
        x.last
      end

      def rest_then_last(*rest, x:)
        rest.first << "s"
        x.last
      end

      def poke(v, *) = v << "s"
    RUBY
  end

  # The lines of `body`, a caller written after the callees, that report `call.undefined-method`.
  def fired(body, sig: {})
    offset = callees.lines.size
    result = analyze("#{callees}#{body}", sig: sig)
    result.diagnostics.select { |d| d.qualified_rule == "call.undefined-method" }.map { |d| d.line - offset }
  end

  it "fires for an argument nothing else reaches (the control that the rule is live)" do
    expect(fired("a = [1]\none(a).bytesize\n")).to eq([2])
  end

  it "is silent for the same local in two positional slots" do
    expect(fired("a = [1]\ntwice(a, a).bytesize\n")).to eq([])
  end

  it "is silent for a literal block that reads the local" do
    expect(fired("a = [1]\nwith_block(a) { a << \"s\" }.bytesize\n")).to eq([])
  end

  it "is silent for a copy of the local in the other slot" do
    expect(fired("a = [1]\nb = a\ntwice(a, b).bytesize\n")).to eq([])
  end

  it "is silent for a copy made inside the other argument" do
    expect(fired("a = [1]\ntwice(a, b = a).bytesize\n")).to eq([])
  end

  it "is silent for a selection that may be the local" do
    expect(fired("a = [1]\nb = [2]\ntwice(a, a.empty? ? b : a).bytesize\n")).to eq([])
  end

  it "is silent for an element read of a container literal holding the local" do
    expect(fired("a = [1]\ntwice(a, [a].first).bytesize\n")).to eq([])
  end

  it "is silent for a container local that holds the argument, in the other slot" do
    expect(fired("a = [1]\nc = [a]\ninto_first(a, c).bytesize\n")).to eq([])
  end

  it "is silent for an instance variable that holds the local, in the other slot" do
    body = "class Keeper\n  def run\n    a = [1]\n    @q = a\n    twice(a, @q).bytesize\n  end\nend\n"
    expect(fired(body)).to eq([])
  end

  it "is silent for the elements of a literal splat" do
    expect(fired("a = [1]\ntwice(*[a, a]).bytesize\n")).to eq([])
  end

  it "is silent for two keyword values" do
    expect(fired("a = [1]\nkw(x: a, y: a).bytesize\n")).to eq([])
  end

  it "is silent for a positional argument and a literal double splat's value" do
    expect(fired("a = [1]\nmixed(a, **{ y: a }).bytesize\n")).to eq([])
    expect(fired("a = [1]\nmixed_read(a, **{ x: a }).bytesize\n")).to eq([])
  end

  it "is silent for a positional argument and a double splat of a local hash that holds it" do
    expect(fired("a = [1]\nh = { x: a }\nmixed_read(a, **h).bytesize\n")).to eq([])
  end

  it "is silent for a lambda literal that captures the local, in another slot" do
    expect(fired("a = [1]\nrun_then_last(a, -> { poke(a) }).bytesize\n")).to eq([])
  end

  it "is silent for a block-pass of a local Method object of the argument" do
    expect(fired("a = [1]\nblk = a.method(:<<)\nwith_proc(a, &blk).bytesize\n")).to eq([])
  end

  it "is silent for a block-pass built in place from the argument" do
    expect(fired("a = [1]\nwith_proc(a, &a.method(:<<)).bytesize\n")).to eq([])
  end

  it "is silent for a block that mutates a copy of the local" do
    expect(fired("a = [1]\nb = a\nwith_block(a) { b << \"s\" }.bytesize\n")).to eq([])
  end

  it "is silent for the same instance variable in two slots" do
    body = "class Holder\n  def run\n    @a = [1]\n    twice(@a, @a).bytesize\n  end\nend\n"
    expect(fired(body)).to eq([])
  end

  it "is silent for a receiver that is the argument (a refinement of Array)" do
    body = <<~RUBY
      module Poke
        refine Array do
          def push_then_last(x)
            self << "s"
            x.last
          end
        end
      end
      using Poke
      a = [1]
      a.push_then_last(a).bytesize
    RUBY
    expect(fired(body)).to eq([])
  end

  it "is silent for a receiver that holds the argument" do
    body = <<~RUBY
      class Box
        def initialize(items) = @items = items

        def push_then_last(x)
          @items << "s"
          x.last
        end
      end
      a = [1]
      box = Box.new(a)
      box.push_then_last(a).bytesize
    RUBY
    expect(fired(body)).to eq([])
  end

  it "is silent for a singleton method given the local twice" do
    body = <<~RUBY
      class Taker
        def self.take(x, y)
          y << "s"
          x.last
        end
      end
      a = [1]
      Taker.take(a, a).bytesize
    RUBY
    expect(fired(body)).to eq([])
  end

  # Guards: these were silent before the rule too. A splat of a local leaves no positional correspondence, and a
  # proc that calls a mutator on its capture floors the local where it is written.
  it "stays silent for a splat of a local that holds the argument, and a proc local that mutates it" do
    expect(fired("a = [1]\nrest = [a]\ntwice(a, *rest).bytesize\n")).to eq([])
    expect(fired("a = [1]\nblk = proc { a << \"s\" }\nwith_proc(a, &blk).bytesize\n")).to eq([])
  end

  describe "precision the rule keeps" do
    it "fires for a block that reads no outer local the argument is" do
      expect(fired("a = [1]\nb = []\nwith_block(a) { b << \"s\" }.bytesize\n")).to eq([3])
    end

    it "fires for a copy of the object in the other slot (a distinct object)" do
      expect(fired("a = [1]\ntwice(a, a.dup).bytesize\n")).to eq([2])
    end

    it "fires for two different locals" do
      expect(fired("a = [1]\nb = [2]\ntwice(a, b).bytesize\n")).to eq([3])
    end

    it "fires for a scalar in the other slot once the local is handed on" do
      expect(fired("a = [1]\nlog = [a]\ntwice(a, \"t\").bytesize\nlog.size\n")).to eq([3])
    end

    it "fires for a block-pass of a symbol once the local is handed on" do
      expect(fired("a = [1]\nlog = [a]\nwith_yield(a, &:succ).bytesize\nlog.size\n")).to eq([3])
    end

    it "fires for a container literal or a splat of another local once the local is handed on" do
      expect(fired("a = [1]\nb = [2]\nlog = [a]\ninto_first(a, [b]).bytesize\nlog.size\n")).to eq([4])
      expect(fired("a = [1]\nb = [2]\nlog = [a]\ninto_first(a, { k: b }).bytesize\nlog.size\n")).to eq([4])
      body = "a = [1]\nb = [2]\nrest = [b]\nlog = [a]\nrest_then_last(*rest, x: a).bytesize\nlog.size\n"
      expect(fired(body)).to eq([5])
    end

    it "fires for a nested block reading the outer block's parameter, and a def's parameter inside the block" do
      expect(fired("a = [1]\nwith_yield(a) { |a| [0].each { a.succ } }.bytesize\n")).to eq([2])
      expect(fired("a = [1]\nwith_yield(a) { def helper(a) = [0].map { a } }.bytesize\n")).to eq([2])
    end

    # The scan reads a call's keywords as a container literal holding their values; that is not another holder.
    it "fires for a keyword value beside a call result" do
      expect(fired("def kw_last(n, x:) = x.last\na = [1]\nkw_last(a.size, x: a).bytesize\n")).to eq([3])
    end

    it "fires for a block whose own parameter has the local's name" do
      expect(fired("a = [1]\nwith_yield(a) { |a| a.succ }.bytesize\n")).to eq([2])
    end
  end

  # The floor is the gradual one a may-alias takes: a literal String floored to the nominal `String` would fail a
  # literal-typed parameter the local satisfies (#3594).
  it "floors a literal String gradually, so a literal-typed parameter still accepts the callee's answer" do
    sig = { "sink.rbs" => "class Sink\n  def mode: (\"r\" | \"w\") -> void\nend\n" }
    body = "def keep(x, y) = x\nm = \"r\"\nSink.new.mode(keep(m, m))\n"
    result = analyze("#{callees}#{body}", sig: sig)
    expect(result.diagnostics.map(&:qualified_rule).grep(/argument-type-mismatch/)).to eq([])
  end
end
