# frozen_string_literal: true

# ADR-116 WD14 G-C — the mutation table `tool/dispatch_answer_census.rb --self-test` applies to an engine (#3570).
#
# Each mutant is one edit to the RBS tier. Its signature, in `signatures.yml` beside this file, is what the edit
# changes on the parity fixture (`spec/integration/fixtures/dispatch_parity/`), recorded on the base engine. A slice
# of the WD14 chain may change a mutant's anchor (`find`, `replace`, `count`) when it moves the code an anchor names;
# it never changes a signature, so it cannot pass by weakening its own control. A mutant whose anchor no longer
# matches fails the self-test until its anchor is updated.
#
# - `find` is a list of alternatives (or `edits:`, a list of `{ find: }`, for a slip that takes several edits). Exactly one alternative matches, in exactly one file under
#   `lib/rigor/inference/`, exactly `count` times (default 1); its `replace` (a `String#gsub` replacement) is applied
#   to every match. The search covers the whole directory so a pure move keeps the anchor matching.
# - `rule` names the `RbsDispatch::Reach::RULES` row (`lib/rigor/inference/method_dispatcher/rbs_dispatch/reach.rb`) or
#   the slip the mutant stands for. The letters A to K are the design record's eleven selection mutants
#   (`docs/notes/20261202-v050-design-rbs-dispatch.md` § "What the corpora see"), M1 to S1 the red team's slips.
module DispatchAnswerCensus
  DISTRIBUTION_LISTS = / +lists = ArgumentDistribution\.lists\(args\)\n/
  DISTRIBUTABLE_EXIT = / +return NOT_DISTRIBUTED unless distributable_arguments\?\(resolved, args\)\n\n/
  PROBE_DEFINITION = /( +)method_definition = probe_definition\([^\n]*\n +return \[\] unless method_definition\n/

  MUTANTS = [
    {
      id: "control",
      rule: "Neutral: the argument lists built on the other side of `distributed_argument_return`'s early return " \
            "(R0 moved the `selector` Hash across it; F1 removed the Hash)",
      find: [
        [/(#{DISTRIBUTION_LISTS})(#{DISTRIBUTABLE_EXIT})/o, "\\2\\1", 2],
        [/(#{DISTRIBUTABLE_EXIT})(#{DISTRIBUTION_LISTS})/o, "\\2\\1", 2]
      ]
    },
    {
      id: "A",
      rule: "union_or_supertype_argument: `distributed_argument_return` never distributes (#2379)",
      find: [[/^( +)per_list = argument_distribution_matches\(resolved, chosen, args, lists, block_required\)\n/,
              "\\1per_list = nil\n"]]
    },
    {
      id: "B",
      rule: "keyword_trigger: the return path skips keyword distribution",
      find: [[/if resolved\.keywords_last && args\.last\.is_a\?\(Type::HashShape\)/,
              "if false && resolved.keywords_last && args.last.is_a?(Type::HashShape)"]]
    },
    {
      id: "C",
      rule: "keyword_trigger: the probe skips its keyword branch",
      find: [[/(return keyword_block_reach\(resolved, args\)) if resolved\.keywords_last/,
              "\\1 if false"]]
    },
    {
      id: "D",
      rule: "faceted_argument / splat: the probe skips its facet and splat branch",
      find: [[/if resolved\.splats \|\| FacetDistribution\.faceted\?\(args\)/, "if false"]]
    },
    {
      id: "E",
      rule: "no_overload_takes_call: the probe's selection keeps the first-overload fallback",
      find: [[/(resolved\.environment), true, false, nil, false\n/, "\\1, false, false, nil, false\n"]]
    },
    {
      id: "F",
      rule: "self_substitution: the probe ignores the `SelfSubstitute` verdict",
      find: [[/^ +self_type = Type::Combinator\.nominal_of\(class_name, type_args: receiver_args\)\n/,
              ""]]
    },
    {
      id: "G",
      rule: "method_level_variable_positions: the probe skips `singleton(T)` binding",
      find: [[/(def compose_singleton_arg_type_vars\([^)]*\)\n)/, "\\1              return type_vars\n"]]
    },
    {
      id: "H",
      rule: "imprecise_argument: the return path joins only the first candidate",
      find: [[/(?<!def )join_candidate_returns\(candidates, /, "join_candidate_returns(candidates.first(1), "]]
    },
    {
      id: "I",
      rule: "splat: `splat_indices` answers nil",
      find: [[/(def splat_indices\(call_node, args\)\n)/, "\\1            return nil\n"]]
    },
    {
      id: "J",
      rule: "block_required: the return path selects with `block_required: false`",
      find: [[/block_required:,(\n +environment: resolved\.environment\n +\)\n +return unselected_reach)/,
              "block_required: false,\\1"]]
    },
    {
      id: "K",
      rule: "union_receiver: the probe takes a union receiver's first member",
      find: [[/^ +return \[\] unless results\.all\? \{ \|r\| VaryingBlockSupply\.agree\?\(r, results\.first\) \}\n/,
              ""]]
    },
    {
      id: "M1",
      rule: "Slip: `mentions_class?` loses `RETURN_TYPE_UNWRAP_DEPTH` (the rescue in `returns_the_walked_ancestry?` " \
            "declines)",
      find: [[/(return false if type\.nil\? \|\| depth > )RETURN_TYPE_UNWRAP_DEPTH/,
              "\\1RETURN_TYPE_UNWRAP_DEPTH_LOST"]]
    },
    {
      id: "M2",
      rule: "Slip: `mentions_variable?` loses `RETURN_TYPE_UNWRAP_DEPTH` (the rescue in `dispatch_one` declines)",
      find: [[/(return true if depth > )RETURN_TYPE_UNWRAP_DEPTH/, "\\1RETURN_TYPE_UNWRAP_DEPTH_LOST"]]
    },
    {
      id: "F1-verdict",
      rule: "Slip: the return path reads the probe's block-less `SelfSubstitute` verdict",
      find: [[/SelfSubstitute\.for\(receiver, receiver_args, context\.method_name, args, context\.block_type\)/,
              "SelfSubstitute.for(receiver, receiver_args, context.method_name, args, nil)"]]
    },
    {
      id: "F1-inferred",
      rule: "Slip: the probe declines an `inferred-return` member",
      find: [[PROBE_DEFINITION, "\\0\\1return [] if RbsExtended.inferred_return?(method_definition)\n"]]
    },
    {
      id: "F1-override",
      rule: "Slip: the probe declines on a return override",
      find: [[PROBE_DEFINITION,
              "\\0\\1return [] if ReturnTranslation.merged_return_type(method_definition, environment: environment)\n"]]
    },
    {
      id: "F1-selector-self",
      rule: "Slip: the probe's `selector_self` from the class rather than the receiver",
      find: [[/(resolved\.definition, args), resolved\.selector_self, (resolved\.instance_type, resolved\.type_vars, true,)/,
              "\\1, resolved.instance_type, \\2"]]
    },
    {
      id: "S1-provenance",
      rule: "Slip: provenance recorded when one or two overloads were reached",
      find: [[/if overloads\.size == 1\n/, "if overloads.size <= 2\n", 2]]
    },
    # Review round 1 (#3590): slips a move can make that the first nineteen did not reach.
    {
      id: "sentinel-copy",
      rule: "Slip: a moved `distributed_keyword_matches` compares against its own copy of `NOT_DISTRIBUTED` " \
            "(#1746 / #1779 fall-through)",
      edits: [
        { find: [[/^( +)private_constant :NOT_DISTRIBUTED\n/,
                  "\\0\\1NOT_DISTRIBUTED_COPY = Object.new.freeze\n"]] },
        { find: [[/return arg_types\.equal\?\(args\) \? NOT_DISTRIBUTED : nil if matches\.empty\?/,
                  "return arg_types.equal?(args) ? NOT_DISTRIBUTED_COPY : nil if matches.empty?"]] }
      ]
    },
    {
      id: "rescue-dropped",
      rule: "Slip: `dispatch_one`'s rescue no longer catches, and moved code raises (M2's lost constant)",
      edits: [
        { find: [[/^( +)rescue StandardError\n( +# Defensive: if RBS' definition builder raises)/,
                  "\\1rescue NoMatchingPatternError\n\\2"]] },
        { find: [[/(return true if depth > )RETURN_TYPE_UNWRAP_DEPTH/, "\\1RETURN_TYPE_UNWRAP_DEPTH_LOST"]] }
      ]
    },
    {
      id: "rescue-probe-swallow",
      rule: "Slip: a constant the probe's moved `block_self_type` loses, swallowed by the probe's rescue",
      find: [[/when :singleton then Type::Combinator\.singleton_of\(class_name\)\n( +)when :interface then receiver/,
              "when :singleton then BLOCK_SELF_LOST.singleton_of(class_name)\n\\1when :interface then receiver"]]
    },
    {
      id: "declared-singleton-kind",
      rule: "Slip: `declared_singleton_return` translates the declared `new` as an instance member",
      find: [[/descriptor = \[class_name, :singleton, NO_RECEIVER_ARGS\]/,
              "descriptor = [class_name, :instance, NO_RECEIVER_ARGS]"]]
    },
    # Review round 2 (#3590): array-conversion slips a move of `array_conversion_free?` can make (M3).
    {
      id: "conv-core-order",
      rule: "Slip: `array_conversion_free?` asks the core free list before the project's hooks",
      find: [[/^( +return false if project_defines_array_conversion\?\(name, scope\)\n)( +return true if ARRAY_CONVERSION_FREE_CORE_CLASSES\.include\?\(name\)\n)/,
              "\\2\\1"]]
    },
    {
      id: "conv-source-owner",
      rule: "Slip: the source hook is asked of the receiver's class, not of each owner",
      find: [[/scope\.discovered_method\?\(owner, hook, :instance\)/,
              "scope.discovered_method?(name, hook, :instance)"]]
    },
    {
      id: "conv-pre-eval-owner",
      rule: "Slip: the `pre_eval:` hook is asked of the receiver's class, not of each owner",
      find: [[/patched&\.lookup\(class_name: owner,/, "patched&.lookup(class_name: name,"]]
    },
    {
      id: "sum-seedless-lost",
      rule: "Slip: a moved `sum_seed_classes` loses `SUM_DEFAULT_SEED` on its seedless-overload exit",
      find: [[/return SUM_DEFAULT_SEED if fun\.required_positionals\.empty\? && fun\.optional_positionals\.empty\?/,
              "return SUM_DEFAULT_SEED_LOST if fun.required_positionals.empty? && fun.optional_positionals.empty?"]]
    },
    # ADR-140 (#3790).
    {
      id: "W-no_cut",
      rule: "Walk: an :all arm does not end the walk",
      find: [["break if step.verdict == :all && !bottom",
              ""]]
    },
    {
      id: "W-part_cuts",
      rule: "Walk: a :part arm ends the walk",
      find: [["break if step.verdict == :all && !bottom",
              "break if %i[all part].include?(step.verdict)"]]
    },
    {
      id: "W-unknown_dropped",
      rule: "Walk: an :unknown arm is not reached",
      find: [["next if step.verdict == :none\n",
              "next if %i[none unknown].include?(step.verdict)\n"]]
    },
    {
      id: "W-strongest_pair",
      rule: "Walk: an arm is as strong as its strongest pair",
      find: [["min_by { |pair| strength(pair) } || :all",
              "max_by { |pair| strength(pair) } || :all"]]
    },
    {
      id: "W-uncertain_shape_proves",
      rule: "Walk: a keyword or splat binding proves :all",
      find: [["verdict = arm.shape.certain ? bound.first.verdict : :unknown",
              "verdict = bound.first.verdict"]]
    },
    {
      id: "W-value_dependent_part",
      rule: "Walk: a class argument at a literal stays :part",
      find: [["PinnedParameter.value_dependent?(param.type, read, reading.context, type_params) ? :unknown : :part",
              ":part"]]
    },
    {
      id: "W-ties_unmerged",
      rule: "Walk: ties are not merged",
      find: [["[type_def.member.__id__,",
              "[type_def.__id__,"]]
    },
    {
      id: "W-ties_across_declarations",
      rule: "Walk: overloads of two declarations merge",
      find: [["[type_def.member.__id__,",
              "[nil,"]]
    },
    {
      id: "W-tie_ignores_block",
      rule: "Walk: a block and a blockless overload merge",
      find: [["type_def.type.block.nil?, ",
              ""]]
    },
    {
      id: "W-tie_by_bounds",
      rule: "Walk: a tie ignores type variable bounds",
      find: [["[places, bounds(method_type.type_params, mentioned)]",
              "places"]]
    },
    {
      id: "W-nil_tie_joined",
      rule: "Walk: a nil-only tie is an ordinary tie",
      find: [["if present.size == 1 && !present.first.is_a?(Type::Bot)",
              "if false"]]
    },
    {
      id: "W-nil_tie_unmarked",
      rule: "Walk: a nil-only tie loses its optimistic mark",
      find: [["return new(present.first, true, false)",
              "return new(present.first, false, false)"]]
    },
    {
      id: "W-tie_plain",
      rule: "Walk: any other tie joins plainly",
      find: [["new(Type::Combinator.union(*types), false, true)",
              "new(Type::Combinator.union(*types), false, false)"]]
    },
    {
      id: "W-unknown_joins_plainly",
      rule: "Walk: an :unknown reach joins plainly",
      find: [["(gradual || arms.any? { |arm| arm.verdict == :unknown })",
              "gradual"]]
    },
    {
      id: "W-facet_joins_plainly",
      rule: "Walk: a facet's lists join plainly",
      find: [["(gradual || arms.any?",
              "(arms.any?"]]
    },
    {
      id: "W-unmatched_list_ignored",
      rule: "Walk: a list no arm takes is ignored",
      find: [["lists.zip(walks).all? {",
              "lists.zip(walks).any? {"]]
    },
    {
      id: "W-whole_list_complete",
      rule: "Walk: a list read whole that reaches an arm is taken",
      find: [["return true if by_partial.key?([])",
              "return true if by_partial.any?"]]
    },
    {
      id: "W-whole_list_by_member",
      rule: "Walk: a member some arm takes proves every combination with it",
      find: [["by_partial.fetch([index], [])",
              "by_partial.values.flatten(1)"]]
    },
    {
      id: "W-whole_list_undecided",
      rule: "Walk: a list read whole is never proven",
      find: [["list.each_with_index.any? do",
              "[].each_with_index.any? do"]]
    },
    {
      id: "W-whole_list_priors",
      rule: "Walk: the priors read a list read whole",
      find: [["return steps if list.any?(&:whole?)",
              ""]]
    },
    {
      id: "W-whole_list_part",
      rule: "Walk: an undecided member leaves a whole argument :part",
      find: [["== 1\n\n          verdicts.include?(:unknown) ? :unknown : :part",
              "== 1\n\n          :part"]]
    },
    {
      id: "W-block_first_arm",
      rule: "Walk: the block answer is the first arm's",
      find: [["answers.first if answers.all? { |answer| VaryingBlockSupply.agree?(answer, answers.first) }",
              "answers.first"]]
    },
    {
      id: "W-no_cap",
      rule: "Walk: argument lists are not capped",
      find: [["count * members.size } > CAP\n              return [choices",
              "count * members.size } > 1000\n              return [choices"]]
    },
    {
      id: "W-required_block_kept",
      rule: "Walk: a call without a block reaches a required-block overload",
      find: [["fitting.reject { |type_def, _| type_def.type.block&.required }",
              "fitting"]]
    },
    {
      id: "W-block_not_engaged",
      rule: "Walk: a call with a block reaches blockless overloads",
      find: [["engaging.empty? ? fitting : engaging",
              "fitting"]]
    },
    {
      id: "W-p1_dropped",
      rule: "Walk: P1 drops nothing",
      find: [["evidenced.empty? ? steps : evidenced",
              "steps"]]
    },
    {
      id: "W-p1_drops_all",
      rule: "Walk: P1 drops the only arm reached",
      find: [["evidenced.empty? ? steps : evidenced",
              "evidenced"]]
    },
    {
      id: "W-p1_no_shape",
      rule: "Walk: P1 reads no unread Array or Hash",
      find: [["Type::Combinator.untyped?(read) || PinnedParameter.unread_shape?(param.type, read, loader)",
              "Type::Combinator.untyped?(read)"]]
    },
    {
      id: "W-p2_dropped",
      rule: "Walk: P2 keeps a facet's nil",
      find: [["members.reject { |member| KeywordArguments.nil_member?(member) }\n\n",
              "members\n\n"]]
    },
    {
      id: "W-p3_dropped",
      rule: "Walk: P3 picks nothing",
      find: [["bottom ? Priors.bottom_pick(steps, reading.call) : steps",
              "steps"]]
    },
    {
      id: "W-p3_first",
      rule: "Walk: P3 picks the first arm in declared order",
      find: [["self_type: call.self_type, environment: call.environment",
              "self_type: call.self_type, environment: nil"]]
    }
  ].freeze
end
