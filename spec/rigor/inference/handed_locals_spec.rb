# frozen_string_literal: true

require "spec_helper"

# Issue #4477 — `foo(h = {})` hands the Hash to `foo` as `h = {}; foo(h)` does, so the contents the literal had are no
# more known afterwards. The hand-off rules read a bare local only, and `h[:a].upcase` reported `upcase` on nil.
#
# Each shape is paired with a control whose callee cannot have filled the object, which must keep reporting.
RSpec.describe Rigor::Inference::HandedLocals, type: :runner do
  def undefined_methods(body)
    source = <<~RUBY
      class Sample
        def fill(x) = x[:a] = "s"
        def fill_key(k:) = k[:a] = "s"
        def fill_rest(*x) = x.each { |y| y[:a] = "s" }
        def fill_values(x, **kw) = kw.each_value { |v| v[:a] = "s" }
        def fill_yielded(x, &b) = b.call(:k)[:a] = "s"
        def look(x, k: nil) = x.size
        def run(other, name)
          #{body}
        end
      end
    RUBY
    analyze(source).diagnostics.select { |row| row.rule == "call.undefined-method" }.map(&:message)
  end

  let(:nil_report) { [/undefined method `upcase' for nil/] }

  # `%s` is the call's name: a method nothing answers, or `look`, which does not write its argument.
  {
    "a write" => "%s(h = {})\nh[:a].upcase",
    "a write in parentheses" => "%s((h = {}))\nh[:a].upcase",
    "the last write in parentheses" => "%s((1; h = {}))\nh[:a].upcase",
    "a keyword's value" => "%s(1, k: (h = {}))\nh[:a].upcase",
    "an or-write" => "h = nil\n%s(h ||= {})\nh[:a].upcase",
    "an and-write" => "h = 1\n%s(h &&= {})\nh[:a].upcase",
    "an operator write" => "n = [nil]\n%s(n += [nil])\nn.last.upcase",
    "the outer local of a chained write" => "%s(h = g = {})\nh[:a].upcase\ng",
    "the inner local of a chained write" => "%s(g = h = {})\nh[:a].upcase\ng",
    "the local a write reads" => "h = {}\n%s(g = h)\nh[:a].upcase\ng",
    "a local in parentheses" => "h = {}\n%s((h))\nh[:a].upcase",
    "a call in an array" => "x = [%s(h = {})]\nh[:a].upcase\nx",
    "a call in a condition" => "if %s(h = {})\nh[:a].upcase\nend",
    "a call in a block" => "[1].each { %s(h = {}); h[:a].upcase }"
  }.each do |shape, body|
    it "floors #{shape} handed to code nothing models" do
      expect(undefined_methods(format(body, "zz_unknown"))).to eq([])
      expect(undefined_methods(format(body, "look"))).to match(nil_report)
    end
  end

  {
    "a write" => "fill(h = {})",
    "a keyword's value" => "fill_key(k: (h = {}))",
    "a rest argument" => "fill_rest(1, h = {})",
    "a chained write" => "fill(g = h = {})",
    "the local a write reads" => "h = {}\nfill(g = h)",
    "a local in parentheses" => "h = {}\nfill((h))",
    "an element of a splatted write" => "fill(*(list = [h = {}]))\nh = list.first",
    "a call on another receiver" => "Sample.new.fill(h = {})",
    "a call of a Proc" => "other.call(h = {})",
    "a call by a computed name" => "send(name, h = {})"
  }.each do |shape, call|
    it "floors #{shape} the project's own method writes" do
      expect(undefined_methods("#{call}\nh[:a].upcase")).to eq([])
    end
  end

  it "floors the block-pass and the splatted elements" do
    expect(undefined_methods("zz_unknown(&h = {})\nh[:a].upcase")).to eq([])
    expect(undefined_methods("zz_unknown(*(n = [[]]))\nn.first.first.upcase")).to eq([])
  end

  # The census owns the call through its first argument, and follows neither form itself.
  it "floors a double splat and a block-pass beside a written, parenthesised or bare local" do
    ["n = 1", "(n)", "n"].each do |argument|
      expect(undefined_methods("n = 1\nh = { k: {} }\nfill_values(#{argument}, **h)\nh[:k][:a].upcase")).to eq([])
      expect(undefined_methods("n = 1\nh = { k: {} }\nfill_yielded(#{argument}, &h)\nh[:k][:a].upcase")).to eq([])
    end
    expect(undefined_methods("n = 1\nh = { k: {} }\nfill_values(n, z: 1)\nh[:k][:a].upcase")).to match(nil_report)
  end

  it "keeps a double splat and a block-pass a core method borrows" do
    expect(undefined_methods("h = { k: {} }\n{ z: 1 }.merge(**h)\nh[:k][:a].upcase")).to match(nil_report)
    expect(undefined_methods("h = { k: {} }\n[:k].map(&h)\nh[:k][:a].upcase")).to match(nil_report)
  end

  # `h` is read before the call that fills it, so only a later iteration sees what the call wrote.
  {
    "a bare local" => "%s(h)",
    "a local in parentheses" => "%s((h))",
    "the local a write reads" => "%s(g = h)\ng",
    "a keyword's value" => "%s_key(k: h)"
  }.each do |shape, call|
    it "floors #{shape} for the next iteration of a block or loop" do
      ["[1, 2].each { |j| h[:a].upcase if j == 2; %s }",
       "while name.pop\nh[:a].upcase if other.go?\n%s\nend"].each do |body|
        filled = "h = {}\n#{format(body, format(call, 'fill'))}"
        expect(undefined_methods(filled)).to eq([])
        expect(undefined_methods(filled.gsub("fill", "look"))).to match(nil_report)
      end
    end
  end

  it "floors a Set the project's method grows and a keyword handed on through super" do
    source = <<~RUBY
      require "rigor/testing"
      include Rigor::Testing
      class Parent
        def keep(**kw) = kw[:h][0] = "s"
      end
      class Child < Parent
        def keep(**kw) = super
        def grow(set) = set.add(3)
        def run
          grow(s = Set[1])
          dump_type(s.include?(3))
          keep(h: (h = {}))
          h[0].upcase
        end
      end
    RUBY
    rows = analyze(source).diagnostics
    expect(rows.select { |row| row.rule == "call.undefined-method" }).to eq([])
    expect(rows.map(&:message).grep(/dump_type/)).to eq(["dump_type: bool"])
  end

  it "reads a block parameter as another local than the one it shadows" do
    expect(undefined_methods("h = {}\ng = {}\n[1].each { |h| other.keep((h), g) }\nh[:a].upcase")).to match(nil_report)
  end

  it "keeps what the callee does not hold" do
    expect(undefined_methods("zz_unknown((h = {}; 1))\nh[:a].upcase")).to match(nil_report)
    expect(undefined_methods("zz_unknown(h = {}, h[:a].upcase)")).to match(nil_report)
    expect(undefined_methods("zz_unknown(h = nil)\nh.upcase")).to match(nil_report)
    expect(undefined_methods("zz_unknown(h = {})\nh = {}\nh[:a].upcase")).to match(nil_report)
    expect(undefined_methods("[1].include?(h = {})\nh[:a].upcase")).to match(nil_report)
  end
end
