# frozen_string_literal: true

require "spec_helper"
require "prism"
require "rigor/inference/scope_indexer"

# Issue #3635 — `ScopeIndexer::ModuleObjectIvars.joinable` names the ivars of a module whose body's writes the class
# ivar census may join: `:all` under `extend self`, and otherwise those a module function writes, less those an
# instance-only def reads (#3681 review). The census's use of it is pinned in `class_ivar_index_spec.rb`.
RSpec.describe Rigor::Inference::ScopeIndexer::ModuleObjectIvars do
  def joinable(source)
    described_class.joinable(Prism.parse("module M\n#{source}end\n").value.statements.body.first.body)
  end

  it "answers :all under a receiverless or self. extend self, and nothing for extend of another module" do
    expect([joinable("extend self\n"), joinable("self.extend self\n"), joinable("extend Other\ndef a = @a = 1\n")])
      .to eq([:all, :all, Set.new])
  end

  it "takes the ivars of a bare module_function region, a module_function def, and a named copy" do
    source = "def b = @b = 1\nmodule_function :b\nmodule_function def c = (@c = 1)\nmodule_function\ndef d = @d ||= 1\n"

    expect(joinable(source)).to eq(Set[:@b, :@c, :@d])
  end

  it "leaves out the ivars a def before the region, after a reset, or in a nested block body reads" do
    source = "def r1 = @a\nmodule_function\ndef w = (@a = @b = @c = 1)\npublic\ndef r2 = @b\n" \
             "private def r3 = [1].each { @c }\n"

    expect(joinable(source)).to eq(Set[])
  end

  it "does not read a def in a nested declaration or a class << self body, nor a singleton def" do
    source = "module_function\ndef w = (@a = @b = @c = 1)\nclass K; def r = @a; end\nclass << self; def r = @b; end\n" \
             "def self.r = @c\n"

    expect(joinable(source)).to eq(Set[:@a, :@b, :@c])
  end

  it "joins nothing for a module with another body in the project, unless it extends itself" do
    body = Prism.parse("module M\nmodule_function\ndef w = @a = 1\nend\n").value.statements.body.first.body
    extended = Prism.parse("module M\nextend self\nend\n").value.statements.body.first.body

    expect([described_class.joinable(body, single: false), described_class.joinable(extended, single: false)])
      .to eq([Set.new, :all])
  end

  it "exposes joinable alone" do
    expect(described_class.singleton_methods(false)).to eq([:joinable])
  end
end
