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
    end
  RBS

  definition = <<~RUBY
    class K
      def three = yield(1, "s", :t)
      def two = yield(1, "s")
      def rest = yield(1, "x")
      def trail = yield(1, "x", :t)
      def opt3 = yield(1, "x")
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
      expect(dumps_for(source)).to eq(["dump_type: Integer"])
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

    it "still binds the leading parameters by position" do
      expect(dumps_for("K.new.opt3 { |a, b, c| Rigor.dump_type([a, b, c]) }\n"))
        .to eq(["dump_type: [Integer, String, Symbol]"])
    end
  end
end
