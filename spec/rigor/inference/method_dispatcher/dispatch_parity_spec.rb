# frozen_string_literal: true

require "spec_helper"
require "json"
require "yaml"

require "rigor/analysis/runner"
require "rigor/configuration"

# ADR-116 WD14 G-P (#3570): the RBS tier's two paths, the return translation and the block-parameter probe, held to
# one table. `spec/integration/fixtures/dispatch_parity/` is checked from inside its directory under its two
# configurations (`.rigor.yml` and `bleeding_edge.rigor.yml`); every call there is a `# row:` of {DispatchParity::ROWS},
# which pins the row's `dump.type` diagnostics in column order (the call's return, then the block parameter) and any
# other diagnostic on its line, the same in both configurations except `bleeding_edge_diagnostics:`.
#
# A marker row (`relation:`) calls a `K` method whose overload i returns `:r<i>` and yields `P<i>`, so its two dumps
# name the overloads each path read. Its relation is computed: *parity* when the probe binds nothing, or binds the one
# overload the return read; otherwise *drift*. A drift row names a {DispatchParity::RULES} row of kind `:drift` (with
# its issue), `:design` (with its reason) or `:unclassified` (with its open question). When a fix makes the last drift
# row of a `:drift` rule agree, the spec fails until that `RULES` row is deleted in the same pull request.
#
# {DispatchParity::RULES} is the starting content of `RbsDispatch::Reach::RULES` (the design record
# `docs/notes/20261202-v050-design-rbs-dispatch.md` § "`Reach` and `RULES`"), kept here until slice S1 or P1′ gives it
# a home in the engine.
# rubocop:disable-next Metrics/ModuleLength -- two data tables, RULES and ROWS, grow by a row per fixture call
module DispatchParity
  FIXTURE = File.expand_path("../../../integration/fixtures/dispatch_parity", __dir__)
  SOURCE = "lib/parity.rb"
  CONFIGS = { default: ".rigor.yml", bleeding_edge: "bleeding_edge.rigor.yml" }.freeze
  ROW_LABEL = /# row: (\w+)/
  RETURN_MARKER = /:r(\d)\b/
  PROBE_MARKER = /\AP(\d)\z/
  KINDS = { drift: :issue, design: :reason, unclassified: :question }.freeze

  # Every difference between the two paths. `return` and `probe` say what each path does; `kind` and its field say
  # why the difference stands. A row no fixture row reads names why in `unobserved`.
  RULES = {
    imprecise_argument: {
      kind: :drift, issue: 2823, return: "joins every gradual match (#521)",
      probe: "positional: the first gradual match; keyword: what the matches agree on"
    },
    union_or_supertype_argument: {
      kind: :drift, issue: 3531, return: "distributes per value (#2379); not under a keyword hash (#1869 item 3)",
      probe: "selects once"
    },
    no_overload_takes_call: {
      kind: :drift, issue: 3531, return: "#2429's block fallback, or decline",
      probe: "`overloads.first` when every overload requires a block"
    },
    keyword_trigger: {
      kind: :unclassified, question: "Q4", return: "distributes a `HashShape` keyword hash only",
      probe: "distributes any keyword hash"
    },
    keyword_fall_through: {
      kind: :design, reason: "a keyword hash with no union value selects as given on the return path",
      return: "selection as given on `NOT_DISTRIBUTED`", probe: "terminal"
    },
    faceted_argument: {
      kind: :design, reason: "#1350, #1750, #1782: the probe binds only what genuine matches agree on",
      return: "member-wise, joined", probe: "genuine matches, every gradual match as the fallback"
    },
    splat: {
      kind: :design, reason: "#1801: both paths hand the splat positions to the selector",
      return: "`splats:` to the selector", probe: "`facet_matches` with the splats"
    },
    block_required: {
      kind: :design, reason: "the return path reads the call's block; the probe runs only for a block",
      return: "`!block_type.nil?`", probe: "`true`"
    },
    interface_accepting: {
      kind: :design, reason: "ADR-130 WD3: the probe runs only for a block literal",
      return: "`InterfaceShape.accepting` with the call's block", probe: "`InterfaceShape.accepting` with `block: true`"
    },
    method_level_variable_positions: {
      kind: :design, reason: "#2845: a bare `T` in the probe would bind a value-pinned memo",
      return: "block return, bare, `Range[A]`, `singleton(T)`", probe: "`singleton(T)` only"
    },
    self_substitution: {
      kind: :design, reason: "#1130: a block may add values the receiver's type arguments do not cover",
      return: "the verdict with the call's block, plus widening", probe: "the verdict with no block"
    },
    return_override: {
      kind: :design, reason: "an override states the return, not the block", return: "answers the override",
      probe: "binds"
    },
    inferred_return_member: {
      kind: :design, reason: "#823: `inferred-return` withholds the return only", return: "declines",
      probe: "binds"
    },
    private_member: {
      kind: :unclassified, question: "Q17", return: "declines under `public_only`", probe: "binds"
    },
    identity_spaceship: {
      kind: :design, reason: "#661: the envelope is a return-side answer", return: "`Integer?` envelope",
      probe: "not asked"
    },
    union_receiver: {
      kind: :design, reason: "a block binder cannot thread per-member parameters", return: "per member, joined",
      probe: "all members equal, or nothing"
    },
    lookup_call_node: {
      kind: :unclassified, question: "Q5", return: "lookup given `call_node`", probe: "lookup without it",
      unobserved: "only the extend bridge reads `call_node` (`singleton_def_shadows_call?`; the return path's side " \
                  "is row `extend_bridge_late_def`), and no `rbs_complete_extends:` module declares a block with " \
                  "parameters for the probe to bind (design record Ev17, Q5)"
    },
    class_keyed_block_params: {
      kind: :drift, issue: 2823, return: "-", probe: "`ClassKeyedBlockParams.rebind` applied"
    }
  }.freeze

  # Every `# row:` of the fixture. `rule` is the RULES row the call exercises (nil for a call that reads no
  # difference: an agreement baseline or a pinned rule of one path).
  ROWS = {
    # Marker rows.
    pos_int: { dumps: [":r0", "P0"], relation: :parity },
    pos_str: { dumps: [":r1", "P1"], relation: :parity },
    pos_union: { dumps: [":r0 | :r1", "P0"], relation: :drift, rule: :union_or_supertype_argument },
    pos_any: { dumps: ["Dynamic[:r0 | :r1]", "P0"], relation: :drift, rule: :imprecise_argument },
    gra_any: { dumps: ["Dynamic[:r0 | :r1]", "P0"], relation: :drift, rule: :imprecise_argument },
    facet_sealed: { dumps: ["Dynamic[:r0 | :r1]", "Dynamic[top]"], relation: :parity, rule: :faceted_argument },
    facet_unsealed: { dumps: [":r0", "P0"], relation: :parity, rule: :faceted_argument },
    sup_numeric: {
      dumps: ["Dynamic[top]", "P0"], relation: :drift, rule: :union_or_supertype_argument,
      diagnostics: ["call.argument-type-mismatch: argument type mismatch at `flo' on K: expected Integer | Float, " \
                    "got Numeric"]
    },
    kw_int: { dumps: [":r0", "P0"], relation: :parity, rule: :keyword_fall_through },
    kw_union: { dumps: [":r0 | :r1", "Dynamic[top]"], relation: :parity, rule: :keyword_fall_through },
    kw_any: { dumps: ["Dynamic[:r0 | :r1]", "Dynamic[top]"], relation: :parity, rule: :imprecise_argument },
    kwp_union: { dumps: ["Dynamic[top]", "Dynamic[top]"], relation: :parity, rule: :union_or_supertype_argument },
    pos_splat: { dumps: ["Dynamic[:r0 | :r1]", "Dynamic[top]"], relation: :parity, rule: :splat },
    pos_sym: {
      dumps: ["Dynamic[top]", "P0"], relation: :drift, rule: :no_overload_takes_call,
      diagnostics: ["call.argument-type-mismatch: argument type mismatch at `pos' on K: expected Integer | String, " \
                    "got :sym"]
    },
    blk_none: { dumps: [":r0"], rule: :block_required },
    blk_given: { dumps: [":r1", "P1"], relation: :parity, rule: :block_required },
    singleton_t: { dumps: %w[P3 P3], rule: :method_level_variable_positions },
    self_generic: { dumps: ["Box[Integer]", "Box[Integer]"], rule: :self_substitution },
    self_plain: { dumps: %w[K K], rule: :self_substitution },
    union_receiver: { dumps: [":r0 | :r2", "Dynamic[top]"], relation: :parity, rule: :union_receiver },
    # Pinned rows.
    core_ancestor: { dumps: ["String"] },
    type_var_vt: { dumps: ["1 | 2"], rule: :method_level_variable_positions },
    type_var_fold: { dumps: ["Integer"], rule: :method_level_variable_positions },
    merge_blockless: { dumps: ["Hash[Symbol, Integer]"], rule: :self_substitution },
    merge_block: { dumps: ["Hash"], rule: :self_substitution },
    decline_inferred: { dumps: ["P0"], rule: :inferred_return_member },
    decline_override: { dumps: %w[non-empty-string P0], rule: :return_override },
    decline_private: { dumps: ["P0"], rule: :private_member },
    identity_spaceship: { dumps: ["Integer?"], rule: :identity_spaceship },
    selector_self_other: { dumps: [":r1", "P1"], relation: :parity },
    selector_self_same: { dumps: [":r0", "P0"], relation: :parity },
    provenance_vs: { dumps: ["top"] },
    provenance_kvs: { dumps: ["top"] },
    provenance_vsb: { dumps: ["top"] },
    for_rest_head: { dumps: ["Integer"] },
    for_rest_tail: { dumps: ["[String, Symbol]"] },
    for_single: { dumps: ["Integer"] },
    numbered: { dumps: [":r0", "P0"], relation: :parity },
    it_param: { dumps: [":r0", "P0"], relation: :parity },
    block_pass: { dumps: [":r0"] },
    interface_receiver: { dumps: [":r0", "P0"], relation: :parity, rule: :interface_accepting },
    singleton_receiver: { dumps: [":r0", "P0"], relation: :parity },
    sequence_element: { dumps: ["Array[Dynamic[top]]", "Integer"] },
    kw_nominal_hash: { dumps: [":r0", "P0"], relation: :parity, rule: :keyword_trigger },
    optional_block_none: { dumps: [":r0"], rule: :block_required },
    optional_block_union: { dumps: [":r0 | :r1", "P0"], relation: :drift, rule: :union_or_supertype_argument },
    class_keyed: { dumps: ["P2"], rule: :class_keyed_block_params },
    class_keyed_any: { dumps: ["Dynamic[top]"], rule: :class_keyed_block_params },
    # Reach rows (review round 1): branches of the tier no row above runs. Gate C's coverage report names what is
    # still unreached; a move slice adds rows here until the code it moves is covered.
    extend_bridge: { dumps: ["nil"] },
    extend_bridge_early_def: { dumps: [":mine"] },
    extend_bridge_late_def: { dumps: ["nil"] },
    extend_owner_stop: { dumps: [":own"] },
    fall_through_kn: { dumps: [":r0"], rule: :keyword_fall_through },
    fall_through_step: { dumps: ["Enumerator::ArithmeticSequence"], rule: :keyword_fall_through },
    conv_rbs: { dumps: ["[K, nil]"] },
    conv_to_ary: { dumps: ["[Dynamic[top], Dynamic[top]]"] },
    conv_object: { dumps: ["[Dynamic[top], Dynamic[top]]"] },
    conv_core: { dumps: ["[Integer, nil]"] },
    conv_module: { dumps: ["[Dynamic[top], Dynamic[top]]"] },
    conv_project: { dumps: ["[Dynamic[top], Dynamic[top]]"] },
    conv_core_hooked: { dumps: ["[Dynamic[top], Dynamic[top]]"] },
    conv_ancestor_source_hook: { dumps: ["[Dynamic[top], Dynamic[top]]"] },
    conv_ancestor_pre_eval_hook: { dumps: ["[Dynamic[top], Dynamic[top]]"] },
    mixin_block: { dumps: [":r0", "P0"], relation: :parity },
    core_block: { dumps: %w[SubIO String] },
    patched_ancestor: { dumps: ["Dynamic[top]"] },
    plugin_ancestor: { dumps: ["P0"] },
    declared_new_self: { dumps: ["singleton(W)"] },
    declared_new_array: { dumps: ["Array[singleton(W)]"] },
    declared_new_tuple: { dumps: ["[singleton(V), V]"] },
    plugin_ancestor_project_ahead: { dumps: ["Dynamic[top]"] },
    plugin_ancestor_rbs_ahead: { dumps: ["Dynamic[top]"] },
    shape_union_key: { dumps: ["\"s\" | 1"] },
    shape_union_first: { dumps: ["\"s\" | 1"] },
    shape_union_dig: { dumps: ["1 | 2"] },
    interface_nilable_block_pass: { dumps: [":r0"] },
    receiver_tuple: { dumps: ["bool"] },
    receiver_hash_shape: { dumps: ["bool"] },
    receiver_data: { dumps: ["Dynamic[top]"] },
    receiver_data_class: { dumps: ["bool"] },
    receiver_struct: { dumps: ["Dynamic[top]"] },
    receiver_struct_class: { dumps: ["bool"] },
    receiver_bound_method: { dumps: ["bool"] },
    receiver_refined: { dumps: ["bool"] },
    receiver_integer_range: { dumps: ["bool"] },
    provenance_kone: {
      dumps: ["top"],
      bleeding_edge_diagnostics: ["static.value-use.void: value use of `void': `Gen#kone' declares `-> void', so its " \
                                  "return recovers to `top' and should not be used as a value"]
    },
    type_var_range: { dumps: ["Integer"] },
    falsey_arms_union: { dumps: ["Array[Integer[2..]]"] },
    falsey_arms_optional: { dumps: ["Array[Integer[2..]]"] },
    type_var_bound: { dumps: ["Integer"] },
    sum_float_seed: { dumps: ["Dynamic[top]"] },
    sum_range: { dumps: ["6"] },
    sum_float_literal: { dumps: ["Dynamic[top]"] },
    sum_block: { dumps: ["Integer"] },
    optimistic_first: { dumps: ["Integer"] },
    optimistic_hash_read: { dumps: ["Integer"] },
    union_receiver_agrees: { dumps: [":r0", "P0"], relation: :parity, rule: :union_receiver },
    kw_facet: { dumps: ["Dynamic[top]", "Dynamic[top]"], relation: :parity, rule: :faceted_argument },
    # Reach rows, review round 2: the arms gate C's enforced coverage rule found unreached
    # (`tool/dispatch_answer_census/coverage_allow.yml` names those no row can reach).
    def_declaration_bridge: { dumps: ["Dynamic[top] | singleton(P0)"] },
    def_declaration_object_surface: { dumps: ["MyRuleOverride"] },
    declared_new_inferred: { dumps: ["W2"] },
    interface_generic: { dumps: ["Integer"] },
    identity_spaceship_singleton: { dumps: ["-1 | 0 | 1 | nil"] },
    mixin_returns_ancestry: { dumps: ["Dynamic[top]"] },
    mixin_dynamic_surface: { dumps: ["Dynamic[top]"] },
    mixin_patched: { dumps: ["Dynamic[1]"] },
    core_ancestor_not_core: { dumps: ["Dynamic[top]"] },
    core_ancestor_dynamic_surface: { dumps: ["Dynamic[top]", "Dynamic[top]"] },
    plugin_ancestor_unsettled: { dumps: ["Dynamic[top]"] },
    kw_dynamic_union: { dumps: ["Dynamic[:r0 | :r1]", "Dynamic[top]"] },
    sum_int_seed_floats: { dumps: ["Dynamic[top]"] },
    sum_range_float_seed: { dumps: ["Dynamic[top]"] },
    sum_rational_seed: { dumps: ["Dynamic[top]"] },
    falsey_arms_redefined: { dumps: ["Array[Dynamic[top]]"] },
    fold_classes_differ: { dumps: ["Dynamic[top]"] },
    fold_splat: { dumps: ["Dynamic[top]"] },
    fold_trailing: { dumps: ["Integer"] },
    fold_keyword: { dumps: ["Dynamic[top]"] },
    fold_nested: { dumps: ["Dynamic[top]"] },
    fold_absent: { dumps: ["Integer"] },
    fold_block_self: { dumps: ["Dynamic[top]"] },
    fold_integer_range: { dumps: ["Integer"] },
    fold_refined: { dumps: ["String"] },
    fold_open_class: { dumps: ["Dynamic[top]"] },
    singleton_class_factory: { dumps: ["Dynamic[top]"] },
    singleton_twice: { dumps: ["P2 | P3", "P2 | P3"] },
    range_pair: { dumps: ["Integer"] },
    range_nominal: { dumps: ["Integer"] },
    range_union: { dumps: ["Dynamic[top]"] },
    # #3533: a block type yielded a varying number of values, agreed by both members of a union receiver.
    union_receiver_varying: { dumps: [":r0", "P0"], relation: :parity, rule: :union_receiver },
    interface_nilable_disagree: { dumps: ["Dynamic[top]"] },
    plugin_ancestor_attr_ahead: { dumps: ["Dynamic[top]"] },
    kw_over_limit: { dumps: ["Dynamic[top]", "Dynamic[top]"] },
    sum_no_seed: { dumps: ["Dynamic[top]"] },
    sum_float_over_ints: { dumps: ["Dynamic[top]"] },
    sum_rational_over_floats: { dumps: ["Dynamic[top]"] },
    fold_post: { dumps: ["Dynamic[top]"] },
    fold_rest: { dumps: ["Dynamic[top]"] },
    fold_second_absent: { dumps: ["Integer"] },
    singleton_concrete: { dumps: %w[1 P0] },
    singleton_namespaced: { dumps: ["1"] },
    singleton_block_argument: { dumps: ["P2"] },
    singleton_rooted_factory: { dumps: ["Dynamic[top]"] },
    type_var_class_param: { dumps: ["\"s\""] },
    range_concrete_param: { dumps: ["\"s\""] },
    range_class_param: { dumps: ["\"s\""] },
    range_not_range: {
      dumps: ["Dynamic[top]"],
      diagnostics: ["call.argument-type-mismatch: argument type mismatch at `rng_pair' on Folds: expected " \
                    "Range[Dynamic[top]], got Array[Integer]"]
    },
    range_union_element: { dumps: ["Float | Integer"] },
    range_literal_element: { dumps: ["Dynamic[top]"] },
    type_var_top_level_def: { dumps: ["Dynamic[top]"] },
    falsey_arms_true: { dumps: ["Array[Dynamic[top]]"] },
    probe_no_match: {
      dumps: [":r1", "Dynamic[top]"],
      diagnostics: ["call.argument-type-mismatch: argument type mismatch at `blk' on K: expected Integer, got \"s\""]
    },
    singleton_redefined: { dumps: ["Dynamic[top]", "Dynamic[top]"] },
    kw_splat: { dumps: ["Dynamic[:r0 | :r1]", "Dynamic[top]"] },
    kw_union_faceted_positional: { dumps: ["Dynamic[top]", "Dynamic[top]"] },
    sum_enum_no_seed: { dumps: ["Integer"] },
    sum_enum_float_seed: { dumps: ["Dynamic[top]"] },
    sum_enum_float_member: { dumps: ["Dynamic[top]"] },
    sum_enum_unranked: { dumps: ["String"] },
    sum_enum_rational_no_block: { dumps: ["Dynamic[top]"] },
    sum_enum_open_member: { dumps: ["Dynamic[top]"] },
    fold_float_range: { dumps: ["Dynamic[top]"] },
    receiver_data_class_members: { dumps: ["Dynamic[top]"] },
    receiver_struct_class_members: { dumps: ["Dynamic[top]"] },
    type_var_interface_bound: { dumps: ["Dynamic[top]"] },
    singleton_nested_factory: {
      dumps: ["Dynamic[top]"],
      diagnostics: ["call.argument-type-mismatch: argument type mismatch at `sng' on K: expected singleton(T), got " \
                    "Rigor::Plugin::Base"]
    },
    sum_enum_float_seed_no_block: { dumps: ["Float"] },
    sum_enum_rational_seed: { dumps: ["Dynamic[top]"] },
    probe_no_match_block_pass: { dumps: [":r1"] },
    probe_no_match_symbol: {
      dumps: [":r1", "Dynamic[top]"],
      diagnostics: ["call.argument-type-mismatch: argument type mismatch at `blk' on K: expected Integer, got :sym"]
    },
    sum_enum_two_seeds: {
      dumps: ["Integer"],
      diagnostics: ["call.wrong-arity: wrong number of arguments to `sum' on Enumerator (given 2, expected 0..1)"]
    },
    type_var_interface_bound_singleton: { dumps: ["Dynamic[top]", "Dynamic[top]"] },
    # #3532 (3487-B3): an argument binds the variable of the parameter Ruby lands it in, or nothing.
    type_var_optional_skipped: { dumps: ["Dynamic[top]?"] },
    type_var_optional_filled: { dumps: ["\"s\"?"] },
    type_var_trailing: { dumps: ["\"s\""] },
    type_var_splat: { dumps: ["Dynamic[top]"] },
    type_var_arity: {
      dumps: ["Dynamic[top]"],
      diagnostics: ["call.wrong-arity: wrong number of arguments to `vt' on K (given 1, expected 2)"]
    },
    singleton_optional_skipped: { dumps: ["Dynamic[top]"] },
    reach_arms_guard: { dumps: ["Dynamic[top]"] }
  }.freeze

  module_function

  # Line => label, from the fixture's source.
  def labels
    File.readlines(File.join(FIXTURE, SOURCE)).each_with_index.filter_map do |line, index|
      match = ROW_LABEL.match(line)
      [index + 1, match[1].to_sym] if match
    end.to_h
  end

  # The relation of a marker row's two dumps: the overloads the return read against those the probe bound.
  def relation(return_dump, probe_dump)
    returned = return_dump.scan(RETURN_MARKER).flatten
    bound = PROBE_MARKER.match(probe_dump)
    return :parity if bound.nil?

    returned == [bound[1]] ? :parity : :drift
  end

  # `label => { dumps:, diagnostics: }` from a diagnostics list, in column order; rows off a labelled line under
  # `nil`, and so are rows in any other file (a signature or `pre_eval:` file).
  def observed(diagnostics, labels)
    diagnostics.sort_by { |d| [d.line, d.column] }.each_with_object({}) do |diagnostic, rows|
      path = diagnostic.path.to_s
      label = path == SOURCE || path.end_with?("/#{SOURCE}") ? labels[diagnostic.line] : nil
      row = rows[label] ||= { dumps: [], diagnostics: [] }
      if diagnostic.rule == "dump.type"
        row[:dumps] << diagnostic.message.delete_prefix("dump_type: ")
      else
        row[:diagnostics] << "#{diagnostic.rule}: #{diagnostic.message}"
      end
    end
  end

  # What a drift RULES row's marker rows say now: the rows still drifting, of the marker rows it names.
  def drifting_rows(rule, rows)
    rows.select { |_, row| row[:rule] == rule && row[:relation] }
        .select { |_, row| relation(*row[:dumps]) == :drift }
  end
