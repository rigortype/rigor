# frozen_string_literal: true

require "spec_helper"
require_relative "../../support/slot_oracle_dimensions"

# 3487-G1 (#3571), ADR-116 WD15 — the slot oracle. `Inference::SlotLanding` (where Ruby lands supplied values) and
# `Inference::SlotDemand` (the projection of a parameter list onto its integers) are held to the interpreter
# running the suite, in two layers:
#
# - layer 1 generates demands as integers, asks CRuby and the kernel, and compares the landings;
# - layer 2 generates parameter lists as source, reads them through Prism and `SlotDemand`, and compares the
#   landing CRuby gives that source with the kernel's for the projected demand.
#
# The dimensions are in spec/support/slot_oracle_dimensions.rb. Each example pins the number of shapes its
# dimension compared, so an emptied generator fails, beside the empty list of disagreements.
# `SLOT_ORACLE_REPORT=1` prints the table. What the oracle does not ask: carriers (`to_ary`, optimistic marks),
# `ruby2_keywords`, a block pass, a lambda in block position, and a brace against a bare hash.
RSpec.describe "the slot landing oracle" do
  # The report is the PR's evidence, printed once after the dimensions have run; it reads no example state.
  after(:context) { SlotOracle.print_report if ENV["SLOT_ORACLE_REPORT"] } # rubocop:disable RSpec/BeforeAfterAll

  let(:landing) { Rigor::Inference::SlotLanding }
  let(:absent) { Rigor::Inference::SlotLanding::ABSENT }

  describe "layer 1: the kernel against CRuby" do
    it "lands a fixed count of values where CRuby does, strictly and leniently" do
      expect(SlotOracle::Kernel.fixed).to eq([1728, []])
    end

    it "lands a multiple assignment's right-hand side as a lenient demand without optionals" do
      expect(SlotOracle::Kernel.multiple_assignment).to eq([184, []])
    end

    it "spreads a lone Array exactly where `auto_splat?` says, and never for a lambda" do
      expect(SlotOracle::Kernel.lone_array).to eq([1296, []])
    end

    it "lands a call's keywords as one more positional exactly when the callee declares none (rule K)" do
      expect(SlotOracle::Kernel.rule_k).to eq([13_608, []])
    end

    it "answers every demand and supply of rule K as CRuby does, `:maybe` being the join of absent and present" do
      answers = %i[none declared forbidden].to_h do |demand|
        [demand, %i[absent present maybe].map { |supply| landing.keyword_value_lands?(demand, supply) }]
      end

      expect(answers).to eq(SlotOracle::Kernel.rule_k_cells)
      expect(answers.values.flatten.tally).to eq(false => 6, true => 1, maybe: 1, error: 1)
    end

    it "starts the rest's range after the leading slots that landed, even when it collects nothing" do
      expect(SlotOracle::Kernel.rest_ranges).to eq([576, []])
      expect(landing.fixed(1, 2, 1, true, 1, strict: false)[1]).to eq(2...2)
    end

    it "raises on a keyword under `**nil` in both modes, and lands the positionals when none is supplied" do
      expect(SlotOracle::Kernel.forbidden_keywords).to eq([2160, []])
    end

    it "keeps leniency positional: a missing or unknown keyword raises for a proc too" do
      expect(SlotOracle::Kernel.strict_keywords).to eq([1440, []])
    end

    it "lands a spread Array's trailing Hash as a positional value, whatever keywords the block declares" do
      expect(SlotOracle::Kernel.array_ending_in_hash).to eq([2304, []])
    end

    it "does not spread a lone Array yielded beside a keyword" do
      expect(SlotOracle::Kernel.array_beside_keyword).to eq([1728, []])
    end

    # Unmodelled, and pinned so a change in CRuby shows: an empty keyword splat is no keyword to rule K, yet
    # beside a lone Array it keeps the spread only for a block whose parameters are all leading required ones
    # (`vm_callee_setup_block_arg`'s fast path spreads before the keyword flag is read). An optional, a rest, a
    # keyword, `**nil` or a `&blk` parameter stops it. `SlotLanding` has no supply kind for it; a consumer that
    # sees an empty or possibly empty `**h` beside a lone Array has no landing to state.
    it "pins CRuby's answers for an empty keyword splat beside a lone Array" do
      spreading = { "a, b" => "[a, b]", "a, b, c" => "[a, b]", "a," => "[a, nil]" }
      stopped = { "a, b = :d" => "[a, b]", "a, *r" => "[a, r]", "*r, b" => "[r, b]", "a, b, k: 0" => "[a, b]",
                  "a, b, **kw" => "[a, b]", "a, b, **nil" => "[a, b]", "a, b, &blk" => "[a, b]" }
      under_empty_splat = lambda do |lists|
        lists.map { |list, body| SlotOracle.callee(:proc, list, body).call([1, 2], **{}) }
      end
      plain = stopped.map { |list, body| SlotOracle.callee(:proc, list, body).call([1, 2]) }

      expect(under_empty_splat.call(spreading)).to eq([[1, 2], [1, 2], [1, nil]])
      expect(under_empty_splat.call(stopped))
        .to eq([[[1, 2], :d], [[1, 2], []], [[], [1, 2]], [[1, 2], nil], [[1, 2], nil], [[1, 2], nil], [[1, 2], nil]])
      expect(plain).to eq([[1, 2], [1, [2]], [[1], 2], [1, 2], [1, 2], [1, 2], [1, 2]])
    end
  end

  describe "layer 1: `range` against CRuby (Q18)" do
    it "answers the union of the landings over a bounded supply of 0 to 3 values" do
      expect(SlotOracle::Range.bounded).to eq([2016, []])
    end

    it "is the union of `fixed` over the counts" do
      expect(SlotOracle::Range.union_of_fixed).to eq([4032, []])
    end

    it "answers an unbounded supply with endless ranges where the landing keeps moving" do
      expect(SlotOracle::Range.unbounded).to eq([576, []])
    end

    it "flags the count-one spread, which the union of `fixed` cannot state" do
      expect(SlotOracle::Range.spread).to eq([4260, []])
    end

    it "answers nil only when every count is a strict arity error" do
      expect(landing.range(0, 1, 2, 0, false, 0, strict: true)).to be_nil
      expect(landing.range(3, nil, 2, 0, false, 0, strict: true)).to be_nil
      expect(landing.range(0, 2, 2, 0, false, 0, strict: true)).to eq([[[0..0, false], [1..1, false]], nil, false])
      expect(landing.range(0, 1, 2, 0, false, 0, strict: false)).to eq([[[0..0, true], [nil, true]], nil, true])
    end

    it "spells the landings the design record's rows name" do
      # `{ |a, *r, z| }` over three values, and `{ |a, b = 9, c| }` over two (#3533).
      expect(landing.fixed(3, 1, 0, true, 1, strict: false)).to eq([[0, 2], 1...2])
      expect(landing.fixed(2, 1, 1, false, 1, strict: false)).to eq([[0, absent, 1], nil])
      # `[T] (?T, Integer)` called with one argument (#3532), and with none.
      expect(landing.fixed(1, 0, 1, false, 1, strict: true)).to eq([[absent, 0], nil])
      expect(landing.fixed(0, 0, 1, false, 1, strict: true)).to be_nil
    end
  end

  describe "layer 2: source through Prism and `SlotDemand` against CRuby" do
    it "projects every generated parameter list onto the demand CRuby's reflection states" do
      expect(SlotOracle::Source.projection).to eq([1619, []])
    end

    it "lands every generated parameter list where CRuby does" do
      expect(SlotOracle::Source.landing).to eq([25_904, []])
    end

    SlotOracle::Source::FORMS.each do |name, (list, body, lenient, strict, arrays)|
      it "reads the source form: #{name}" do
        source = SlotOracle::Source.block_source(:proc, list, body)
        projected = [false, true].map { |mode| SlotOracle::Source.project(source, mode) }
        shapes, disagreements = SlotOracle::Source.compare(list, body, arrays: arrays != false)

        expect([projected, disagreements]).to eq([[lenient, strict || lenient], []])
        expect(shapes).to eq(arrays == false ? 12 : 16)
      end
    end

    it "lands a destructuring group's names by a second lenient landing over the slot's value" do
      group = proc { |(a, b), _c| [[a, b], nil] }
      disagreements = (0..3).filter_map do |size|
        value = SlotOracle.sentinels(size, "e")
        got = SlotOracle.decode(group.call(value, :c), value)
        want = SlotOracle.kernel(size, [2, 0, false, 0], false)
        [size, got, want] unless got == want
      end

      expect(disagreements).to eq([])
    end

    it "pins the spreads that separate the source forms" do
      pair = [1, "s"]

      expect([proc { |a,| a }.call(pair), proc { |a| a }.call(pair)]).to eq([1, pair])
      expect([proc { _2 }.call(pair), proc { _1 }.call(pair), proc { it }.call(pair)]).to eq(["s", pair, pair])
      expect { lambda { |a,| a }.call(1, "s") }.to raise_error(ArgumentError) # rubocop:disable Style/Lambda
      expect(proc { |(a, b), c| [a, b, c] }.call([1, "s"], :t)).to eq([1, "s", :t])
    end

    it "projects an RBS function onto the demand of the Ruby parameter list it describes" do
      expect(SlotOracle::Source.rbs_projection).to eq([216, []])
      expect(Rigor::Inference::SlotDemand.of_rbs(RBS::Parser.parse_method_type("(?) -> void").type)).to be_nil
    end
  end

  describe "the two files' dependencies (I8)" do
    let(:lib) { File.expand_path("../../../lib/rigor/inference", __dir__) }

    it "keeps `SlotLanding` free of every require and of every constant but its own" do
      path = File.join(lib, "slot_landing.rb")

      expect(File.read(path)).not_to match(/^\s*require/)
      expect(SlotOracle::Source.constants_named(path)).to eq(%w[ABSENT Array Inference Rigor SlotLanding])
    end

    it "lets `SlotDemand` name Prism and nothing of the engine" do
      path = File.join(lib, "slot_demand.rb")

      expect(File.read(path).scan(/^\s*require\w*\s+"([^"]+)"/).flatten).to eq(["prism"])
      expect(SlotOracle::Source.constants_named(path))
        .to eq(%w[IT Inference NO_PARAMETERS Prism::ImplicitRestNode Prism::NoKeywordsParameterNode Rigor SlotDemand])
    end
  end
end
