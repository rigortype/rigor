# frozen_string_literal: true

require "spec_helper"

RSpec.describe Rigor::Inference::ConstructorRedefinition do
  def mentions?(body) = described_class.mentions_new?(Prism.parse(body).value)

  describe ".mentions_new?" do
    {
      "a `def new` at any depth" => "class << self\n  def new(v) = v\nend",
      "`alias`" => "class << self\n  alias new maybe\nend",
      "`define_method`" => "singleton_class.define_method(:new) { }",
      "`define_singleton_method` in a method body" => "def self.setup = define_singleton_method(:new) { }",
      "`alias_method`" => "singleton_class.alias_method(:new, :maybe)",
      "a String name" => "define_singleton_method(\"new\") { }",
      "`attr_reader` among other names" => "class << self\n  attr_reader :old, :new\nend",
      "`delegate`" => "class << self\n  delegate :new, to: :factory\nend",
      "`def_delegator` renaming to it" => "def_delegator :@f, :build, :new",
      "`def_delegators`" => "def_delegators :@f, :build, :new",
      "a definer sent by name" => "singleton_class.send(:define_method, :new) { }",
      "a definer sent with `public_send`" => "public_send(:define_singleton_method, :new) { }"
    }.each do |spelling, body|
      it "reads #{spelling}" do
        expect(mentions?(body)).to be(true)
      end
    end

    {
      "a call to `new`" => "def self.build = new(v: 1)",
      "an alias of it under another name" => "class << self\n  alias_method :build, :new\nend",
      "a keyword alias of it" => "class << self\n  alias build new\nend",
      "another method's definition" => "def initialize(v:) = super",
      "a delegation that reads it" => "def_delegator :@f, :new, :build",
      "a send of something else" => "send(:new, :new)",
      "a nested class's own" => "class Inner\n  def self.new = nil\nend",
      "a nested module's own" => "module Inner\n  def self.new = nil\nend"
    }.each do |spelling, body|
      it "does not read #{spelling}" do
        expect(mentions?(body)).to be(false)
      end
    end
  end
end
