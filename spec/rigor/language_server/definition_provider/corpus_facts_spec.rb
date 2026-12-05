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

  it "counts a mixin into an object no constant names, and none of a call that passes only literals" do
    expect(facts("x.extend(M)\nbase.include(M, N)\nk.send(:prepend, M)\nM.extend_object(o)\n").wild).to eq(4)
    expect(facts("list.include('a')\nfiles.prepend(:b)\nM.extend_object(self)\n").wild).to eq(0)
    expect(facts("class C <").wild).to eq(1)
  end
end
