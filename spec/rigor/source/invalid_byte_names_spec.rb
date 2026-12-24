# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

# Issue #1821 — a String literal may carry bytes no Symbol can hold, and `"\xff".to_sym` raises EncodingError. Each
# reader of a literal method name reads such a name as computed instead, so the file's other diagnostics survive and
# `rigor sig-gen` still emits a signature.
RSpec.describe "literal names with invalid bytes (#1821)", type: :runner do
  cases = {
    "private" => {
      source: "class A\n  def ok = 1\n  private \"\\xff\"\nend\n",
      sigs: { ok: "def ok: () -> 1" }
    },
    "protected" => {
      source: "class A\n  protected \"\\xff\", :ok\n  def ok = 1\nend\n",
      sigs: { ok: "def ok: () -> 1" }
    },
    "module_function" => {
      source: "module M\n  module_function \"\\xff\"\n  def self.z = 1\nend\n",
      sigs: { z: "def self.z: () -> 1" }
    },
    "method" => {
      source: "class A\n  def y = method(\"\\xff\")\nend\n",
      sigs: { y: "def y: () -> Method" }
    },
    "attr_accessor" => {
      source: "class A\n  attr_accessor \"\\xff\", :ok\nend\n",
      sigs: { ok: nil, :ok= => nil }
    },
    "alias_method" => {
      source: "class A\n  def x = 1\n  alias_method \"\\xff\", :x\nend\n",
      sigs: { x: "def x: () -> 1" }
    }
  }

  def sig_gen(source)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "a.rb")
      File.binwrite(path, source)
      configuration = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge("paths" => [path]))
      Rigor::SigGen::Generator.new(configuration: configuration, paths: [path]).run
    end
  end

  cases.each do |label, entry|
    it "analyses `#{label}` with an invalid-byte name and keeps later diagnostics" do
      diagnostics = analyze("#{entry.fetch(:source)}1.no_such_method\n").diagnostics

      expect(diagnostics.map(&:rule)).to contain_exactly("call.undefined-method")
      expect(diagnostics.first.message).to include("no_such_method")
    end

    it "generates signatures for `#{label}` with an invalid-byte name" do
      candidates = sig_gen(entry.fetch(:source))

      expect(candidates.to_h { |c| [c.method_name, c.rbs] }).to eq(entry.fetch(:sigs))
    end
  end

  # Issue #4211 — the readers that match, split or intern a literal's text outside {Rigor::Source::SymbolName}.
  {
    "const_get" => 'Object.const_get("A\xff")',
    "const_set" => 'Object.const_set("A\xff", 1)',
    "a us-ascii const_get" => %(# -*- coding: us-ascii -*-\nObject.const_get("A\\xB1")),
    "class_variable_set" => %(class A\n  class_variable_set("\\xff", 1)\n  def a = @@x = 1\nend),
    "class_variable_set beside a constant cvar" =>
      %(class A\n  K = [1].freeze\n  @@x = K\n  class_variable_set("\\xff", K)\n  def a = @@x\nend),
    "instance_variable_set" => %(class A\n  def a = instance_variable_set("\\xff", 1)\nend),
    "instance_variable_set on a parameter" =>
      %(class A\n  def keep(o, h) = o.instance_variable_set("\\xff", h)\n) +
      %(  def go(o)\n    h = { a: 1 }\n    keep(o, h)\n    h[:a]\n  end\nend),
    "send" => %(class A\n  def poke(h) = h.clear\n  def go\n    h = { a: 1 }\n    send("\\xff", h)\n    h[:a]\n  end\nend),
    "public_send" => %(def go(o)\n  h = { a: 1 }\n  o.public_send("\\xff", h)\n  h[:a]\nend),
    "send with a returning block" =>
      %(class A\n  def initialize\n    send("\\xff") { return 1 }\n    @a = 1\n  end\n  def a = @a\nend),
    "attr_writer beside a constructor" =>
      %(class A\n  attr_writer "\\xff"\n  def initialize\n    @a = 1\n    go\n  end\n) +
      %(  def go = @a.succ\n  def self.make = new\nend),
    "remove_const beside a constant ivar" =>
      %(class A\n  K = [1].freeze\n  def initialize = @a = K\n  def a = @a\n  send(:remove_const, "\\xff")\n) +
      %(  remove_const("\\xff")\nend),
    "a mixin through a constant beside const_set" =>
      %(module M\n  def m = 1\nend\nLIST = [M].freeze\nclass A\n  include(*LIST)\n) +
      %(  const_set("\\xff", 1)\n  def a = m\nend),
    "a block call on a chain from the literal" =>
      %(class A\n  def initialize = @a = 1\n  def b = "\\xff".dup.instance_eval { @a = "s" }\n  def a = @a\nend),
    "a named Struct" => %(Struct.new("A\\xff", :a) do\n  def b = a\nend),
    "define_singleton_method on a local" =>
      %(def go\n  o = Object.new\n  o.define_singleton_method("\\xff") { 1 }\n  o.to_s\nend),
    "respond_to? where a refinement is in effect" =>
      %(module R\n  refine(String) { def shout = upcase }\nend\nusing R\n"a".respond_to?("\\xff"))
  }.each do |label, source|
    it "keeps later diagnostics after #{label}" do
      diagnostics = analyze("#{source}\n1.no_such_method\n").diagnostics

      expect(diagnostics.map(&:rule)).not_to include("internal-error")
      expect(diagnostics.map(&:message)).to include(a_string_including("no_such_method"))
    end
  end
end
