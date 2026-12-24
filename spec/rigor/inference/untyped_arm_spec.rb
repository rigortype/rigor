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
    tests = ["op ? 1 : nil", "!op ? nil : 1", "op.nil? ? nil : 1", "(op || rand > 2) ? 1 : nil", "(o = op) ? 1 : nil",
             "(!op && rand > 0.5) ? nil : 1"]
    expect(reported(tests.map { |test| each_op("v = #{test}; v.abs") }).reject { |_, found| found }.keys).to eq([])
  end

  it "reads a test for truth as a value test over true and false" do
    body = "@flags.each { |f| v = if f then 1 elsif !f then 2 end; [v].each { |w| w.abs } }"
    expect(reported([body]).values).to eq([false])
  end

  it "keeps the value a passed test names" do
    lookup = "l = { add: 1 }[op]; l.abs"
    bodies = [
      each_op("next unless op == :add; #{lookup}"), each_op("next if op != :add; #{lookup}"),
      each_op("case op when :add then #{lookup} end"), each_op("while op == :add do #{lookup}; op = :sub end"),
      each_op("if op == :add && rand > 0.5 then #{lookup} end"),
      each_op("case op when :add, :sub then l = LABELS[op]; l.upcase end"),
      each_op("op = :other if op.nil?; if op == :new then l = { new: 1 }[op]; l.abs end")
    ]
    expect(reported(bodies).select { |_, found| found }.keys).to eq([])
  end

  it "keeps the listed Integers a passed literal or range takes" do
    lookup = "l = { 0 => 'zero' }[b]; l.upcase"
    bodies = [
      "@bits.each { |b| case b when 0 then #{lookup} end }", "@bits.each { |b| case b when 0, 5 then #{lookup} end }",
      "@bits.each { |b| case b when 0...1 then #{lookup} end }",
      "@bits.each { |b| case b when ..0 then #{lookup} end }",
      "@bits.each { |b| l = case b when 0 then { 0 => 'zero' }[b] else 'x' end; l.upcase }",
      "@bits.each { |b| next unless b.is_a?(Integer); case b when 0 then #{lookup} end }"
    ]
    expect(reported(bodies).select { |_, found| found }.keys).to eq([])
    missed = ["@bits.each { |b| case b when 1 then #{lookup} end }",
              "@bits.each { |b| case b when 0..1 then #{lookup} end }"]
    expect(reported(missed).values).to eq([true, true])
    read = "bit = other || (rand > 0.5 ? 0 : 1); read = case bit"
    expect(dump("#{read} when 1 then bit else raise end", "read")).to eq("1 | Dynamic[top]")
    expect(dump("#{read} when 1..4 then bit else raise end", "read")).to eq("1 | Dynamic[top]")
    expect(dump("#{read} when 5 then bit else raise end", "read")).to eq("Dynamic[top]")
    sized = "size = other || ARGV.first.to_s.to_i; read = case size when 0..4 then size else raise end"
    expect(dump(sized, "read")).to eq("Integer | Numeric")
  end

  it "keeps the untyped arm where a method answers a class for it" do
    bodies = ["l = { ':add' => 1, ':sub' => 2 }[op.inspect]; l.abs",
              "l = { 'add' => 1, 'sub' => 2 }[op.inspect[1..]]; l.abs"]
    expect(reported(bodies.map { |body| each_op(body) }).values).to eq([false, false])
    expect(reported([each_op("l = { ':add' => 1 }[op.inspect]; l.abs")]).values).to eq([true])
    expect(dump("op = other || :add", "op.inspect")).to eq("\":add\" | Dynamic[top]")
    expect(dump("op = other || ARGV.size", "op.inspect")).to eq("String")
  end

  it "lists no value a test names once the paths of the test meet again" do
    bodies = [
      each_op('puts "none" if op.nil?; op.size'), each_op('puts "none" if op == :none; l = LABELS[op]; l.upcase'),
      each_op("next if op == :sub; l = { add: 1 }[op]; l.abs"),
      each_op('case op when :sub then next when nil then puts "none" end; l = { add: 1 }[op]; l.abs'),
      each_op("case op when Symbol then 1 when String then 2 end; op.abs")
    ]
    expect(reported(bodies).select { |_, found| found }.keys).to eq([])
  end

  it "types a value of a class no listed value is of by a passed class test" do
    expect(reported([each_op("op.lenght if op.is_a?(String)")]).values).to eq([true])
  end

  it "keeps a class it is tested for over a union of classes and listed values" do
    dumped = dump("value = rand > 0.5 ? 'text' : (rand > 0.5 ? 1 : other)", "value.is_a?(Integer) ? value : 1")
    expect(dumped).to eq("1 | Dynamic[top]")
    mixed = "value = rand > 0.5 ? ARGV.first.to_s : (other || 1)"
    expect(dump(mixed, "value.is_a?(String) ? value : 1")).to eq("1 | String")
  end

  it "takes the nil off a value a collection includes" do
    body = each_op("o = rand > 0.5 ? op : nil; o.size if %i[add sub].include?(o)")
    expect(reported([body]).values).to eq([false])
  end

  it "reads what a splat collects as untyped" do
    bodies = ["@pairs.each { |op, *rest| v = rest.first; v.abs }",
              "@lists.each { |op, *rest| rest.each { |v| v.abs } }"]
    expect(reported(bodies).values).to eq([false, false])
  end

  it "still reports a nil the path did not give" do
    test = "if op == :add || op == :sub then"
    bodies = [
      each_op('v = [nil, "a"].sample; v = "b" if op == :add || op == :sub; v.upcase'),
      each_op("v = nil; #{test} 1 else 2 end; v.abs"),
      each_op("#{test} 1 else v = [1, 2].map { |i| next nil if i > 1; i }; w = v[1]; w.abs end")
    ]
    expect(reported(bodies).reject { |_, found| found }.keys).to eq([])
  end

  it "withholds the nil a return in a block carries out of a path only the untyped arm reaches" do
    guarded = "if op == :add || op == :sub then 1 else [1].each { return nil }; 2 end"
    expect(reported(["#{each_op('v = kind(op); v.abs')}\nend\ndef kind(op)\n#{guarded}"]).values).to eq([false])
  end

  it "takes the nil a path gives a local, and what the path lists for it stays" do
    arms = "if op == :add then v = 1 elsif op == :sub then v = 2 end"
    once = "v = 1 if op == :add || op == :sub"
    expect(reported([arms, once].map { |body| each_op("v = nil; #{body}; v.abs") }).values).to eq([false, false])
    bound = "op = other || :add; if op == :add then v = 1 else v = { b: 2 }[op] end"
    expect(dump(bound, "v")).to eq("1 | 2 | Dynamic[top]")
  end

  it "withholds the nil of a path nested in another one" do
    outer = "bit = @bits.first; op = @ops.first; if op == :add || op == :sub then 1 else"
    exits = "bit = @bits.first; @ops.each { |op| case op when :add, :sub then next else 1 end;"
    total = "w = case bit when 0 then 1 when 1 then 2 end; [w].each { |v| v.abs }"
    test = "v = bit == 0 || bit == 1 ? 1 : nil; v.abs"
    failed = "v = bit != 0 && bit != 1 ? nil : 1; v.abs"
    bodies = [total, test, failed].map { |body| "#{outer} #{body} end" } +
             [total, test].map { |body| "#{exits} #{body} }" }
    expect(reported(bodies).select { |_, found| found }.keys).to eq([])
    unknown = "#{outer} v = rand > 0.5 ? 1 : nil; v.abs end"
    expect(reported([unknown]).values).to eq([true])
  end

  it "reads no nil out of a collection that may have lost it in place" do
    bodies = [
      "cells.compact!; cells.each { |c| c.upcase }", "cells.compact!; cells.flatten.each { |c| c.upcase }",
      "cells.reject!(&:nil?); first, = cells; first.upcase", "cells.compact!; case cells; in [c] then c.upcase; end",
      "cells.each { |c| c.upcase }"
    ].map { |body| "cells = other || [nil, 'a']; #{body}" }
    hash = "opts = other || { a: nil, b: 1 }; opts.compact!; opts.each { |_key, value| value.succ }"
    expect([*bodies, hash].select { |body| nil_reported?(body) }).to eq([])
  end

  it "reads no nil out of a listed row a block spreads" do
    source = <<~RUBY
      class Rows
        def initialize = (@rows = ARGV.map { |s| [s == "+" ? :add : :sub, s == "-" ? nil : 1] })
        def add(x) = @rows << x
        def read = @rows.each { |op, v| v.succ }
      end
    RUBY
    expect(analyze(source).diagnostics.map(&:rule)).not_to include("call.possible-nil-receiver")
  end

  it "lists no class a test names once the paths of the test meet again" do
    lookup = "l = LABELS[op]; l.upcase"
    bodies = [
      each_op("puts 1 if op.is_a?(String); #{lookup}"),
      each_op("kind = op.is_a?(String) ? 1 : 2; #{lookup}; kind"),
      each_op("case op when String then puts 1 end; #{lookup}"),
      each_op("next if op.is_a?(String) && op.empty?; #{lookup}"),
      each_op("next if op == :noop && $DEBUG; #{lookup}"), each_op("next if op.nil? && $DEBUG; op.size"),
      each_op("next unless !op.nil? || $DEBUG; op.size"), each_op("next unless op.nil? || $DEBUG; op.size")
    ]
    expect(reported(bodies).select { |_, found| found }.keys).to eq([])
  end

  it "keeps what a compound test names, writes, or mutates" do
    named = each_op("if op == :new || op == :old then l = { new: 1, old: 2 }[op]; l.abs end")
    expect(reported([named]).values).to eq([false])
    expect(dump("op = other || :add; 1 if (op = nil) && other", "op")).to eq("nil")
    expect(dump("s = other || 'a'; s << 'b' if other", "s")).to include("String")
    expect(dump("l = other || [1]; l << 2 if ARGV.first", "l")).to include("Array[")
    array = "l = rand > 0.5 ? ARGV.dup : (other || :add); l << 1 if ARGV.first"
    expect(dump(array, "l")).to include("Array[Dynamic[top] | String]")
    covered = "op = other || :add; case op when nil then 1 when String then 2 else raise end"
    expect(dump(covered, "op")).to eq("NilClass | String")
  end

  it "ends the path with its arm, and keeps the path around a nested one" do
    after = each_op("(op == :add || op == :sub) ? 1 : 2; v = rand > 0.5 ? nil : 1; v.abs")
    left = each_op("w = if op == :add || op == :sub then 1 else 2 end; v = [1].map { next nil }.first; v.abs")
    later = "@ops.map { |op| if op == :add || op == :sub then 1 else 2 end; next nil if rand > 0.5; 1 }" \
            ".each { |v| v.abs }"
    expect(reported([after, left, later]).values).to eq([true, true, true])
  end

  it "still reports the nil of a path a test for the truth of an instance variable leads to" do
    expect(reported(["@op = @ops.last\nv = @op ? 1 : nil\nv.abs"]).values).to eq([true])
  end

  it "keeps the class a value has beside the last listed one a test takes" do
    mixed = "value = rand > 0.5 ? ARGV.first.to_s : (other || :add)"
    left = "left = case value when :add, :sub then 0 else value end"
    expect(dump("#{mixed}; #{left}", "left")).to eq("0 | Dynamic[top] | String")
  end

  it "reads a path out of an instance variable" do
    body = "@op = @ops.last\nv = case @op when :add then 1 when :sub then 2 end\n[v].each { |w| w.abs }"
    expect(reported([body]).values).to eq([false])
  end

  it "does not count up over a fold or a loop" do
    ["memo.fetch(x, 0) + 1", "1 + memo.fetch(x, 0)", "(memo[x] || 0).succ"].each do |step|
      keys = dump("h = [1, 2].each_with_object({}) { |x, memo| memo[x] = #{step} }", "h.keys.first")
      expect(keys).to eq("1 | 2"), "#{step}: #{keys}"
    end
    expect(dump("n = other || 0; [1, 2].each { n += 1 }", "n")).to eq("0 | 1 | Dynamic[top]")
    expect(dump("n = 0; [1, 2].each { n += 1 }", "n")).to eq("Integer")
    counted = "h = {}; [1, 2].each { |e| h[e] = (h[e] || 0).succ }"
    expect(dump(counted, "h")).to eq("Hash[1 | 2, 1 | Dynamic[top]]")
    passed = "a = other || 1; b = other || 2; [1, 2].each { a = b; b = 's' }"
    expect(dump(passed, "a")).to eq("Dynamic[top] | Integer | String")
  end

  it "steps a listed value once" do
    bodies = ["@bits.each { |b| l = { 1 => 'a', 2 => 'b' }[b + 1]; l.upcase }",
              "@bits.each { |b| l = { 1 => 'a', 2 => 'b' }[1 + b]; l.upcase }",
              "@bits.each { |b| l = { 1 => 'a', 2 => 'b' }[b.succ]; l.upcase }"]
    expect(reported(bodies).values).to eq([false, false, false])
  end

  it "does not list what a collection held before a store Rigor cannot place" do
    expect(dump("list = other || [0]; list << 'a'", "list.last")).to eq("Dynamic[top]")
    expect(dump("pair = other || [0, 'a']", "pair.first")).to eq("0 | Dynamic[top]")
    expect(dump("pair = other || [1, nil]", "pair.sample")).to eq("Dynamic[top]")
    expect(dump("op = other || :add", "op.to_proc")).to eq("Dynamic[top]")
  end

  describe "over a signature" do
    let(:sig) { { "sink.rbs" => <<~RBS } }
      class Sink
        def take: (String) -> void
        def take_any: (String?) -> void
        def last: (untyped) -> String
        def none: (untyped) -> String
        def maybe: (untyped) -> String?
      end
    RBS
    let(:source) { <<~RUBY }
      class Sink
        def take(value) = nil
        def take_any(value) = nil
        def last(other)
          list = [0]
          list << other
          Sink.new.take(list.last)
          Sink.new.take(0)
          list.last
        end
        def none(other)
          list = [0, nil]
          list << other
          Sink.new.take(list.sample)
          Sink.new.take_any(list.sample)
          list.sample
        end
        def maybe(other) = [nil, other || 0].sample
        def pair(other) = Sink.new.take(other || [1, nil])
      end
    RUBY

    it "judges no argument and no return by the listed values" do
      found = analyze(source, sig: sig).diagnostics.map { |d| [d.line, d.rule.to_s] }
      expect(found).to contain_exactly([8, "call.argument-type-mismatch"], [14, "call.argument-type-mismatch"],
                                       [11, "def.return-type-mismatch"])
    end
  end

  # The type of `value` after `setup` in a method whose parameter `other` Rigor cannot type.
  def dump(setup, value)
    source = "require 'rigor/testing'\ndef run(other)\n#{setup}\nRigor::Testing.dump_type(#{value})\nend\n"
    analyze(source).diagnostics.map(&:message).grep(/dump_type/).first.to_s.delete_prefix("dump_type: ")
  end

  def nil_reported?(body)
    analyze("def run(other)\n#{body}\nend\n").diagnostics.any? { |d| d.rule.to_s == "call.possible-nil-receiver" }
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

    it "takes a value out of a typed part without its nil" do
      nilable = comb.union(listed, comb.constant_of(nil))
      expect(described_class.taken(nilable)).to eq(comb.union(listed, comb.untyped))
      expect(described_class.taken(comb.tuple_of(listed, comb.constant_of(nil)))).to eq(comb.untyped)
      expect(described_class.join([nilable])).to eq(comb.union(nilable, comb.untyped))
    end

    it "keeps the block types a receiver with an untyped arm has" do
      receiver = comb.union(listed, comb.untyped)
      expect(described_class.block_params(receiver) { [string] }).to eq([string])
      expect(described_class.block_params(receiver) { |type| type == listed ? [listed] : [] })
        .to eq([comb.union(listed, comb.untyped)])
    end

    it "asks a listed receiver again only over an answer that lists values beside a class" do
      receiver = comb.union(listed, comb.untyped)
      inspected = comb.constant_of(":add")
      credited = ->(answer) { described_class.credit_receiver(answer, receiver) { inspected } }
      expect(credited.call(comb.union(inspected, string))).to eq(comb.union(inspected, comb.untyped))
      kept = [string, comb.union(string, comb.nominal_of("Integer")), comb.union(inspected, string, comb.untyped),
              comb.union(comb.constant_of(true), comb.constant_of(false))]
      kept.each { |answer| expect(credited.call(answer)).to eq(answer) }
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
