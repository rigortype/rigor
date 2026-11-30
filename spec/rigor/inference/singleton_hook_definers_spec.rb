# frozen_string_literal: true

require "spec_helper"

# Issues #3373 and #3451 — whether an `included` hook may define a singleton method on its includer. Several shapes
# here are withheld by another path in a whole-program run as well, so this reads the classifier alone.
RSpec.describe Rigor::Inference::SingletonHookDefiners do
  def hook(source)
    node = Prism.parse(source).value.statements.body.first
    node.is_a?(Prism::CallNode) && node.name != :define_singleton_method ? node.block : node
  end

  def may_define?(source) = described_class.may_define_singleton?(hook(source))

  describe ".may_define_singleton?" do
    it "reads a hook that only mixes constants into its includer as defining nothing" do
      expect([
        "def self.included(base) = base.extend(Cm)",
        "def self.included(base); raise 'no' unless base; base.extend(Cm); end",
        "def self.included(base); [1].each { |x| next if x }; base.extend(Cm); end",
        "def self.included(base); f = -> { return 1 }; base.extend(Cm); end",
        "def self.included(base = nil) = nil",
        "def self.included(*bases) = nil",
        "def self.included(base); base.extend(Cm) if base; end",
        "def self.included(base) = (base.extend(Cm))",
        "def self.included(base) = base ? nil : base.extend(Cm)",
        "define_singleton_method(:included) { |base| base.extend(Cm) }",
        "define_singleton_method(:included) { 1 }"
      ].map { |source| may_define?(source) }).to all(be(false))
    end

    # #3451 — Ruby binds the includer to a parameter the walk does not follow by name.
    it "withholds when no single required, optional or named rest parameter binds the includer" do
      {
        "an anonymous rest" => "def self.included(*) = Helper.go(*)",
        "a post after an anonymous rest" => "def self.included(*, b) = Helper.go(b)",
        "a required after an optional" => "def self.included(a = nil, b) = Helper.go(b)",
        "a destructure" => "def self.included((a, _b)) = Helper.go(a)",
        "a post after a named rest" => "def self.included(*r, b) = Helper.go(b)",
        "a second required" => "def self.included(a, b) = Helper.go(a)",
        "an implicit block rest" => "define_singleton_method(:included) { |a,| Helper.go(a) }"
      }.each { |shape, source| expect(may_define?(source)).to be(true), shape }
    end

    it "withholds for an it or numbered block parameter" do
      expect(may_define?("define_singleton_method(:included) { Helper.go(it) }")).to be(true)
      expect(may_define?("define_singleton_method(:included) { Helper.go(_1) }")).to be(true)
    end

    # #3451 — `extend`, `include` and `prepend` return their receiver: a read of the value reads the includer.
    it "withholds when the hook reads a mixin call's value" do
      {
        "a receiver" => "def self.included(base) = base.extend(Cattr).cattr(:dyn)",
        "an assigned value" => "def self.included(base); k = base.extend(Cattr); k.cattr(:dyn); end",
        "a block's receiver" => "def self.included(base) = base.extend(Plain).then { |k| Helper.go(k) }",
        "an argument" => "def self.included(base) = Helper.go(base.extend(Plain))",
        "a parenthesised receiver" => "def self.included(base) = (base.extend(Plain)).cattr(:dyn)",
        "a branch's value" => "def self.included(base) = (base.extend(Plain) if base).cattr(:dyn)",
        "an else branch's value" => "def self.included(base) = (base ? 1 : base.extend(Plain)).cattr(:dyn)",
        "a returned value" => "def self.included(base); [1].map { next base.extend(Plain) }.first.cattr(:dyn); end"
      }.each { |shape, source| expect(may_define?(source)).to be(true), shape }
    end
  end
end
