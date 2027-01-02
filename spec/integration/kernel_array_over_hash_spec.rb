# frozen_string_literal: true

require "spec_helper"

# Issue #4160 — `Kernel#Array` converts through `to_ary` / `to_a`, so `Array(h)` over a Hash is its pairs and not
# `[h]`. Runtime, on Ruby 4.0.10: `Array({a: 1}) # => [[:a, 1]]`, `Array({}) # => []`.
RSpec.describe "Kernel#Array over a Hash (#4160)", type: :runner do
  def findings(source)
    analyze(source).diagnostics.reject { |d| d.severity == :info }.map(&:qualified_rule)
  end

  def dumped(source, sig: {})
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source}), sig: sig)
      .diagnostics.filter_map do |diagnostic|
        diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
      end
  end

  # `run` of `Holder`, typed by a signature file.
  def holder(params, body) = "class Holder\n  def run(#{params})\n    #{body}\n  end\nend\n"

  def holder_sig(types) = { "holder.rbs" => "class Holder\n  def run: (#{types}) -> void\nend\n" }

  let(:grown) { "[Dynamic[top] | Symbol, Dynamic[top] | Integer]" }
  let(:pairs) { "Array[[Symbol, Integer]]" }

  it "reports nothing for the issue's program" do
    source = holder("syms", "arr = Array(syms)\n    arr.first&.last&.succ")
    result = analyze(source, sig: holder_sig("Hash[Symbol, Integer] syms"))
    expect(result.diagnostics.reject { |d| d.severity == :info }).to eq([])
  end

  it "answers a Hash typed by a signature as its to_a does, in both spellings" do
    source = holder("h", "dump_type(h.to_a)\n    dump_type(Array(h))\n    dump_type(Kernel.Array(h))")
    expect(dumped(source, sig: holder_sig("Hash[Symbol, Integer] h"))).to eq([pairs, pairs, pairs])
  end

  # A literal may have grown since (#4544), so no length and no literal element is claimed.
  it "answers the pairs of a Hash literal, and an unknown element for an empty one" do
    source = "dump_type({ a: 1 }.to_a)\ndump_type(Array({ a: 1 }))\ndump_type({}.to_a)\ndump_type(Array({}))\n"
    expect(dumped(source)).to eq(["[[:a, 1]]", "Array[#{grown}]", "[]", "Array[Dynamic[top]]"])
  end

  it "claims no fixed length for a Hash with an optional key" do
    source = holder("h", "dump_type(Array(h))")
    expect(dumped(source, sig: holder_sig("{ a: Integer, ?b: Integer } h"))).to eq(["Array[#{grown}]"])
  end

  it "answers the pairs for the Hash arm of a union, wrapping nothing for nil and the scalar for the other" do
    source = holder("maybe, mixed", "dump_type(Array(maybe))\n    dump_type(Array(mixed))")
    sig = holder_sig("Hash[Symbol, Integer]? maybe, Hash[Symbol, Integer] | Integer mixed")
    expect(dumped(source, sig: sig)).to eq([pairs, "Array[Integer | [Symbol, Integer]]"])
  end

  # Guards: none of these reaches the Hash arm.
  it "keeps Array(nil), Array([1]) and Array(1)" do
    source = "dump_type(Array(nil))\ndump_type(Array([1]))\ndump_type(Array(1))\n"
    expect(dumped(source)).to eq(["Array[bot]", "Array[1]", "Array[1]"])
  end

  # Runtime: `class M < Hash; end; Array(M.new) # => []`, and a subclass may redefine `to_a`.
  it "claims no element for a subclass of Hash, direct or indirect, alone or in a union" do
    source = "class MyHash < Hash\nend\nclass Deep < MyHash\nend\n" \
             "dump_type(Array(MyHash.new))\ndump_type(Array(Deep.new))\n" \
             "dump_type(Array(rand > 0.5 ? MyHash.new : 1))\n"
    expect(dumped(source)).to eq(["Array[Dynamic[top]]", "Array[Dynamic[top]]", "Array[1 | Dynamic[top]]"])
  end

  it "claims no element for a subclass of Hash declared by a signature" do
    sig = { "bag.rbs" => "class Bag < Hash[Symbol, Integer]\nend\n" }
    expect(dumped("dump_type(Array(Bag.new))\n", sig: sig)).to eq(["Array[Dynamic[top]]"])
  end

  it "claims no element for a project subclass of a Hash subclass a signature declares" do
    sig = { "bag.rbs" => "class Bag < Hash[Symbol, Integer]\nend\n" }
    source = "class Mine < Bag\nend\ndump_type(Array(Mine.new))\n"
    expect(dumped(source, sig: sig)).to eq(["Array[Dynamic[top]]"])
  end

  it "claims no element when a pre_eval: file redefines Hash#to_a" do
    files = { "code.rb" => %(require "rigor/testing"\ninclude Rigor::Testing\ndump_type(Array({ a: 1 }))\n),
              "patches/hash.rb" => "class Hash\n  def to_a = [1]\nend\n" }
    result = analyze(files: files, config: { "pre_eval" => ["patches/hash.rb"] })
    dumps = result.diagnostics.map(&:message).grep(/\Adump_type: /)
    expect(dumps).to eq(["dump_type: Array[Dynamic[top]]"])
  end

  %w[to_a to_ary].each do |hook|
    it "claims no element when the project redefines Hash##{hook}" do
      source = "class Hash\n  def #{hook} = [1]\nend\n" \
               "dump_type(Array({ a: 1 }))\ndump_type(Array(rand > 0.5 ? { a: 1 } : 2))\n"
      expect(dumped(source)).to eq(["Array[Dynamic[top]]", "Array[2 | Dynamic[top]]"])
    end
  end

  # Guard: the ownership gate ahead of the tier.
  it "leaves a project method named Array alone" do
    source = "def Array(value) = :mine\ndump_type(Array({ a: 1 }))\n"
    expect(dumped(source)).to eq([":mine"])
  end
end
