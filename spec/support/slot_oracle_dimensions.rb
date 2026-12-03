# frozen_string_literal: true

require "prism"
require "rbs"
require "rigor/inference/slot_landing"
require "rigor/inference/slot_demand"
require_relative "slot_oracle"

# 3487-G1 (#3571) — the dimensions of the slot oracle (spec/rigor/inference/slot_landing_oracle_spec.rb). Each
# function generates its shapes, asks CRuby ({SlotOracle}) and the kernel (`Rigor::Inference::SlotLanding`), and
# answers `[shapes, disagreements]` through {SlotOracle.record}: how many shapes it compared and the first few
# that disagree, each as the row and the two landings.
module SlotOracle
  LANDING = Rigor::Inference::SlotLanding
  DEMAND = Rigor::Inference::SlotDemand

  # `[callee kind, how it is reached, strict]` for the three ways a fixed count of values arrives.
  MODES = [[:lambda, :call, true], [:proc, :call, false], [:proc, :yield, false]].freeze
  # The two ways a varying supply arrives: a lambda called with `*xs`, a block yielded `*xs`.
  RANGE_MODES = [[:lambda, :call, true], [:proc, :yield, false]].freeze

  @report = {}

  class << self
    attr_reader :report

    # Records a dimension's totals for the report and answers what its example pins.
    def record(dimension, shapes, disagreements)
      @report[dimension] = [shapes, disagreements.size]
      [shapes, disagreements.first(5)]
    end

    def print_report(io = $stderr)
      @report.each do |dimension, (shapes, count)|
        io.puts format("%-56<d>s %6<s>d shapes  %<c>d disagreements", d: dimension, s: shapes, c: count)
      end
    end

    # CRuby's landing of `values` in `demand`, decoded against `supply`.
    def cruby(kind, demand, values, how: :call, keywords: nil, tail: :none, supply: values)
      callee = callee(kind, parameter_list(*demand, keywords: tail), result_expression(*demand))
      decode(land(callee, values, how: how, keywords: keywords), supply)
    end

    def kernel(count, demand, strict) = expected(LANDING.fixed(count, *demand, strict: strict))
  end

  # Layer 1: demands generated as integers.
  module Kernel
    module_function

    def fixed
      shapes = 0
      disagreements = []
      SlotOracle.demands.product((0..7).to_a) do |demand, count|
        values = SlotOracle.sentinels(count)
        MODES.each do |kind, how, strict|
          shapes += 1
          got = SlotOracle.cruby(kind, demand, values, how: how)
          want = SlotOracle.kernel(count, demand, strict)
          disagreements << [kind, how, demand, count, got, want] unless got == want
        end
      end
      SlotOracle.record("fixed: lambda, proc, yield", shapes, disagreements)
    end

    # A multiple assignment has no optional target, and none at all is not one.
    def multiple_assignment
      shapes = 0
      disagreements = []
      SlotOracle.demands(optional: 0..0).product((0..7).to_a) do |(front, _, rest, back), count|
        next if (front + back).zero? && !rest

        shapes += 1
        values = SlotOracle.sentinels(count)
        got = SlotOracle.decode(SlotOracle.multiple_assignment(front, rest, back).call(values), values)
        want = SlotOracle.kernel(count, [front, 0, rest, back], false)
        disagreements << [front, rest, back, count, got, want] unless got == want
      end
      SlotOracle.record("fixed: multiple assignment", shapes, disagreements)
    end

    # One Array of 0 to 5 values: its elements are the supply exactly where `auto_splat?` says.
    def lone_array
      shapes = 0
      disagreements = []
      SlotOracle.demands.product((0..5).to_a) do |demand, size|
        array = SlotOracle.sentinels(size, "e")
        MODES.each do |kind, how, strict|
          shapes += 1
          supply = !strict && LANDING.auto_splat?(*demand) ? array : [array]
          got = SlotOracle.cruby(kind, demand, [array], how: how, supply: supply)
          want = SlotOracle.kernel(supply.size, demand, strict)
          disagreements << [kind, how, demand, size, got, want] unless got == want
        end
      end
      SlotOracle.record("auto_splat?: one Array of 0-5 values", shapes, disagreements)
    end

    # Rule K. The supplies are none, `k: v` and an empty `**{}`, which is no keyword to CRuby. The values are
    # Symbols, so the lone-Array case an empty `**{}` changes (the oracle spec pins it) does not arise.
    def rule_k
      shapes = 0
      disagreements = []
      supplies = { absent: [nil, :absent], present: [{ k: :v }, :present], empty_splat: [{}, :absent] }
      SlotOracle.demands.product(%i[none optional rest], supplies.keys, (0..6).to_a) do |demand, tail, supply, count|
        values = SlotOracle.sentinels(count)
        keywords, kind_of_supply = supplies.fetch(supply)
        lands = LANDING.keyword_value_lands?(KEYWORD_DEMANDS.fetch(tail), kind_of_supply)
        MODES.each do |kind, how, strict|
          shapes += 1
          got = SlotOracle.cruby(kind, demand, values, how: how, keywords: keywords, tail: tail)
          want = SlotOracle.kernel(count + (lands ? 1 : 0), demand, strict)
          disagreements << [kind, how, demand, tail, supply, count, got, want] unless got == want
        end
      end
      SlotOracle.record("rule K: no keyword, k:, **{} against none, k: 0, **kw", shapes, disagreements)
    end

    # Every cell of rule K as CRuby states it, `{ demand => [absent, present, maybe] }`: whether a call's keywords
    # land as one more positional. `:maybe` is no supply CRuby can be handed, so its cell is the join of the two
    # it can: the one answer when a call without keywords (or with an empty `**{}`) and a call with one agree,
    # `:maybe` when they differ, a raise left out because the Hash lands nowhere on the path that does not raise.
    def rule_k_cells
      KEYWORD_DEMANDS.values.uniq.to_h do |demand|
        tails = KEYWORD_DEMANDS.select { |tail, projected| projected == demand && tail != :required }.keys
        absent = observed_cell(tails, nil) | observed_cell(tails, {})
        present = observed_cell(tails, { k: :v })
        joined = (absent | present) - [:error]
        [demand, [absent, present, joined].map { |answers| answers.size == 1 ? answers.first : :maybe }]
      end
    end

    # The answers CRuby gives for `keywords` over every proc with a rest (which shows one more value wherever
    # it lands) and one of `tails`, called with 0 to 3 values: `true` where the landing is the kernel's for one
    # more value, `false` where it is the kernel's for the values alone, `:error` where the call raised.
    def observed_cell(tails, keywords)
      rows = SlotOracle.demands.select { |demand| demand[2] }.product(tails, (0..3).to_a)
      rows.map do |demand, tail, count|
        got = SlotOracle.cruby(:proc, demand, SlotOracle.sentinels(count), keywords: keywords, tail: tail)
        next :error if got.nil?
        next true if got == SlotOracle.kernel(count + 1, demand, false)

        got == SlotOracle.kernel(count, demand, false) ? false : :unknown
      end.uniq
    end

    # What `fixed` and `range` answer for the rest beyond its members, which CRuby's Array cannot show: a
    # half-open range that starts after the leading slots that landed (after every leading slot, for `range`)
    # and never runs backwards, so an empty rest still says where it would begin.
    def rest_ranges
      shapes = 0
      disagreements = []
      SlotOracle.demands.select { |demand| demand[2] }.product((0..7).to_a, [true, false]) do |demand, count, strict|
        shapes += 1
        leading = demand[0] + demand[1]
        answers = [fixed_rest_start(count, demand, strict), LANDING.range(count, nil, *demand, strict: strict),
                   LANDING.range(0, count, *demand, strict: strict)]
        ok = answers[0] != false && forward_from?(answers[1][1], leading) && answers[1][1].end.nil? &&
             (answers[2].nil? || forward_from?(answers[2][1], leading))
        disagreements << [demand, count, strict, answers] unless ok
      end
      SlotOracle.record("the rest's range: start and direction", shapes, disagreements)
    end

    # Whether `fixed`'s rest starts after the leading slots that landed; nil on an arity error.
    def fixed_rest_start(count, demand, strict)
      slots, rest = LANDING.fixed(count, *demand, strict: strict)
      return nil if slots.nil?

      forward_from?(rest, demand[0] + slots[demand[0], demand[1]].count { |index| index != ABSENT })
    end

    # A half-open (or endless) range that starts at `start` and does not run backwards.
    def forward_from?(range, start)
      range.begin == start && (range.end.nil? || (range.end >= start && range.exclude_end?))
    end

    # `**nil`: a keyword raises in both modes; none, or an empty `**{}`, lands the positionals. The values are
    # Symbols, so the lone-Array case an empty `**{}` changes does not arise.
    def forbidden_keywords
      shapes = 0
      disagreements = []
      supplies = { absent: [nil, :absent], empty_splat: [{}, :absent], present: [{ k: :v }, :present] }
      SlotOracle.demands.product(supplies.keys, (0..4).to_a) do |demand, supply, count|
        keywords, kind_of_supply = supplies.fetch(supply)
        raises = LANDING.keyword_value_lands?(:forbidden, kind_of_supply) == :error
        [[:lambda, true], [:proc, false]].each do |kind, strict|
          shapes += 1
          got = SlotOracle.cruby(kind, demand, SlotOracle.sentinels(count), keywords: keywords, tail: :forbidden)
          want = raises ? nil : SlotOracle.kernel(count, demand, strict)
          disagreements << [kind, demand, supply, count, got, want] unless got == want
        end
      end
      SlotOracle.record("keyword kinds: **nil", shapes, disagreements)
    end

    # Leniency is positional only: a missing required keyword and an unknown one raise for a proc too.
    def strict_keywords
      shapes = 0
      disagreements = []
      SlotOracle.demands.product((0..4).to_a, %i[lambda proc]) do |demand, count, kind|
        shapes += 2
        values = SlotOracle.sentinels(count)
        missing = SlotOracle.cruby(kind, demand, values, tail: :required)
        unknown = SlotOracle.cruby(kind, demand, values, keywords: { z: :v }, tail: :optional)
        disagreements << [kind, demand, count, missing, unknown] unless missing.nil? && unknown.nil?
      end
      SlotOracle.record("keyword kinds: required and unknown", shapes, disagreements)
    end

    # A spread Array's trailing Hash is a positional value, whatever keywords the block declares.
    def array_ending_in_hash
      shapes = 0
      disagreements = []
      SlotOracle.demands.product(%i[none optional rest forbidden], (0..3).to_a,
                                 %i[call yield]) do |demand, tail, size, how|
        shapes += 1
        array = SlotOracle.sentinels(size, "e") + [{ k: :v }]
        supply = LANDING.auto_splat?(*demand) ? array : [array]
        got = SlotOracle.cruby(:proc, demand, [array], how: how, tail: tail, supply: supply)
        want = SlotOracle.kernel(supply.size, demand, false)
        disagreements << [how, demand, tail, size, got, want] unless got == want
      end
      SlotOracle.record("an Array ending in a Hash", shapes, disagreements)
    end

    # A lone Array beside a keyword is not spread.
    def array_beside_keyword
      shapes = 0
      disagreements = []
      SlotOracle.demands.product(%i[none optional rest], (0..3).to_a, %i[call yield]) do |demand, tail, size, how|
        shapes += 1
        array = SlotOracle.sentinels(size, "e")
        lands = LANDING.keyword_value_lands?(KEYWORD_DEMANDS.fetch(tail), :present)
        got = SlotOracle.cruby(:proc, demand, [array], how: how, keywords: { k: :v }, tail: tail, supply: [array])
        want = SlotOracle.kernel(lands ? 2 : 1, demand, false)
        disagreements << [how, demand, tail, size, got, want] unless got == want
      end
      SlotOracle.record("one Array beside a keyword", shapes, disagreements)
    end
  end

  # Layer 1, the varying supply (Q18): `SlotLanding.range` against the landings CRuby gives count by count.
  module Range
    INTERVALS = (0..3).flat_map { |min| (min..3).map { |max| [min, max] } }.freeze
    VALUES = {
      values: ->(count) { SlotOracle.sentinels(count) },
      arrays: ->(count) { Array.new(count) { |i| [:"a#{i}"] } }
    }.freeze

    module_function

    # The union of per-count landings in `range`'s terms: per slot the indices seen and whether some count left
    # it absent, and the indices seen in the rest. nil when no count landed. Each landing is `[slots, rest]`.
    def union(landings, slot_count, rest)
      landings = landings.compact
      return nil if landings.empty?

      slots = Array.new(slot_count) do |slot|
        seen = landings.map { |landed, _| landed[slot] }
        [(seen - [ABSENT]).uniq.sort, seen.include?(ABSENT)]
      end
      [slots, rest ? landings.flat_map { |_, in_rest| in_rest.to_a }.uniq.sort : nil]
    end

    # What CRuby lands over every count in `counts`.
    def observed(kind, how, demand, counts, values_for = VALUES.fetch(:values))
      landings = counts.map { |count| SlotOracle.cruby(kind, demand, values_for.call(count), how: how) }
      union(landings, demand[0] + demand[1] + demand[3], demand[2])
    end

    # A bounded `range` answer with its ranges spelled out.
    def spelled(answer)
      return nil if answer.nil?

      slots, rest, = answer
      [slots.map { |indices, missing| [indices.to_a, missing] }, rest&.to_a]
    end

    # 0 to 3 values, sentinels or sentinel Arrays. A lone Array is the spread, which {spread} compares.
    def bounded
      shapes = 0
      disagreements = []
      SlotOracle.demands.product(INTERVALS, VALUES.keys, RANGE_MODES) do |demand, (min, max), kind_of_value, mode|
        next if kind_of_value == :arrays && (min..max).cover?(1)

        shapes += 1
        kind, how, strict = mode
        got = observed(kind, how, demand, min..max, VALUES.fetch(kind_of_value))
        want = spelled(LANDING.range(min, max, *demand, strict: strict))
        disagreements << [kind, demand, min, max, kind_of_value, got, want] unless got == want
      end
      SlotOracle.record("range: yield(*xs), 0-3 values", shapes, disagreements)
    end

    def union_of_fixed
      shapes = 0
      disagreements = []
      SlotOracle.demands.product((0..6).to_a, (0..6).to_a, [true, false]) do |demand, min, max, strict|
        next if max < min

        shapes += 1
        landings = (min..max).map { |count| LANDING.fixed(count, *demand, strict: strict) }
        want = union(landings, demand[0] + demand[1] + demand[3], demand[2])
        got = spelled(LANDING.range(min, max, *demand, strict: strict))
        disagreements << [demand, min, max, strict, got, want] unless got == want
      end
      SlotOracle.record("range: the union of fixed, 0-6 values", shapes, disagreements)
    end

    # No upper bound: CRuby is asked up to `horizon` values and one more. A slot or rest whose indices grew with
    # the extra value must be an endless range, any other a bounded one, and both must start as CRuby's do.
    def unbounded(horizon = 9)
      shapes = 0
      disagreements = []
      SlotOracle.demands.product((0..3).to_a, RANGE_MODES) do |demand, min, (kind, how, strict)|
        shapes += 1
        near = observed(kind, how, demand, min..horizon)
        far = observed(kind, how, demand, min..(horizon + 1))
        answer = LANDING.range(min, nil, *demand, strict: strict)
        next if near.nil? && answer.nil?

        got = answer && unbounded_answer(answer, near)
        want = near && unbounded_observation(near, far)
        disagreements << [kind, demand, min, got, want] unless !got.nil? && got == want
      end
      SlotOracle.record("range: no upper bound", shapes, disagreements)
    end

    def unbounded_answer(answer, near)
      slots, rest, = answer
      near_slots, near_rest = near || [[], nil]
      [slots.each_with_index.map do |(indices, missing), slot|
        [indices ? indices.first(near_slots.dig(slot, 0).to_a.size) : [], missing, !indices.nil? && indices.end.nil?]
      end, rest && [rest.first(near_rest.to_a.size), rest.end.nil?]]
    end

    def unbounded_observation(near, far)
      [near[0].each_with_index.map { |(seen, missing), slot| [seen, missing, far[0][slot][0].size > seen.size] },
       near[1] && [near[1], far[1].size > near[1].size]]
    end

    # `spread_at_one`: where the interval holds count one, CRuby is handed a lone Array and the flag decides
    # which supply its landing is read against, so a missing or a spurious flag is a disagreement. A flag on an
    # interval without count one is one too, and that is all such an interval is checked for: the shape count
    # includes those flag-only answers, for which CRuby is not asked.
    def spread
      shapes = 0
      disagreements = []
      SlotOracle.demands.product(INTERVALS, (0..3).to_a, RANGE_MODES) do |demand, (min, max), size, mode|
        kind, how, strict = mode
        answer = LANDING.range(min, max, *demand, strict: strict)
        next if answer.nil?

        shapes += 1
        next disagreements << [kind, demand, min, max, :flag] if answer[2] && !(min..max).cover?(1)
        next unless (min..max).cover?(1)

        array = SlotOracle.sentinels(size, "e")
        supply = answer[2] ? array : [array]
        got = SlotOracle.cruby(kind, demand, [array], how: how, supply: supply)
        want = SlotOracle.kernel(supply.size, demand, strict)
        disagreements << [kind, demand, min, max, size, got, want] unless got == want
      end
      SlotOracle.record("range: spread_at_one", shapes, disagreements)
    end
  end

  # Layer 2: parameter lists generated as source, read through Prism and `SlotDemand`.
  module Source
    LISTS = [0, 1, 2].product([0, 1, 2], [false, "*rest", "*"], [0, 1, 2], KEYWORD_TAILS.keys,
                              [nil, "&blk"], [nil, "; local"]).freeze

    # The source forms whose reading is the projection's own (the red team's B1-B3). Each is the parameter list
    # (nil for none between the bars), a body, the demand `SlotDemand` must answer leniently, the strict demand
    # where it differs, and `false` for a body that reads a group's first name, which is the slot's value only
    # while that value is not an Array. A body spells a slot it cannot read `:skipped`.
    FORMS = {
      "a trailing comma is a rest for a proc" =>
        ["a,", "[[a], nil]", [1, 0, true, 0, :none], [1, 0, false, 0, :none]],
      "a trailing comma after two" =>
        ["a, b,", "[[a, b], nil]", [2, 0, true, 0, :none], [2, 0, false, 0, :none]],
      "`_1` alone is one slot" => [nil, "[[_1], nil]", [1, 0, false, 0, :none]],
      "`_1` and `_2`" => [nil, "[[_1, _2], nil]", [2, 0, false, 0, :none]],
      "`_2` alone is two slots" => [nil, "[[:skipped, _2], nil]", [2, 0, false, 0, :none]],
      "`_3` alone is three slots" => [nil, "[[:skipped, :skipped, _3], nil]", [3, 0, false, 0, :none]],
      "`it` is one slot" => [nil, "[[it], nil]", [1, 0, false, 0, :none]],
      "no parameter list" => [nil, "[[], nil]", [0, 0, false, 0, :none]],
      "a block-local is not a parameter" => ["a; b", "[[a], nil]", [1, 0, false, 0, :none]],
      "two block-locals" => ["a, b; c, d", "[[a, b], nil]", [2, 0, false, 0, :none]],
      "a destructuring group is one slot" => ["(a, b), c", "[[a, c], nil]", [2, 0, false, 0, :none]],
      "a lone destructuring group" => ["(a, b)", "[[a], nil]", [1, 0, false, 0, :none], nil, false],
      "a group with a splat inside" => ["a, (b, *c), d", "[[a, b, d], nil]", [3, 0, false, 0, :none]],
      "a group after a rest" => ["*rest, (a, b)", "[[a], rest]", [0, 0, true, 1, :none], nil, false],
      "a block parameter takes nothing" => ["a, &b", "[[a], nil]", [1, 0, false, 0, :none]],
      "`**nil` forbids keywords" => ["a, **nil", "[[a], nil]", [1, 0, false, 0, :forbidden]],
      "a keyword is not positional" => ["a, k: 0", "[[a], nil]", [1, 0, false, 0, :declared]]
    }.freeze

    module_function

    def block_source(kind, list, body) = "#{kind} { #{"|#{list}| " unless list.nil?}#{body} }"

    # The demand `SlotDemand` projects the block literal in `source` onto.
    def project(source, strict)
      node = Prism.parse(source).value.statements.body.first.block.parameters
      case node
      when Prism::NumberedParametersNode then DEMAND.of_numbered(node.maximum)
      when Prism::ItParametersNode then DEMAND.of_it
      else DEMAND.of_block(node, strict: strict)
      end
    end

    # The demand CRuby's own reflection states for a lambda. Without an optional or a rest every required
    # positional is a leading one, to CRuby and to Prism alike.
    def reflected(callee)
      kinds = callee.parameters.map(&:first)
      positional = kinds.take_while { |kind| %i[req opt rest].include?(kind) }
      leading = positional.take_while { |kind| kind == :req }.size
      [leading, kinds.count(:opt), kinds.include?(:rest), positional.count(:req) - leading, reflected_keywords(kinds)]
    end

    def reflected_keywords(kinds)
      return :forbidden if kinds.include?(:nokey)

      kinds.intersect?(%i[key keyreq keyrest]) ? :declared : :none
    end

    # A generated list as source, or nil for the one Ruby cannot spell (block-locals after no parameter).
    def generated_list(required, optional, rest, post, tail, block, local)
      parts = [SlotOracle.parameter_list(required, optional, rest, post, keywords: tail), block]
      list = parts.compact.reject(&:empty?).join(", ")
      return nil if list.empty? && local

      "#{list}#{local}"
    end

    def projection
      shapes = 0
      disagreements = []
      LISTS.each do |row|
        list = generated_list(*row)
        next if list.nil?

        shapes += 1
        source = block_source(:lambda, list, "nil")
        got = project(source, true)
        want = reflected(SlotOracle.callee(:lambda, list, "nil"))
        disagreements << [source, got, want] unless got == want
        disagreements << [source, :lenient] unless project(source, false) == got
      end
      SlotOracle.record("projection: generated lists against reflection", shapes, disagreements)
    end

    def landing
      shapes = 0
      disagreements = []
      LISTS.each do |row|
        list = generated_list(*row)
        next if list.nil?

        counted, found = compare(list, SlotOracle.result_expression(*row.first(4)),
                                 keywords: row[4] == :required ? { k: :v } : nil)
        shapes += counted
        disagreements.concat(found)
      end
      SlotOracle.record("landing: generated lists through SlotDemand", shapes, disagreements)
    end

    # Compares one source's landings with the kernel's for its projected demand, as a lambda and as a proc, over
    # 0 to 5 values and (with `arrays`) a lone Array of 2 and of 3. A keyword beside the lone Array stops the
    # spread.
    def compare(list, body, keywords: nil, arrays: true)
      shapes = 0
      disagreements = []
      [[:lambda, true], [:proc, false]].each do |kind, strict|
        source = block_source(kind, list, body)
        demand = project(source, strict).first(4)
        spreads = !strict && keywords.nil? && LANDING.auto_splat?(*demand)
        supplies(arrays, spreads).each do |values, supply|
          shapes += 1
          got = SlotOracle.decode(SlotOracle.land(SlotOracle.callee(kind, list, body), values, keywords: keywords),
                                  supply)
          want = readable(SlotOracle.kernel(supply.size, demand, strict), got)
          disagreements << [source, values, got, want] unless got == want
        end
      end
      [shapes, disagreements]
    end

    # `[values passed, supply the landing is read against]`.
    def supplies(arrays, spreads)
      lone = (arrays ? [2, 3] : []).map do |size|
        array = SlotOracle.sentinels(size, "e")
        [[array], spreads ? array : [array]]
      end
      (0..5).map { |count| [SlotOracle.sentinels(count)] * 2 } + lone
    end

    # `want` with the slots the body could not read, and an unnamed rest, taken out of the comparison.
    def readable(want, got)
      return want if want.nil? || got.nil?

      [want[0].each_with_index.map { |index, slot| got[0][slot] == :skipped ? :skipped : index },
       got[1].nil? ? nil : want[1]]
    end

    # An RBS function against the demand CRuby reflects for the Ruby parameter list it describes. RBS, like
    # Ruby, has no trailing positional without an optional or a rest before it: a generated `(r, 0, false, p)`
    # is read as `(r + p, 0, false, 0)` by both sides, so those rows restate the all-required ones.
    def rbs_projection
      shapes = 0
      disagreements = []
      spelled = { none: nil, optional: "?k: Integer", required: "k: Integer", rest: "**Integer" }
      [0, 1, 2].product([0, 1, 2], [false, true], [0, 1, 2], spelled.keys) do |required, optional, rest, post, tail|
        shapes += 1
        params = (["Integer"] * required) + (["?Integer"] * optional) + (rest ? ["*Integer"] : []) +
                 (["Integer"] * post) + [spelled.fetch(tail)].compact
        list = SlotOracle.parameter_list(required, optional, rest, post, keywords: tail)
        want = reflected(SlotOracle.callee(:lambda, list, "nil"))
        got = DEMAND.of_rbs(RBS::Parser.parse_method_type("(#{params.join(', ')}) -> void").type)
        disagreements << [params, got, want] unless got == want
      end
      SlotOracle.record("projection: RBS functions against reflection", shapes, disagreements)
    end

    # The constants a file names, for the dependency examples (I8).
    def constants_named(path)
      names = []
      visit = lambda do |node|
        names << node.slice if node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)
        node.compact_child_nodes.each(&visit) unless node.is_a?(Prism::ConstantPathNode)
      end
      visit.call(Prism.parse_file(path).value)
      names.uniq.sort
    end
  end
end
