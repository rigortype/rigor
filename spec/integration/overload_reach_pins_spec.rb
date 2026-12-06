# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"

require "rigor/analysis/runner"
require "rigor/configuration"

# ADR-140 S0 (#3790): overload selection's answers before the redesign, pinned. `spec/integration/fixtures/
# overload_reach/` is checked from inside its directory; every call there is a `# row:` whose `dump.type` diagnostics
# (column order) and other diagnostics this spec pins.
#
# Three kinds of row:
#
# - wrong: today's answer contradicts Ruby or the RBS's ordered semantics. Each example pins it with the issue whose
#   fix flips it, and the slice that fixes it updates the pin.
# - held: core precision ADR-140's rule must keep (`Array#[]`, `String#[]`, `Array#*`, Integer arithmetic, block-or-not
#   selection). A slice that moves one of these has hit a falsifier, not a pin.
# - loss: a precise answer ADR-140 accepts trading for `Dynamic`; the slice that trades it updates the pin.
#
# Ruby is the ground truth: {OverloadReachPins::TRUTH} runs each core expression under the running interpreter
# (4.0.10 in the Flake), so every `wrong` row on a core method shows the value today's answer misses.
module OverloadReachPins
  FIXTURE = File.expand_path("fixtures/overload_reach", __dir__)
  SOURCE = "lib/overload_reach.rb"
  ROW_LABEL = /# row: (\w+)/

  # Label => [Ruby expression, its `inspect` under Ruby]: the row's call with values Ruby can run. Every row has a
  # truth here or a reason in {NO_TRUTH}.
  TRUTH = {
    array_times_float: ["([1, 2, 3] * 2.0).class", "Array"],
    coerce_numeric: ["(1 + MyNum.new).class", "MyNum"],
    affinity_object_arm: ["Pref.new.m(Sub1.new)", ":base"],
    spaceship_non_string: ['"a" <=> 1', "nil"],
    union_receiver_no_arm: ['[{ "a" => 1 }, [1], 3].map { |j| j["a"] rescue $!.class }', "[1, TypeError, TypeError]"],
    wide_facet_times: ["(1 * (2**-1)).class", "Rational"],
    wide_facet_sleep: ["sleep(2**-20).class", "Integer"],
    array_index_int: ["[1, 2, 3][1].class", "Integer"],
    array_index_range: ["[1, 2, 3][0..1]", "[1, 2]"],
    array_index_start_length: ["[1, 2, 3][1, 5]", "[2, 3]"],
    array_index_literal: ["[1, 2, 3][0]", "1"],
    array_index_union: ["[[1, 2, 3][1], [1, 2, 3][0..1], [1, 2, 3][9]]", "[2, [1, 2], nil]"],
    array_first_untyped: ["[1, 2, 3].first(2)", "[1, 2]"],
    string_index_int: ['"abc"[1]', '"b"'],
    string_index_range: ['"abc"[0..1]', '"ab"'],
    string_index_literal: ['"abc"[0]', '"a"'],
    array_times_int: ["[1, 2] * 2", "[1, 2, 1, 2]"],
    array_times_string: ['[1, 2] * ","', '"1,2"'],
    array_times_literal_string: ['[1, 2] * ","', '"1,2"'],
    array_times_literal_int: ["[1, 2] * 2", "[1, 2, 1, 2]"],
    integer_plus_integer: ["(1 + 2).class", "Integer"],
    integer_plus_union: ["[1 + 2, 1 + 2.0].map(&:class)", "[Integer, Float]"],
    integer_times_untyped: ["[1 * 2, 1 * 2.0, 1 * 1r, 1 * 1i].map(&:class)", "[Integer, Float, Rational, Complex]"],
    integer_plus_float: ["(1 + 2.0).class", "Float"],
    integer_plus_rational: ["(1 + 1r).class", "Rational"],
    integer_minus_numeric: ["[1 - 2.0, 1 - 1r, 1 - 1i].map(&:class)", "[Float, Rational, Complex]"],
    blockless_map: ["[1].map.class", "Enumerator"],
    block_map: ["[1].map(&:to_s)", '["1"]'],
    blockless_times: ["3.times.class", "Enumerator"],
    block_times: ["3.times { nil }", "3"],
    rand_integer: ["[rand(0).class, rand(3).class]", "[Float, Integer]"],
    prior_value_pin: ['[/a/.match?("a"), /a/.match?(nil)]', "[true, false]"],
    prior_facet_nil: ['(1 + Integer("2")).class', "Integer"]
  }.freeze

  # Rows Ruby cannot check, and why: their methods exist only in the fixture's RBS, whose ordered semantics are the
  # truth, or their value depends on no runnable input.
  NO_TRUTH = {
    singleton_second_arm: "RBS only: `(singleton(Gadget))` takes `Gadget`",
    exact_second_arm: "RBS only: `(Cat)` takes a `Cat`",
    second_arm_project_class: "RBS only: `(Symbol, Mark)` takes a `Mark`",
    supertype_argument: "RBS only: an `Animal` reaches both arms",
    identical_parameters: "RBS only: the declaration says either return",
    bounded_variable: "RBS only: a String is no `X < Numeric`",
    empty_double_splat: "RBS only: `mi(**{})` passes nothing",
    block_probe_untyped: "RBS only: a String argument takes the `(String)` arm",
    block_probe_report: "RBS only: as block_probe_untyped",
    array_times_float_report: "the report of array_times_float",
    coerce_numeric_report: "the report of coerce_numeric",
    affinity_object_arm_report: "the report of affinity_object_arm",
    prior_bot_argument: "the argument raises, so the call never returns"
  }.freeze

  PRELUDE = <<~RUBY
    class MyNum < Numeric
      def coerce(_other) = [MyNum.new, self]
      def +(_other) = MyNum.new
    end
    class Base1; end
    class Sub1 < Base1; end
    class Pref
      def m(x) = x.is_a?(Base1) ? :base : :obj
    end
  RUBY

  module_function

  # Line => label, from the fixture's source.
  def labels
    File.readlines(File.join(FIXTURE, SOURCE)).each_with_index.filter_map do |line, index|
      match = ROW_LABEL.match(line)
      [index + 1, match[1].to_sym] if match
    end.to_h
  end

  # `label => { dumps:, diagnostics: }`, in column order; diagnostics off a labelled line under `nil`.
  def observed
    @observed ||= Dir.chdir(FIXTURE) do
      runner = Rigor::Analysis::Runner.new(configuration: Rigor::Configuration.load(".rigor.yml"), cache_store: nil,
                                           workers: 0)
      result = runner.run
      InternalAnalyzerErrorGuard.check!(result, context: "overload_reach_pins_spec")
      by_label(result.diagnostics, labels)
    end
  end

  def by_label(diagnostics, labels)
    diagnostics.sort_by { |d| [d.line, d.column] }.each_with_object({}) do |diagnostic, rows|
      path = diagnostic.path.to_s
      label = path.end_with?(SOURCE) ? labels[diagnostic.line] : nil
      row = rows[label] ||= { dumps: [], diagnostics: [] }
      if diagnostic.rule == "dump.type"
        row[:dumps] << diagnostic.message.delete_prefix("dump_type: ")
      else
        row[:diagnostics] << diagnostic.rule
      end
    end
  end

  # Label => the `inspect` Ruby gives its {TRUTH} expression, from one child interpreter.
  def ruby_truth
    @ruby_truth ||= begin
      script = PRELUDE + TRUTH.map { |label, (expr, _)| "puts \"#{label}\\t\#{(#{expr}).inspect}\"" }.join("\n")
      out, err, status = Open3.capture3(RbConfig.ruby, "-e", script, stdin_data: "")
      raise "truth script failed: #{err}" unless status.success?

      out.lines.to_h { |line| line.chomp.split("\t", 2).then { |label, value| [label.to_sym, value] } }
    end
  end
