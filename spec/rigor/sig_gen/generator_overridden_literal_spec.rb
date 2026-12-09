# frozen_string_literal: true

require "fileutils"
require "tmpdir"

# Issue #3777 — sig-gen wrote `def directed?: () -> false` for rgl's `Graph#directed?`, a module default the
# including classes override with `true`. The engine declines to fold a self-call to such a method
# (`ExpressionTyper#degrade_if_overridable`), and the generated declaration restored that fold for every receiver. A
# value-pinned return of a method a related project class or module redefines is widened to its class.
RSpec.describe Rigor::SigGen::Generator do
  let(:tmpdir) { Dir.mktmpdir }

  after { FileUtils.remove_entry(tmpdir) }

  def write_fixture(rel_path, contents)
    full = File.join(tmpdir, rel_path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, contents)
    full
  end

  def run_over(paths)
    configuration = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge("paths" => paths))
    described_class.new(configuration: configuration, paths: paths).run
  end

  def outcome(candidates, class_name, method_name, kind = :instance)
    candidate = candidates.find do |c|
      c.class_name == class_name && c.method_name == method_name && c.kind == kind
    end
    candidate.classification == Rigor::SigGen::Classification::SKIPPED ? candidate.skip_reason : candidate.rbs
  end

  # The rgl shape: a module default, a class including it through another module that overrides it, and a subclass
  # of that class overriding it back.
  it "widens a module default that an includer overrides, and keeps the literal nothing overrides" do
    path = write_fixture("lib/graph.rb", <<~RUBY)
      module RGL
        module Graph
          def directed? = false
        end
        module MutableGraph
          include Graph
        end
        class DirectedAdjacencyGraph
          include MutableGraph
          def directed? = true
        end
        class AdjacencyGraph < DirectedAdjacencyGraph
          def directed? = false
        end
      end
    RUBY

    candidates = run_over([path])

    expect(outcome(candidates, "RGL::Graph", :directed?)).to eq("def directed?: () -> (false | true)")
    expect(outcome(candidates, "RGL::DirectedAdjacencyGraph", :directed?)).to eq("def directed?: () -> (false | true)")
    expect(outcome(candidates, "RGL::AdjacencyGraph", :directed?)).to eq("def directed?: () -> false")
  end

  it "widens an integer literal and a tuple of literals, keeping the tuple's shape" do
    path = write_fixture("lib/codec.rb", <<~RUBY)
      class Codec
        def version = 1
        def pair = [1, :a]
      end
      class CodecV2 < Codec
        def version = 2
        def pair = [2, :b]
      end
    RUBY

    candidates = run_over([path])

    expect(outcome(candidates, "Codec", :version)).to eq("def version: () -> Integer")
    expect(outcome(candidates, "Codec", :pair)).to eq("def pair: () -> [Integer, Symbol]")
  end

  it "widens a singleton method a subclass's singleton overrides" do
    path = write_fixture("lib/loader.rb", <<~RUBY)
      class Loader
        def self.remote? = false
      end
      class HttpLoader < Loader
        def self.remote? = true
      end
    RUBY

    candidates = run_over([path])

    expect(outcome(candidates, "Loader", :remote?, :singleton)).to eq("def self.remote?: () -> (false | true)")
  end

  # The engine's gate counts only a related class's or module's own `def`; #3029's reading also counts a
  # `define_method` and a module the class prepends, and the generated line would fold either just the same.
  it "widens a default a subclass overrides with `define_method`, or a prepended module overrides" do
    path = write_fixture("lib/base.rb", <<~RUBY)
      class Base
        def via_define = false
        def via_prepend = false
      end
      module PreMod
        def via_prepend = true
      end
      class Base
        prepend PreMod
      end
      class Sub < Base
        define_method(:via_define) { true }
      end
    RUBY

    candidates = run_over([path])

    expect(outcome(candidates, "Base", :via_define)).to eq("def via_define: () -> (false | true)")
    expect(outcome(candidates, "Base", :via_prepend)).to eq("def via_prepend: () -> (false | true)")
  end

  # The engine's reading alone: a class that prepends the module and defines the method itself counts as an override
  # of the module's method there, while #3029's reading sees the prepended module's `def` shadowing the class's.
  it "widens a module default a prepending class redefines, by the engine's reading" do
    path = write_fixture("lib/config.rb", <<~RUBY)
      module Defaults
        def level = 0
      end
      class Config
        prepend Defaults
        def level = 1
      end
    RUBY

    candidates = run_over([path])

    expect(outcome(candidates, "Defaults", :level)).to eq("def level: () -> Integer")
  end

  # Not a fix but the line drawn: `nil` has no class to widen to, so an overridden `nil` default is still proposed as
  # it is (the #744 guard withholds it when the override is not emitted).
  it "keeps an overridden `nil` default, which has no class to widen to" do
    path = write_fixture("lib/field.rb", <<~RUBY)
      class Field
        def target_class = nil
      end
      class RecordField < Field
        def target_class = :record
      end
    RUBY

    candidates = run_over([path])

    expect(outcome(candidates, "Field", :target_class)).to eq("def target_class: () -> nil")
  end

  it "keeps the literal of a method only a reopening of its own class redefines" do
    path = write_fixture("lib/flag.rb", <<~RUBY)
      class Flag
        def on? = false
      end
      class Flag
        def on? = false
      end
    RUBY

    candidates = run_over([path])

    expect(outcome(candidates, "Flag", :on?)).to eq("def on?: () -> false")
  end
end
