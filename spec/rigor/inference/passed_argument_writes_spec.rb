# frozen_string_literal: true

require "spec_helper"

# Issue #4470 — Ruby evaluates the arguments of a `yield` or `super` in order before it hands them over, so what they
# write or mutate holds in the later arguments and after the call. The evaluator had no handler for either node and
# kept the scope the arguments started from, so `yield(s = 1); s.bit_length` reported `bit_length` on the old String.
#
# Each shape is paired with a control that writes another local, or a String, and must keep reporting: a scope that
# forgot `s` altogether would pass without it.
RSpec.describe "what the arguments of a yield or super write", type: :runner do
  def undefined_methods(body)
    source = "class Sample\ndef run(other)\ns = \"a\"\n#{body}\nend\nend\n"
    analyze(source).diagnostics.select { |row| row.rule == "call.undefined-method" }.map(&:message)
  end

  {
    "after a yield" => "yield(%s)\ns.bit_length",
    "after a super" => "super(%s)\ns.bit_length",
    "after a super with a block" => "super(%s) { 2 }\ns.bit_length",
    "after a super's block-pass argument" => "super(&(%s))\ns.bit_length",
    "in a later argument" => "yield((%s), s.bit_length)",
    "after a write inside a splat and a keyword" => "yield(*[1], key: (%s))\ns.bit_length",
    "after a yield whose value is assigned" => "x = yield(%s)\ns.bit_length\nx",
    "after a yield in an array" => "[yield(%s)]\ns.bit_length",
    "after a yield passed to a call" => "puts(yield(%s))\ns.bit_length",
    "after a yield a call is made on" => "yield(%s).foo\ns.bit_length",
    "after a nested yield" => "yield(yield(%s))\ns.bit_length",
    "in the branch a yield decides" => "if yield(%s)\ns.bit_length\nend"
  }.each do |shape, body|
    it "holds #{shape}" do
      expect(undefined_methods(format(body, "s = 1"))).to eq([])
      expect(undefined_methods(format(body, "other = 1"))).to contain_exactly(/undefined method `bit_length' for "a"/)
      expect(undefined_methods(format(body, "s = :b"))).to contain_exactly(/undefined method `bit_length' for :b/)
    end
  end

  it "holds an in-place mutation" do
    expect(undefined_methods("list = []\nyield(list.push(1))\nlist.first.bit_length")).to eq([])
    expect(undefined_methods("list = []\nyield(list.dup)\nlist.first.bit_length"))
      .to contain_exactly(/undefined method `bit_length' for nil/)
  end

  # The block or the superclass method may change what it is handed.
  {
    "a Hash" => ["yield(h = {})", "h[:a].upcase"],
    "an Array handed to a super" => ["super(h = [])", "h.first.upcase"],
    "a Hash that holds another key" => ["yield(h = { b: 1 })", "h[:a].upcase"],
    "a Hash handed to a super that holds another key" => ["super(h = { b: 1 })", "h[:a].upcase"],
    "a Hash as a keyword" => ["yield(1, key: (h = {}))", "h[:a].upcase"],
    "a Hash inside an Array" => ["yield([h = {}])", "h[:a].upcase"],
    "an Array two locals name" => ["yield(h = i = [])", "h.first.upcase\ni.first.upcase"],
    "an Array in an operand" => ["puts(yield(h = []))", "h.first.upcase"],
    "an Array a super's block fills" => ["super(h = []) { h << \"a\" }", "h.first.upcase"],
    "an instance variable" => ["yield(@passed = [])", "@passed.first.upcase"],
    "an instance variable in an operand" => ["[yield(@passed = [])]", "@passed.first.upcase"],
    "an instance variable a super in an operand takes" => ["x = { k: super(@passed = nil) }", "@passed.upcase\nx"],
    "a global" => ["yield($passed = nil)", "$passed.upcase"],
    "a class variable" => ["yield(@@passed = nil)", "@@passed.upcase"]
  }.each do |shape, (call, use)|
    it "does not hold the literal contents of #{shape} written in an argument" do
      expect(undefined_methods("#{call}\n#{use}")).to eq([])
    end
  end

  it "does not hold a flag of an options Hash written in an argument" do
    source = "def run\nyield(opts = { verbose: false })\nputs 1 if opts[:verbose]\nend\n"

    expect(analyze(source).diagnostics.map(&:rule).grep(/\Aflow\./)).to eq([])
  end

  it "keeps the class of what a block of the super assigns to a local its argument wrote" do
    ["super(n = 1) { n = \"a\" }", "[super(n = 1) { n = \"a\" }]"].each do |call|
      expect(undefined_methods("#{call}\nn.upcase")).to eq([])
    end
  end

  it "evaluates a super's block-pass after its arguments" do
    expect(undefined_methods("b = [1]\nsuper(b.push(\"a\"), &b.last.nope)")).to eq([])
    expect(undefined_methods("b = [1]\nsuper(b.dup, &b.last.nope)")).to contain_exactly(/undefined method `nope'/)
  end

  it "holds in the rescue clause of a call that raises" do
    body = "begin\nyield(%s)\nrescue StandardError\ns.bit_length\nend"

    expect(undefined_methods(format(body, "s = 1"))).to eq([])
    expect(undefined_methods(format(body, "other = 1"))).to contain_exactly(/undefined method `bit_length'/)
  end

  # A global, since a local or instance variable the block captures is marked for its writes anyway.
  it "gives a rescue clause what a super's block wrote before it raised" do
    body = "$x = nil\nbegin\nyield(super(1) { %s = \"s\"; work; $x = nil })\nrescue ArgumentError\n$x.upcase\nend"

    expect(undefined_methods(format(body, "$x"))).to eq([])
    expect(undefined_methods(format(body, "$y"))).to contain_exactly(/undefined method `upcase' for nil/)
  end

  it "keeps a local that only a nested block's or method's own local shares its name with" do
    ["yield(z = 1, [1].each { |_x; h| h = {} })", "yield(z = 1, def helper = (h = {}))"].each do |call|
      expect(undefined_methods("h = { a: nil }\n#{call}\nh[:a].upcase")).to contain_exactly(/`upcase' for nil/)
    end
  end

  it "threads nested arguments once under a rescue" do
    evaluations = lambda do |depth|
      count = 0
      counted = receive(:eval_local_write).and_wrap_original do |original, node|
        count += 1
        original.call(node)
      end
      allow_any_instance_of(Rigor::Inference::StatementEvaluator).to counted # rubocop:disable RSpec/AnyInstance
      nested = (1..depth).reduce("s") { |inner, _| "yield((s = 1), #{inner})" }
      undefined_methods("begin\n#{nested}\nrescue StandardError\nend")
      count
    end

    expect(evaluations.call(8)).to be < evaluations.call(4) * 4
  end

  it "joins the path of a next in an argument" do
    source = <<~RUBY
      require "rigor/testing"
      include Rigor::Testing
      def run
        s = :before
        [1, nil].each do |x|
          s = :arg
          yield(x || next)
          s = :after
        end
        dump_type(s)
      end
    RUBY
    dumped = analyze(source).diagnostics.map(&:message).grep(/dump_type/)

    expect(dumped).to contain_exactly(a_string_including(":before", ":arg", ":after"))
  end
end
