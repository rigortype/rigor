# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# #1730. A module `extend`ed onto N can reshape N's INSTANCE side: its `def self.extended(base) = base.include(Y)`
# runs against N at the `extend`, and its instance `def included(o) = o.include(Z)` becomes N's own hook and runs
# against N's includers. Neither is a fact of the tables, and the extended module sits on N's singleton chain, so
# N's instance readers used to answer as if nothing had moved: `call.wrong-arity` from `Base#greet` on a call Ruby
# answers from `Y#greet`. The resolution chain now marks N's instance side unpositioned (`"*"`) when a module N
# extends records `"*"` on its own instance side and defines such a hook, and the readers decline. The oracle for
# the warm cases is a full `--no-cache` run of the same tree; the driver is `IncrementalSession`.
RSpec.describe "a hook on an extended module — instance-side taint" do
  def configuration(dir) = Rigor::Configuration.new("paths" => [dir])

  def shared_environment = (@shared_environment ||= Rigor::Environment.for_project)

  def rows(list)
    list.select { |d| %w[call.wrong-arity call.undefined-method].include?(d.rule) }
        .map { |d| [File.basename(d.path), d.line, d.rule] }.sort
  end

  def full_run(dir)
    runner = Rigor::Analysis::Runner.new(configuration: configuration(dir), cache_store: nil,
                                         environment: shared_environment)
    rows(guarded_run(runner).diagnostics)
  end

  def cold(files)
    Dir.mktmpdir do |dir|
      files.each { |name, source| File.write(File.join(dir, name), source) }
      full_run(dir)
    end
  end

  let(:greeters) do
    "module Y\n  def greet(name) = name\nend\n\nclass Base\n  def greet = \"hi\"\nend\n"
  end

  describe "a cold run" do
    it "declines a call an `extended` hook's include answers" do
      cm = "module ClassMethods\n  def self.extended(base)\n    base.include(Y)\n  end\nend\n"
      expect(cold("g.rb" => greeters, "cm.rb" => cm,
                  "k.rb" => "class K < Base\n  extend ClassMethods\nend\nK.new.greet(\"bob\")\n")).to eq([])
    end

    it "declines a call on an includer of a module that extends one with an instance `included` hook" do
      hookish = "module Hookish\n  def included(o)\n    super\n    o.include(Y)\n  end\nend\n"
      user = "module N\n  extend Hookish\nend\n\nclass C < Base\n  include N\nend\nC.new.greet(\"bob\")\n"
      expect(cold("g.rb" => greeters, "h.rb" => hookish, "c.rb" => user)).to eq([])
    end

    it "puts a refinement in effect through a `using` of a module whose extended hook includes the refiner" do
      source = <<~RUBY
        module A
          refine(String) { def shout = upcase }
        end
        module CM
          def self.extended(base)
            base.include(A)
          end
        end
        module D
          extend CM
        end
        using D
        "a".shout
      RUBY
      expect(cold("u.rb" => source)).to eq([])
    end

    it "still reports when the extended module's hook mixes nothing in" do
      cm = "module ClassMethods\n  def self.extended(base) = nil\nend\n"
      expect(cold("g.rb" => greeters, "cm.rb" => cm,
                  "k.rb" => "class K < Base\n  extend ClassMethods\nend\nK.new.greet(\"bob\")\n"))
        .to eq([["k.rb", 4, "call.wrong-arity"]])
    end

    # The mark makes a candidate-set read unknown and leaves every other reader on the chain's own order: master's
    # breadth-first order would find `Base::LIMIT` ahead of the `M::LIMIT` that `A` includes.
    it "leaves a constant lookup on the chain's order" do
      source = <<~RUBY
        module Y
          def other = 1
        end
        module M
          LIMIT = "str"
        end
        module A
          include M
        end
        class Base
          LIMIT = 1
        end
        module ClassMethods
          def self.extended(base)
            base.include(Y)
          end
        end
        class K < Base
          extend ClassMethods
          include A
          def run = LIMIT.upcase
        end
      RUBY
      expect(cold("k.rb" => source)).to eq([])
    end

    # #3581 — not the hook taint: a mixin on a method parameter may reach any class, so `Y#greet` is read as possibly
    # answering. Ruby 4.0.5 prints "bob" once `ClassMethods.setup(K)` runs, which no table can rule out.
    it "declines through the class-mixed mark when the extended module mixes into its parameter outside a hook" do
      cm = "module ClassMethods\n  def self.setup(base)\n    base.include(Y)\n  end\nend\n"
      k = "class K < Base\n  extend ClassMethods\nend\nClassMethods.setup(K)\nK.new.greet(\"bob\")\n"
      expect(cold("g.rb" => greeters, "cm.rb" => cm, "k.rb" => k))
        .to eq([])
    end
  end

  describe "a warm run" do
    let(:hooked) { "module ClassMethods\n  def self.extended(base)\n    base.include(Y)\n  end\nend\n" }
    let(:plain) { "module ClassMethods\n  def self.extended(base) = nil\nend\n" }
    let(:files) do
      {
        "g.rb" => greeters,
        "k.rb" => "class K < Base\n  extend ClassMethods\nend\n",
        "b.rb" => "K.new.greet(\"bob\")\n"
      }
    end

    def walk(initial, steps)
      Dir.mktmpdir do |dir|
        initial.each { |name, source| File.write(File.join(dir, name), source) }
        session = Rigor::Analysis::IncrementalSession.new(configuration: configuration(dir), paths: [dir],
                                                          environment: shared_environment)
        baseline = rows(guarded_baseline(session))
        expect(baseline).to eq(full_run(dir))
        steps.each do |edits|
          edits.each do |name, source|
            path = File.join(dir, name)
            source.nil? ? File.delete(path) : File.write(path, source)
          end
          yield rows(guarded_recheck(session).diagnostics), full_run(dir)
        end
      end
    end

    it "matches a cold run as the extended module's hook appears, goes and comes back" do
      colds = []
      steps = [{ "cm.rb" => hooked }, { "cm.rb" => plain }, { "cm.rb" => hooked }]
      walk(files.merge("cm.rb" => plain), steps) do |warm, cold|
        colds << cold
        expect(warm).to eq(cold)
      end
      expect(colds).to eq([[], [["b.rb", 1, "call.wrong-arity"]], []])
    end

    it "matches a cold run when a nearer module of the extended name appears and goes" do
      k = "module Outer\n  class K < Base\n    extend ClassMethods\n  end\nend\n"
      initial = files.merge("cm.rb" => hooked, "k.rb" => k, "b.rb" => "Outer::K.new.greet(\"bob\")\n")
      shadow = "module Outer\n  module ClassMethods\n  end\nend\n"
      colds = []
      walk(initial, [{ "s.rb" => shadow }, { "s.rb" => nil }]) do |warm, cold|
        colds << cold
        expect(warm).to eq(cold)
      end
      expect(colds).to eq([[["b.rb", 1, "call.wrong-arity"]], []])
    end

    it "matches a cold run when a new file reopens the extended module to add the hook" do
      reopen = "module ClassMethods\n  def self.extended(base)\n    base.include(Y)\n  end\nend\n"
      walk(files.merge("cm.rb" => "module ClassMethods\nend\n"), [{ "cm_hook.rb" => reopen }]) do |warm, cold|
        expect(cold).to eq([])
        expect(warm).to eq(cold)
      end
    end
  end
end
