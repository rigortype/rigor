# frozen_string_literal: true

require "spec_helper"

# Issue #4151 — a store or mutator on the receiver floors each `receiver[key]` narrowing to `Dynamic[top]`, and drops it
# only where the write is proven able to leave the slot empty or holding another element. Each row fills the slot with
# `||= 0`, runs the write, reads the slot back and calls `succ` on it. The comment beside a row is what that last call
# does under Ruby.
RSpec.describe Rigor::Inference::IndexedNarrowing::SlotWrite, type: :runner do
  # `:dropped` (the slot reads its declared type and the nil receiver is reported), `:floored` (`Dynamic[top]`, no
  # report), or the type the narrowing still answers.
  def outcome(write, slot, params)
    source = <<~RUBY
      class Slots
        def run(#{params.keys.join(', ')})
          #{slot} ||= 0
          #{write}
          x = #{slot}
          Rigor.dump_type(x)
          x.succ
        end
      end
    RUBY
    signature = params.map { |name, type| "#{type} #{name}" }.join(", ")
    rbs = "class Slots\n  def run: (#{signature}) -> void\nend\n"
    diagnostics = analyze(source, sig: { "slots.rbs" => rbs }).diagnostics
    dumped = diagnostics.filter_map { |d| d.message[/\Adump_type: (.*)/, 1] }.fetch(0)
    return :dropped if diagnostics.any? { |d| d.rule.to_s == "call.possible-nil-receiver" }

    dumped == "Dynamic[top]" ? :floored : dumped
  end

  def hash_outcome(write, **params)
    outcome(write, "h[:k]", { "h" => "Hash[Symbol, Integer?]" }.merge(params.transform_keys(&:to_s)))
  end

  def array_outcome(write, **params)
    outcome(write, "a[0]", { "a" => "Array[Integer?]" }.merge(params.transform_keys(&:to_s)))
  end

  describe "a mutator on a Hash" do
    {
      "h.merge!({ z: 1 })" => :floored, # 1
      "h.update(z: 1)" => :floored, # 1
      "h.store(:z, 1)" => :floored, # 1
      "h.default = 3" => :floored, # 1
      "h.compare_by_identity" => :floored, # 1
      "h.delete(:z)" => :floored, # 1
      'h.delete("k")' => :floored, # 1: the String is another key
      "h.delete(:k)" => :dropped, # NoMethodError
      "h.clear" => :dropped, # NoMethodError
      "h.replace({})" => :dropped, # NoMethodError
      "h.transform_values! { |v| v }" => :dropped, # 1: `rewrites` alone drops, a kept false positive
      "h.transform_values! { nil }" => :dropped # NoMethodError
    }.each do |write, expected|
      it "#{expected == :dropped ? 'drops' : 'floors'} the slot after `#{write}`" do
        expect(hash_outcome(write)).to eq(expected)
      end
    end

    it "drops the slot after a `delete` of a key that is not a literal" do
      expect(hash_outcome("h.delete(z)", z: "Symbol")).to eq(:dropped) # NoMethodError when z is :k
    end

    # Known lost reports: a keyed or filling store floors whatever it writes. A follow-up reads a literal-keyed `store`
    # / `merge!` argument as `[]=` is read.
    ["h.merge!({ k: nil })", "h.update(k: nil)", "h.store(:k, nil)"].each do |write|
      it "floors the slot after `#{write}`, where Ruby raises" do
        expect(hash_outcome(write)).to eq(:floored) # NoMethodError
      end
    end

    # Known lost report: `compare_by_identity` floors. Without frozen string literals the second `"k"` is another
    # object, so the read misses and Ruby raises NoMethodError.
    it "floors a String-keyed slot after `compare_by_identity`" do
      expect(outcome("h.compare_by_identity", 'h["k"]', { "h" => "Hash[String, Integer?]" })).to eq(:floored)
    end

    it "drops a floored slot at a later `clear`" do
      expect(hash_outcome("h.merge!({ z: 1 })\n    h.clear")).to eq(:dropped) # NoMethodError
    end

    it "floors the slot after a writer no call spells (`h.default ||= 3`)" do
      expect(hash_outcome("h.default ||= 3")).to eq(:floored) # 1
    end

    it "floors the slot after an attribute target (`h.default, y = 3, 1`)" do
      expect(hash_outcome("h.default, y = 3, 1")).to eq(:floored) # 1
    end
  end

  describe "a mutator on an Array" do
    {
      "a.push(1)" => :floored, # 1
      "a << nil" => :floored, # 1
      "a.append(nil)" => :floored, # 1
      "a.concat([nil])" => :floored, # 1
      "a.unshift(nil)" => :dropped, # NoMethodError
      "a.unshift(1)" => :dropped, # 2: reports as on the base
      "a.prepend(nil)" => :dropped, # NoMethodError
      "a.insert(0, nil)" => :dropped, # NoMethodError
      "a.insert(0, 1)" => :dropped, # 2: reports as on the base
      "a.insert(-1, 1)" => :dropped, # 1: any `insert` drops, as on the base
      "a.shift" => :dropped, # NoMethodError
      "a.pop" => :dropped, # NoMethodError
      "a.reverse!" => :dropped, # 1 here; NoMethodError when a nil element lands on the slot
      "a.replace([nil])" => :dropped, # NoMethodError
      "a.delete(5)" => :dropped, # NoMethodError when the slot holds 5
      "a.map! { |v| v }" => :dropped # 1: `rewrites` alone drops, a kept false positive
    }.each do |write, expected|
      it "#{expected == :dropped ? 'drops' : 'floors'} the slot after `#{write}`" do
        expect(array_outcome(write)).to eq(expected)
      end
    end

    # Known lost report: `fill` adds and rewrites, so it floors.
    it "floors the slot after `a.fill(nil)`, where Ruby raises" do
      expect(array_outcome("a.fill(nil)")).to eq(:floored) # NoMethodError
    end
  end

  describe "a store on a Hash" do
    it "keeps the slot after a store under another literal key" do
      expect(hash_outcome("h[:z] = 1")).to start_with("0") # 1
    end

    it "drops the slot after a store of nil under the same key" do
      expect(hash_outcome("h[:k] = nil")).to eq(:dropped) # NoMethodError
    end

    {
      "h[q] = 1" => :floored, # 1
      "h[q] ||= 1" => :floored, # 1
      "h[q] += 1" => :floored, # 1
      "h[q], y = 2, 1" => :floored, # 1 or 3
      "h[q] = nil" => :dropped, # NoMethodError when q is :k
      "h[q] = v" => :dropped, # NoMethodError when q is :k and v is nil
      "h[q] &&= nil" => :dropped, # NoMethodError when q is :k
      "h[q] ||= v" => :dropped, # 1: the stored type may be nil, so it reports as on the base
      "h[q], y = nil, 1" => :dropped # NoMethodError when q is :k
    }.each do |write, expected|
      it "#{expected == :dropped ? 'drops' : 'floors'} the slot after `#{write}`" do
        expect(hash_outcome(write, q: "Symbol", v: "Integer?")).to eq(expected)
      end
    end
  end

  describe "a store on an Array" do
    {
      "a[i] = 1" => :floored, # 1 or 2
      "a[-1] = 1" => :floored, # 2
      "a[i] = nil" => :dropped, # NoMethodError when i is 0
      "a[-1] = nil" => :dropped, # NoMethodError
      "a[0, 2] = [1]" => :dropped, # 2, but the splice moves every later element
      "a[r] = 1" => :dropped, # as above
      "a[0..1] = 1" => :dropped, # as above
      "a[*s] = 1" => :dropped # as above
    }.each do |write, expected|
      it "#{expected == :dropped ? 'drops' : 'floors'} the slot after `#{write}`" do
        expect(array_outcome(write, i: "Integer", r: "Range[Integer]", s: "[Integer, Integer]")).to eq(expected)
      end
    end
  end
end
