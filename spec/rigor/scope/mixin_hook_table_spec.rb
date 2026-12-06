# frozen_string_literal: true

require "spec_helper"

# Issue #3761 — the mixin hook table, checked against the running Ruby: which hooks each verb runs, in which order, and
# that each is handed the target the verb mixes into (the subclass, for `inherited`). `ClassMixinMarks` reads a hook's
# first parameter as that target, so a hook the table names must receive it.
RSpec.describe "the mixin hook table (#3761)" do
  let(:table) { Rigor::Scope::DiscoveryIndex::MIXIN_HOOKS_BY_VERB }

  # `[[hook, target], …]` in the order Ruby runs the hooks of a module (or, for `inherited`, a class) recording each,
  # and the target the block returns.
  def runs
    log = []
    recorder = Module.new do
      %i[append_features included prepend_features prepended extend_object extended inherited].each do |hook|
        define_method(hook) do |target|
          log << [hook, target]
          super(target)
        end
      end
    end
    target = yield(recorder)
    [log, target]
  end

  def hooked(recorder) = Module.new.tap { |mod| mod.singleton_class.prepend(recorder) }

  it "names, for `include`, the hooks `Module#include` runs, each handed the includer" do
    log, target = runs { |recorder| Class.new.tap { |klass| klass.include(hooked(recorder)) } }

    expect(log).to eq(table.fetch(:include).map { |hook| [hook, target] })
  end

  it "names, for `prepend`, the hooks `Module#prepend` runs, each handed the prepender" do
    log, target = runs { |recorder| Class.new.tap { |klass| klass.prepend(hooked(recorder)) } }

    expect(log).to eq(table.fetch(:prepend).map { |hook| [hook, target] })
  end

  it "names, for `extend`, the hooks `Object#extend` runs, each handed the extended object" do
    log, target = runs { |recorder| Object.new.tap { |object| object.extend(hooked(recorder)) } }

    expect(log).to eq(table.fetch(:extend).map { |hook| [hook, target] })
  end

  it "names, for a subclass, the hook `Class.new` runs on the superclass, handed the subclass" do
    log, target = runs { |recorder| Class.new(Class.new.tap { |base| base.singleton_class.prepend(recorder) }) }

    expect(log).to eq(table.fetch(:subclass).map { |hook| [hook, target] })
  end

  it "is every hook name the class-mixed reading and the mixin walk know" do
    names = table.values.flatten

    expect(names.sort).to eq(Rigor::Scope::DiscoveryIndex::MIXIN_HOOK_NAMES.sort)
    expect(Rigor::Inference::ScopeIndexer::MixinEffects.const_get(:HOOK_DEFS).sort).to eq(names.sort)
  end
end
