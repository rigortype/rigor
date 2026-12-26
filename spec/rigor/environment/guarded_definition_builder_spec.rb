# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/environment"
require_relative "../../support/recursive_definition_cases"

# Issue #4148 — a module whose `singleton(…)` self type leads back to itself ran rbs's definition builder out of
# stack, which aborted every command. The build is now this class's definition-build failure.
RSpec.describe Rigor::Environment::GuardedDefinitionBuilder do
  needs_singleton_self_types = { skip: !RecursiveDefinitionCases::SINGLETON_SELF_TYPES && "rbs #{RBS::VERSION} has no such syntax" }

  let(:root) { Dir.mktmpdir("rigor-recursive-definition-") }

  after { FileUtils.rm_rf(root) }

  def write_signatures(source)
    FileUtils.mkdir_p(File.join(root, "sig"))
    File.write(File.join(root, "sig", "a.rbs"), source)
  end

  def environment_for(source)
    write_signatures(source)
    loader = RBS::EnvironmentLoader.new
    loader.add(path: Pathname(File.join(root, "sig")))
    RBS::Environment.from_loader(loader).resolve_type_names
  end

  def type_name(name)
    RBS::TypeName.parse("::#{name}")
  end

  describe "through the loader" do
    # Built on first use, after the example has written its signatures.
    let(:loader) do
      Rigor::Environment.for_project(root: root).rbs_loader.tap { |built| allow(built).to receive(:warn) }
    end

    def ask(name, side)
      if side == :instance
        loader.instance_method(class_name: name, method_name: :x)
      else
        loader.singleton_method(class_name: name, method_name: :x)
      end
    end

    RecursiveDefinitionCases::OVERFLOWING.each do |shape, (source, name, side)|
      it "makes #{shape} that class's build failure", **needs_singleton_self_types do
        write_signatures(source)

        expect(ask(name, side)).to be_nil
        expect(loader.definition_build_failures.map { |row| row.first(2) })
          .to eq([[name, "Rigor::Environment::RecursiveDefinitionError"]])
      end
    end

    RecursiveDefinitionCases::REPORTED_BY_RBS.each do |shape, (source, name, side)|
      it "leaves #{shape} to rbs's own error", **needs_singleton_self_types do
        write_signatures(source)

        expect(ask(name, side)).to be_nil
        expect(loader.definition_build_failures.map { |row| row.first(2) })
          .to eq([[name, "RBS::RecursiveAncestorError"]])
      end
    end

    it "builds a `singleton(T)` self type that nothing leads back from", **needs_singleton_self_types do
      write_signatures(RecursiveDefinitionCases::ACYCLIC)

      expect(loader.instance_method(class_name: "Other", method_name: :y)).not_to be_nil
      expect(loader.singleton_method(class_name: "Third", method_name: :z)).not_to be_nil
      expect(loader.singleton_method(class_name: "Sub", method_name: :table)).not_to be_nil
      expect(loader.definition_build_failures).to be_empty
    end
  end

  describe "the in-progress record" do
    let(:plain_class) { "class K\n  def x: () -> Integer\nend\n" }
    # A record is kept only in an env where a loop is possible, so one unrelated module has a singleton self type.
    let(:marker) { RecursiveDefinitionCases::SINGLETON_SELF_TYPES ? "module Marker : singleton(Object)\nend\n" : "" }
    let(:env) { environment_for(plain_class + marker) }
    let(:builder) { described_class.new(env: env) }

    def refused_by_a_build(builder)
      state = Rigor::TypingState.current
      state.open_capture
      begin
        builder.build_instance(type_name("K"))
      ensure
        refused, = state.close_capture
      end
      refused
    end

    # A push refuses every open capture (ADR-129), and typing builds definitions: with a push for every build the
    # `type_of` memo stored no entry whose typing met a class first.
    it "leaves a type_of capture alone in an env where no singleton self type can close a loop" do
      expect(refused_by_a_build(described_class.new(env: environment_for(plain_class)))).to be(false)
    end

    it "refuses a type_of capture where it keeps a record", **needs_singleton_self_types do
      expect(refused_by_a_build(builder)).to be(true)
    end

    it "forgets a build that raised, so the class builds afterwards" do
      allow(builder.ancestor_builder).to receive(:instance_ancestors).and_raise(SystemStackError)
      expect { builder.build_instance(type_name("K")) }.to raise_error(SystemStackError)

      allow(builder.ancestor_builder).to receive(:instance_ancestors).and_call_original
      expect(builder.build_instance(type_name("K")).methods).to include(:x)
    end

    it "does not read two threads building one class as a loop" do
      inside = Thread::Queue.new
      release = Thread::Queue.new
      allow(builder.ancestor_builder).to receive(:instance_ancestors).and_wrap_original do |original, name|
        if Thread.current[:held_build]
          inside << true
          release.pop
        end
        original.call(name)
      end

      held = Thread.new do
        Thread.current[:held_build] = true
        builder.build_instance(type_name("K")).methods.key?(:x)
      end
      begin
        inside.pop
        expect(builder.build_instance(type_name("K")).methods).to include(:x)
      ensure
        release << true
      end
      expect(held.value).to be(true)
    end

    it "does not read a build under another builder as a loop" do
      other = described_class.new(env: env)
      nested = nil
      allow(builder.ancestor_builder).to receive(:instance_ancestors).and_wrap_original do |original, name|
        nested ||= other.build_instance(type_name("K"))
        original.call(name)
      end

      expect(builder.build_instance(type_name("K")).methods).to include(:x)
      expect(nested.methods).to include(:x)
    end

    it "counts an alias and its target as one build", **needs_singleton_self_types do
      builder = described_class.new(env: environment_for("module M1 : singleton(M1)\nend\nmodule Also = M1\n"))

      expect { builder.build_instance(type_name("Also")) }.to raise_error(
        Rigor::Environment::RecursiveDefinitionError,
        "definition of ::M1 depends on itself: ::M1 -> singleton(::M1) -> ::M1"
      )
    end

    it "names the side, the class and the chain", **needs_singleton_self_types do
      source, = RecursiveDefinitionCases::OVERFLOWING.fetch("a self type naming a class that includes the module")
      builder = described_class.new(env: environment_for(source))

      expect { builder.build_singleton(type_name("K1")) }.to raise_error(RBS::DefinitionError) do |error|
        expect([error.side, error.type_name.to_s]).to eq([:singleton, "::K1"])
        expect(error.message)
          .to eq("definition of singleton(::K1) depends on itself: singleton(::K1) -> ::K1 -> singleton(::K1) " \
                 "(::M1 has the self type singleton(::K1))")
      end
    end

    it "names an extended module as well as an included one",
       **needs_singleton_self_types do
      builder = described_class.new(env: environment_for(<<~SIGNATURES))
        module M1 : singleton(K2)
        end
        class K1
          extend M1
        end
        module M2 : singleton(K1)
        end
        class K2
          include M2
        end
      SIGNATURES

      expect { builder.build_singleton(type_name("K1")) }.to raise_error(
        Rigor::Environment::RecursiveDefinitionError,
        "definition of singleton(::K1) depends on itself: " \
        "singleton(::K1) -> singleton(::K2) -> ::K2 -> singleton(::K1) " \
        "(::M1 has the self type singleton(::K2)) (::M2 has the self type singleton(::K1))"
      )
    end

    # `C` extends a module whose self type names `P`, but the chain goes from `singleton(C)` to `P` as its
    # superclass, not through `M`.
    it "names no module for a link that is no self type", **needs_singleton_self_types do
      builder = described_class.new(env: environment_for(<<~SIGNATURES))
        module M : singleton(P)
        end
        module N : singleton(C)
        end
        class P
          include N
        end
        class C < P
          extend M
        end
      SIGNATURES

      expect { builder.build_singleton(type_name("C")) }.to raise_error(
        Rigor::Environment::RecursiveDefinitionError,
        "definition of singleton(::C) depends on itself: singleton(::C) -> ::P -> singleton(::C) " \
        "(::N has the self type singleton(::C))"
      )
    end

    {
      "a module whose self type is a module" => [
        "module M1 : M2\nend\nmodule M2 : singleton(M1)\nend\n", "M1", "(::M2 has the self type singleton(::M1))"
      ],
      "a mixin that reaches it through two module self types" => [
        "module N : singleton(K)\nend\nmodule M : N\nend\nmodule P : M\nend\nclass K\n  include P\nend\n",
        "K", "(::N has the self type singleton(::K))"
      ],
      "a module read by a module that has the same self type" => [
        "module M1 : singleton(K)\n  extend M2\nend\nmodule M2 : singleton(K)\nend\nmodule P : singleton(M1)\nend\n" \
        "class K\n  include P\nend\n",
        "K", "(::P has the self type singleton(::M1)) (::M2 has the self type singleton(::K))"
      ],
      "a mixin of a class that is a self type" => [
        "class C\n  include N\nend\nmodule N : singleton(M)\nend\nmodule M : C\nend\n",
        "M", "(::N has the self type singleton(::M))"
      ]
    }.each do |shape, (signatures, name, note)|
      it "names #{shape}", **needs_singleton_self_types do
        builder = described_class.new(env: environment_for(signatures))

        expect { builder.build_instance(type_name(name)) }.to raise_error(
          Rigor::Environment::RecursiveDefinitionError, /#{Regexp.escape(note)}\z/
        )
      end
    end

    it "names a module once when two mixins lead to it", **needs_singleton_self_types do
      builder = described_class.new(env: environment_for(<<~SIGNATURES))
        module M : singleton(K), C
        end
        module N : singleton(K)
        end
        class C
          include N
        end
        class K
          include M
          include N
        end
      SIGNATURES

      expect { builder.build_instance(type_name("K")) }
        .to raise_error(Rigor::Environment::RecursiveDefinitionError) do |e|
        expect(e.message.scan("::N has the self type").size).to eq(1)
      end
    end

    it "trims the chain to the loop it entered from outside", **needs_singleton_self_types do
      builder = described_class.new(env: environment_for("module L : singleton(L)\nend\nclass U\n  include L\nend\n" \
                                                         "class V < U\nend\n"))

      expect { builder.build_instance(type_name("V")) }.to raise_error(
        Rigor::Environment::RecursiveDefinitionError,
        "definition of singleton(::L) depends on itself: singleton(::L) -> ::L -> singleton(::L)"
      )
    end

    it "leaves no record after a finished build" do
      builder.build_instance(type_name("K"))

      slot = Rigor::TypingState.slot(:definition_builds_in_progress)
      expect(Rigor::TypingState.current.stack(slot.index)).to be_empty
    end
  end

  # The two other places a builder is made. Both rescue `StandardError` only, so a plain builder aborts here.
  describe "at the loader's other construction sites", **needs_singleton_self_types do
    let(:source) { "module M1 : singleton(M1)\n  def x: () -> Integer\nend\n" }

    it "guards the gated vendored signatures' trial build" do
      env = environment_for(source)
      allow(Rigor::Environment::RbsLoader).to receive(:gated_type_names).and_return([type_name("M1")])

      failed, = Rigor::Environment::RbsLoader.send(:gated_failures, env, [], [[], []])

      expect(failed.map(&:to_s)).to eq(["::M1"])
    end

    it "guards the dropped inline RBS walk" do
      env = environment_for(source)

      dropped = Rigor::Environment::InlineRbsDrops.derive(env, [["virtual:test:a.rb", source]])

      expect(dropped.map(&:first)).to eq(["virtual:test:a.rb"])
    end
  end

  it "builds every class of the default environment as the plain builder does" do
    env = Rigor::Environment.for_project(root: root).rbs_loader.send(:env)
    plain = RBS::DefinitionBuilder.new(env: env)
    guarded = described_class.new(env: env)
    outcome = lambda do |builder, side, name|
      definition = builder.public_send(side, name)
      definition.methods.transform_values { |method| method.method_types.size }
    rescue RBS::BaseError => e
      e.class.name
    end

    differing = env.class_decls.keys.product(%i[build_instance build_singleton]).reject do |name, side|
      outcome.call(plain, side, name) == outcome.call(guarded, side, name)
    end

    expect(env.class_decls.size).to be > 100
    expect(differing.map { |name, side| "#{name} #{side}" }).to eq([])
  end
end
