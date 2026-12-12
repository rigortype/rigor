# frozen_string_literal: true

# Issue #3447 — a `when C` class guard narrows the falsey edge as if `C === x` were `Module#===`,
# even when `C` (or an ancestor's singleton class) defines its own `self.===`. Ruby promises
# nothing then: `Foo === foo` with `def self.===(other) = false` never matches, so the `else` is
# reachable and the case value keeps its `nil` arm. A class guard now narrows only when `C.===`
# resolves to `Module#===` — on either edge, since a custom `===` may answer truthy for
# non-members as readily as falsey for members. The plain-class control keeps the exhaustive
# behaviour, so the rule is narrowed, not disabled.

require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/configuration"

RSpec.describe "a when guard over a class with its own self.=== (#3447)" do
  def run_files(files, sig_files = {})
    FileUtils.mkdir_p("lib")
    files.each { |name, source| File.write(File.join("lib", name), source) }
    unless sig_files.empty?
      FileUtils.mkdir_p("sig")
      sig_files.each { |name, source| File.write(File.join("sig", name), source) }
    end
    configuration = Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib], "workers" => 0)
    )
    guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[lib])
  end

  def rules_for(source, sig: {})
    run_files({ "demo.rb" => source }, sig).diagnostics.map(&:qualified_rule).reject { |r| r == "dump.type" }
  end

  def dumps_for(source, sig: {})
    run_files({ "demo.rb" => source }, sig).diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message)
  end

  around do |example|
    Dir.mktmpdir("rigor-case-guard-self-eq-") { |dir| Dir.chdir(dir) { example.run } }
  end

  it "keeps the else of a case over a self.=== class reachable and the subject unsubtracted" do
    source = <<~RUBY
      class Foo
        def self.===(other) = false
      end

      def probe
        foo = Foo.new
        case foo
        when Foo then 1
        else
          Rigor.dump_type(foo)
        end
      end
    RUBY

    expect(rules_for(source)).not_to include("flow.unreachable-clause")
    expect(dumps_for(source)).to eq(["dump_type: Foo"])
  end

  it "keeps the nil arm of an exhaustive-looking case over a self.=== class" do
    source = <<~RUBY
      class Foo
        def self.===(other) = false
      end

      foo = Foo.new
      r = case foo
          when Foo then "f"
          end
      Rigor.dump_type(r)
    RUBY

    expect(dumps_for(source)).to eq(['dump_type: "f"?'])
  end

  it "honours a self.=== defined on an ancestor's singleton class" do
    source = <<~RUBY
      class Base
        def self.===(other) = false
      end

      class Sub < Base
      end

      def probe
        sub = Sub.new
        case sub
        when Sub then 1
        else
          Rigor.dump_type(sub)
        end
      end
    RUBY

    expect(rules_for(source)).not_to include("flow.unreachable-clause")
    expect(dumps_for(source)).to eq(["dump_type: Sub"])
  end

  it "does not narrow the truthy edge either under a custom self.===" do
    source = <<~RUBY
      class Foo
        def self.===(other) = true
      end

      def probe(x)
        case x
        when Foo then Rigor.dump_type(x)
        end
      end
    RUBY

    expect(dumps_for(source)).to eq(["dump_type: Dynamic[top]"])
  end

  # The custom must not fold to a constant (review): `= false` lets the typer fold the whole
  # `if` condition and the branches are taken by value, so the narrowing gate is never consulted
  # and the example would pass with the gate deleted. `other.is_a?(String)` stays opaque.
  it "keeps the if-form Foo === x falsey edge unsubtracted" do
    source = <<~RUBY
      class Foo
        def self.===(other) = other.is_a?(String)
      end

      def probe
        foo = Foo.new
        if Foo === foo
          1
        else
          Rigor.dump_type(foo)
        end
      end
    RUBY

    expect(dumps_for(source)).to eq(["dump_type: Foo"])
  end

  it "honours a define_singleton_method(:===) outside the class body" do
    source = <<~RUBY
      class Foo
      end

      Foo.define_singleton_method(:===) { |other| other.is_a?(String) }

      def probe
        foo = Foo.new
        case foo
        when Foo then 1
        else
          Rigor.dump_type(foo)
        end
      end
    RUBY

    expect(rules_for(source)).not_to include("flow.unreachable-clause")
    expect(dumps_for(source)).to eq(["dump_type: Foo"])
  end

  it "honours a signature-declared self.=== on an RBS ancestor of a project subclass" do
    source = <<~RUBY
      class Sub < Base
      end

      def probe
        sub = Sub.new
        case sub
        when Sub then 1
        else
          Rigor.dump_type(sub)
        end
      end
    RUBY
    sig = { "base.rbs" => "class Base\n  def self.===: (untyped) -> bool\nend\n" }

    expect(rules_for(source, sig: sig)).not_to include("flow.unreachable-clause")
    expect(dumps_for(source, sig: sig)).to eq(["dump_type: Sub"])
  end

  it "keeps a value-position case arm over a self.=== class at maybe certainty" do
    source = <<~RUBY
      class Foo
        def self.===(other) = false
      end

      def probe
        foo = Foo.new
        Rigor.dump_type(case foo
                        when Foo then "f"
                        end)
      end
    RUBY

    expect(dumps_for(source)).to eq(['dump_type: "f"?'])
  end

  it "keeps the exhaustive behaviour for a plain class with no self.=== override" do
    source = <<~RUBY
      class Bar
      end

      def probe
        bar = Bar.new
        case bar
        when Bar then 1
        else bar
        end
      end

      bar = Bar.new
      r = case bar
          when Bar then "f"
          end
      Rigor.dump_type(r)
    RUBY

    expect(rules_for(source)).to include("flow.unreachable-clause")
    expect(dumps_for(source)).to eq(['dump_type: "f"'])
  end

  # Round 2 — a foreign `def C.===` files no per-class table; its object-singleton envelope declines.
  it "honours a def C.=== written outside the class body" do
    source = <<~RUBY
      class Baz3447
      end

      def Baz3447.===(other) = false

      def probe
        b = Baz3447.new
        case b
        when Baz3447 then 1
        else
          Rigor.dump_type(b)
        end
      end
    RUBY

    expect(rules_for(source)).not_to include("flow.unreachable-clause")
    expect(dumps_for(source)).to eq(["dump_type: Baz3447"])
  end

  it "honours a def C.=== written in another file" do
    result = run_files(
      { "a.rb" => "class Bar3447\nend\n\ndef Bar3447.===(other) = false\n",
        "b.rb" => <<~RUBY }
          def probe
            b = Bar3447.new
            case b
            when Bar3447 then 1
            else
              Rigor.dump_type(b)
            end
          end
        RUBY
    )

    expect(result.diagnostics.map(&:qualified_rule)).not_to include("flow.unreachable-clause")
    expect(result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message))
      .to eq(["dump_type: Bar3447"])
  end

  it "honours a def === inside C.singleton_class.class_eval" do
    source = <<~RUBY
      class E3447
      end

      E3447.singleton_class.class_eval do
        def ===(other)
          false
        end
      end

      def probe
        e = E3447.new
        case e
        when E3447 then 1
        else
          Rigor.dump_type(e)
        end
      end
    RUBY

    expect(rules_for(source)).not_to include("flow.unreachable-clause")
    expect(dumps_for(source)).to eq(["dump_type: E3447"])
  end

  it "honours a cross-file define_singleton_method(:===)" do
    result = run_files(
      { "a.rb" => "class Foo3447\nend\n\nFoo3447.define_singleton_method(:===) { |other| false }\n",
        "b.rb" => <<~RUBY }
          def probe
            foo = Foo3447.new
            case foo
            when Foo3447 then 1
            else
              Rigor.dump_type(foo)
            end
          end
        RUBY
    )

    expect(result.diagnostics.map(&:qualified_rule)).not_to include("flow.unreachable-clause")
    expect(result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message))
      .to eq(["dump_type: Foo3447"])
  end

  # Round 2 — extend grafts the module's instance === onto the class; include does not touch C.===.
  it "declines the guard when an RBS-only extended module declares ===" do
    source = <<~RUBY
      class C3447
        extend M3447
      end

      def probe
        c = C3447.new
        case c
        when C3447 then 1
        else
          Rigor.dump_type(c)
        end
      end
    RUBY

    expect(rules_for(source, sig: { "m.rbs" => "module M3447\n  def ===: (untyped) -> bool\nend\n" }))
      .not_to include("flow.unreachable-clause")
    expect(dumps_for(source, sig: { "m.rbs" => "module M3447\n  def ===: (untyped) -> bool\nend\n" }))
      .to eq(["dump_type: C3447"])
  end

  it "still narrows the guard when an included RBS-only module declares self.===" do
    source = <<~RUBY
      class D3447
        include N3447
      end

      def probe
        d = D3447.new
        case d
        when D3447 then 1
        else
          Rigor.dump_type(d)
        end
      end
    RUBY

    expect(rules_for(source, sig: { "n.rbs" => "module N3447\n  def self.===: (untyped) -> bool\nend\n" }))
      .to include("flow.unreachable-clause")
  end

  # Round 2 — ClauseCoverage: a declined custom === covers nothing, and is itself never proven covered.
  it "does not let a declined custom === cover a later clause" do
    source = <<~RUBY
      class BaseC8
        def self.===(other) = false
      end
      class ExtraC8 < BaseC8
        def self.===(other) = other.is_a?(ExtraC8)
      end
      class OtherC8
      end

      class FPC8
        def make = ExtraC8.new
      end

      m8 = FPC8.new.make
      case m8
      when BaseC8 then 1
      when nil then 2
      when OtherC8 then 3
      when ExtraC8 then 4
      end
    RUBY

    expect(rules_for(source, sig: { "f.rbs" => "class FPC8\n  def make: () -> (OtherC8 | nil)\nend\n" }))
      .not_to include("flow.unreachable-clause")
  end

  it "does not prove a later clause covered when its own === is custom (when and in)" do
    when_source = <<~RUBY
      class LateBase
      end
      class LateCustom < LateBase
        def self.===(other) = !other.nil?
      end
      class SneakyLate
      end

      class FPLate
        def make = SneakyLate.new
      end

      ml = FPLate.new.make
      case ml
      when LateBase then 1
      when LateCustom then 2
      end
    RUBY
    in_source = when_source.gsub("when LateBase", "in LateBase").gsub("when LateCustom", "in LateCustom")
                           .gsub("LateBase", "LateBaseI").gsub("LateCustom", "LateCustomI")
                           .gsub("SneakyLate", "SneakyLateI").gsub("FPLate", "FPLateI").gsub("ml", "mi")

    expect(rules_for(when_source, sig: { "f.rbs" => "class FPLate\n  def make: () -> LateBase\nend\n" }))
      .not_to include("flow.unreachable-clause")
    expect(rules_for(in_source, sig: { "f.rbs" => "class FPLateI\n  def make: () -> LateBaseI\nend\n" }))
      .not_to include("flow.unreachable-clause")
  end

  it "declines the bare in-pattern guard under a custom self.===" do
    source = <<~RUBY
      class Foo3447
        def self.===(other) = false
      end

      def probe
        foo = Foo3447.new
        case foo
        in Foo3447 then 1
        else
          Rigor.dump_type(foo)
        end
      end
    RUBY

    expect(rules_for(source)).not_to include("flow.unreachable-clause")
    expect(dumps_for(source)).to eq(["dump_type: Foo3447"])
  end

  it "declines the guard under an unnamed extend" do
    source = <<~RUBY
      def mods3447
        [Enumerable]
      end

      class U2
        extend mods3447.first
      end

      def probe
        u = U2.new
        case u
        when U2 then 1
        else
          Rigor.dump_type(u)
        end
      end
    RUBY

    expect(rules_for(source)).not_to include("flow.unreachable-clause")
    expect(dumps_for(source)).to eq(["dump_type: U2"])
  end
end