end

RSpec.describe "ADR-116 WD14 G-P: the RBS tier's return path and block probe agree where RULES says" do
  def run_fixture(config)
    Dir.chdir(DispatchParity::FIXTURE) do
      configuration = Rigor::Configuration.load(config)
      runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil, workers: 0)
      guarded_run(runner).diagnostics
    end
  end

  let(:labels) { DispatchParity.labels }

  it "names every fixture call in ROWS, and every ROWS entry in the fixture" do
    expect(labels.values).to match_array(DispatchParity::ROWS.keys)
  end

  DispatchParity::CONFIGS.each do |name, config|
    context "with #{config}" do
      let(:observed) { DispatchParity.observed(run_fixture(config), labels) }

      it "reports nothing off a labelled row" do
        expect(observed[nil]).to be_nil, "rows off a `# row:` line: #{observed[nil].inspect}"
      end

      it "answers every row as pinned (#{name})" do
        drift = DispatchParity::ROWS.filter_map do |label, row|
          extra = name == :bleeding_edge ? row.fetch(:bleeding_edge_diagnostics, []) : []
          want = { dumps: row[:dumps], diagnostics: row.fetch(:diagnostics, []) + extra }
          got = observed.fetch(label, { dumps: [], diagnostics: [] })
          next if got == want

          rule = row[:rule] && DispatchParity::RULES[row[:rule]]
          fixes = rule && rule[:kind] == :drift
          note = fixes ? " (if this fixes #{row[:rule]}, ##{rule[:issue]}, delete its RULES row)" : ""
          "#{label}: pinned #{want.inspect}, answered #{got.inspect}#{note}"
        end
        expect(drift).to be_empty, drift.join("\n")
      end

      it "computes each marker row's relation as declared (#{name})" do
        wrong = DispatchParity::ROWS.filter_map do |label, row|
          next unless row[:relation]

          got = observed.fetch(label, { dumps: [] })[:dumps]
          relation = got.size == 2 ? DispatchParity.relation(*got) : :missing
          unless relation == row[:relation]
            "#{label}: declared #{row[:relation]}, computed #{relation} from #{got.inspect}"
          end
        end
        expect(wrong).to be_empty, wrong.join("\n")
      end
    end
  end

  it "declares a relation for every row whose dumps are both markers" do
    undeclared = DispatchParity::ROWS.select do |_, row|
      row[:relation].nil? && row[:dumps].size == 2 &&
        row[:dumps][0].match?(DispatchParity::RETURN_MARKER) &&
        row[:dumps][1].match?(DispatchParity::PROBE_MARKER)
    end
    expect(undeclared.keys).to be_empty
  end

  it "keeps every drifting row under a RULES row that says why" do
    unexplained = DispatchParity::ROWS.select do |_, row|
      row[:relation] == :drift && !DispatchParity::RULES.key?(row[:rule])
    end
    expect(unexplained.keys).to be_empty
  end

  it "names only RULES rows that exist" do
    unknown = DispatchParity::ROWS.values.filter_map { |row| row[:rule] }.uniq - DispatchParity::RULES.keys
    expect(unknown).to be_empty
  end

  it "gives every RULES row its kind's reason and a fixture row, or says why none reads it" do
    malformed = DispatchParity::RULES.filter_map do |key, rule|
      field = DispatchParity::KINDS[rule[:kind]]
      next "#{key}: unknown kind #{rule[:kind].inspect}" if field.nil?
      next "#{key}: a #{rule[:kind]} row names its #{field}" if rule[field].nil?
      next "#{key}: says what each path does" unless rule[:return] && rule[:probe]

      read = DispatchParity::ROWS.values.any? { |row| row[:rule] == key }
      "#{key}: no fixture row reads it and it says not why" unless read || rule[:unobserved]
    end
    expect(malformed).to be_empty, malformed.join("\n")
  end

  it "deletes a drift RULES row once none of its marker rows drifts" do
    fixed = DispatchParity::RULES.filter_map do |key, rule|
      next unless rule[:kind] == :drift
      next unless DispatchParity::ROWS.values.any? { |row| row[:rule] == key && row[:relation] }

      "#{key} (##{rule[:issue]})" if DispatchParity.drifting_rows(key, DispatchParity::ROWS).empty?
    end
    expect(fixed).to be_empty, "no marker row drifts any more; delete the RULES row: #{fixed.join(', ')}"
  end

  it "reads a relation from the overloads the two dumps name" do
    expect(DispatchParity.relation(":r0", "P0")).to eq(:parity)
    expect(DispatchParity.relation(":r0 | :r1", "Dynamic[top]")).to eq(:parity)
    expect(DispatchParity.relation("Dynamic[top]", "Dynamic[top]")).to eq(:parity)
    expect(DispatchParity.relation(":r0 | :r1", "P0")).to eq(:drift)
    expect(DispatchParity.relation("Dynamic[top]", "P0")).to eq(:drift)
    expect(DispatchParity.relation(":r1", "P0")).to eq(:drift)
  end
end
