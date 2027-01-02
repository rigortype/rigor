# frozen_string_literal: true

require "spec_helper"

# Issue #4501 — a self-call in the receiver or an argument of a call may write an instance variable, whose old `nil` was
# still read past the statement and in the call's block. Each shape is paired with a control where nothing can have
# written it, which must keep reporting.
RSpec.describe "An instance variable past a self-call in another call's operands (issue #4501)", type: :runner do
  def rows(body, rule: "call.undefined-method")
    source = <<~RUBY
      require "rigor/testing"
      include Rigor::Testing

      class Sample
        attr_reader :name

        def initialize
          @x = nil
          @name = "n"
        end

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

  def after(callee, call: "$stdout.puts(callee)")
    rows("@x = nil\n#{call}\n@x.upcase\nend\n#{callee}\ndef other")
  end

  [
    "$stdout.puts(%s)", "$stdout&.puts(%s)", "$stdout.puts(*%s)", "$stdout.puts(a: %s)", '$stdout.puts("#{%s}")',
    "z = $stdout.puts(%s)", "[%s].size", "%s.to_s.size", "h = {}; h[:a] = [%s]", "return if [%s].empty?",
    "$stdout.puts([1].map { %s })", "$stdout.puts(1 > 2 ? 1 : %s)", "noop(%s)", "$stdout.puts(self.%s)",
    "$stdout.puts(build, %s)", "[%s].each { 1 }"
  ].each do |shape|
    it "forgets the nil the self-call may have overwritten: `#{shape}`" do
      expect(rows("@x = nil\n#{format(shape, 'reset')}\n@x.upcase")).to eq([])
    end

    it "keeps the report when the self-call writes another variable: `#{shape}`" do
      expect(rows("@x = nil\n#{format(shape, 'quiet')}\n@x.upcase")).to match(nil_report)
    end
  end

  it "forgets it in the call's own block" do
    expect(rows("@x = nil\n[reset].each { @x.upcase }")).to eq([])
    expect(rows("@x = nil\n[quiet].each { @x.upcase }")).to match(nil_report)
  end

  it "keeps the report of a nil the block writes" do
    expect(rows("@x = nil\n[reset].each { @x = nil; @x.upcase }")).to match(nil_report)
  end

  it "forgets a nil that only a guard showed" do
    expect(rows("return if @x\n$stdout.puts(reset)\n@x.upcase")).to eq([])
  end

  it "keeps the report past a call not seen to write the variable" do
    ["$stdout.puts(name)", "$stdout.puts(build)", "$stdout.puts(self.class)", "$stdout.puts(inspect)",
     "$stdout.puts(-> { reset })"].each do |call|
      expect(rows("@x = nil\n#{call}\n@x.upcase")).to match(nil_report)
    end
  end

  it "reads the callee's body and those of the self-calls it makes" do
    ["def callee = (@x, _y = build)", "def callee = (@x ||= build)", "def callee = (@x = nil; @x = build)",
     "def callee = [1].each { @x = build }", "def callee = (callee; tap { reset })"].each do |callee|
      expect(after(callee)).to eq([])
    end
    ["def callee = -> { @x = build }", "def callee\ndef inner = (@x = build)\nbuild\nend"].each do |callee|
      expect(after(callee)).to match(nil_report)
    end
  end

  it "keeps the report past a callee that assigns only a literal nil, proven or not" do
    expect(after("def callee = (@x = nil)")).to match(nil_report)
    expect(after("def callee = (@x = nil; build)")).to match(nil_report)
  end

  it "takes a proven write from a method the class's own hides" do
    source = <<~RUBY
      module Pre
        def reset = (@x = "s")
      end

      class Prepended
        prepend Pre
        def initialize = (@x = nil)
        def reset = 1

        def run
          @x = nil
          $stdout.puts(reset)
          @x.upcase
        end
      end
    RUBY
    expect(analyze(files: { "code.rb" => source }).diagnostics.map(&:rule)).not_to include("call.undefined-method")
  end

  it "makes the variable untyped, so a branch on it may go either way" do
    expect(rows("@x = nil\n$stdout.puts(reset)\nv = @x\ndump_type(v)")).to eq(["dump_type: Dynamic[top]"])
    branch = "@x = nil\n$stdout.puts(%s)\nt = @x.nil? ? \"ok\" : nil\nt.upcase"
    expect(rows(format(branch, "reset"), rule: "call.possible-nil-receiver")).to match([/possible nil receiver/])
    expect(rows(format(branch, "quiet"), rule: "call.possible-nil-receiver")).to eq([])
  end

  it "counts any value a callee assigns, whatever it assigns last" do
    expect(after("def callee = (@x = build; @x = nil)")).to eq([])
  end

  it "stops following self-calls at a budget" do
    chain = ->(size) { (1..size).map { |i| "def c#{i} = c#{i + 1}" }.join("\n") + "\ndef c#{size + 1} = (@x = build)" }
    expect(after("def callee = c1\n#{chain.call(5)}")).to eq([])
    expect(after("def callee = c1\n#{chain.call(40)}")).to match(nil_report)
  end

  it "holds in a class method" do
    methods = "1\nend\ndef self.fill = (@z = 1.to_s)\ndef self.idle = 1\ndef self.go\n@z = nil\n" \
              "$stdout.puts(%s)\n@z.upcase"
    expect(rows(format(methods, "fill"))).to eq([])
    expect(rows(format(methods, "idle"))).to match(nil_report)
  end

  it "leaves a variable that is not nil at its type" do
    ["$stdout.puts(reset)", "$stdout.puts(build)", "[reset].each { 1 }"].each do |call|
      %w[2 false].each do |value|
        expect(rows("@x = #{value}\n#{call}\nv = @x\ndump_type(v)")).to eq(["dump_type: #{value}"])
      end
    end
  end

  it "widens past a `yield` beside the self-call as before" do
    expect(rows("@x = 2\n$stdout.puts(yield, quiet)\nv = @x\ndump_type(v)")).to match([/"s"/])
  end

  describe "against a declared return type" do
    def mismatches(body, returns)
      source = <<~RUBY
        class Report
          attr_reader :path

          def initialize(path)
            @path = path
            @rows = File.readlines(path)
          end

          def load
            @rows = File.readlines(@path) if @rows.nil?
            @rows
          end

          def renumber = (@rows = [1, 2, 3])

          def ids
            #{body}
            @rows
          end
        end
      RUBY
      sig = "class Report\n  def ids: () -> #{returns}\nend\n"
      analyze(files: { "lib/report.rb" => source, "sig/report.rbs" => sig },
              config: { "paths" => ["lib"], "signature_paths" => ["sig"] })
        .diagnostics.map(&:rule).grep("def.return-type-mismatch")
    end

    it "adds no type the callee does not store" do
      expect(mismatches("@rows = [1]\n$stdout.puts(load.size)", "Array[Integer]")).to eq([])
      expect(mismatches("@rows = nil\n$stdout.puts(path)", "nil")).to eq([])
      expect(mismatches("@rows = nil\n$stdout.puts(renumber.size)", "Array[Integer]?")).to eq([])
      expect(mismatches("@rows = nil\n$stdout.puts(path)", "Integer")).to eq(["def.return-type-mismatch"])
    end
  end
end
