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

  let(:record_plain) do
    record_custom.gsub("BaseD3447", "PBaseD3447").gsub("def self.===(other) = false\n", "")
                 .gsub("SubD3447", "PSubD3447").gsub("OtherD3447", "POtherD3447")
                 .gsub("FPDC3447", "PFPDC3447").gsub("\bd\b", "pd")
  end
  # Round 3 — the record skip isolated: a declined custom base covers nothing, so the later
  # plain subclass clause is reachable; the plain-base control still fires unreachable.
  let(:record_custom) do
    <<~RUBY
      class BaseD3447
        def self.===(other) = false
      end
      class SubD3447 < BaseD3447
      end
      class OtherD3447
      end

      class FPDC3447
        def make = SubD3447.new
      end

      d = FPDC3447.new.make
      case d
      when BaseD3447 then 1
      when nil then 2
      when OtherD3447 then 3
      when SubD3447 then 4
      end
    RUBY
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

  # Round 3 — a `define_method` on the singleton class, by any spelling an eval body or a
  # direct call runs it, declines the guard like the `def` forms do; computed names decline
  # through the open-singleton-names mark.
  it "honours define_method on the singleton class in an eval block, cross-file" do
    result = run_files(
      { "a.rb" => "class CEDM3447\nend\n\nCEDM3447.singleton_class.class_eval do\n  " \
                  "define_method(:===) { |other| false }\nend\n",
        "b.rb" => <<~RUBY }
          def probe
            c = CEDM3447.new
            case c
            when CEDM3447 then 1
            else
              Rigor.dump_type(c)
            end
          end
        RUBY
    )

    expect(result.diagnostics.map(&:qualified_rule)).not_to include("flow.unreachable-clause")
    expect(result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message))
      .to eq(["dump_type: CEDM3447"])
  end

  it "honours define_method on the singleton class via instance_eval, cross-file" do
    result = run_files(
      { "a.rb" => "class IEDM3447\nend\n\nIEDM3447.singleton_class.instance_eval do\n  " \
                  "define_method(:===) { |other| false }\nend\n",
        "b.rb" => <<~RUBY }
          def probe
            c = IEDM3447.new
            case c
            when IEDM3447 then 1
            else
              Rigor.dump_type(c)
            end
          end
        RUBY
    )

    expect(result.diagnostics.map(&:qualified_rule)).not_to include("flow.unreachable-clause")
    expect(result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message))
      .to eq(["dump_type: IEDM3447"])
  end

  it "honours singleton_class.send(:define_method, :===)" do
    source = <<~RUBY
      class SDSM3447
      end

      SDSM3447.singleton_class.send(:define_method, :===) { |other| other.is_a?(String) }

      def probe
        c = SDSM3447.new
        case c
        when SDSM3447 then 1
        else
          Rigor.dump_type(c)
        end
      end
    RUBY

    expect(rules_for(source)).not_to include("flow.unreachable-clause")
    expect(dumps_for(source)).to eq(["dump_type: SDSM3447"])
  end

  # Round 4 — a send-spelled constant define_singleton_method files and censuses like
  # the direct spelling: cross-file through the envelope, same-file through the census.
  it "honours a send-spelled cross-file define_singleton_method(:===)" do
    result = run_files(
      { "a.rb" => "class SF3447\nend\n\nSF3447.send(:define_singleton_method, :===) { |other| false }\n",
        "b.rb" => <<~RUBY }
          def probe
            c = SF3447.new
            case c
            when SF3447 then 1
            else
              Rigor.dump_type(c)
            end
          end
        RUBY
    )

    expect(result.diagnostics.map(&:qualified_rule)).not_to include("flow.unreachable-clause")
    expect(result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message))
      .to eq(["dump_type: SF3447"])
  end

  it "honours a send-spelled same-file define_singleton_method(:===)" do
    source = <<~RUBY
      class SSF3447
      end

      SSF3447.send(:define_singleton_method, :===) { |other| false }

      def probe
        c = SSF3447.new
        case c
        when SSF3447 then 1
        else
          Rigor.dump_type(c)
        end
      end
    RUBY

    expect(rules_for(source)).not_to include("flow.unreachable-clause")
    expect(dumps_for(source)).to eq(["dump_type: SSF3447"])
  end

  # Round 4 — the eval walk stops at a definer body and at nested evals: a define_method
  # inside another define_method's body installs only when that method runs, so the guard
  # still narrows; a plain block body in the eval still runs at eval time and declines.
  it "narrows past a define_method nested in a definer body in an eval block" do
    result = run_files(
      { "a.rb" => "class NDM3447\nend\n\nNDM3447.singleton_class.class_eval do\n  " \
                  "define_method(:helper) { define_method(:===) { |other| false } }\nend\n",
        "b.rb" => <<~RUBY }
          def probe
            c = NDM3447.new
            case c
            when NDM3447 then 1
            else
              Rigor.dump_type(c)
            end
          end
        RUBY
    )

    expect(result.diagnostics.map(&:qualified_rule)).to include("flow.unreachable-clause")
  end

  it "honours a define_method in a plain block inside an eval block, cross-file" do
    result = run_files(
      { "a.rb" => "class EBM3447\nend\n\nEBM3447.singleton_class.class_eval do\n  " \
                  "[1].each { define_method(:===) { |other| false } }\nend\n",
        "b.rb" => <<~RUBY }
          def probe
            c = EBM3447.new
            case c
            when EBM3447 then 1
            else
              Rigor.dump_type(c)
            end
          end
        RUBY
    )

    expect(result.diagnostics.map(&:qualified_rule)).not_to include("flow.unreachable-clause")
    expect(result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message))
      .to eq(["dump_type: EBM3447"])
  end

  # Round 5 — computed send dispatch, self-send DSM, nested bare evals and send-spelled
  # singleton evals all define a real custom === and decline the guard.
  it "honours a computed-dispatch send define_singleton_method(:===), cross-file" do
    result = run_files(
      { "a.rb" => "class CDF3447\nend\n\nCDF3447.send(ARGV[0].to_sym, :===) { |other| false }\n",
        "b.rb" => <<~RUBY }
          def probe
            c = CDF3447.new
            case c
            when CDF3447 then 1
            else
              Rigor.dump_type(c)
            end
          end
        RUBY
    )

    expect(result.diagnostics.map(&:qualified_rule)).not_to include("flow.unreachable-clause")
    expect(result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message))
      .to eq(["dump_type: CDF3447"])
  end

  it "honours a self-send define_singleton_method in the class body, cross-file" do
    result = run_files(
      { "a.rb" => "class SSD3447\n  send(:define_singleton_method, :===) { |other| false }\nend\n",
        "b.rb" => <<~RUBY }
          def probe
            c = SSD3447.new
            case c
            when SSD3447 then 1
            else
              Rigor.dump_type(c)
            end
          end
        RUBY
    )

    expect(result.diagnostics.map(&:qualified_rule)).not_to include("flow.unreachable-clause")
    expect(result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message))
      .to eq(["dump_type: SSD3447"])
  end

  it "honours a define_method in a nested bare class_eval in a singleton eval, cross-file" do
    result = run_files(
      { "a.rb" => "class NE3447\nend\n\nNE3447.singleton_class.class_eval do\n  " \
                  "class_eval { define_method(:===) { |other| false } }\nend\n",
        "b.rb" => <<~RUBY }
          def probe
            c = NE3447.new
            case c
            when NE3447 then 1
            else
              Rigor.dump_type(c)
            end
          end
        RUBY
    )

    expect(result.diagnostics.map(&:qualified_rule)).not_to include("flow.unreachable-clause")
    expect(result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message))
      .to eq(["dump_type: NE3447"])
  end

  it "honours a send-spelled singleton class_eval with define_method, cross-file" do
    result = run_files(
      { "a.rb" => "class SE3447\nend\n\nSE3447.singleton_class.send(:class_eval) do\n  " \
                  "define_method(:===) { |other| false }\nend\n",
        "b.rb" => <<~RUBY }
          def probe
            c = SE3447.new
            case c
            when SE3447 then 1
            else
              Rigor.dump_type(c)
            end
          end
        RUBY
    )

    expect(result.diagnostics.map(&:qualified_rule)).not_to include("flow.unreachable-clause")
    expect(result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message))
      .to eq(["dump_type: SE3447"])
  end

  it "honours a def === in a send-spelled singleton class_eval, cross-file" do
    result = run_files(
      { "a.rb" => "class SED3447\nend\n\nSED3447.singleton_class.send(:class_eval) do\n  " \
                  "def ===(other) = false\nend\n",
        "b.rb" => <<~RUBY }
          def probe
            c = SED3447.new
            case c
            when SED3447 then 1
            else
              Rigor.dump_type(c)
            end
          end
        RUBY
    )

    expect(result.diagnostics.map(&:qualified_rule)).not_to include("flow.unreachable-clause")
    expect(result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message))
      .to eq(["dump_type: SED3447"])
  end

  # Round 5 (M2) — the walk stops at a nested eval on another constant and skips definer
  # calls on non-self receivers: neither defines on the outer singleton class, so the
  # guard still narrows.
  it "narrows past a define_method in a nested eval on another constant" do
    result = run_files(
      { "a.rb" => "class Other3447\nend\n\nclass NEO3447\nend\n\n" \
                  "NEO3447.singleton_class.class_eval do\n  " \
                  "Other3447.singleton_class.class_eval { define_method(:===) { |o| false } }\nend\n",
        "b.rb" => <<~RUBY }
          def probe
            c = NEO3447.new
            case c
            when NEO3447 then 1
            else
              Rigor.dump_type(c)
            end
          end
        RUBY
    )

    expect(result.diagnostics.map(&:qualified_rule)).to include("flow.unreachable-clause")
  end

  it "narrows past a constant-receiver define_method in a singleton eval body" do
    result = run_files(
      { "a.rb" => "class Other3447\nend\n\nclass NSR3447\nend\n\n" \
                  "NSR3447.singleton_class.class_eval do\n  " \
                  "Other3447.define_method(:===) { |o| false }\nend\n",
        "b.rb" => <<~RUBY }
          def probe
            c = NSR3447.new
            case c
            when NSR3447 then 1
            else
              Rigor.dump_type(c)
            end
          end
        RUBY
    )

    expect(result.diagnostics.map(&:qualified_rule)).to include("flow.unreachable-clause")
  end

  # Round 6 — computed-name twins: a self-send DSM with a computed name opens the
  # singleton side; a computed dispatch on the singleton class opens it too.
  it "declines the guard under a self-send DSM with a computed name, cross-file" do
    result = run_files(
      { "a.rb" => "class CNM3447\n  send(:define_singleton_method, ARGV[0].to_sym) { |other| false }\nend\n",
        "b.rb" => <<~RUBY }
          def probe
            c = CNM3447.new
            case c
            when CNM3447 then 1
            else
              Rigor.dump_type(c)
            end
          end
        RUBY
    )

    expect(result.diagnostics.map(&:qualified_rule)).not_to include("flow.unreachable-clause")
    expect(result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message))
      .to eq(["dump_type: CNM3447"])
  end

  it "declines the guard under a computed-dispatch singleton_class send, cross-file" do
    result = run_files(
      { "a.rb" => "class CDS3447\nend\n\nCDS3447.singleton_class.send(ARGV[0].to_sym, :===) { |o| false }\n",
        "b.rb" => <<~RUBY }
          def probe
            c = CDS3447.new
            case c
            when CDS3447 then 1
            else
              Rigor.dump_type(c)
            end
          end
        RUBY
    )

    expect(result.diagnostics.map(&:qualified_rule)).not_to include("flow.unreachable-clause")
    expect(result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message))
      .to eq(["dump_type: CDS3447"])
  end

  # Round 6 — same-file computed-dispatch singleton_class send declines (envelope and
  # census both read it; the census-only arm is pinned by the CEN3447 example below).
  it "declines the guard under a same-file computed-dispatch singleton_class send" do
    source = <<~RUBY
      class CDSF3447
      end

      CDSF3447.singleton_class.send(ARGV[0].to_sym, :===) { |other| false }

      def probe
        c = CDSF3447.new
        case c
        when CDSF3447 then 1
        else
          Rigor.dump_type(c)
        end
      end
    RUBY

    expect(rules_for(source)).not_to include("flow.unreachable-clause")
    expect(dumps_for(source)).to eq(["dump_type: CDSF3447"])
  end

  # Round 6 (F6, kept) — a block-carrying computed send may replace a known singleton
  # method, so the call reads Dynamic rather than the stale recorded body.
  it "reads Dynamic for a method a block-carrying computed send may replace" do
    source = <<~RUBY
      class DSB3447
        def self.known = 1
        send(ARGV[0].to_sym, :known) { "s" }
      end

      def probe
        Rigor.dump_type(DSB3447.known)
      end
    RUBY

    expect(dumps_for(source)).to eq(["dump_type: Dynamic[top]"])
  end

  # Round 7 — a send-spelled eval on a constant receiver walks as an eval: its
  # `def self.===` lands on the constant's singleton side and declines the guard.
  it "honours a def self.=== in a send-spelled constant class_eval, cross-file" do
    result = run_files(
      { "a.rb" => "class SCE3447\nend\n\nSCE3447.send(:class_eval) { def self.===(other) = false }\n",
        "b.rb" => <<~RUBY }
          def probe
            c = SCE3447.new
            case c
            when SCE3447 then 1
            else
              Rigor.dump_type(c)
            end
          end
        RUBY
    )

    expect(result.diagnostics.map(&:qualified_rule)).not_to include("flow.unreachable-clause")
    expect(result.diagnostics.select { |d| d.qualified_rule == "dump.type" }.map(&:message))
      .to eq(["dump_type: SCE3447"])
  end

  # Round 7 (F4) — a def under a send-spelled singleton eval inside another class body
  # lands on the singleton's singleton, never the lexical owner: no phantom slot.
  it "narrows past a def self.=== in a nested send-spelled singleton eval" do
    result = run_files(
      { "a.rb" => "class InnerF43447\nend\n\nclass OuterF43447\n  " \
                  "InnerF43447.singleton_class.send(:class_eval) { def self.===(other) = false }\nend\n",
        "b.rb" => <<~RUBY }
          def probe
            c = OuterF43447.new
            case c
            when OuterF43447 then 1
            else
              Rigor.dump_type(c)
            end
          end
        RUBY
    )

    expect(result.diagnostics.map(&:qualified_rule)).to include("flow.unreachable-clause")
  end

  # Round 7 (F5) — a computed-dispatch send naming === on an unrelated local declines
  # the same-file guard through the census alone (no envelope names the class).
  it "declines the guard under a same-file computed send naming === on a local" do
    source = <<~RUBY
      class CEN3447
      end

      CEN3447.new.send(ARGV[0].to_sym, :===) { |other| false }

      def probe
        c = CEN3447.new
        case c
        when CEN3447 then 1
        else
          Rigor.dump_type(c)
        end
      end
    RUBY

    expect(rules_for(source)).not_to include("flow.unreachable-clause")
    expect(dumps_for(source)).to eq(["dump_type: CEN3447"])
  end

  # Round 7 (F3) — computed dispatch with a literal name files per-name: a sibling
  # singleton method keeps its recorded body.
  it "keeps a sibling singleton method a computed-dispatch send does not name" do
    source = <<~RUBY
      class F3P3447
        def self.other = 2
      end

      F3P3447.send(ARGV[0].to_sym, :known) { "s" }

      def probe
        Rigor.dump_type(F3P3447.other)
      end
    RUBY

    expect(dumps_for(source)).to eq(["dump_type: 2"])
  end

  it "declines the guard under a computed-name define_singleton_method" do
    source = <<~RUBY
      class CDG13447
      end

      meth_name3447 = ARGV[0].to_sym

      CDG13447.define_singleton_method(meth_name3447) { |other| false }

      def probe
        c = CDG13447.new
        case c
        when CDG13447 then 1
        else
          Rigor.dump_type(c)
        end
      end
    RUBY

    expect(rules_for(source)).not_to include("flow.unreachable-clause")
    expect(dumps_for(source)).to eq(["dump_type: CDG13447"])
  end

  it "does not let a declined custom clause cover a later plain subclass clause" do
    expect(rules_for(record_custom, sig: { "f.rbs" => "class FPDC3447\n  def make: () -> (OtherD3447 | nil)\nend\n" }))
      .not_to include("flow.unreachable-clause")
    expect(rules_for(record_plain, sig: { "f.rbs" => "class PFPDC3447\n  def make: () -> (POtherD3447 | nil)\nend\n" }))
      .to include("flow.unreachable-clause")
  end

  # Round 3 — precision narrow sides: an RBS module declaring no `===` answers from Kernel
  # (the universal default), and a foreign definer on an extended module's own singleton is
  # never inherited through `extend`; both guards still narrow.
  it "still narrows the guard when an extended RBS module declares no ===" do
    source = <<~RUBY
      class CEmpty3447
        extend MEmpty3447
      end

      def probe
        c = CEmpty3447.new
        case c
        when CEmpty3447 then 1
        else
          Rigor.dump_type(c)
        end
      end
    RUBY

    expect(rules_for(source, sig: { "m.rbs" => "module MEmpty3447\nend\n" }))
      .to include("flow.unreachable-clause")
  end

  it "still narrows the guard under a foreign definer on an extended module's singleton" do
    source = <<~RUBY
      module OMod3447
      end

      def OMod3447.===(other) = false

      class OCls3447
        extend OMod3447
      end

      def probe
        c = OCls3447.new
        case c
        when OCls3447 then 1
        else
          Rigor.dump_type(c)
        end
      end
    RUBY

    expect(rules_for(source)).to include("flow.unreachable-clause")
  end
end
