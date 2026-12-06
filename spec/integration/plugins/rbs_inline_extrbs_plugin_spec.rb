# frozen_string_literal: true

# Issue #1073 / ADR-112 WD1–WD2 — `# @extrbs` comment lines read as a type source by the bundled `rigor-rbs-inline`
# plugin. Each fact attaches to the synthesized member as the `%a{rigor:v1:…}` annotation that says the same thing,
# so the call site and the method body read it as they read one written in `.rbs`.

require "spec_helper"

unless defined?(RBS_INLINE_PLUGIN_LIB)
  RBS_INLINE_PLUGIN_LIB = File.expand_path(
    "../../../plugins/rigor-rbs-inline/lib", __dir__
  )
end
$LOAD_PATH.unshift(RBS_INLINE_PLUGIN_LIB) unless $LOAD_PATH.include?(RBS_INLINE_PLUGIN_LIB)
require "rigor-rbs-inline"

RSpec.describe "plugins/rigor-rbs-inline: `# @extrbs` comments (#1073)" do
  before { Rigor::Plugin.unregister! }
  after { Rigor::Plugin.unregister! }

  let(:plugin_class) { Rigor::Plugin::RbsInline }

  def synthesize(source)
    Dir.mktmpdir("rigor-rbs-inline-extrbs-") do |dir|
      path = File.join(dir, "subject.rb")
      File.write(path, source)
      Rigor::Plugin::RbsInline::Synthesizer.new(require_magic_comment: false).call(path)
    end
  end

  # The synthesized RBS without the comment lines the gem's writer echoes above each member.
  def rbs_of(outcome)
    text = outcome.is_a?(Array) ? outcome[1] : outcome
    text.lines.grep_v(/\A\s*#/).join
  end

  def notices_of(outcome)
    outcome.is_a?(Array) ? outcome[2] : []
  end

  def messages(result, rule)
    result.diagnostics.select { |d| d.qualified_rule == rule }.map(&:message)
  end

  # The probe rows X and Y of docs/notes/20260912-inline-refinement-carrier-probe.md, plus the standalone form.
  describe "the return position" do
    {
      "standalone" => ["# @extrbs return: non-empty-string"],
      "row X: above `# @rbs return: String`" => ["# @extrbs return: non-empty-string", "# @rbs return: String"],
      "row X: above `#: () -> String`" => ["# @extrbs return: non-empty-string", "#: () -> String"],
      "row Y: below `#: () -> String`" => ["#: () -> String", "# @extrbs return: non-empty-string"]
    }.each do |label, comment_lines|
      it "types the call site as the refinement (#{label})" do
        comments = comment_lines.map { |line| "  #{line}\n" }.join
        result = run_plugin(source: <<~RUBY)
          require "rigor/testing"

          class Probe
          #{comments}  def name = "x"
          end

          Rigor.assert_type("non-empty-string", Probe.new.name)
        RUBY

        expect(result.diagnostics.map(&:message)).to be_empty
      end

      it "keeps the plain `() -> String` beside the annotation (#{label})" do
        comments = comment_lines.map { |line| "  #{line}\n" }.join
        outcome = synthesize("class Probe\n#{comments}  def name = \"x\"\nend\n")

        expect(rbs_of(outcome)).to include("%a{rigor:v1:return: non-empty-string}\n  def name: () -> String")
        expect(notices_of(outcome)).to be_empty
      end
    end

    it "checks the body against the refinement" do
      result = run_plugin(source: <<~RUBY)
        class Probe
          # @extrbs return: non-empty-string
          # @rbs return: String
          def name = 1
        end
      RUBY

      expect(messages(result, "def.return-type-mismatch").join).to include("declared non-empty-string")
    end

    it "lets the neighbouring `@rbs` still bind the slots the `@extrbs` line does not state" do
      result = run_plugin(source: <<~RUBY)
        class Probe
          # @extrbs f: finite-float
          # @rbs return: String
          def g(f) = 1
        end
      RUBY

      expect(messages(result, "def.return-type-mismatch").join).to include("declared String")
    end
  end

  describe "a parameter position" do
    ["# @extrbs f: finite-float", "# @extrbs f: finite-float\n  # @rbs f: Float"].each do |comments|
      it "narrows the parameter in the body and at the call site (#{comments.lines.size} line(s))" do
        result = run_plugin(source: <<~RUBY)
          require "rigor/testing"

          class Probe
            #{comments}
            def g(f)
              Rigor.assert_type("finite-float", f)
              f
            end
          end

          Probe.new.g(Float::NAN)
        RUBY

        expect(messages(result, "assert.type-mismatch")).to be_empty
        expect(messages(result, "call.argument-type-mismatch").join).to include("finite-float")
      end
    end

    it "declares a plain-RBS `@extrbs` as `@rbs` would, with no diagnostic" do
      outcome = synthesize(<<~RUBY)
        class Probe
          # @extrbs order: :asc | :desc
          def h(order) = order
        end
      RUBY

      expect(rbs_of(outcome)).to include("def h: (:asc | :desc order) -> untyped")
      expect(rbs_of(outcome)).not_to include("rigor:v1:param")
      expect(notices_of(outcome)).to be_empty
    end

    it "uses the plain `@extrbs` type over a `#:` that states the same slot" do
      outcome = synthesize(<<~RUBY)
        class Probe
          #: (Symbol) -> void
          # @extrbs order: :asc | :desc
          def h(order) = nil
        end
      RUBY

      expect(rbs_of(outcome)).to include("def h: (:asc | :desc) -> void")
      expect(notices_of(outcome)).to be_empty
    end

    it "attaches a refinement-readable plain type beside an `@rbs` for the slot, so the `@rbs` still binds" do
      outcome = synthesize(<<~RUBY)
        class Probe
          # @extrbs value: Integer
          # @rbs value: String
          def h(value) = value
        end
      RUBY

      expect(rbs_of(outcome)).to include("%a{rigor:v1:param: value is Integer}")
      expect(rbs_of(outcome)).to include("(String value)")
    end
  end

  describe "the method-type and `%a{…}` forms" do
    it "splits a method type into its parameter and return slots, by the `def`'s own parameters" do
      outcome = synthesize(<<~RUBY)
        class Probe
          # @extrbs (non-empty-string s, ?Integer[1..10], k: :a | :b) -> positive-int
          def m(s, n = 1, k:) = 1
        end
      RUBY

      rbs = rbs_of(outcome)
      expect(rbs).to include("%a{rigor:v1:param: s is non-empty-string}")
      expect(rbs).to include("%a{rigor:v1:param: n is Integer[1..10]}")
      expect(rbs).to include("%a{rigor:v1:return: positive-int}")
      expect(rbs).to include("def m: (String s, ?Integer n, k: :a | :b) -> Integer")
      expect(notices_of(outcome)).to be_empty
    end

    it "carries an `%a{…}` line onto the member" do
      outcome = synthesize(<<~RUBY)
        class Probe
          # @extrbs %a{pure}
          # @rbs return: Integer
          def pp = 1
        end
      RUBY

      expect(rbs_of(outcome)).to include("%a{pure}\n  def pp: () -> Integer")
    end

    it "picks an annotation delimiter the payload does not close" do
      outcome = synthesize(<<~RUBY)
        class Probe
          # @extrbs return: { a: non-empty-string }
          def rec = { a: "x" }
        end
      RUBY

      expect(rbs_of(outcome)).to include("%a(rigor:v1:return: { a: non-empty-string })")
    end
  end

  # ADR-112 WD2 and ADR-32 WD12: a line Rigor does not read is reported, never swallowed, and never becomes a type.
  describe "lines that are not read" do
    it "reports a mis-indented `# @extrbs` absorbed into the `@rbs` paragraph above it" do
      outcome = synthesize(<<~RUBY)
        class Probe
          # @rbs return: String
          #  @extrbs return: non-empty-string
          def name = "x"
        end
      RUBY

      expect(rbs_of(outcome)).not_to include("rigor:v1:return")
      expect(notices_of(outcome).size).to eq(1)
      expect(notices_of(outcome).first).to include("line 3", "continuation of the annotation above it")
    end

    it "surfaces the absorbed line as `source-rbs-annotation-not-honoured` through a real run" do
      result = run_plugin(source: <<~RUBY)
        class Probe
          # @rbs return: String
          #  @extrbs return: non-empty-string
          def name = "x"
        end
      RUBY

      rows = result.diagnostics.select { |d| d.qualified_rule == "source-rbs-annotation-not-honoured" }
      expect(rows.map(&:severity)).to eq([:info])
      expect(rows.first.message).to include("@extrbs")
    end

    {
      "a slot the method does not have" => ["# @extrbs nope: String\n  def bad(a) = 1", "`nope` names no parameter"],
      "a splat in a method type" => ["# @extrbs (*Integer) -> String\n  def bad(*a) = 1", "does not read"],
      "a method type of another arity" => ["# @extrbs (Integer, Integer) -> String\n  def bad(a) = 1",
                                           "does not match the method's parameters"],
      "a tag form `@extrbs` does not take" => ["# @extrbs skip\n  def bad = 1", "is not one of the forms"],
      "a line above a non-method" => ["# @extrbs return: String\n  attr_reader :bad", "not a method definition"]
    }.each do |label, (body, reason)|
      it "reports #{label} and applies nothing" do
        outcome = synthesize("class Probe\n  #{body}\nend\n")

        expect(rbs_of(outcome)).not_to match(/rigor:v1:(?:return|param):/)
        expect(notices_of(outcome).join).to include(reason)
      end
    end

    it "reads the first of two lines for one slot and reports the second" do
      outcome = synthesize(<<~RUBY)
        class Probe
          # @extrbs return: non-empty-string
          # @extrbs return: positive-int
          def name = "x"
        end
      RUBY

      expect(rbs_of(outcome)).to include("%a{rigor:v1:return: non-empty-string}")
      expect(rbs_of(outcome)).not_to include("positive-int")
      expect(notices_of(outcome).join).to include("line 3", "a second time")
    end

    it "reports an `@extrbs` line attached to no declaration" do
      outcome = synthesize("class Probe\n  # @rbs return: Integer\n  def ok = 1\nend\n\n# @extrbs return: String\n")

      expect(notices_of(outcome).join).to include("line 6", "not in the comment block of a method definition")
    end

    it "opts a file whose only annotation is an `@extrbs` line into synthesis" do
      outcome = synthesize("class Probe\n  # @extrbs return: non-empty-string\n  def name = \"x\"\nend\n")

      expect(outcome).not_to be_nil
    end

    it "leaves a file with no `@extrbs` and no annotation alone" do
      expect(synthesize("class Probe\n  # @extrbs-like prose\n  def name = \"x\"\nend\n")).to be_nil
    end
  end
end
