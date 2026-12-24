# frozen_string_literal: true

require "spec_helper"

# Issue #4218 — an element that lists values, in an ivar another method stores anything into, is those values beside an
# untyped arm. No report about the value itself survives, and a `nil` only the untyped arm can reach does not report.
RSpec.describe Rigor::Inference::UntypedArm, type: :runner do
  # The ivars every example reads, each stored into with an argument Rigor cannot type.
  let(:setup) { <<~RUBY }
    LABELS = { add: "plus", sub: "minus" }.freeze
    BITS = { 0 => "zero", 1 => "one" }.freeze
    def initialize
      @ops = ARGV.map { |s| s == "+" ? :add : :sub }
      @bits = ARGV.map { |s| s == "+" ? 0 : 1 }
      @flags = ARGV.map { |s| s == "+" }
      @pairs = ARGV.map { |s| [s == "+" ? :add : :sub, s] }
      @hashes = ARGV.map { |s| { op: s == "+" ? :add : :sub } }
      @lists = ARGV.map { |s| s.chars.map { |c| c == "+" ? :add : :sub } }
      @words = ARGV.map(&:upcase)
    end
    def push(x)
      [@ops << x, @bits << x, @flags << x, @pairs << x, @hashes << x, @lists << x]
    end
  RUBY

  # Whether each of `bodies`, a method body of its own in one class, has a diagnostic.
  def reported(bodies)
    source = "class Ops\n#{setup}"
    lines = bodies.to_h do |body|
      first = source.count("\n") + 1
      source << "def m#{first}\n#{body}\nend\n"
      [body, first..source.count("\n")]
    end
    found = analyze("#{source}end\n").diagnostics.select { |d| %i[error warning].include?(d.severity) }.map(&:line)
    lines.transform_values { |range| found.any? { |line| range.cover?(line) } }
  end

  def each_op(body) = "@ops.each { |op| #{body} }"

  it "reports nothing about the value" do
    bodies = ["@ops.last.abs", "@bits.last.upcase", "@flags.last.abs", "@pairs.last.abs", "@lists.last.last.abs"]
    expect(reported(bodies).values).to all(be(false))
  end

  it "reports no nil of a lookup the listed values all find" do
    bodies = [
      each_op("l = LABELS[op]; l.upcase"), each_op("l = LABELS[op.to_sym]; l.upcase"),
      each_op("l = LABELS.values_at(op).first; l.upcase"), each_op("l = LABELS.dig(op); l.upcase"),
      each_op("next unless op.is_a?(Symbol); l = LABELS[op]; l.upcase"),
      each_op("case op when Symbol then l = LABELS[op]; l.upcase end"),
      each_op('i = %i[add sub].index(op); l = "a b".split[i]; l'),
      "@bits.each { |b| l = BITS[b ^ 1]; l.upcase }", "@bits.each { |b| l = BITS[1 - b]; l.upcase }",
      "@ops.map { |op| LABELS[op] }.each { |l| l.upcase }",
      "@pairs.each { |op, text| l = LABELS[op]; l.upcase }",
      "@pairs.each { |pair| op, text = pair; l = LABELS[op]; l.upcase }",
      "@pairs.each { |pair| l = LABELS[pair.first]; l.upcase }",
      "@pairs.each { |pair| case pair; in [op, text] then l = LABELS[op]; l.upcase; end }",
      "@hashes.each { |h| l = LABELS[h[:op]]; l.upcase }",
      "@hashes.each { |h| h => { op: }; l = LABELS[op]; l.upcase }",
      "@lists.each { |ops| ops.each { |op| l = LABELS[op]; l.upcase } }",
      "@lists.flatten.each { |op| l = LABELS[op]; l.upcase }"
    ]
    expect(reported(bodies).select { |_, found| found }.keys).to eq([])
  end

  it "reports no nil of a path only the untyped arm reaches" do
    bodies = [
      each_op('v = case op when :add then "a" when :sub then "b" end; [v].each { |w| w.upcase }'),
      each_op('case op when :add then v = "a" when :sub then v = "b" end; [v].each { |w| w.upcase }'),
      each_op('v = nil; case op when :add then v = "a" when :sub then v = "b" end; v.upcase'),
      each_op('v = if op == :add then "a" elsif op == :sub then "b" end; [v].each { |w| w.upcase }'),
      each_op("[case op when :add then 1 when :sub then 2 end].each { |v| v.abs }"),
      each_op('v = op == :add || op == :sub ? "a" : nil; v.upcase'),
      each_op('v = "a"; v = nil unless op == :add || op == :sub; v.upcase'),
      each_op('unless op != :add && op != :sub then v = "a" end; v.upcase'),
      each_op('unless op == :add || op == :sub then v = nil else v = "a" end; v.upcase'),
      each_op('v = %i[add sub].include?(op) ? "a" : nil; v.upcase'),
      each_op("v = LABELS.key?(op) ? 1 : nil; v.abs"),
      "#{each_op('v = kind(op); v.upcase')}\nend\ndef kind(op)\nreturn nil unless %i[add sub].include?(op)\n1",
      "@ops.map { |op| next nil unless op == :add || op == :sub; 1 }.each { |v| v.abs }",
      '@flags.each { |f| v = case f when true then "a" when false then "b" end; [v].each { |w| w.upcase } }'
    ]
    expect(reported(bodies).select { |_, found| found }.keys).to eq([])
  end

  it "still reports a nil a listed value reaches" do
    bodies = [
      each_op("l = { add: 1 }[op]; l.abs"), each_op("v = case op when :add then 1 end; v.abs"),
      each_op("v = op == :add ? nil : 1; v.abs"), each_op("v = nil; v = 1 if op == :add; v.abs"),
      each_op("v = if op == :add then 1 elsif op == :other then 2 end; v.abs"),
      each_op("v = %i[add].include?(op) ? 1 : nil; v.abs"),
      "@pairs.each { |op, text| l = { sub: 1 }[op]; l.abs }"
    ]
    expect(reported(bodies).reject { |_, found| found }.keys).to eq([])
  end

  it "still reports the nil of a path a test for truth alone leads to, which an untyped nil takes" do
    bodies = [each_op("v = (1 if op); v.abs"), each_op("v = op.nil? ? nil : 1; v.abs"),
              each_op("v = nil; v = 1 if (op); v.abs"), each_op("v = nil; v = 1 unless !op || rand > 1; v.abs")]
    expect(reported(bodies).reject { |_, found| found }.keys).to eq([])
  end

  it "reads a test for truth as a value test over true and false" do
    body = "@flags.each { |f| v = if f then 1 elsif !f then 2 end; [v].each { |w| w.abs } }"
    expect(reported([body]).values).to eq([false])
  end

  it "does not count up over a fold" do
    source = <<~RUBY
      require "rigor/testing"
      Rigor::Testing.dump_type([1, 2].each_with_object({}) { |x, memo| memo[x] = memo.fetch(x, 0) + 1 })
    RUBY
    expect(analyze(source).diagnostics.map(&:message)).to include("dump_type: Hash[1 | 2, Dynamic[top]]")
  end

  it "keeps the class a call answers over a listed argument where it would list a further value" do
    source = <<~RUBY
      require "rigor/testing"
      def step(other)
        suffix = rand > 0.5 ? "b" : other
        Rigor::Testing.dump_type("a" + suffix)
      end
    RUBY
    expect(analyze(source).diagnostics.map(&:message)).to include("dump_type: String")
  end

  it "still reports the listed value where nothing else is stored" do
    expect(reported(["@words.last.abs"]).values).to eq([true])
  end

  describe "over types" do
    let(:comb) { Rigor::Type::Combinator }
    let(:listed) { comb.union(comb.constant_of(:add), comb.constant_of(:sub)) }
    let(:string) { comb.nominal_of("String") }

    it "takes a typed part only beside an untyped arm, and only where it lists values" do
      expect(described_class.typed_part(comb.union(listed, comb.untyped))).to eq(listed)
      [listed, comb.untyped, comb.union(string, comb.untyped), comb.union(comb.constant_of(nil), comb.untyped),
       comb.union(string, listed)].each { |type| expect(described_class.typed_part(type)).to be_nil }
    end

    it "joins the types that list values beside an untyped arm, and nothing else" do
      expect(described_class.join([listed, string, nil])).to eq(comb.union(listed, comb.untyped))
      expect(described_class.join([string])).to eq(comb.untyped)
    end

    it "leaves a call over classes to the answer it has" do
      nilable = comb.union(string, comb.constant_of(nil))
      expect { |b| described_class.credit(nilable, [comb.union(string, comb.untyped)], &b) }.not_to yield_control
      expect { |b| described_class.credit(string, [listed], &b) }.not_to yield_control
      expect(described_class.credit(nilable, [comb.union(listed, comb.untyped)]) { nilable }).to eq(nilable)
      expect(described_class.credit(nilable, [comb.union(listed, comb.untyped)]) { comb.bot }).to eq(nilable)
    end
  end
end
