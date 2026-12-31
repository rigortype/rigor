# frozen_string_literal: true

require "spec_helper"

# ADR-140 slice S2 (#2823) — the block-parameter probe reads a call's overloads through `OverloadReach`: what every
# reached overload declares alike, or nothing. A call with a keyword hash or a splat still goes through
# `RbsDispatch::Reach.block_reach` (until S7).
RSpec.describe "the block probe over the walk (#2823)", type: :runner do
  let(:sig) do
    { "pick.rbs" => <<~RBS }
      class Widget
      end
      class Gadget
      end
      class User < Object
      end
      class Admin < Object
      end
      class Box[T]
        def self.int: () -> Box[Integer]
        def nested: [T] (Array[T]) { (Integer) -> void } -> void | (untyped) { (String) -> void } -> void
        def noarg: [T] () { (T) -> void } -> void
      end
      class Array[unchecked out Elem]
        def alike_to: (self) { (Integer) -> void } -> void | (untyped) { (String) -> void } -> void
      end
      interface _Blank
        def blank?: () -> bool
      end
      class Pick
        def shut: (_Closable, ?untyped) { (Integer) -> void } -> void | (untyped, ?untyped) { (String) -> void } -> void
        def path: (_ToStr, ?untyped) { (Integer) -> void } -> void | (untyped, ?untyped) { (String) -> void } -> void
        def blank: (_Blank, ?untyped) { (Integer) -> void } -> void | (untyped, ?untyped) { (String) -> void } -> void
        def ints: () -> Array[Integer]
        def count: (Integer) { (Integer) -> void } -> void | (String, String) { (String) -> void } -> void
        def any: () -> untyped
        def int_or_sym: () -> (Integer | Symbol)
        def two: (Integer) { (Integer) -> void } -> void | (String) { (String) -> void } -> void
        def alike: (Integer) { (Symbol, Integer) -> void } -> void | (String) { (Symbol, Integer) -> void } -> void
        def part: (Integer) { (Symbol, Integer) -> void } -> void | (String) { (Symbol, String) -> void } -> void
        def conv: (_ToInt) { (Integer) -> void } -> void | (String) { (String) -> void } -> void
        def keyed: (Integer, ?k: Integer) { (Integer) -> void } -> void
                 | (String, ?k: Integer) { (String) -> void } -> void
        def own: [T] (T) { (T) -> void } -> void
        def own2: [T] (T) { (Array[T]) -> void } -> void | (String, String) { (String) -> void } -> void
        def make: [T] (singleton(T)) { (T) -> void } -> void
        def make2: (singleton(Widget)) { (Widget) -> void } -> void | (singleton(Gadget)) { (Gadget) -> void } -> void
        def made: [T] (singleton(T)) { (T) -> void } -> void | (Widget) { (Widget) -> void } -> void
        def held: () -> Widget
        def record: (User, ?untyped) { (Integer) -> void } -> void | (untyped, ?untyped) { (String) -> void } -> void
        def log: (Logger, ?untyped) { (Integer) -> void } -> void | (untyped, ?untyped) { (String) -> void } -> void
        def num: (Integer, ?untyped) { (Integer) -> void } -> void | (String, ?untyped) { (String) -> void } -> void
        def rnd: (Random::Base, ?untyped) { (Integer) -> void } -> void | (untyped, ?untyped) { (String) -> void } -> void
        def retry: (Errno::EAGAIN, ?untyped) { (Integer) -> void } -> void | (SystemCallError, ?untyped) { (String) -> void } -> void
        def rows: (_Each[untyped], ?untyped) { (Integer) -> void } -> void | (untyped, ?untyped) { (String) -> void } -> void
        def pair: (Integer, String) { (Integer) -> void } -> void | (String, Integer) { (String) -> void } -> void
      end
    RBS
  end

  def bound(call)
    source = "pk = Pick.new\npk.#{call}\n"
    analyze(source, sig: sig).diagnostics.select { |d| d.rule.to_s == "dump.type" }
                             .map { |d| d.message.delete_prefix("dump_type: ") }
  end

  def errors(call) = analyze("pk = Pick.new\npk.#{call}\n", sig: sig).diagnostics.select(&:error?).map(&:rule)

  it "binds no overload's block parameter for an untyped argument the overloads split on" do
    expect(bound("two(pk.any) { |v| Rigor.dump_type(v) }")).to eq(["Dynamic[top]"])
    expect(errors("two(pk.any) { |v| v.upcase }")).to eq([])
    expect(errors("two(pk.any) { |v| v.even? }")).to eq([])
  end

  it "binds the overload a typed argument takes, and still reports a wrong call on it" do
    expect(bound('two("a") { |v| Rigor.dump_type(v) }')).to eq(["String"])
    expect(errors('two("a") { |v| v.even? }')).to eq(["call.undefined-method"])
  end

  it "binds what the reached overloads declare alike, whole lists only" do
    expect(bound("alike(pk.any) { |s, i| Rigor.dump_type([s, i]) }")).to eq(["[Symbol, Integer]"])
    expect(bound("part(pk.any) { |s, i| Rigor.dump_type([s, i]) }")).to eq(["[Dynamic[top], Dynamic[top]]"])
  end

  it "reads the arguments together, not one at a time" do
    expect(bound('pair("a", 1) { |v| Rigor.dump_type(v) }')).to eq(["String"])
    expect(bound("pair(pk.any, 1) { |v| Rigor.dump_type(v) }")).to eq(["String"])
  end

  it "proves an interface parameter refuses a class with neither RBS nor source for the member" do
    expect(bound("conv(String.new) { |v| Rigor.dump_type(v) }")).to eq(["String"])
  end

  it "leaves a bare method type variable unbound, for one list or several (#2845)" do
    expect(bound("own(1) { |v| Rigor.dump_type(v) }")).to eq(["Dynamic[top]"])
    expect(bound("own(pk.int_or_sym) { |v| Rigor.dump_type(v) }")).to eq(["Dynamic[top]"])
    expect(bound("own2(pk.int_or_sym) { |v| Rigor.dump_type(v) }")).to eq(["Array[Dynamic[top]]"])
  end

  it "binds singleton(T) to the instances of a union of class objects, whose lists one overload takes" do
    expect(bound("make(rand > 0.5 ? Widget : Gadget) { |v| Rigor.dump_type(v) }")).to eq(["Gadget | Widget"])
  end

  # The walk is consulted only where an argument is untyped: here the selection's own answer stands, as before it.
  it "leaves a call with no untyped argument to the selection, wherever the walk would disagree" do
    expect(bound("make2(rand > 0.5 ? Widget : Gadget) { |v| Rigor.dump_type(v) }")).to eq(["Widget"])
    expect(bound("part(\"a\") { |s, i| Rigor.dump_type([s, i]) }")).to eq(["[Symbol, String]"])
    expect(bound("record(Admin.new) { |v| Rigor.dump_type(v) }")).to eq(["Integer"])
    expect(bound("two(*[1]) { |v| Rigor.dump_type(v) }")).to eq(["Integer"])
  end

  # The whole argument binds no `T`: one member of it is no class object. The first overload is reached by the other.
  it "binds singleton(T) from the members that reach the overload, not from the whole argument" do
    # flip this when a project class is provably apart from another (ADR-140's class row, amendment 2026-12-31):
    # ["Widget"].
    expect(bound("made(rand > 0.5 ? Widget : pk.held) { |v| Rigor.dump_type(v) }")).to eq(["Dynamic[top]"])
  end

  # `[X] (_Each[X])` takes any Array, so the walk ends there and never reaches `(*_Each[U])`, which disagrees.
  it "binds the parameters of zip with one and two arguments" do
    expect(bound('ints.zip(["a"]) { |x, _y| Rigor.dump_type(x) }')).to eq(["Integer"])
    expect(bound('ints.zip(["a"], [1]) { |x, _y, _z| Rigor.dump_type(x) }')).to eq(["Integer"])
    expect(bound('ints.lazy.zip(["a"]) { |x, _y| Rigor.dump_type(x) }')).to eq(["Integer"])
    expect(bound('ints.lazy.zip(["a"], [1]) { |x, _y| Rigor.dump_type(x) }')).to eq(["Dynamic[top]"])
    expect(errors('ints.zip(["a"]) { |x, _y| x.upcase }')).to eq(["call.undefined-method"])
  end

  it "binds nothing for a keyword call or a splat the overloads split on" do
    expect(bound("keyed(pk.any, k: 1) { |v| Rigor.dump_type(v) }")).to eq(["Dynamic[top]"])
    expect(bound('keyed("a", k: 1) { |v| Rigor.dump_type(v) }')).to eq(["String"])
    expect(bound("two(*pk.any) { |v| Rigor.dump_type(v) }")).to eq(["Dynamic[top]"])
    expect(bound("count(*pk.any) { |v| Rigor.dump_type(v) }")).to eq(["Dynamic[top]"])
  end

  # The block parameter keeps the receiver's pinned arguments (`Array[1 | 2]`); the overloads are read under the return
  # path's `self`, `Array[Integer]`.
  it "withholds the block parameter where the selection and the walk disagree on a self parameter" do
    expect(bound("ints.then { [1, 2].alike_to(pk.ints) { |v| Rigor.dump_type(v) } }")).to eq(["Dynamic[top]"])
  end

  # The method's own `[U]` is not the receiver class's `U`: `each_with_object`'s memo is not the hash's value.
  context "with a method type variable named as the receiver class's" do
    let(:sig) do
      { "capture.rbs" => <<~RBS }
        class Ledger[T, U] < Hash[T, U]
          def self.sample: () -> Ledger[String, Integer]
        end
        class Indifferent[T, U] < Hash[T, U]
        end
        class Hash[unchecked out K, unchecked out V]
          def indifferent: () -> Indifferent[String, Integer]
        end
        class Tree[A]
          include Enumerable[A]
          def self.of_strings: () -> Tree[String]
          def each: () { (A) -> void } -> void
        end
        class Box[T]
          def self.of_float: () -> Box[Float]
          def plain: [T] (T) { (T) -> void } -> void
        end
      RBS
    end

    def diagnostics(source)
      analyze(source, sig: sig).diagnostics.map { |d| [d.rule.to_s, d.message.delete_prefix("dump_type: ")] }
    end

    it "binds a block parameter typed by it from nothing of the receiver's" do
      expect(diagnostics(<<~RUBY)).to eq([["dump.type", "Dynamic[top]"]] * 4)
        Ledger.sample.each_with_object({}) { |(_k, _c), memo| Rigor.dump_type(memo) }
        { "a" => 1 }.indifferent.each_with_object({}) { |(_k, _c), memo| Rigor.dump_type(memo) }
        Tree.of_strings.inject(0) { |sum, _s| Rigor.dump_type(sum) }
        Box.of_float.plain("s") { |v| Rigor.dump_type(v) }
      RUBY
    end

    it "reports nothing on the calls a capture misread" do
      expect(diagnostics(<<~RUBY)).to eq([])
        Ledger.sample.each_with_object({}) { |(key, count), memo| memo[key] = count * 2 }
        Ledger.sample.each_with_object([]) { |(key, _count), memo| memo << key }
        { "a" => 1 }.indifferent.each_with_object({}) { |(key, count), memo| memo[key] = count * 2 }
        Tree.of_strings.inject(0) { |sum, s| sum.abs + s.size }
        Box.of_float.plain("s") { |v| v.upcase }
      RUBY
    end
  end

  # A signature outside `core/` may leave out a method its class has (`CSV#close`), and a library may add one to a
  # core class (`String#blank?`), so a missing member there is no proof.
  it "does not prove a member missing from a standard library class or from a project's interface" do
    source = %(require "csv"\npk = Pick.new\npk.shut(CSV.new("a,b"), pk.any) { |v| Rigor.dump_type(v) }\n)
    dumped = analyze(source, sig: sig).diagnostics.select { |d| d.rule.to_s == "dump.type" }

    expect(dumped.map(&:message)).to eq(["dump_type: Dynamic[top]"])
    expect(bound('path(StringScanner.new(""), pk.any) { |v| Rigor.dump_type(v) }')).to eq(["Dynamic[top]"])
    expect(bound("path(1, pk.any) { |v| Rigor.dump_type(v) }")).to eq(["Dynamic[top]"])
    expect(bound('blank("x", pk.any) { |v| Rigor.dump_type(v) }')).to eq(["Dynamic[top]"])
    expect(errors('blank("x", pk.any) { |v| v.even? }')).to eq([])
  end

  # ADR-140's class row: two classes are apart only by the core and stdlib proof, so a project class is never ruled
  # out, whatever its signature writes: a `sig/` may leave out a superclass the source has.
  it "does not bind past a class row between project classes" do
    expect(bound("record(Admin.new, pk.any) { |v| Rigor.dump_type(v) }")).to eq(["Dynamic[top]"])
    expect(errors("record(Admin.new, pk.any) { |v| v.upcase }")).to eq([])
  end

  # The project may bind a standard library name itself, in spellings no name lookup catches, so a stdlib class on
  # either side is undecided. Two core classes are apart: Ruby refuses either another superclass.
  it "does not call a standard library class apart from another" do
    expect(dumps("", "log")).to eq(["Dynamic[top]"])
    expect(dumps("class Object\n  class Logger < IO\n  end\nend\n", "log")).to eq(["Dynamic[top]"])
    expect(dumps("", "num")).to eq(["String"])
  end

  def dumps(prelude, method)
    call = method == "num" ? %(num("a", pk.any)) : "log(IO.new(1), pk.any)"
    source = "#{prelude}pk = Pick.new\npk.#{call} { |v| Rigor.dump_type(v) }\n"
    analyze(source, sig: sig).diagnostics.select { |d| d.rule.to_s == "dump.type" }
                             .map { |d| d.message.delete_prefix("dump_type: ") }
  end

  # `Random < Random::Base` is missing from the signatures.
  it "does not call a core class apart from a superclass its signature leaves out" do
    expect(bound("rnd(Random.new, pk.any) { |v| Rigor.dump_type(v) }")).to eq(["Dynamic[top]"])
  end

  # One object under two names: `Errno::EWOULDBLOCK` is `Errno::EAGAIN`, whatever the signatures list.
  it "does not call an alias constant's class apart from the class it is" do
    expect(bound("retry(Errno::EWOULDBLOCK.new, pk.any) { |v| Rigor.dump_type(v) }")).to eq(["Dynamic[top]"])
  end

  # Issue #4310 — a skeleton signature lists only some of a class, so it proves no member missing.
  it "proves no member missing from a class whose signature is a skeleton" do
    reader = 'Gem::Package::TarReader.new(StringIO.new(""))'

    expect(bound("rows(#{reader}, pk.any) { |v| Rigor.dump_type(v) }")).to eq(["Dynamic[top]"])
  end

  it "shadows the receiver's type variable with the method's own, nested in a parameter or with no argument" do
    expect(errors_on('Box.int.nested(["s"]) { |v| v.upcase }')).to eq(["call.undefined-method"])
    source = "Box.int.noarg { |v| Rigor.dump_type(v) }\n"
    dumped = analyze(source, sig: sig).diagnostics.select { |d| d.rule.to_s == "dump.type" }

    expect(dumped.map(&:message)).to eq(["dump_type: Dynamic[top]"])
  end

  def errors_on(source) = analyze("#{source}\n", sig: sig).diagnostics.select(&:error?).map(&:rule)
end
