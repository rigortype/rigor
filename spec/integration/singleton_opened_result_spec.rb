# frozen_string_literal: true

# Issue #3847 — `o.extend(M)` answers `o` with `M`'s methods on its singleton, and `o.tap { |x| x.extend(M) }` answers
# `o` after the block ran. Such a value is typed `Dynamic` over its class (`Inference::SingletonOpenedResult`), so a
# name the class lacks is not reported as undefined. Each line's comment is what CRuby 4.0 does with it.
require "spec_helper"

RSpec.describe "the value of an expression that extends its receiver (#3847)", type: :runner do
  let(:sig) do
    {
      "dog.rbs" => "class Dog\n  def bark: () -> String\nend\nmodule QuackMixin\n  def quack: () -> String\nend\n" \
                   "class Builder\nend\nclass Stamp\n  def extend: (untyped) -> Integer\nend\n" \
                   "class Gem3847\n  def extend: (untyped) -> self\nend\n"
    }
  end

  let(:defs) do
    <<~RUBY
      module QuackMixin
        def quack = "quack"
      end
      class Dog
        def bark = "w"
      end
      class Foo
        def foo_method = "s"
        def self.make = new.extend(QuackMixin)
      end
      class Builder
        def extend(_other) = 42
      end
      class Stamp
        def extend(_other) = 42
      end
    RUBY
  end

  # The 1-based lines, counted from the first line of `body`, that report `rule`.
  def lines(body, rule = "call.undefined-method")
    offset = defs.lines.size
    analyze("#{defs}#{body}", sig: sig).diagnostics
                                       .select { |d| d.rule == rule }.map { |d| d.line - offset }.sort
  end

  def mismatches(body)
    analyze("#{defs}#{body}", sig: sig).diagnostics.select { |d| d.rule == "assert.type-mismatch" }.map(&:message)
  end

  # Known limit (#3885): the `Dynamic` decline reads the class's own methods through `Dynamic` too, so their return
  # types, arity and argument types go unchecked on an extended value. Flip this when #3885 is fixed: CRuby raises on
  # every line below, `NoMethodError` (`String#zzz`) on the first two and `ArgumentError` on the last.
  describe "the class's own methods on an extended value (known limit, #3885)" do
    it "does not report what the class's own method returns, nor its arity" do
      body = "Foo.make.foo_method.zzz\nFoo.new.extend(QuackMixin).foo_method.zzz\nf = Foo.make\nf.foo_method(1)\n"

      expect([lines(body), lines(body, "call.wrong-arity")]).to eq([[], []])
    end

    # A method the class's RBS declares is still read through its signature (`Dog#bark`); one only the source
    # defines is not (`Foo#foo_method`, `"s"` without the extend).
    it "types a source-only method of the class as Dynamic" do
      body = "z = Dog.new.extend(QuackMixin)\nassert_type(\"String\", z.bark)\n" \
             "assert_type(\"Dynamic[top]\", Foo.make.foo_method)\n"

      expect(mismatches(body)).to eq([])
    end
  end

  describe "a `tap` block" do
    # Every line answers `quack` but the controls, which raise NoMethodError.
    {
      "send(:extend)" => "Dog.new.tap { |x| x.send(:extend, QuackMixin) }.quack",
      "public_send(:extend)" => "Dog.new.tap { |x| x.public_send(:extend, QuackMixin) }.quack",
      "an `it` parameter" => "Dog.new.tap { it.extend(QuackMixin) }.quack",
      "a numbered parameter" => "Dog.new.tap { _1.extend(QuackMixin) }.quack",
      "a singleton def" => "Dog.new.tap { |x| def x.quack = 1 }.quack",
      "class << x" => "Dog.new.tap { |x| class << x; def quack = 1; end }.quack",
      "define_singleton_method" => "Dog.new.tap { |x| x.define_singleton_method(:quack) { 1 } }.quack",
      "singleton_class.include" => "Dog.new.tap { |x| x.singleton_class.include(QuackMixin) }.quack",
      "an instance_eval that defines" => "Dog.new.tap { |x| x.instance_eval { def quack = 1 } }.quack",
      "an instance_eval given code" => "Dog.new.tap { |x| x.instance_eval(\"def quack = 1\") }.quack",
      "an instance_eval that includes on its singleton class" =>
        "Dog.new.tap { |x| x.instance_eval { singleton_class.include(QuackMixin) } }.quack",
      "singleton_class.send(:include)" => "Dog.new.tap { |x| x.singleton_class.send(:include, QuackMixin) }.quack",
      "a singleton_class.class_eval that defines" =>
        "Dog.new.tap { |x| x.singleton_class.class_eval { def quack = 1 } }.quack",
      "a class with its own extend" => "Builder.new.tap { |x| def x.qqq = 1 }.qqq"
    }.each do |label, line|
      it "is silent when the block opens its parameter with #{label}" do
        expect(lines("#{line}\n")).to eq([])
      end
    end

    {
      "another object's extend" => "o = Object.new\nDog.new.tap { |x| o.extend(QuackMixin) }.quack",
      "a shadowing inner parameter" => "Dog.new.tap { |x| [Object.new].each { |x| x.extend(QuackMixin) } }.quack",
      "a read of singleton_class" => "Dog.new.tap { |x| x.singleton_class.include?(QuackMixin) }.quack",
      "a bare singleton_class" => "Dog.new.tap { |x| x.singleton_class }.quack",
      "an instance_eval that only reads" => "Dog.new.tap { |x| x.instance_eval { @a } }.quack",
      # The review's qack shapes: each block defines nothing on `x`'s singleton.
      "a bare singleton_class read in an instance_eval" =>
        "Dog.new.tap { |x| x.instance_eval { singleton_class } }.quack",
      "a define_method in a Class.new body" =>
        "Dog.new.tap { |x| x.instance_eval { Class.new { define_method(:z) { 1 } } } }.quack",
      "an include in a Module.new body" =>
        "Dog.new.tap { |x| x.instance_eval { Module.new { include Comparable } } }.quack",
      "a def in a Struct.new body" => "Dog.new.tap { |x| x.instance_eval { Struct.new(:a) { def z = 1 } } }.quack",
      "a def in a class body" => "Dog.new.tap { |x| x.instance_eval { class Inner3847; def z = 1; end } }.quack",
      "an extend after a reassignment" => "Dog.new.tap { |x| x = Object.new; x.extend(QuackMixin) }.quack",
      "a singleton_class.send that defines nothing" => "Dog.new.tap { |x| x.singleton_class.send(:name) }.quack",
      "a singleton_class.instance_eval that only reads" =>
        "Dog.new.tap { |x| x.singleton_class.instance_eval { @a } }.quack",
      "an instance_exec with arguments only" => "Dog.new.tap { |x| x.instance_exec(1) { |a| a } }.quack",
      "an extend in a def's own parameter" => "Dog.new.tap { |x| def helper(x) = x.extend(QuackMixin) }.quack"
    }.each do |label, line|
      it "still reports when the block has only #{label}" do
        expect(lines("#{line}\n")).to eq([line.lines.size])
      end
    end
  end

  describe "a receiver dispatch widens to its class" do
    # Each answers `quack`.
    {
      "a String literal" => "\"lit\".extend(QuackMixin).quack",
      "a duplicated String" => "\"abc\".dup.extend(QuackMixin).quack",
      "an Array literal" => "[1, 2].extend(QuackMixin).quack",
      "a Hash literal" => "{ a: 1 }.extend(QuackMixin).quack",
      "a String in a tap" => "\"x\".dup.tap { |s| s.extend(QuackMixin) }.quack"
    }.each do |label, line|
      it "is silent on #{label}" do
        expect(lines("#{line}\n")).to eq([])
      end
    end

    it "is silent on an Array extended with MonitorMixin" do
      expect(lines("require \"monitor\"\nq = [].extend(MonitorMixin)\nq.synchronize { 1 }\n")).to eq([])
    end
  end

  describe "a class with an `extend` of its own" do
    it "keeps the report where the project defines it" do
      # NoMethodError: undefined method 'qqq' for an instance of Integer. Rigor reads the call as `Kernel#extend`
      # (`Builder`), and reports `qqq` on `Builder` as it does without the extend.
      expect(lines("Builder.new.extend(1).qqq\n")).to eq([1])
    end

    it "keeps the report where its signature answers something else" do
      # NoMethodError: undefined method 'qqq' for an instance of Integer.
      expect(lines("Stamp.new.extend(1).qqq\n")).to eq([1])
    end

    # A gem class whose signature gives it its own `extend` (no source here): its `extend` need not add methods.
    it "keeps the report where an RBS owner other than Kernel declares it" do
      expect(lines("Gem3847.new.extend(1).qqq\n")).to eq([1])
    end
  end
end
