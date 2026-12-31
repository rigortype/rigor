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

  it "keeps what the callee does not hold" do
    expect(undefined_methods("zz_unknown((h = {}; 1))\nh[:a].upcase")).to match(nil_report)
    expect(undefined_methods("zz_unknown(h = {}, h[:a].upcase)")).to match(nil_report)
    expect(undefined_methods("zz_unknown(h = nil)\nh.upcase")).to match(nil_report)
    expect(undefined_methods("zz_unknown(h = {})\nh = {}\nh[:a].upcase")).to match(nil_report)
    expect(undefined_methods("[1].include?(h = {})\nh[:a].upcase")).to match(nil_report)
  end
end
