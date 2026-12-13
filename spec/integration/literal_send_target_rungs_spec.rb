# frozen_string_literal: true

# Issues #3369 / #3368 — the `send_target` entry of the call ladder: a literal `send`'s target asks the
# top-level-def rung and the overriding-def rung ahead of the dispatcher, as a plain call does. Before the
# fix `send(:format, "x")` read `Kernel#format`'s `String` where the project top-level `def format` answers
# `1`, and `sub.send(:target)` read a project ancestor's `-> nil` declaration where `sub.target` reads the
# subclass's own `def`. The rung examples carry a control line that must still fire, so clean lines are
# pinned against a blanket silence; the alias-floor examples pin the argument alignment itself (each
# call with fresh locals), through the top-level rung, the overriding rung, and the
# user-method fallback an undeclared receiver reaches.

require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/configuration"

RSpec.describe "literal send asks the top-level-def and overriding-def rungs (#3369, #3368)" do
  # unless its own singleton def answers, and a Hash shape binds it unless RBS ahead of Object wins.
  let(:carrier_source) { <<~RUBY }
    def format(x) = 1
    def length(x) = "s"

    S = Struct.new(:format)
    S.new(5).send(:format).upcase
    S.new(5).send(:format).bit_length

    Plain = Struct.new(:aaa)
    Plain.new("x").send(:format, "y").upcase
    Struct.new(:aaa).new("x").send(:format, "y").upcase
    Data.define(:aaa).new("x").send(:format, "y").upcase
    Data.define(:aaa).new("x").send(:format, "y").bit_length

    class K
    end

    K.send(:format, "x").upcase

    class K2
      def self.format(x) = "s"
    end

    K2.send(:format, "x").upcase
    K2.send(:format, "x").bit_length

    { "a" => 1 }.send(:format, "x").upcase
    { "a" => 1 }.send(:length).upcase
  RUBY

  def diagnostics(source, sig: nil)
    FileUtils.mkdir_p("lib")
    File.write(File.join("lib", "t.rb"), source)
    if sig
      FileUtils.mkdir_p("sig")
      File.write(File.join("sig", "base.rbs"), sig)
    end
    configuration = Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib], "workers" => 0)
    )
    result = guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[lib])
    result.diagnostics.map { |d| [d.line, d.qualified_rule] }
  end

  def diagnostics_in(files)
    FileUtils.mkdir_p("lib")
    files.each { |name, source| File.write(File.join("lib", name), source) }
    configuration = Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib], "workers" => 0)
    )
    result = guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[lib])
    result.diagnostics.map { |d| [d.path, d.line, d.qualified_rule] }
  end

  around do |example|
    Dir.mktmpdir("rigor-literal-send-rungs-") { |dir| Dir.chdir(dir) { example.run } }
  end

  it "answers a bare send from the top-level def a plain call answers from (#3369)" do
    source = <<~RUBY
      def format(x) = 1

      format("x").bit_length
      send(:format, "x").bit_length
      public_send(:format, "x").bit_length
      send(:format, "x").upcase
    RUBY

    expect(diagnostics(source)).to eq([[6, "call.undefined-method"]])
  end

  # Issue #3970 — `send` with an EXPLICIT receiver reaches the top-level `def` too: it is a private
  # `Object` method, ahead of `Kernel` in every MRO, and `send` ignores visibility. Before the fix the
  # rung's implicit-self test declined the explicit form and the dispatcher answered `Kernel#format`'s
  # `String`. The control line pins the clean lines against a blanket silence.
  it "answers an explicit-receiver send and __send__ from the top-level def (#3970)" do
    source = <<~RUBY
      def format(x) = 1

      Object.new.send(:format, "x").bit_length
      Object.new.__send__(:format, "x").bit_length
      "s".send(:format, "x").bit_length
      "s".send(:format, "x").upcase
    RUBY

    expect(diagnostics(source)).to eq([[6, "call.undefined-method"]])
  end

  it "answers an explicit self.send from the top-level def (#3970)" do
    source = <<~RUBY
      def format(x) = 1

      class K
        def run = send(:format, "x").bit_length
        def run2 = self.send(:format, "x").bit_length
        def run3 = self.send(:format, "x").upcase
      end
    RUBY

    expect(diagnostics(source)).to eq([[6, "call.undefined-method"]])
  end

  # Issue #3970 constraints — `public_send` cannot reach the private top-level `def`, and a plain
  # explicit call never reached it either; both keep answering `Kernel#format`'s `String`.
  it "does not bind the top-level def for an explicit public_send or a plain call (#3970)" do
    source = <<~RUBY
      def format(x) = 1

      "s".public_send(:format, "x").bit_length
      "s".public_send(:format, "x").upcase
      "s".format("x").bit_length
    RUBY

    expect(diagnostics(source)).to eq([[3, "call.undefined-method"], [5, "call.undefined-method"]])
  end

  # Issue #3970 constraint — a receiver whose own class defines the name answers with that method, not
  # the top-level `def` behind it in the MRO.
  it "lets the receiver's own def win over the top-level def (#3970)" do
    source = <<~RUBY
      def format(x) = 1

      class Greeter
        def format(x) = "s"
      end

      Greeter.new.send(:format, "x").upcase
      Greeter.new.send(:format, "x").bit_length
    RUBY

    expect(diagnostics(source)).to eq([[8, "call.undefined-method"]])
  end

  # Issue #3970 constraint — an RBS declaration on an owner before `::Object` (`Array#first`) also wins
  # over the top-level `def`; only a name owned by `Object`/`Kernel` themselves binds it.
  it "lets an RBS ancestor before Object win over the top-level def (#3970)" do
    source = <<~RUBY
      def first(x) = "s"

      [1, 2].send(:first).bit_length
      [1, 2].send(:first).upcase
    RUBY

    expect(diagnostics(source)).to eq([[4, "call.undefined-method"]])
  end

  # Issue #3970 constraint — where the receiver cannot be decided, the send declines to `Dynamic`
  # rather than picking the top-level body or the `Kernel` declaration.
  it "declines to Dynamic where the explicit receiver cannot be decided (#3970)" do
    source = <<~RUBY
      def format(x) = 1

      def probe(thing)
        thing.send(:format, "x").bit_length
        thing.send(:format, "x").upcase
      end
    RUBY

    expect(diagnostics(source)).to eq([])
  end

  it "binds the top-level def's parameters to the send's own arguments, not its selector (#3369)" do
    source = <<~RUBY
      def shout(x) = x.upcase

      shout("a").size
      send(:shout, "a").size
      send(:shout, "a").bit_length
    RUBY

    expect(diagnostics(source)).to eq([[5, "call.undefined-method"]])
  end

  it "answers a send from the receiver's own overriding def over an ancestor's declaration (#3368)" do
    # `Sub` is declared (without `target`) so the dispatcher answers the ancestor's `-> nil` for a Sub
    # receiver: without the declaration the dispatcher declines and the user-method fallback answers the
    # same body the overriding rung reads, and the example would pass with the rung removed.
    sig = <<~RBS
      class Base
        def target: () -> nil
      end

      class Sub < Base
      end
    RBS
    source = <<~RUBY
      class Base
        def target = nil
      end

      class Sub < Base
        def target = "real"
      end

      Sub.new.target.upcase
      Sub.new.send(:target).upcase
      Sub.new.public_send(:target).upcase
      Base.new.send(:target).upcase
    RUBY

    expect(diagnostics(source, sig: sig)).to eq([[12, "call.undefined-method"]])
  end

  # Issue #3369 (review round 2) — a send target's body is re-typed with the target's argument types
  # against the OUTER send node's N+1 argument nodes, so the shared-argument floor landed one slot
  # late: a stale floored shape fired here, and an unshared last parameter was over-floored silent.
  # Each source makes one call with fresh locals (a call widens the locals it took).
  it "floors a shared top-level argument in its own slot, as the plain call does" do
    source = <<~RUBY
      def growh(x, y, z)
        y[:zz] = 5
        x
      end

      h1 = { k: 1 }
      w1 = { w: 0 }
      send(:growh, h1, h1, w1)[:zz].bit_length
    RUBY

    expect(diagnostics(source)).to eq([])
  end

  it "does not floor an unshared last top-level argument, as the plain call does not" do
    source = <<~RUBY
      def m3z(x, y, z) = z

      a1 = [1, 2]
      c1 = [3, 4]
      send(:m3z, a1, a1, c1).first.nope
    RUBY

    expect(diagnostics(source)).to eq([[5, "call.undefined-method"]])
  end

  it "floors a shared overriding argument in its own slot, as the plain call does" do
    sig = <<~RBS
      class Base
        def target: (untyped, untyped, untyped) -> untyped
      end

      class Sub < Base
      end
    RBS
    source = <<~RUBY
      class Sub < Base
        def target(x, y, z)
          y[:zz] = 5
          x
        end
      end

      h1 = { k: 1 }
      w1 = { w: 0 }
      Sub.new.send(:target, h1, h1, w1)[:zz].bit_length
    RUBY

    expect(diagnostics(source, sig: sig)).to eq([])
  end

  # The same alignment through the user-method fallback: with no declaration of the receiver, a send
  # target falls past the dispatcher to that rung with the outer node — floors land in their slots.
  it "floors a shared user-method argument in its own slot, as the plain call does" do
    source = <<~RUBY
      class PBox
        def mrg(x, y, z)
          y[:zz] = 5
          x
        end
      end

      h1 = { k: 1 }
      w1 = { w: 0 }
      PBox.new.mrg(h1, h1, w1)[:zz].bit_length
      h2 = { k: 1 }
      w2 = { w: 0 }
      PBox.new.send(:mrg, h2, h2, w2)[:zz].bit_length
    RUBY

    expect(diagnostics(source)).to eq([])
  end

  it "does not floor an unshared last user-method argument, as the plain call does not" do
    source = <<~RUBY
      class PBox2
        def m3u(x, y, z) = z
      end

      a1 = [1, 2]
      c1 = [3, 4]
      PBox2.new.send(:m3u, a1, a1, c1).first.nope
    RUBY

    expect(diagnostics(source)).to eq([[7, "call.undefined-method"]])
  end

  # Issue #3970 (review) — a BasicObject descendant's MRO has no Object, so the private top-level
  # def is unreachable through it, implicit or explicit: the answer is Dynamic, never the def's body.
  it "does not bind the top-level def for a BasicObject receiver or self (#3970)" do
    source = <<~RUBY
      def format(x) = 1

      class Bare < BasicObject
        def m = format("x").upcase
        def n = format("x").bit_length
      end

      Bare.new.send(:format, "x").upcase
      Bare.new.send(:format, "x").bit_length
    RUBY

    expect(diagnostics(source)).to eq([])
  end

  # Issue #3970 (review) — a BasicObject descendant that answers the name itself still answers it:
  # the own method wins over the unreachable-binding decline, implicit and explicit alike.
  it "lets a BasicObject descendant's own def answer its implicit and explicit sends (#3970)" do
    source = <<~RUBY
      def format(x) = 1

      class Bare < BasicObject
        def format(x) = "s"
        def m = format("x").bit_length
      end

      Bare.new.send(:format, "x").bit_length
    RUBY

    expect(diagnostics(source)).to eq([[5, "call.undefined-method"], [8, "call.undefined-method"]])
  end

  # Issue #3970 (review) — the ancestry walk resolves superclass tokens through the lexical
  # nesting: a nested chain to BasicObject is unreachable, a nested BasicObject shadow is not.
  it "resolves nested and shadowed BasicObject tokens through the nesting (#3970)" do
    source = <<~RUBY
      def format(x) = 1

      module M
        class B < BasicObject; end
        class A < B; end
      end

      M::A.new.send(:format, "x").upcase

      module N
        class BasicObject; end
        class C < BasicObject; end
      end

      N::C.new.send(:format, "x").upcase
    RUBY

    expect(diagnostics(source)).to eq([[15, "call.undefined-method"]])
  end

  # Issue #3970 (review) — an explicit send inside an opaque block binds a CROSS-FILE top-level def:
  # the receiver, not the block's unmodelled self, decides, so the #316 gate does not decline it
  # (the implicit cross-file send in the same block still declines to Dynamic).
  it "binds a cross-file top-level def for an explicit send inside an opaque block (#3970)" do
    files = {
      "a.rb" => "def format(x) = 1\n",
      "b.rb" => <<~RUBY
        File.open("out.txt", "w") do |f|
          Object.new.send(:format, "x").upcase
          Object.new.send(:format, "x").bit_length
          send(:format, "x").upcase
        end
      RUBY
    }

    expect(diagnostics_in(files)).to eq([["lib/b.rb", 2, "call.undefined-method"]])
  end

  # Issue #3970 (review) — the remaining receiver carriers: a Struct member reader answers ahead of
  # the def, a memberless Struct and an anonymous Struct bind it, a class-object receiver binds it

  it "judges Struct, Singleton and HashShape receivers (#3970)" do
    expect(diagnostics(carrier_source)).to eq(
      [[5, "call.undefined-method"], [9, "call.undefined-method"], [10, "call.undefined-method"],
       [11, "call.undefined-method"], [17, "call.undefined-method"], [24, "call.undefined-method"],
       [26, "call.undefined-method"], [27, "call.undefined-method"]]
    )
  end

  # Issue #3970 (review) — a union receiver binds only when every member provably never answers;
  # members that disagree decline to Dynamic.
  it "binds a union receiver only when every member never answers (#3970)" do
    source = <<~RUBY
      def format(x) = 1

      class Greeter
        def format(x) = "s"
      end

      def probe(flag)
        (flag ? Object.new : "s").send(:format, "x").upcase
        (flag ? Greeter.new : Object.new).send(:format, "x").upcase
        (flag ? Greeter.new : Object.new).send(:format, "x").bit_length
      end
    RUBY

    expect(diagnostics(source)).to eq([[8, "call.undefined-method"]])
  end

  # Round 3 — the explicit arm's may-answer chain arms (open names, unnamed mixin) decline
  # to Dynamic rather than bind: either may define the name the tables do not enumerate.
  it "declines an explicit send whose receiver chain opens its names (#3970 review)" do
    source = <<~RUBY
      def format(x) = 1

      FLAGS = [:aaa]

      class W
        attr_accessor(*FLAGS)
      end

      W.new.send(:format, "x").upcase
      W.new.send(:format, "x").bit_length
      1.upcase
    RUBY

    expect(diagnostics(source)).to eq([[11, "call.undefined-method"]])
  end

  it "declines an explicit send whose receiver mixes in unnamed modules (#3970 review)" do
    source = <<~RUBY
      def format(x) = 1

      MODS = []

      class V
        include(*MODS)
      end

      V.new.send(:format, "x").upcase
      V.new.send(:format, "x").bit_length
      1.upcase
    RUBY

    expect(diagnostics(source)).to eq([[11, "call.undefined-method"]])
  end

  # Round 3 — a class-object receiver answers through the Class→Object chain, so a
  # BasicObject descendant's own send binds the top-level def (it is not unreachable).
  it "binds a BasicObject descendant class object's send (#3970 review)" do
    source = <<~RUBY
      def format(x) = 1

      class Bare < BasicObject; end

      Bare.send(:format, "x").upcase
      Bare.send(:format, "x").bit_length
    RUBY

    expect(diagnostics(source)).to eq([[5, "call.undefined-method"]])
  end
end
