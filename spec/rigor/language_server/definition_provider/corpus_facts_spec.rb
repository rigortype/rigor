# frozen_string_literal: true

require "spec_helper"
require "rigor/language_server"

# #143 S4 (issue #3564) — what `Corpus` reads of one file's tree.
RSpec.describe Rigor::LanguageServer::DefinitionProvider::CorpusFacts do
  def facts(source) = described_class.read(source)

  it "names each declaration under its nesting, with its superclass and the mixins on its self" do
    read = facts("module A\n  class B < Base\n    include M\n    class << self\n      extend N\n    end\n  end\nend\n" \
                 "Fake = Class.new(A::B) { prepend P }\nA.class_eval { include Q }\nA.send(:include, R)\n")
    shape = read.decls.map { |decl| [decl.name, decl.superclass, decl.mixins.map(&:argument)] }

    expect(shape).to eq([["A", nil, []], ["A::B", "Base", %w[M N]], ["Fake", "A::B", ["P"]], ["A", nil, ["Q"]],
                         ["A", nil, ["R"]]])
    expect(read.mixins.map(&:nesting)).to eq([%w[A A::B], %w[A A::B], [], [], []])
    expect(read.wild).to eq(0)
  end

  it "reads a mixin on a hook's parameter as the hook's, under each spelling of the hook" do
    read = facts("module H\n  def self.included(base) = base.extend(CM)\n  def self.extended(base)\n    " \
                 "base.send(:include, I)\n    base.class_eval { prepend P }\n  end\n  class << self\n    " \
                 "def inherited(sub)\n      class << sub\n        include S\n      end\n    end\n  end\nend\n")

    expect(read.hooks.map { |hook| [hook.argument, hook.owner, hook.kind.to_s] })
      .to eq([%w[CM H included], %w[I H extended], %w[P H extended], %w[S H inherited]])
    expect(read.wild).to eq(0)
  end

  it "reads a mixin on another receiver in a hook, a top-level hook and a non-hook parameter as wild" do
    other = "module H\n  def self.included(*) = nil\n  def self.extended(base) = other.include(M)\nend\n"

    expect(facts(other).wild).to eq(1)
    expect(facts("def self.included(base) = base.include(M)\n").wild).to eq(1)
    expect(facts("module H\n  def self.helper(base) = base.include(M)\nend\n").wild).to eq(1)
    expect(facts("module H\n  def included(base) = base.include(M)\nend\n").wild).to eq(1)
    after = "module H\n  def self.included(base) = base.include(M)\n  def self.helper(base) = base.include(N)\nend\n"
    expect([facts(after).wild, facts(after).hooks.size]).to eq([1, 1])
    body = "module H\n  def self.included(base) = nil\n  base = other\n  base.include(M)\nend\n"
    expect([facts(body).wild, facts(body).hooks.size]).to eq([1, 0])
  end

  it "counts a mixin into an object no constant names, and none of a call that passes only literals" do
    expect(facts("x.extend(M)\nbase.include(M, N)\nk.send(:prepend, M)\nM.extend_object(o)\n").wild).to eq(4)
    expect(facts("list.include('a')\nfiles.prepend(:b)\nM.extend_object(self)\nextend_object(a, b)\n").wild).to eq(0)
    reflective = "x.method(:extend).call(M)\nModule.instance_method(:include).bind_call(k, M)\n" \
                 "k.send(:public_send, :prepend, M)\nM.method(:extend_object).call(o)\n" \
                 "Module.instance_method(:include).bind_call(*a)\n"
    expect(facts(reflective).wild).to eq(5)
    expect(facts("A.method(:include).call(R)\nx.method(:inspect).call(M)\n").then { [it.wild, it.decls.map(&:name)] })
      .to eq([0, ["A"]])
    expect(facts("node.prepend(Item.new(1))\n").then { [it.wild, it.instances.map(&:constant)] }).to eq([0, ["Item"]])
    expect([facts("class C <").wild, facts("class C <").parsed]).to eq([0, false])
  end
end
