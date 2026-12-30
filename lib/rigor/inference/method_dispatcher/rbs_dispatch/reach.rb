# frozen_string_literal: true

require_relative "../../../type"
require_relative "../../rbs_type_translator"
require_relative "../argument_distribution"
require_relative "../argument_nodes"
require_relative "../overload_selector"
require_relative "../type_var_shadowing"

module Rigor
  module Inference
    module MethodDispatcher
      module RbsDispatch
        # ADR-116 WD14 (#3487, slice S1; moved out of `rbs_dispatch.rb` by P1) — the overloads each path of the tier
        # reaches for a call, apart from what the path then makes of them. {.return_reach} is the return path's
        # selection and {.block_reach} the block-parameter probe's for a call with a keyword hash or a splat; each
        # answers the matching arms and leaves the policy (join, agreement, provenance) to its caller. The probe reads
        # every other call through {OverloadReach} (ADR-140), which asks no selector.
        # They are the only code in the tier that asks a selector (`OverloadSelector.select*` and `.contested_matches`,
        # `KeywordArguments.distributions`, `ArgumentDistribution.lists`, `FacetDistribution.select`), beside the two
        # `InterfaceShape.accepting` sites that pick an interface member's overloads before `Resolved` is built
        # (`spec/rigor/inference/method_dispatcher/rbs_dispatch_reach_spec.rb`, I4). Selection records no ADR-46
        # dependency edge, so separating it moves none.
        #
        # An answer is one of:
        #
        # - an Array of overloads: on the return path the selector's candidates, read with the call's own argument
        #   list; on the probe the genuine matches the caller binds only where they all agree;
        # - an `RBS::MethodType` (probe only): the one overload the call selected;
        # - a {Distributed}: the argument lists a union or supertype argument, or a keyword hash's union value,
        #   distributes into, each with the overloads it reaches (return path only);
        # - a {Readings} (return path only): the argument lists a `**` hash stands for (#3651), each with the answer it
        #   reaches;
        # - {Reach::OVER_LIMIT}: no overload set is a sound narrower reading (a distribution past its limit, or a
        #   distributed list no overload takes), on both paths alike; the return path answers `Dynamic[top]` and the
        #   probe binds nothing;
        # - {Reach::UNMATCHED}: the selection itself reached no overload; the return path declines and the probe binds
        #   nothing.
        #
        # `Reach::OVER_LIMIT` is not `ArgumentDistribution::OVER_LIMIT`, which {.return_reach} translates into it, so
        # every reference to either is qualified.
        #
        # {RULES} declares every difference between the two functions, as a design row with its reason or a drift row
        # with its issue; the parity fixture (`spec/rigor/inference/method_dispatcher/dispatch_parity_spec.rb`) holds
        # the code to it.
        # rubocop:disable-next Metrics/ModuleLength
        module Reach
          OVER_LIMIT = Object.new.freeze
          UNMATCHED = Object.new.freeze

          # Issue #1746 — a keyword hash holding a union value (`headers: flag` with `flag : bool`) selects per member
          # at runtime, so the return reads one overload per {KeywordArguments.distributions} list. Selecting once for
          # the whole value took one member's overload (`Symbol` for `(headers: true) -> Symbol | (?headers: false) ->
          # Integer`). Each list counts only a genuine match: a member no overload takes, or more lists than the limit,
          # answers {OVER_LIMIT} rather than lend the first-overload fallback to the join. A keyword hash with no union
          # value answers {NOT_DISTRIBUTED}, and the call selects as before; so does one whose values do not split
          # (#1779) and that no overload genuinely takes.
          NOT_DISTRIBUTED = Object.new.freeze
          private_constant :NOT_DISTRIBUTED

          # The argument lists a distributed call reads (`[[arg_types, overloads], …]`), and whether a keyword hash's
          # union value split them (#1746) or a positional argument did (#2379); the two join their returns
          # differently.
          class Distributed
            attr_reader :lists

            def initialize(lists, keyword)
              @lists = lists
              @keyword = keyword
              freeze
            end

            def keyword? = @keyword
          end

          # Issue #3651 — the argument lists a trailing `**` hash stands for on a method that declares no keywords
          # (`[[arg_types, answer], …]`): the call without it, with it as a positional `Hash`, or both.
          Readings = Data.define(:lists)

          # Every difference between the two paths, {OverloadReach}'s walk included on the probe's side. `return` and
          # `probe` say what each path does; `kind` and its field say why the difference stands: `:drift` with its
          # `issue`, `:design` with its `reason`, `:unclassified` with its open `question`. A row no parity fixture row
          # reads names why in `unobserved`.
          RULES = {
            union_or_supertype_argument: {
              kind: :design,
              reason: "#3531, ADR-140 WD3: the probe binds only what the overloads every list reaches agree on",
              return: "distributes per value (#2379), a member no overload takes on the first-overload fallback; " \
                      "not under a keyword hash (#1869 item 3)",
              probe: "distributes per value; a member no overload takes binds nothing; past the cap the arguments " \
                     "are read whole"
            },
            no_overload_takes_call: {
              kind: :design, reason: "#3531: no fallback names the overload a block is yielded from",
              return: "#2429's block fallback, or decline", probe: "binds nothing"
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
              kind: :design, reason: "#1350, #1750, #1782: the probe binds only what the reached overloads agree on",
              return: "member-wise, joined",
              probe: "member-wise through the walk; keyword: genuine matches, every gradual match as the fallback"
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
              return: "`InterfaceShape.accepting` with the call's block",
              probe: "`InterfaceShape.accepting` with `block: true`"
            },
            method_level_variable_positions: {
              kind: :design, reason: "#2845: a bare `T` in the probe would bind a value-pinned memo",
              return: "block return, bare, `Range[A]`, `singleton(T)`", probe: "`singleton(T)` only"
            },
            self_substitution: {
              kind: :design, reason: "#1130: a block may add values the receiver's type arguments do not cover",
              return: "the verdict with the call's block, plus widening",
              probe: "the verdict with no block; the walk reads the return path's (`Resolved#reach_self`)"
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
              kind: :design, reason: "a block binder cannot thread per-member parameters",
              return: "per member, joined", probe: "all members equal, or nothing"
            },
            lookup_call_node: {
              kind: :unclassified, question: "Q5", return: "lookup given `call_node`", probe: "lookup without it",
              unobserved: "only the extend bridge reads `call_node` (`singleton_def_shadows_call?`; the return " \
                          "path's side is row `extend_bridge_late_def`), and no `rbs_complete_extends:` module " \
                          "declares a block with parameters for the probe to bind (design record Ev17, Q5)"
            },
            class_keyed_block_params: {
              kind: :design, reason: "#2686: RBS cannot spell a block parameter keyed on the class argument",
              return: "-", probe: "`ClassKeyedBlockParams.rebind` applied"
            }
          }.each_value(&:freeze).freeze

          class << self
            # The return path's reach for `args`, with `block_required` true when the call passes a block.
            def return_reach(resolved, args, block_required)
              readings = double_splat_readings(resolved, args, block_required)
              return readings if readings

              if resolved.keywords_last && args.last.is_a?(Type::HashShape)
                distributed = keyword_reach(resolved, args, block_required)
                return distributed unless distributed.equal?(NOT_DISTRIBUTED)
              end

              positional_reach(resolved, args, block_required, resolved.keywords_last)
            end

            # The block-parameter probe's reach for `args`, the arguments of a call with a keyword hash or a splat
            # (ADR-140 S7 moves these to the walk). The probe runs only for a block, so every selection requires one.
            def block_reach(resolved, args)
              lists = double_splat_lists(resolved, args, true)
              return double_splat_block_reach(resolved, lists) if lists
              return keyword_block_reach(resolved, args) if resolved.keywords_last

              positional_block_reach(resolved, args)
            end

            private

            # {#double_splat_lists} each with its return-path answer, or nil to read the call as given: where both
            # lists select the same overloads, selection has nothing to choose, and the argument binder keeps its own
            # rule for a count the call does not state (issue #303).
            def double_splat_readings(resolved, args, block_required)
              lists = double_splat_lists(resolved, args, block_required)
              return nil unless lists

              readings = lists.map { |list| [list, positional_reach(resolved, list, block_required, false)] }
              answers = readings.map(&:last)
              return nil if answers.size > 1 && answers.first.is_a?(Array) && answers.uniq.size == 1

              Readings.new(readings)
            end

            # The probe's reading of a list with no keyword hash taken as keywords.
            def positional_block_reach(resolved, args)
              # A splat (#1801) leaves the positional count open, so every overload some count reaches must agree.
              return facet_matches(resolved, args, true) if resolved.splats || FacetDistribution.faceted?(args)

              method_type = genuine_block_match(resolved, args)
              # Issue #3531 — a union or supertype argument selects per value, as on the return path (#2379), and the
              # caller binds what the overloads it reaches agree on.
              distributed = block_argument_reach(resolved, method_type, args)
              return distributed unless distributed.equal?(NOT_DISTRIBUTED)
              # A call no overload takes as given binds no block parameter: neither the first overload nor the return
              # path's block fallback (#2429), which picks by arity, by a bare-`nil` parameter (#4112) and by return,
              # is the overload the block is yielded from.
              return UNMATCHED unless method_type

              method_type
            end

            # Issue #3651 — the argument lists a trailing `**` hash stands for
            # ({ArgumentNodes.double_splat_count}), less those no overload takes: `sum(0.0, **opts)` with a non-empty
            # `opts` raises, so only `sum(0.0)` answers. Nil, leaving the call as given, when the method declares
            # keywords (#1727 reads the hash then), a positional splat hides the count, or no list is taken.
            def double_splat_lists(resolved, args, block_required)
              return nil unless resolved.keywords_last && !resolved.splats

              count = ArgumentNodes.double_splat_count(resolved.call_node, args)
              return nil if count.nil? || KeywordArguments.any_declares?(resolved.definition.method_types)

              lists = count == :none ? [args[0...-1]] : [args[0...-1], args]
              lists = lists.select { |list| list_taken?(resolved, list, block_required) }
              lists unless lists.empty?
            end

            # Whether some overload genuinely takes `list`, or one of the lists its union arguments spell out (#2379).
            # Past the distribution limit the list stays, for its own selection to answer {Reach::OVER_LIMIT}.
            def list_taken?(resolved, list, block_required)
              spelled = ArgumentDistribution.lists(list)
              return true if spelled.equal?(ArgumentDistribution::OVER_LIMIT)

              (spelled || [list]).any? { |members| !keyword_matches(resolved, members, block_required).empty? }
            end

            # The probe's reach over {#double_splat_lists}: where the lists reach one answer, that answer, else every
            # overload any of them reaches, for the caller to bind what they agree on.
            def double_splat_block_reach(resolved, lists)
              reached = lists.map { |list| positional_block_reach(resolved, list) }
              return reached.first if reached.uniq.size == 1
              return Reach::OVER_LIMIT if reached.include?(Reach::OVER_LIMIT)

              reached.flat_map { |answer| Array(answer) }.reject { |answer| answer.equal?(Reach::UNMATCHED) }
            end

            # The return path's selection for one argument list. `keywords_last` says its last entry is the call's
            # keyword hash.
            def positional_reach(resolved, args, block_required, keywords_last)
              candidates = OverloadSelector.select_candidates(
                resolved.definition,
                arg_types: args,
                keywords_last:, splats: resolved.splats,
                self_type: resolved.selector_self,
                instance_type: resolved.instance_type, type_vars: resolved.type_vars,
                block_required:,
                environment: resolved.environment
              )
              return unselected_reach(resolved, args, block_required, keywords_last) if candidates.empty?

              selected_reach(candidates, resolved, args, block_required, keywords_last)
            end

            # Issue #2429 — a block call no overload matches, whose block overloads the fallback (arity, and
            # a bare-`nil` parameter, #4112) cannot decide between, selects nothing. An argument union may still
            # select per value (#2379): `S.h(flag ? "s" : 1) { }` takes the `String` arm for `"s"` and the `Integer` arm
            # for `1`.
            def unselected_reach(resolved, args, block_required, keywords_last)
              return UNMATCHED if keywords_last

              distributed = argument_reach(resolved, nil, args, block_required)
              distributed.equal?(NOT_DISTRIBUTED) ? UNMATCHED : distributed
            end

            # The overloads the call selected, or the lists a union or supertype argument distributes into where they
            # select more than `candidates` ({#argument_reach}).
            def selected_reach(candidates, resolved, args, block_required, keywords_last)
              return candidates unless candidates.size == 1 && !keywords_last

              distributed = argument_reach(resolved, candidates.first, args, block_required)
              distributed.equal?(NOT_DISTRIBUTED) ? candidates : distributed
            end

            def keyword_reach(resolved, args, block_required)
              # One overload is the only one any member can select, and a wide union value (`receiver_type: Type::t`)
              # spelled out member by member would only pass the distribution limit.
              method_types = resolved.definition.method_types
              return NOT_DISTRIBUTED if method_types.size < 2
              # A keyword hash no overload takes as keywords is a positional `Hash` throughout (#1737).
              return NOT_DISTRIBUTED unless KeywordArguments.any_declares?(method_types)
              return NOT_DISTRIBUTED if args.last.pairs.none? { |_name, value| KeywordArguments.union_members(value) }

              per_list = distributed_keyword_matches(resolved, args, block_required)
              return NOT_DISTRIBUTED if per_list.equal?(NOT_DISTRIBUTED)
              return Reach::OVER_LIMIT if per_list.nil?

              Distributed.new(per_list, true)
            end

            # Each distribution list with its genuine matches, or nil past the distribution limit or when a list has
            # none. When no value split (no union value's key discriminates between the overloads, #1779), the one list
            # is the call as given, and one with no genuine match answers {NOT_DISTRIBUTED}: the call then selects as it
            # did before #1746, first-overload fallback included (`1.step(10, by: (c ? 1 : 2.0))` is
            # `Enumerator::ArithmeticSequence` through the incomplete stdlib RBS).
            def distributed_keyword_matches(resolved, args, block_required)
              distributions = keyword_distributions(resolved, args)
              return nil if distributions.nil?

              distributions.map do |arg_types|
                matches = keyword_matches(resolved, arg_types, block_required)
                return arg_types.equal?(args) ? NOT_DISTRIBUTED : nil if matches.empty?

                [arg_types, matches]
              end
            end

            # Issue #2379 — a positional argument selects its overload per runtime value, as the receiver does
            # (`dispatch` distributes a union receiver). Selecting once for the whole argument took the first overload
            # it `maybe`-matched: `Integer#+` with an `Integer | Float` argument read `(Integer) -> Integer`, and with a
            # `Numeric` one as well. So a precise union argument selects per member ({ArgumentDistribution.lists}; a
            # member no overload takes keeps the first-overload fallback, as a non-matching argument does), and a
            # nominal argument wider than the selected overload's parameter takes every strictly typed overload it
            # overlaps ({OverloadSelector.contested_matches}). Union arguments that combine past the list limit answer
            # {OVER_LIMIT}: neither the first overload nor any narrower reading is sound there. When every list selects
            # `chosen` alone the call answers {NOT_DISTRIBUTED} and reads as before, so a precise argument keeps its
            # answer; so does a call holding an imprecise argument (the #521 join owns it) or a splat.
            def argument_reach(resolved, chosen, args, block_required)
              return NOT_DISTRIBUTED unless distributable_arguments?(resolved, args)

              lists = ArgumentDistribution.lists(args)
              return Reach::OVER_LIMIT if lists.equal?(ArgumentDistribution::OVER_LIMIT)

              per_list = argument_distribution_matches(resolved, chosen, args, lists, block_required)
              return NOT_DISTRIBUTED if per_list.nil?

              Distributed.new(per_list, false)
            end

            # Each argument list (`lists`, from {ArgumentDistribution.lists}, or the call's own) with the overloads it
            # selects, or nil when every list selects `chosen` alone. Selection reads `resolved`'s declaration, `self`,
            # `instance` and type variables.
            def argument_distribution_matches(resolved, chosen, args, lists, block_required)
              return nil if lists.nil? && args.none?(Type::Nominal)

              definition = resolved.definition
              per_list = (lists || [args]).map do |arg_types|
                picked = chosen if arg_types.equal?(args)
                picked ||= OverloadSelector.select(
                  definition, arg_types:, self_type: resolved.selector_self, instance_type: resolved.instance_type,
                              type_vars: resolved.type_vars, block_required:, environment: resolved.environment
                )
                # #2429's block fallback may answer no overload; the call then reads as it did undistributed.
                return nil unless picked

                contested = OverloadSelector.contested_matches(
                  definition, picked, arg_types:, self_type: resolved.selector_self,
                                      instance_type: resolved.instance_type, type_vars: resolved.type_vars,
                                      block_required:, environment: resolved.environment
                )
                [arg_types, contested || [picked]]
              end
              per_list unless per_list.all? { |_, matches| matches.size == 1 && matches.first.equal?(chosen) }
            end

            # Only a call with overloads to choose between and precise arguments it spells out one by one may select
            # differently per argument value: an imprecise argument is the #521 join's, a splat hides the positions.
            def distributable_arguments?(resolved, args)
              resolved.definition.method_types.size > 1 && !args.empty? &&
                !ImpreciseArgument.any_in?(args, false) && !resolved.splats
            end

            # The overload the call selects as given among genuine matches only, or nil: the first-overload fallback
            # must not bind a block parameter (#3531). Overload selection reads a `Dynamic` self's static facet,
            # mirroring the return path; the substitution verdict here is built from the receiver's type arguments
            # alone.
            def genuine_block_match(resolved, args)
              OverloadSelector.select_declared(
                resolved.definition, args, resolved.selector_self, resolved.instance_type, resolved.type_vars, true,
                resolved.environment, true, false, nil, false
              ).first
            end

            # The probe's {#argument_reach}: the overloads every argument list reaches, for the caller to bind what
            # they agree on, or {Reach::OVER_LIMIT} past the list limit or where a list no overload genuinely takes.
            # {NOT_DISTRIBUTED} when the arguments do not distribute, or every list selects `chosen` alone.
            def block_argument_reach(resolved, chosen, args)
              return NOT_DISTRIBUTED unless distributable_arguments?(resolved, args)

              lists = ArgumentDistribution.lists(args)
              return Reach::OVER_LIMIT if lists.equal?(ArgumentDistribution::OVER_LIMIT)
              return NOT_DISTRIBUTED if lists.nil? && (chosen.nil? || args.none?(Type::Nominal))

              reached = block_distribution_matches(resolved, chosen, args, lists || [args])
              return reached unless reached.is_a?(Array)

              reached.size == 1 && reached.first.equal?(chosen) ? NOT_DISTRIBUTED : reached
            end

            # The distinct overloads `lists` reach with genuine matches, each list's contested overloads included, or
            # {Reach::OVER_LIMIT} at the first list no overload takes.
            def block_distribution_matches(resolved, chosen, args, lists)
              lists.flat_map do |arg_types|
                picked = arg_types.equal?(args) ? chosen : genuine_block_match(resolved, arg_types)
                return Reach::OVER_LIMIT unless picked

                OverloadSelector.contested_matches(
                  resolved.definition, picked, arg_types:, self_type: resolved.selector_self,
                                               instance_type: resolved.instance_type, type_vars: resolved.type_vars,
                                               block_required: true, environment: resolved.environment
                ) || [picked]
              end.uniq
            end

            # The probe's keyword reach: every distribution list's genuine matches, for the caller to bind what they
            # agree on. A member no overload takes must not lend the first-overload fallback to the agreement, which
            # bound `headers: (true | nil)`'s block to the `true` arm; it answers {Reach::OVER_LIMIT}, as the return
            # path's {#keyword_reach} does for the same list.
            def keyword_block_reach(resolved, args)
              distributions = keyword_distributions(resolved, args)
              return Reach::OVER_LIMIT if distributions.nil?

              candidates = []
              distributions.each do |arg_types|
                matches = keyword_matches(resolved, arg_types, true)
                return Reach::OVER_LIMIT if matches.empty?

                candidates.concat(matches)
              end
              candidates
            end

            # {KeywordArguments.distributions} for the call's keyword hash. An overload that declares no keywords may
            # read the hash as a positional `Hash`, and then every union value splits: with
            # `(a: Integer) -> Integer | (Hash[Symbol, String]) -> String`, `a: Integer | String`'s `String` member
            # takes the second overload and its `Integer` member the first. A parameter that cannot take a `Hash`
            # (`(String)`) leaves the split to the keyword declarations.
            # A splat argument (`resolved.splats`) hides how many positional arguments precede the hash.
            def keyword_distributions(resolved, args)
              hash = Type::Combinator.nominal_of("Hash")
              count = resolved.splats ? nil : args.size
              selector_self = resolved.selector_self
              KeywordArguments.distributions(args, true, resolved.definition.method_types, count) do |param, overload|
                param_type = RbsTypeTranslator.translate(
                  param.type, self_type: selector_self, instance_type: resolved.instance_type,
                              type_vars: TypeVarShadowing.shadow(overload, resolved.type_vars),
                              alias_expander: resolved.environment.rbs_loader
                )
                !param_type.accepts(hash, mode: :gradual).no?
              end
            end

            # One distribution's genuine matches. A faceted positional argument (a `Dynamic` with sealed facet members)
            # is read member-wise as `OverloadSelector.select_candidates` reads it, but every list answers only a
            # genuine match: the first-overload fallback must not count toward the block probe's agreement or the
            # return path's join.
            def keyword_matches(resolved, arg_types, block_required)
              unless FacetDistribution.faceted?(arg_types)
                return OverloadSelector.select_declared(
                  resolved.definition, arg_types, resolved.selector_self, resolved.instance_type, resolved.type_vars,
                  block_required, resolved.environment, true, true, resolved.splats, false
                )
              end

              facet_matches(resolved, arg_types, block_required)
            end

            # Issue #1750 — the overloads a faceted argument list may reach, read member-wise with genuine matches
            # only. Where `FacetDistribution.select` falls back to the arguments as given (overloads not provable, more
            # lists than its cap, or a member no overload takes), the bare `Dynamic` gradually matches every arm and the
            # strict pass's pick is the first by position, so the answer is every gradual match
            # (`OverloadSelector.select_declared`'s `:gradual`) and the caller binds only what they all agree on. The
            # keyword hash is the last argument exactly when `resolved.keywords_last` says so: the keyword paths reach
            # here only with one, the probe's splat and facet branch only without.
            def facet_matches(resolved, arg_types, block_required)
              definition = resolved.definition
              environment = resolved.environment
              FacetDistribution.select(arg_types, definition, member_wise: true, environment:) do |list, member|
                # The fallback list (`member` false) answers every gradual match rather than the strict pass's pick.
                OverloadSelector.select_declared(definition, list, resolved.selector_self, resolved.instance_type,
                                                 resolved.type_vars, block_required, environment, member || :gradual,
                                                 resolved.keywords_last, resolved.splats, false)
              end
            end
          end
        end
      end
    end
  end
end
