# frozen_string_literal: true

require "rigor/references/mixin_scan"

# Issue #3567 (ADR-136 WD3) — the mixin calls that open a module's includer set: an `include`, `prepend` or `extend`
# off a constant and off lexical `self`, or one whose argument could be any module.
RSpec.describe Rigor::References::MixinScan do
  def scan(source) = described_class.scan(source)

  describe "a mixin call the tables cannot place" do
    it "opens a constant mixed into a local, a parameter, a block parameter or a call's value" do
      found = scan(<<~RUBY)
        item.extend(Shouting)
        def self.included(base) = base.prepend(Installer::Overrides)
        [Item].each { |k| k.prepend(Loud) }
        make.include(Mixed)
      RUBY

      expect(found.opened).to contain_exactly("Shouting", "Installer::Overrides", "Loud", "Mixed")
      expect(found.anywhere).to be_empty
    end

    it "opens a constant an implicit-self mixin names inside a def, a block or the top level" do
      found = scan(<<~RUBY)
        include TopLevel
        module Tracker
          def inherited(sub) = sub.class_eval { prepend InBlock }
        end
        class Base
          def self.inherited(sub) = (sub.include(InDef); prepend(Bare))
        end
      RUBY

      expect(found.opened).to contain_exactly("TopLevel", "InBlock", "InDef", "Bare")
    end

    it "opens what a reflective mixin names off a constant, a name no literal fixes included" do
      found = scan("klass.send(:include, Sent)\nsend(name, Computed)\n")

      expect(found.opened).to contain_exactly("Sent", "Computed")
    end
  end

  describe "a mixin call the tables record" do
    it "leaves a constant receiver, a class body, `class << self` and a `class_eval` on a constant closed" do
      found = scan(<<~RUBY)
        C.include(M)
        D.send(:prepend, N)
        E.class_eval { include P }
        class F; include Q; extend R; end
        class G; class << self; include S; end; end
        module H; extend self; end
      RUBY

      expect([found.opened, found.anywhere]).to eq([[], []])
    end
  end

  describe "an argument that could be any module" do
    it "is anywhere for a splat, a local or a call, whatever the receiver" do
      found = scan("class C; include(*MODS); end\nobj.extend(mod)\nD.include(pick)\n")

      expect(found.anywhere.size).to eq(3)
      expect(found.opened).to be_empty
    end

    it "is nowhere for a literal that cannot be a module" do
      expect(scan("x.include(:a, 'b', 1, [2], { c: 3 }, nil)\n").anywhere).to be_empty
    end

    it "is nowhere for an RSpec `include` matcher, a receiverless call another call's argument holds" do
      found = scan(<<~RUBY)
        it { expect(list).to include(item) }
        it { expect(list).to include(a).and include(b) }
      RUBY

      expect([found.opened, found.anywhere]).to eq([[], []])
    end

    it "is anywhere for a file that does not parse" do
      expect(scan("x.include(M\n").anywhere).to eq([0])
    end
  end

  describe "the corpus census" do
    it "binds each constant a write or a literal const_set names, as written and under its headers" do
      census = scan(<<~RUBY).census
        L = Loud
        module NS
          class Inner
            M ||= Loud
            Object.const_set(:K, Loud)
            const_set("J", Loud)
          end
          SomeGem::Helpers = Loud
          ::Top = Loud
        end
        obj::Loose = Loud
        mod.const_set(:Dyn, Loud)
      RUBY

      expect(census.constants).to contain_exactly(
        "L", "M", "NS::M", "NS::Inner::M", "K", "J", "NS::J", "NS::Inner::J",
        "SomeGem::Helpers", "NS::SomeGem::Helpers", "Top"
      )
      expect([census.loose, census.constants_anywhere]).to eq([%w[Loose Dyn], false])
    end

    it "binds anything for a const_set whose name is no literal" do
      expect(scan("Object.const_set(name, Loud)\n").census.constants_anywhere).to be(true)
    end

    it "lists the ivars another object's code may write, and any for a computed name or an evaluated string" do
      census = scan(<<~RUBY).census
        box.instance_variable_set(:@item, 1)
        box.instance_eval { @held = 1; def x = (@not_this = 1) }
        box.instance_exec(1) { |v| @other = v }
      RUBY

      expect([census.ivars, census.ivars_anywhere]).to eq([%i[@item @held @other], false])
      expect(scan("box.instance_variable_set(name, 1)\n").census.ivars_anywhere).to be(true)
      expect(scan("box.instance_eval('@x = 1')\n").census.ivars_anywhere).to be(true)
    end

    it "is anything for a file that does not parse and may write" do
      census = scan("L = (\n").census

      expect([census.constants_anywhere, census.ivars_anywhere]).to eq([true, true])
    end
  end

  it "reads a spelling as every module whose name ends in it" do
    expect(%w[Overrides Installer::Overrides Other::Overrides XOverrides].select do |name|
      described_class.names?("Overrides", name)
    end).to eq(%w[Overrides Installer::Overrides Other::Overrides])
  end
end
