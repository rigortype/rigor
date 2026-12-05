# frozen_string_literal: true

# Issue #3533 (ADR-116 WD15, slice 3487-K1) — a block literal's positional parameters receive the values Ruby
# lands in them, end to end: the RBS block type through the dispatcher's probe to `BlockParameterBinder`.
#
# The probe answers the block type's `required + optional` list. For a block type with an optional, rest or
# trailing positional that list is not a count of values, so a slot whose landing moves with the count binds
# `Dynamic[top]`: the "no diagnostic" examples below are programs CRuby runs without error.

require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/configuration"

RSpec.describe "where a block literal's positional values land (#3533)" do
  signature = <<~RBS
    class K
      def three: () { (Integer, String, Symbol) -> void } -> void
      def two: () { (Integer, String) -> void } -> void
      def rest: () { (Integer, *String) -> void } -> void
      def trail: () { (Integer, *String, Symbol) -> void } -> void
      def opt3: () { (Integer, ?String, ?Symbol) -> void } -> void
      def one_rest: () { (Integer, *String) -> void } -> void
      def one_opt: () { (Integer, ?String) -> void } -> void
      def pick: (Integer) { (Integer, *String) -> void } -> void
              | (String) { (Integer, *String) -> void } -> void
      def give: [T] () { (Integer, *String) -> T } -> T
    end

    class KF
      def o2: () { (Integer, String) -> void } -> void
      def both: (Integer) { (Integer, String) -> void } -> void
              | (String) { (Integer, ?String) -> void } -> void
    end

    class KV
      def o2: () { (Integer, ?String) -> void } -> void
    end

    class KW
      def rest: () { (Integer, *String) -> void } -> void
    end

    class KOpt
      def each: () { (?Integer, k: String) -> void } -> void
      def lead: () { (Integer, ?Integer, k: String) -> void } -> void
    end

    class KReq
      def each: () { (Integer, k: String) -> void } -> void
    end
  RBS

  definition = <<~RUBY
    class K
      def three = yield(1, "s", :t)
      def two = yield(1, "s")
      def rest = yield(1, "x")
      def trail = yield(1, "x", :t)
      def opt3 = yield(1, "x")
      def one_rest = yield(1)
      def one_opt = yield(1)
      def pick(_key) = yield(1, "x")
      def give = yield(1, "x")
    end

    class KF
      def o2 = yield(1, "s")
      def both(_key) = yield(1, "s")
    end

    class KV
      def o2 = yield(1)
    end

    class KW
      def rest = yield(1, "x")
    end

    class KOpt
      def each = yield(k: "x")
      def lead = yield(1, k: "x")
    end

    class KReq
      def each = yield(1, k: "x")
    end
  RUBY

  define_method(:diagnostics_for) do |source|
    FileUtils.mkdir_p("lib")
    FileUtils.mkdir_p("sig")
    File.write(File.join("lib", "k.rb"), definition)
    File.write(File.join("lib", "use.rb"), source)
    File.write(File.join("sig", "k.rbs"), signature)
    configuration = Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib], "workers" => 0)
    )
    guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[lib]).diagnostics
  end

  def dumps_for(source)
    diagnostics_for(source).select { |d| d.qualified_rule == "dump.type" }.map(&:message)
  end

  # Everything the run reports about the calling file other than the dumps.
  def findings_for(source)
    diagnostics_for(source).reject { |d| d.qualified_rule == "dump.type" }
                           .map { |d| "#{d.qualified_rule}: #{d.message}" }
  end

  around do |example|
    Dir.mktmpdir("rigor-block-slot-landing-") { |dir| Dir.chdir(dir) { example.run } }
  end

  describe "a block type that yields a fixed number of values" do
    it "binds a parameter after a rest from the last value" do
      expect(dumps_for("K.new.three { |a, *r, z| Rigor.dump_type(z) }\n")).to eq(["dump_type: Symbol"])
    end

    it "binds a parameter after an optional one before the optional" do
      source = "K.new.two { |a, b = 9, c| Rigor.dump_type(b); Rigor.dump_type(c) }\n"

      expect(dumps_for(source)).to eq(["dump_type: Dynamic[top]", "dump_type: String"])
    end

    it "spreads a tuple the same way" do
      source = "[[1, \"s\"]].each { |a, b = 9, c| Rigor.dump_type(b); Rigor.dump_type(c) }\n"

      expect(dumps_for(source)).to eq(["dump_type: Dynamic[top]", 'dump_type: "s"'])
    end

    it "reports a call the landed type does not answer" do
      expect(findings_for("K.new.three { |a, *r, z| z.center(3) }\n")).to include(a_string_matching(/center/))
    end
  end

  describe "a block type that yields a varying number of values" do
    it "reports nothing on a trailing parameter of a block type with a rest" do
      source = "K.new.rest { |a = 0, z| puts z.upcase; Rigor.dump_type(a) }\n"

      expect(findings_for(source)).to eq([])
      # `a` is its default when one value is yielded and the `Integer` when more are.
      expect(dumps_for(source)).to eq(["dump_type: Dynamic[top]"])
    end

    it "reports nothing on a trailing parameter of a block type with a rest and a trailing positional" do
      expect(findings_for("K.new.trail { |a = 0, z| puts z.to_proc }\n")).to eq([])
    end

    it "reports nothing on a parameter after a rest whichever optional the yield reaches" do
      # `z` is the `String` when two values are yielded and the `Symbol` when three are.
      expect(findings_for("K.new.opt3 { |a, *r, z| puts z.center(3) }\n")).to eq([])
      expect(findings_for("K.new.opt3 { |a, *r, z| puts z.to_proc }\n")).to eq([])
      expect(dumps_for("K.new.opt3 { |a, *r, z| Rigor.dump_type(z) }\n")).to eq(["dump_type: Dynamic[top]"])
    end

    it "reports nothing on an optional parameter a short yield leaves to its default" do
      # Ruby prints S: one value is yielded, `z` takes it, and `a` keeps its default.
      expect(findings_for("K.new.one_rest { |a = \"s\", z| puts a.upcase }\n")).to eq([])
      expect(findings_for("K.new.one_opt { |a, b = 0| puts b.bit_length }\n")).to eq([])
      expect(dumps_for("K.new.one_opt { |a, b = 0| Rigor.dump_type([a, b]) }\n"))
        .to eq(["dump_type: [Integer, Dynamic[top]]"])
    end

    it "still binds the required leading parameters by position" do
      expect(dumps_for("K.new.opt3 { |a, b, c| Rigor.dump_type([a, b, c]) }\n"))
        .to eq(["dump_type: [Integer, String, Symbol]"])
    end
  end

  # The interval reaches the binder as a property of the probe's list (`VaryingBlockSupply`), so every route the
  # list takes has to keep it. Each example reads `z` in `|a = 0, z|`, which a list read as a fixed count binds
  # to a value's type.
  describe "the routes a varying block type takes to the binder" do
    it "keeps the interval when every member of a union receiver declares the same block type" do
      source = "kv = rand < 0.5 ? K.new : KW.new\nkv.rest { |a = 0, z| puts z.upcase; Rigor.dump_type(z) }\n"

      expect(findings_for(source)).to eq([])
      expect(dumps_for(source)).to eq(["dump_type: Dynamic[top]"])
    end

    it "does not read a fixed and a varying member of a union receiver as one answer" do
      source = "fv = rand < 0.5 ? KF.new : KV.new\nfv.o2 { |a = 0, z| Rigor.dump_type(z) }\n"

      expect(dumps_for(source)).to eq(["dump_type: Dynamic[top]"])
    end

    it "keeps the interval through overload selection" do
      source = "K.new.pick(1) { |a = 0, z| puts z.upcase; Rigor.dump_type(z) }\n"

      expect(findings_for(source)).to eq([])
      expect(dumps_for(source)).to eq(["dump_type: Dynamic[top]"])
    end

    it "does not read a fixed and a varying overload a splat reaches as one answer" do
      source = "args = [rand < 0.5 ? 1 : \"k\"]\nKF.new.both(*args) { |a = 0, z| Rigor.dump_type(z) }\n"

      expect(dumps_for(source)).to eq(["dump_type: Dynamic[top]"])
    end

    it "keeps the interval on the block-return path" do
      source = "v = K.new.give { |a = 0, z| z.upcase }\nRigor.dump_type(v)\n"

      expect(findings_for(source)).to eq([])
      expect(dumps_for(source)).to eq(["dump_type: Dynamic[top]"])
    end
  end

  # Issue #3485 — a block literal that takes no keyword receives the block type's keyword as one more positional
  # Hash, after the values yielded: `KOpt#each` yields `k: "x"` alone, which binds `|a|` to `{k: "x"}`.
  describe "a block type that declares a keyword" do
    it "reports nothing on a slot the keyword Hash may fill" do
      source = "KOpt.new.each { |a| p a.fetch(:k); Rigor.dump_type(a) }\n"

      expect(findings_for(source)).to eq([])
      expect(dumps_for(source)).to eq(["dump_type: Dynamic[top]"])
      expect(dumps_for("KOpt.new.lead { |a, b| Rigor.dump_type(b) }\n")).to eq(["dump_type: Dynamic[top]"])
    end

    it "keeps a slot every count fills with a required positional" do
      expect(dumps_for("KReq.new.each { |a| Rigor.dump_type(a) }\n")).to eq(["dump_type: Integer"])
      expect(dumps_for("KOpt.new.lead { |a, b| Rigor.dump_type(a) }\n")).to eq(["dump_type: Integer"])
    end

    # Guard: a block that takes a keyword or `**` parameter receives the Hash there, not in a positional slot.
    it "keeps the positional slot of a block that takes the keywords itself" do
      expect(dumps_for("KOpt.new.each { |a, k:| Rigor.dump_type(a) }\n")).to eq(["dump_type: Integer"])
      expect(dumps_for("KOpt.new.each { |a, **| Rigor.dump_type(a) }\n")).to eq(["dump_type: Integer"])
      expect(dumps_for("KOpt.new.each { |a, **nil| Rigor.dump_type(a) }\n")).to eq(["dump_type: Dynamic[top]"])
    end
  end
end
