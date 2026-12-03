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

      def first_last(x, y)
        y << "s"
        x.first.last
      end

      def value_last(h, y)
        y << "s"
        h[:k].last
      end

      def kw_first_last(x:, y:)
        y << "s"
        x.first.last
      end

      def block_first_last(x)
        yield
        x.first.last
      end

      def string_key_last(x, h)
        x << "s"
        h["y"].last
      end

      def any_value_last(x, h)
        x << "s"
        h.values.first.last
      end

      def key_y_last(x, h)
        x << "s"
        h[:y].last
      end

      def key_z_last(x, h)
        x << "s"
        h[:z].last
      end

      def string_z_last(x, h)
        x << "s"
        h["z"].last
      end

      def values_twice(x, y)
        y.values.first << "s"
        x.values.first.last
      end

      def block_values_last(h)
        yield
        h.values.first.last
      end

      def one_key_last(x, h)
        x << "s"
        h[1].last
      end

      def key_last(h, y)
        y << "s"
        h.keys.first.last
      end

      def forwarded(...) = twice(...)
    RUBY
  end

  # Every diagnostic of `body`, a caller written after the callees, as `line:rule`: a silent example reports nothing
  # at all.
  def reported(body, sig: {})
    offset = callees.lines.size
    analyze("#{callees}#{body}", sig: sig).diagnostics.map { |d| "#{d.line - offset}:#{d.qualified_rule}" }
  end

  # The lines of `body` that report `call.undefined-method`.
  def fired(body)
    reported(body).filter_map do |entry|
      entry.delete_suffix(":call.undefined-method").to_i if entry.end_with?(":call.undefined-method")
    end
  end

  it "fires for an argument nothing else reaches (the control that the rule is live)" do
    expect(fired("a = [1]\none(a).bytesize\n")).to eq([2])
  end

  it "is silent for the same local in two positional slots" do
    expect(reported("a = [1]\ntwice(a, a).bytesize\n")).to eq([])
  end

  it "is silent for a literal block that reads the local" do
    expect(reported("a = [1]\nwith_block(a) { a << \"s\" }.bytesize\n")).to eq([])
  end

  it "is silent for a copy of the local in the other slot" do
    expect(reported("a = [1]\nb = a\ntwice(a, b).bytesize\n")).to eq([])
  end

  it "is silent for a copy made inside the other argument" do
    expect(reported("a = [1]\ntwice(a, b = a).bytesize\n")).to eq([])
  end

  it "is silent for a selection that may be the local" do
    expect(reported("a = [1]\nb = [2]\ntwice(a, a.empty? ? b : a).bytesize\n")).to eq([])
  end

  it "is silent for an element read of a container literal holding the local" do
    expect(reported("a = [1]\ntwice(a, [a].first).bytesize\n")).to eq([])
  end

  it "is silent for a container local that holds the argument, in the other slot" do
    expect(reported("a = [1]\nc = [a]\ninto_first(a, c).bytesize\n")).to eq([])
  end

  it "is silent for an instance variable that holds the local, in the other slot" do
    body = "class Keeper\n  def run\n    a = [1]\n    @q = a\n    twice(a, @q).bytesize\n  end\nend\n"
    expect(reported(body)).to eq([])
  end

  it "is silent for the elements of a literal splat" do
    expect(reported("a = [1]\ntwice(*[a, a]).bytesize\n")).to eq([])
  end

  it "is silent for two keyword values" do
    expect(reported("a = [1]\nkw(x: a, y: a).bytesize\n")).to eq([])
  end

  it "is silent for a positional argument and a literal double splat's value" do
    expect(reported("a = [1]\nmixed(a, **{ y: a }).bytesize\n")).to eq([])
    expect(reported("a = [1]\nmixed_read(a, **{ x: a }).bytesize\n")).to eq([])
  end

  it "is silent for a positional argument and a double splat of a local hash that holds it" do
    expect(reported("a = [1]\nh = { x: a }\nmixed_read(a, **h).bytesize\n")).to eq([])
  end

  it "is silent for a lambda literal that captures the local, in another slot" do
    expect(reported("a = [1]\nrun_then_last(a, -> { poke(a) }).bytesize\n")).to eq([])
  end

  it "is silent for a block-pass of a local Method object of the argument" do
    expect(reported("a = [1]\nblk = a.method(:<<)\nwith_proc(a, &blk).bytesize\n")).to eq([])
  end

  it "is silent for a block-pass built in place from the argument" do
    expect(reported("a = [1]\nwith_proc(a, &a.method(:<<)).bytesize\n")).to eq([])
  end

  it "is silent for a block that mutates a copy of the local" do
    expect(reported("a = [1]\nb = a\nwith_block(a) { b << \"s\" }.bytesize\n")).to eq([])
  end

  it "is silent for the same instance variable in two slots" do
    body = "class Holder\n  def run\n    @a = [1]\n    twice(@a, @a).bytesize\n  end\nend\n"
    expect(reported(body)).to eq([])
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
    expect(reported(body)).to eq([])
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
    expect(reported(body)).to eq([])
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
    expect(reported(body)).to eq([])
  end

  describe "an object a container slot holds" do
    it "is silent for a container literal holding the local" do
      expect(reported("a = [1]\nfirst_last([a], a).bytesize\n")).to eq([])
    end

    it "is silent for a container local holding the local" do
      expect(reported("a = [1]\nc = [a]\nfirst_last(c, a).bytesize\n")).to eq([])
    end

    it "is silent for a container element of a literal splat" do
      expect(reported("a = [1]\nfirst_last(*[[a], a]).bytesize\n")).to eq([])
    end

    it "is silent for a hash literal or a hash local whose value is the local" do
      expect(reported("a = [1]\nvalue_last({ k: a }, a).bytesize\n")).to eq([])
      expect(reported("a = [1]\nh = { k: a }\nvalue_last(h, a).bytesize\n")).to eq([])
    end

    it "is silent for a hash literal whose key is the local" do
      expect(reported("a = [1]\nkey_last({ a => 1 }, a).bytesize\n")).to eq([])
    end

    it "is silent for a keyword value that holds the local" do
      expect(reported("a = [1]\nkw_first_last(x: [a], y: a).bytesize\n")).to eq([])
    end

    it "is silent for a container local a block's capture is held by" do
      expect(reported("a = [1]\nc = [a]\nblock_first_last(c) { a << \"s\" }.bytesize\n")).to eq([])
    end

    it "is silent for a hash built under a key that is no literal, which types as no shape" do
      expect(reported("a = [1]\nk = rand.to_s\nany_value_last(a, { k => a }).bytesize\n")).to eq([])
      expect(reported("a = [1]\nk = rand.to_s\nany_value_last(a, k => a).bytesize\n")).to eq([])
    end

    it "is silent for a hash local of no shape in two slots, the one argument the floor changes" do
      expect(reported("k = rand.to_s\nh = { k => [1] }\nvalues_twice(h, h).bytesize\n")).to eq([])
    end

    it "is silent for keywords of no shape whose value a block captures" do
      expect(reported("a = [1]\nk = rand.to_s\nblock_values_last(k => a) { a << \"s\" }.bytesize\n")).to eq([])
    end

    it "is silent for a container that is one of two shapes, or one of two hashes of no shape" do
      expect(reported("a = [1]\nc = rand > 0.5 ? [a] : [a, a]\nfirst_last(c, a).bytesize\n")).to eq([])
      body = "k = rand.to_s\nn = rand(3)\nh = n.zero? ? { k => [1] } : { n => [1] }\nvalues_twice(h, h).bytesize\n"
      expect(reported(body)).to eq([])
    end

    it "fires for a container holding another object" do
      expect(fired("a = [1]\nb = [2]\nfirst_last([a], b).bytesize\n")).to eq([3])
    end
  end

  describe "a keyword hash's keys" do
    it "is silent for a String key" do
      expect(reported("a = [1]\nstring_key_last(a, \"y\" => a).bytesize\n")).to eq([])
    end

    it "is silent for a key that is a local" do
      expect(reported("a = [1]\nk = :y\nkey_y_last(a, k => a).bytesize\n")).to eq([])
    end

    it "is silent for a literal key that is neither a Symbol nor a String" do
      expect(reported("a = [1]\none_key_last(a, 1 => a).bytesize\n")).to eq([])
    end

    it "fires for the String key beside the shared one" do
      expect(fired("a = [1]\nb = [2]\nstring_z_last(a, \"y\" => a, \"z\" => b).bytesize\n")).to eq([3])
    end

    it "fires for the keyword beside the shared one" do
      expect(fired("a = [1]\nb = [2]\nkey_z_last(a, y: a, z: b).bytesize\n")).to eq([3])
    end
  end

  describe "a binding that is no local" do
    it "is silent for the same constant in two slots" do
      expect(reported("LIST = [1]\ntwice(LIST, LIST).bytesize\n")).to eq([])
      expect(reported("module Box\n  LIST = [1]\nend\ntwice(Box::LIST, Box::LIST).bytesize\n")).to eq([])
    end

    it "is silent for the same global in two slots" do
      expect(reported("$shared = [1]\ntwice($shared, $shared).bytesize\n")).to eq([])
    end

    it "is silent for a global that holds the local, in the other slot" do
      expect(reported("a = [1]\n$held = a\ntwice(a, $held).bytesize\n")).to eq([])
    end

    it "fires for a constant beside a local, once the local is handed on" do
      expect(fired("LIST = [2]\na = [1]\nlog = [a]\ntwice(a, LIST).bytesize\nlog.size\n")).to eq([4])
    end
  end

  it "is silent for a block parameter default that reads the local" do
    expect(reported("a = [1]\nwith_block(a) { |q = a| q << \"s\" }.bytesize\n")).to eq([])
  end

  # Guards: these were silent before the rule too. A splat of a local leaves no positional correspondence, and a
  # proc that calls a mutator on its capture floors the local where it is written.
  it "stays silent for a splat of a local that holds the argument, and a proc local that mutates it" do
    expect(reported("a = [1]\nrest = [a]\ntwice(a, *rest).bytesize\n")).to eq([])
    expect(reported("a = [1]\nblk = proc { a << \"s\" }\nwith_proc(a, &blk).bytesize\n")).to eq([])
  end

  # A guard for `...`: the outer call floors both arguments, and the forwarding call inside binds what its frame
  # was given. No arm of the rule reads a `...` on its own.
  it "is silent for arguments a callee forwards with `...`" do
    expect(reported("a = [1]\nforwarded(a, a).bytesize\n")).to eq([])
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
    expect(reported(body, sig: sig)).to eq([])
  end
end
