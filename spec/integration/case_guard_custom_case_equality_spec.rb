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
end
