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
end
