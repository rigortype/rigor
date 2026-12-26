# frozen_string_literal: true

require "spec_helper"

# Issue #4367 — which writes take the mark. The diagnostics are `spec/integration/unknown_length_slice_spec.rb`.
RSpec.describe Rigor::Inference::UnknownLengthSlice do
  def call(source) = Prism.parse(source).value.statements.body.last

  def marked?(expression, prelude: "")
    source = "#{prelude}a = ARGV\ns = ENV.fetch(\"X\")\nq = Marshal.load(s)\ni = ARGV.size\ny = #{expression}\ny\n"
    program = Prism.parse(source).value
    index = Rigor::Inference::ScopeIndexer.index(
      program, default_scope: Rigor::Scope.empty(environment: Rigor::Environment.default)
    )
    index[program.statements.body.last].declaration_sourced?(:popped_element, :y)
  end

  it "asks only for [] and slice from a written 0 with a second argument that is not an Integer literal" do
    shaped = %w[a[0,n] a.slice(0,n)]
    others = %w[a[n] a[0] a[1,n] a[z,n] a[0,2] a.fetch(0,n) a&.slice(0,n) a.slice(0,n,1)] + ["a.slice(0, n) { }"]
    expect(shaped.map { |source| described_class.shaped?(call("a = n = z = 1\n#{source}")) }).to all(be(true))
    expect(others.map { |source| described_class.shaped?(call("a = n = z = 1\n#{source}")) }).to all(be(false))
  end

  it "marks a slice of a core Array or String with a length of unknown type" do
    marked = [
      "a[0, q]", "a.slice(0, q)", "s[0, q]", "\"abc\"[0, q]", "[\"a\"][0, q]", "File.dirname(s)[0, q]",
      "a[0, ARGV.empty? ? q : [i, 3].min]", "(a[0, q])", "ARGV.empty? ? a[0, q] : []", "ARGV.empty? ? a[0, q] : a.pop"
    ]
    expect(marked.reject { |expression| marked?(expression) }).to eq([])
  end

  it "marks no slice whose length may be negative or whose receiver is no core Array or String" do
    unmarked = [
      "a[0, i]", "a[0, Integer(s)]", "a[0, ARGV.empty? ? q : -1]", "a[0, ARGV.empty? ? q : nil]",
      "a[0, ARGV.empty? ? 1 : 2]", "q[0, q]", "{ a: 1 }[0, q]", "ARGV.empty? ? a[0, q] : nil",
      "(ARGV.empty? ? a : s)[0, q]",
      "s.to_sym[0, q]", ":abc[0, q]", "a[0, ARGV.empty? ? q : i - 1]"
    ]
    expect(unmarked.select { |expression| marked?(expression) }).to eq([])
  end
end
