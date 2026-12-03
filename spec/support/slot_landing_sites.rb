# frozen_string_literal: true

require "prism"
require "rbs"
require "rigor"
require "rigor/inference/slot_landing"
require "rigor/inference/slot_demand"
require_relative "oracle_rows"
require_relative "slot_oracle"

# 3487-G1 (#3571), ADR-116 WD15 — the adapters of the sites table (spec/fixtures/oracle_rows/slot_landing_sites.yml,
# held by spec/rigor/inference/slot_landing_sites_spec.rb). An adapter drives one site with a marker type per
# supplied value, reads back which marker reached which slot, and compares with `Rigor::Inference::SlotLanding`,
# which the slot oracle holds to CRuby. It changes no site: it calls each as the engine does, through `send` where
# the method is private.
#
# An adapter answers `[shapes, disagreements, unanswered]` ({tally}). A disagreement is a shape where a slot reads
# a value Ruby lands elsewhere, or (for an `exact` site, which floors nothing by design) reads none where Ruby
# lands one. `unanswered` counts the shapes where a site answers nothing for a slot the kernel lands and nothing
# wrong for any other, for the sites whose row says that is agreement.
module SlotLandingSites
  LANDING = Rigor::Inference::SlotLanding
  ABSENT = LANDING::ABSENT
  COMBINATOR = Rigor::Type::Combinator
  TYPE_VAR_BINDING = Rigor::Inference::MethodDispatcher::RbsDispatch::TypeVarBinding
  PATH = File.join(OracleRows::DIR, "slot_landing_sites.yml")

  # Row id => the adapter's method name.
  ADAPTERS = {
    "block-parameter-binder" => :block_parameter_binder,
    "block-auto-splat-tuple-table" => :block_auto_splat_tuple_table,
    "block-auto-splat-parameter-shape" => :block_auto_splat_parameter_shape,
    "type-var-binding-arguments" => :type_var_binding_arguments,
    "type-var-binding-singletons" => :type_var_binding_singletons,
    "multi-target-slot-offsets" => :multi_target_slot_offsets,
    "for-yield-slots" => :for_yield_slots,
    "overload-selector-positional-params" => :overload_selector_positional_params
  }.freeze

  @results = {}

  class << self
    def harness = (@harness ||= OracleRows.load_harness(PATH))

    # Runs the row's adapter and keeps the answer for the report.
    def run(id) = (@results[id] = public_send(ADAPTERS.fetch(id)))

    def print_report(io = $stderr)
      harness.fetch("rows").each do |row|
        shapes, disagreements, unanswered = @results[row.fetch("id")]
        next if shapes.nil?

        io.puts format("%-52<site>s %-13<state>s %4<shapes>d shapes %4<wrong>d disagree %4<unanswered>d unanswered",
                       site: row.fetch("site").sub(/\A.*::(?=\w+[.#])/, ""), state: row.fetch("state"),
                       shapes: shapes, wrong: disagreements.size, unanswered: unanswered)
        io.puts "    first: #{disagreements.first.inspect}" unless disagreements.empty?
      end
    end

    # Compares, per row, the `[got, want]` slot lists the block answers (nil for a row that is no shape).
    def tally(rows, exact: true)
      shapes = 0
      disagreements = []
      unanswered = 0
      rows.each do |row|
        got, want = yield(*row)
        next if got.nil?

        shapes += 1
        next if got == want

        wrong = exact || got.each_with_index.any? { |read, slot| read != ABSENT && read != want[slot] }
        wrong ? disagreements << [*row, got, want] : unanswered += 1
      end
      [shapes, disagreements, unanswered]
    end

    def markers(count, prefix = "s") = Array.new(count) { |i| COMBINATOR.constant_of(:"#{prefix}#{i}") }

    # The index of the marker `type` is; `ABSENT` for nothing or the `Dynamic[top]` floor.
    def index_of(type, supplied)
      return ABSENT if type.nil? || COMBINATOR.untyped?(type)

      supplied.index(type) || :unknown
    end

    def block_node(list) = Prism.parse("m { |#{list}| }").value.statements.body.first.block

    # `{ |list| }` bound by `BlockParameterBinder` from `supplied`: name => type.
    def bound(list, supplied)
      Rigor::Inference::BlockParameterBinder.new(expected_param_types: supplied).bind(block_node(list))
    end

    # Lenient, a block yielded 0 to 5 values that are not Arrays. The rest is not compared.
    def block_parameter_binder
      tally(SlotOracle.demands.product((0..5).to_a)) do |demand, count|
        supplied = markers(count)
        bindings = bound(SlotOracle.parameter_list(*demand), supplied)
        names = SlotOracle.slot_names(demand[0], demand[1], demand[3])
        [names.map do |name|
          index_of(bindings[name.to_sym], supplied)
        end, LANDING.fixed(count, *demand, strict: false)[0]]
      end
    end

    # Lenient, a Tuple of 0 to 5 elements spread over the demands that spread.
    def block_auto_splat_tuple_table
      tally(SlotOracle.demands.product((0..5).to_a)) do |demand, size|
        required, optional, rest, post = demand
        shape = Rigor::Inference::BlockAutoSplat::ParameterShape.new(required: required, optional: optional,
                                                                     post: post, rest: rest)
        next unless shape.splats?

        supplied = markers(size)
        table = Rigor::Inference::BlockAutoSplat.for(shape, COMBINATOR.tuple_of(*supplied))
        [Array.new(required + optional + post) { |slot| index_of(table.types[slot], supplied) },
         LANDING.fixed(size, *demand, strict: false)[0]]
      end
    end

    def block_auto_splat_parameter_shape
      lists = SlotOracle.demands.map { |demand| SlotOracle.parameter_list(*demand) } +
              ["a,", "a, b,", "a, &b", "a, k: 1", "a, **nil", "a; b"]
      tally(lists.map { |list| [list] }) do |list|
        node = block_node(list).parameters
        shape = node.parameters && Rigor::Inference::BlockAutoSplat::ParameterShape.of(node.parameters)
        [[shape ? shape.splats? : false],
         [LANDING.auto_splat?(*Rigor::Inference::SlotDemand.of_block(node, strict: false).first(4))]]
      end
    end

    def type_var_binding_arguments
      compare_bindings(lambda(&:to_s), ->(count) { [markers(count)] * 2 }) do |method_type, supplied|
        TYPE_VAR_BINDING.send(:arg_type_var_bindings, method_type, {}, supplied)
      end
    end

    def type_var_binding_singletons
      arguments = lambda do |count|
        names = Array.new(count) { |i| "S#{i}" }
        [names.map { |name| COMBINATOR.singleton_of(name) }, names.map { |name| COMBINATOR.nominal_of(name) }]
      end
      compare_bindings(->(name) { "singleton(#{name})" }, arguments) do |method_type, supplied|
        declared = method_type.type_params.map(&:name)
        TYPE_VAR_BINDING.send(:singleton_bindings, method_type, method_type.type, supplied, declared, {}, nil)
      end
    end

    # Strict. A method type with one type variable per positional parameter, each spelled by `spell`, called
    # with 1 to 5 arguments; a count that is an arity error is not a shape. `arguments` answers the argument
    # types and what each binds its variable to; the block answers the site's bindings. RBS reads a demand
    # `(r, 0, false, p)` as `(r + p, 0, false, 0)`, which lands every count the same way, so those rows restate
    # the all-required ones for both binding adapters and for the overload selector's.
    def compare_bindings(spell, arguments)
      tally(SlotOracle.demands(required: 0..2).product((1..5).to_a), exact: false) do |demand, count|
        want = LANDING.fixed(count, *demand, strict: true)&.first
        next if want.nil?

        names = Array.new(want.size) { |i| :"T#{i}" }
        supplied, bound_to = arguments.call(count)
        bindings = yield(variable_method_type(names, demand, spell), supplied)
        [names.map { |name| bindings.key?(name) ? bound_to.index(bindings[name]) || :unknown : ABSENT }, want]
      end
    end

    def variable_method_type(names, demand, spell)
      required, optional, rest, post = demand
      params = names.first(required).map(&spell) + names[required, optional].map { |name| "?#{spell.call(name)}" } +
               (rest ? ["*#{spell.call(:R)}"] : []) + names.last(post).map(&spell)
      RBS::Parser.parse_method_type("[#{[*names, :R].join(', ')}] (#{params.join(', ')}) -> void")
    end

    # Lenient, no optional target: `fronts, *rest, backs = ` an Array of 0 to 7 elements.
    def multi_target_slot_offsets
      tally(SlotOracle.demands(optional: 0..0).product((0..7).to_a)) do |(front, _, rest, back), size|
        offsets = Rigor::Inference::MultiTargetBinder.send(:slot_offsets, size, front, back, rest_present: rest)
        [offsets.flatten.map { |offset| offset < size ? offset : ABSENT },
         LANDING.fixed(size, front, 0, rest, back, strict: false)[0]]
      end
    end

    # Lenient, a varying supply: a block signature `[required, optional, rest, trailing]` that always yields two
    # or more values and is not fixed-arity, read by a `for` index of `front` targets, a splat when `index_rest`,
    # and `back` targets.
    def for_yield_slots
      signatures = SlotOracle.demands(required: 0..2).select do |r, o, rest, t|
        r + t >= 2 && ((o + t).positive? | rest)
      end
      rows = signatures.product([0, 1, 2, 3], [0, 1, 2], [false, true]).reject do |_, _, back, rest|
        back.positive? && !rest
      end
      tally(rows, exact: false) do |signature, front, back, index_rest|
        [for_yield_site(signature, front, back), for_yield_kernel(signature, front, back, index_rest)]
      end
    end

    def for_yield_signature(required, optional, rest, trailing)
      Rigor::Inference::BlockSignature.new(
        required: markers(required, "r"), optional: markers(optional, "o"),
        rest: rest ? COMBINATOR.constant_of(:rest) : nil, trailing: markers(trailing, "t"), keywords: false
      )
    end

    def for_yield_site(signature, front, back)
      fronts, _rest_type, backs = Rigor::Inference::ForYieldSlots.slots(for_yield_signature(*signature), front, back,
                                                                        nil)
      (fronts + backs).map { |type| COMBINATOR.untyped?(type) ? ABSENT : type }
    end

    # Per index slot, the one declared positional it reads when every count the block may receive lands the same
    # one there; `ABSENT` when no single type can be stated.
    def for_yield_kernel(signature, front, back, index_rest)
      required, optional, rest, trailing = signature
      least = required + trailing
      readings = (least..(least + optional + (rest ? 4 : 0))).map do |count|
        LANDING.fixed(count, front, 0, index_rest, back, strict: false)[0].map do |index|
          supplied_kind(index, count, markers(required, "r"), markers(trailing, "t"))
        end
      end
      readings.transpose.map { |read| read.uniq.size == 1 && read.first != :middle ? read.first : ABSENT }
    end

    # Which declared positional the value at `index` of `count` yielded values is: a required one, a trailing one,
    # or `:middle` for an optional or rest one.
    def supplied_kind(index, count, required, trailing)
      return ABSENT if index == ABSENT
      return required[index] if index < required.size

      index >= count - trailing.size ? trailing[index - (count - trailing.size)] : :middle
    end

    # Strict, read the other way: the parameter each of 0 to 7 arguments lands in, and `arity_compatible?` as
    # the arity error.
    def overload_selector_positional_params
      selector = Rigor::Inference::MethodDispatcher::OverloadSelector
      tally(SlotOracle.demands.product((0..7).to_a)) do |demand, count|
        function = integer_function(*demand)
        landed = LANDING.fixed(count, *Rigor::Inference::SlotDemand.of_rbs(function).first(4), strict: true)
        compatible = selector.send(:arity_compatible?, function, count)
        next [[:arity, compatible], [:arity, !landed.nil?]] unless compatible && landed

        [selector.send(:positional_params_for, function, count).map(&:object_id),
         parameters_by_argument(function, landed, count).map(&:object_id)]
      end
    end

    def integer_function(required, optional, rest, post)
      params = (["Integer"] * required) + (["?Integer"] * optional) + (rest ? ["*Integer"] : []) + (["Integer"] * post)
      RBS::Parser.parse_method_type("(#{params.join(', ')}) -> void").type
    end

    # The kernel's landing inverted: argument index => the declared parameter it lands in.
    def parameters_by_argument(function, landed, count)
      declared = function.required_positionals + function.optional_positionals + function.trailing_positionals
      expected = Array.new(count)
      landed[0].each_with_index { |index, slot| expected[index] = declared[slot] unless index == ABSENT }
      landed[1]&.each { |index| expected[index] = function.rest_positionals }
      expected
    end
  end
end
