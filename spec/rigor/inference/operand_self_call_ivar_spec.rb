# frozen_string_literal: true

require "spec_helper"

# Issue #4501 — a self-call in the receiver or an argument of a call may write an instance variable, which was still
# read at its old value past the statement and in the call's block. Each shape is paired with a control where nothing
# can have written it, which must keep reporting.
RSpec.describe "An instance variable past a self-call in another call's operands (issue #4501)", type: :runner do
  def rows(body, rule: "call.undefined-method")
    source = <<~RUBY
      require "rigor/testing"
      include Rigor::Testing

      class Sample
        def initialize
          @x = nil
          @rows = nil
        end

        def clear(*) = (@x = nil)

        def reset = (@x = "s")
        def quiet = (@y = 1)
        def noop(_value) = 1
        def build = eval("[1]")
        def run(*)
          #{body}
        end
      end
    RUBY
    analyze(source).diagnostics.select { |row| row.rule == rule || row.message.start_with?("dump_type") }.map(&:message)
  end

  let(:nil_report) { [/undefined method `upcase' for nil/] }

  [
    "$stdout.puts(%s)", "$stdout&.puts(%s)", "$stdout.puts(*%s)", "$stdout.puts(a: %s)", '$stdout.puts("#{%s}")',
    "z = $stdout.puts(%s)", "[%s].size", "%s.to_s.size", "h = {}; h[:a] = [%s]", "return if [%s].empty?",
    "[1].each(&%s)", "$stdout.puts([1].map { %s })", "$stdout.puts(1 > 2 ? 1 : %s)", "noop(%s)"
  ].each do |shape|
    it "reads what the self-call may have written: `#{shape}`" do
      expect(rows("@x = nil\n#{format(shape, 'reset')}\n@x.upcase")).to eq([])
    end

    it "keeps the report when the self-call writes another variable: `#{shape}`" do
      expect(rows("@x = nil\n#{format(shape, 'quiet')}\n@x.upcase")).to match(nil_report)
    end
  end

  it "reads what the self-call may have written in the call's own block" do
    expect(rows("@x = nil\n[reset].each { @x.upcase }")).to eq([])
    expect(rows("@x = nil\n[quiet].each { @x.upcase }")).to match(nil_report)
  end

  it "keeps the report when the self-call is in a lambda the statement does not run" do
    expect(rows("@x = nil\n$stdout.puts(-> { reset })\n@x.upcase")).to match(nil_report)
  end

  describe "a binding that had ruled nil out" do
    let(:possible_nil) { [/possible nil receiver/] }

    def possible_nils(body) = rows(body, rule: "call.possible-nil-receiver")

    it "gains no nil that the callee is not seen to write, here or in what the method returns" do
      expect(possible_nils("return unless @x\n$stdout.puts(build)\nt = @x\nt.upcase")).to eq([])
      ["@rows = []\n@rows.concat(build)", "(@rows ||= []).concat(build)", "(@rows ||= {}).fetch(build) { 1 }",
       "@rows = []\n$stdout.puts(build)"].each do |fill|
        expect(possible_nils("#{fill}\n@rows\nend\ndef count\nlist = run\nlist.size")).to eq([])
      end
    end

    it "is no proof in a truthiness test" do
      truthy = "flow.always-truthy-condition"
      expect(rows("return unless @x\n$stdout.puts(build)\n@x ? 1 : 2", rule: truthy)).to eq([])
      expect(rows("return unless @x\n$stdout.puts(quiet)\n@x ? 1 : 2", rule: truthy)).to match([/always truthy/])
    end

    it "still reports a nil written after the reset" do
      expect(possible_nils("return unless @x\n[build].each { @x = nil }\nt = @x\nt.upcase")).to match(possible_nil)
      ["clear(build) { 1 }", "clear(yield) { 1 }", "[yield].each { @x = nil }"].each do |call|
        expect(possible_nils("return unless @x\n#{call}\nt = @x\nt.upcase")).to match(possible_nil)
      end
    end

    it "gains no nil from a callee that writes one and then another value" do
      refill = "end\ndef refill = (@x = nil; @x = build)\ndef size\nx = run\nx.size"
      expect(possible_nils("@x = \"a\"\n$stdout.puts(refill)\n@x\n#{refill}")).to eq([])
    end
  end

  describe "a binding that is not nil" do
    it "keeps its type unless a callee is seen to assign the variable" do
      ["$stdout.puts(build)", "[1].each(&method(:build))", "[build].each { 1 }"].each do |call|
        expect(rows("@x = 2\n#{call}\nv = @x\ndump_type(v)")).to eq(["dump_type: 2"])
      end
      expect(rows("@x = 2\n$stdout.puts(reset)\nv = @x\ndump_type(v)")).to match([/"s"/])
      pair = "end\ndef pair = (@x, _y = build)\ndef other"
      expect(rows("@x = 2\n$stdout.puts(pair)\nv = @x\ndump_type(v)\n#{pair}")).not_to eq(["dump_type: 2"])
      through = "end\ndef through(*) = tap { reset }\ndef other"
      expect(rows("@x = 2\n$stdout.puts(through(build))\nv = @x\ndump_type(v)\n#{through}")).to match([/"s"/])
      expect(rows("@x = 2\n$stdout.puts(build, reset)\nv = @x\ndump_type(v)")).to match([/"s"/])
    end
  end

  it "is not written by a callee's `||=` once it holds a truthy value" do
    ["@x ||= \"s\"", "(@x ||= \"s\"; build)"].each do |body|
      fill = "v = @x\ndump_type(v)\nend\ndef fill = (#{body})\ndef other"
      expect(rows("@x = 2\n$stdout.puts(fill)\n#{fill}")).to eq(["dump_type: 2"])
      expect(rows("@x = false\n$stdout.puts(fill)\n#{fill}")).to match([/"s"/])
    end
  end

  it "takes a proven write from a method the class's own hides" do
    source = <<~RUBY
      module Pre
        def reset = (@x = "s")
      end

      class Prepended
        prepend Pre
        def initialize = (@x = 0)
        def reset = 1

        def run
          @x = 0
          $stdout.puts(reset)
          @x.upcase
        end
      end
    RUBY
    expect(analyze(files: { "code.rb" => source }).diagnostics.map(&:rule)).not_to include("call.undefined-method")
  end

  it "may be nil in a test past a `yield`, whose block may write anything" do
    ["$stdout.puts(yield)", "[yield].each { 1 }"].each do |call|
      expect(rows("@x = \"a\"\n#{call}\nr = @x ? 1 : 2\ndump_type(r)")).to eq(["dump_type: 1 | 2"])
    end
  end

  it "keeps the value's truthiness in a type" do
    expect(rows("@x = 2\n$stdout.puts(build)\nv = @x || [nil, 1].sample\ndump_type(v)")).to eq(["dump_type: 2"])
  end

  it "keeps the report past a call that asks self what it is, unless the project defines it" do
    # A `to_s` of its own is enough for {Rigor::Inference::SelfCallIvarWrites} to prove nothing about the class.
    body = "@x = nil\n$stdout.puts(self.class, is_a?(String))\n@x.upcase\nend\ndef to_s\n\"c\""
    expect(rows(body)).to match([/undefined method/])
    expect(rows("#{body}\nend\ndef class\n@x = \"s\"")).to eq([])
  end

  describe "a variable the operand writes after the self-call" do
    it "keeps the value written" do
      expect(rows("$stdout.puts(@rows = [build, 1].size)\nv = @rows\ndump_type(v)")).to eq(["dump_type: 2"])
      expect(rows("(@rows = [build, 1].size).times { v = @rows\ndump_type(v) }")).to eq(["dump_type: 2"])
      expect(rows("@rows = nil\n$stdout.puts(@rows ||= [build, 1].size)\nv = @rows\ndump_type(v)"))
        .to eq(["dump_type: 2"])
    end

    it "is widened when another self-call is outside the write" do
      expect(rows("$stdout.puts(@x = [1, 1].size, reset)\nv = @x\ndump_type(v)")).to match([/"s"/])
    end

    it "is widened when the write may be skipped or is another object's" do
      expect(rows("@x = 0\n$stdout.puts([1].map { @x = yield ? 1 : next })\n@x.upcase")).to eq([])
      expect(rows("@x = nil\n$stdout.puts(String.instance_eval { @x = yield })\n@x.upcase")).to eq([])
      ["((@x = [reset].size) rescue 1)", "begin; @x = [reset].size; rescue; 1; end",
       "(while 1 > [2].size; @x = [reset].size; end)", "(until 1 > [2].size; @x = [reset].size; end)",
       "(for i in [1]; @x = [reset].size; end)"].each do |skipped|
        expect(rows("@x = nil\n$stdout.puts(#{skipped})\nv = @x\ndump_type(v)")).to match([/"s"/])
      end
    end
  end
end