end

RSpec.describe "ADR-140 S0: overload selection's answers today (#3790)" do
  def row(label) = OverloadReachPins.observed.fetch(label, { dumps: [], diagnostics: [] })

  def dumps(label) = row(label)[:dumps]

  def diagnostics(label) = row(label)[:diagnostics]

  it "reports nothing off a labelled row, and has a truth only for rows that exist" do
    expect(OverloadReachPins.observed[nil]).to be_nil
    expect(OverloadReachPins::TRUTH.keys - OverloadReachPins.labels.values).to eq([])
  end

  it "gives every row a Ruby truth or a reason it has none, never both" do
    labels = OverloadReachPins.labels.values
    expect(labels - OverloadReachPins::TRUTH.keys - OverloadReachPins::NO_TRUTH.keys).to eq([])
    expect(OverloadReachPins::TRUTH.keys & OverloadReachPins::NO_TRUTH.keys).to eq([])
    expect(OverloadReachPins::NO_TRUTH.keys - labels).to eq([])
  end

  it "pins every fixture row in an example of this file" do
    pinned = File.read(__FILE__).scan(/(?:dumps|diagnostics)\(:(\w+)\)/).flatten.map(&:to_sym).uniq
    expect(OverloadReachPins.labels.values - pinned).to eq([])
  end

  it "records Ruby's answer for every core expression" do
    expect(OverloadReachPins.ruby_truth).to eq(OverloadReachPins::TRUTH.transform_values(&:last))
  end

  describe "wrong today" do
    it "takes the first singleton arm for the second arm's class object" do
      # RBS: `pick2(Gadget)` takes `(singleton(Gadget)) -> Gadget`. Flip this when #2844 is fixed.
      expect(dumps(:singleton_second_arm)).to eq(["Widget"])
    end

    it "takes the first arm for an argument of exactly the second arm's class" do
      # RBS: a `Cat` takes `(Cat) -> :cat`. Flip this when #2844 is fixed.
      expect(dumps(:exact_second_arm)).to eq([":dog"])
    end

    it "takes the first arm for a project class the second arm names, beside a core arm" do
      # RBS: a `Mark` takes `(Symbol, Mark) -> Mark` (textbringer's `Buffer#[]=`). Flip this when #2844 is fixed.
      expect(dumps(:second_arm_project_class)).to eq(["Integer"])
    end

    it "takes the first arm for a supertype argument both arms overlap" do
      # RBS: an `Animal` may take either arm, `:dog | :cat`. Flip this when #2385 is fixed.
      expect(dumps(:supertype_argument)).to eq([":dog"])
    end

    it "reads the first of two arms with identical parameters" do
      # RBS: `() -> String | () -> Integer` declares either, `String | Integer`. Flip this when #1462 is fixed.
      expect(dumps(:identical_parameters)).to eq(["String"])
    end

    it "ignores the upper bound of a method type variable" do
      # RBS: a String is no `X < Numeric`, so `[T] (T) -> Array[T]` answers `Array[String]`.
      # Flip this when #3033 is fixed.
      expect(dumps(:bounded_variable)).to eq(["String"])
    end

    it "lets a Hash reading of an empty double splat reach an int parameter" do
      # Ruby: `mi(**{})` passes nothing and takes `() -> :none`; a Hash is no `int`. Flip this when #3721 is fixed.
      expect(dumps(:empty_double_splat)).to eq(["Dynamic[:int | :none]"])
    end

    it "binds the first arm's block parameter for an untyped argument while the return joins both" do
      # A String argument takes `(String) { (String) -> void }`. Flip this when #2823 is fixed.
      expect(dumps(:block_probe_untyped)).to eq(["Integer"])
    end

    it "reports a String method on the first arm's block parameter" do
      # The error-level false positive of #2823: `v.upcase` runs for a String argument. Flip this when #2823 is fixed.
      expect(diagnostics(:block_probe_report)).to eq(["call.undefined-method"])
    end

    it "answers bot for a wide Dynamic facet against Kernel#sleep" do
      # Ruby: `sleep(2**-20)` is an Integer. Flip this when #1368 is fixed.
      expect(dumps(:wide_facet_sleep)).to eq(["bot"])
    end

    it "reads a wide Dynamic facet through the receiver-affinity arm" do
      # Ruby: `1 * (2**-1)` is a Rational. Flip this when #1368 is fixed.
      expect(dumps(:wide_facet_times)).to eq(["Integer"])
    end

    it "types Array * Float through the string arm" do
      # Ruby: `[1, 2, 3] * 2.0` is an Array (`int` through `Float#to_int`). Flip this when #3790 is fixed.
      expect(dumps(:array_times_float)).to eq(["String"])
      expect(diagnostics(:array_times_float_report)).to eq(["call.undefined-method"])
    end

    it "types Integer + a coercing Numeric as Integer" do
      # Ruby: `1 + MyNum.new` goes through `coerce` and is a MyNum; no RBS arm takes it.
      # Flip this when #3790 is fixed.
      expect(dumps(:coerce_numeric)).to eq(["Integer"])
      expect(diagnostics(:coerce_numeric_report)).to eq(["call.undefined-method"])
    end

    it "moves an (Object) catch-all ahead of the arm a subclass argument takes" do
      # Ruby and RBS: a `Sub1` takes `(Base1) -> :base`; the affinity reorder reads `(Object)` first, so the comparison
      # is reported always falsey (flow.always-truthy-condition). Flip this when #3790 is fixed.
      expect(dumps(:affinity_object_arm)).to eq([":obj"])
      expect(diagnostics(:affinity_object_arm_report)).to eq(["flow.always-truthy-condition"])
    end

    it "types String <=> Integer as a comparison result" do
      # Ruby: `"a" <=> 1` is nil. Flip this when #3790 is fixed.
      expect(dumps(:spaceship_non_string)).to eq(["-1 | 0 | 1"])
    end

    it "adds the first overload's return of union members no arm takes" do
      # Ruby: `[1]["a"]` and `3["a"]` raise TypeError; only the Hash member answers. Flip this when #3790 is fixed.
      expect(dumps(:union_receiver_no_arm)).to eq(["1 | Integer"])
    end
  end

  describe "held: core precision the redesign keeps" do
    it "reads Array#[] by its argument" do
      expect(dumps(:array_index_int)).to eq(["Integer"])
      expect(dumps(:array_index_range)).to eq(["Array[Integer]?"])
      expect(dumps(:array_index_start_length)).to eq(["Array[Integer]?"])
      expect(dumps(:array_index_literal)).to eq(["1"])
    end

    it "reads String#[] by its argument" do
      expect(dumps(:string_index_int)).to eq(["String?"])
      expect(dumps(:string_index_range)).to eq(["String?"])
      expect(dumps(:string_index_literal)).to eq(['"a"'])
    end

    it "reads Array#* by its argument" do
      expect(dumps(:array_times_int)).to eq(["Array[Integer]"])
      expect(dumps(:array_times_string)).to eq(["String"])
      expect(dumps(:array_times_literal_string)).to eq(['"1,2"'])
      expect(dumps(:array_times_literal_int)).to eq(["[1, 2, 1, 2]"])
    end

    it "reads Integer arithmetic by its argument" do
      expect(dumps(:integer_plus_integer)).to eq(["Integer"])
      expect(dumps(:integer_plus_float)).to eq(["Float"])
      expect(dumps(:integer_plus_rational)).to eq(["Rational"])
      expect(dumps(:integer_plus_union)).to eq(["Float | Integer"])
      expect(dumps(:integer_minus_numeric)).to eq(["Complex | Float | Integer | Rational"])
      expect(dumps(:integer_times_untyped)).to eq(["Dynamic[BigDecimal | Complex | Float | Integer | Rational]"])
    end

    it "distributes a union argument over Array#[]'s arms" do
      expect(dumps(:array_index_union)).to eq(["Array[Integer] | Integer | nil"])
    end

    it "reads Array#first(untyped) through the arm its arity admits" do
      expect(dumps(:array_first_untyped)).to eq(["Array[Integer]"])
    end

    it "selects by block presence" do
      expect(dumps(:blockless_map)).to eq(["Enumerator[Integer, Array[Dynamic[top]]]"])
      expect(dumps(:block_map)).to eq(["Array[decimal-int-string]"])
      expect(dumps(:blockless_times)).to eq(["Enumerator[Integer, Integer]"])
      expect(dumps(:block_times)).to eq(["Integer"])
    end
  end

  describe "held by ADR-140's named priors" do
    it "keeps an untyped argument out of a value-pinned arm beside another (P1)" do
      # `Regexp#match?` declares `(nil) -> false` beside `(interned?, ?int) -> bool`.
      expect(dumps(:prior_value_pin)).to eq(["bool"])
    end

    it "drops a Dynamic facet's nil member (P2)" do
      # `Integer(untyped)` is `Dynamic[Integer | nil]`; no `Integer#+` arm takes the `nil`.
      expect(dumps(:prior_facet_nil)).to eq(["Integer"])
    end

    it "reads a bot argument through the receiver-affinity arm (P3)" do
      expect(dumps(:prior_bot_argument)).to eq(["Integer"])
    end
  end

  describe "loss: precise today, Dynamic under ADR-140" do
    it "reads rand(Integer) as Float | Integer" do
      # ADR-140 reads `(Integer)` against `?0` as a value-dependent reach, so the slice that lands the walk answers
      # `Dynamic[Float | Integer]` and updates this pin.
      expect(dumps(:rand_integer)).to eq(["Float | Integer"])
    end
  end
end
