# frozen_string_literal: true

require_relative "../../../type"
require_relative "../../../rbs_extended"
require_relative "../../rbs_type_translator"
require_relative "../../dynamic_origin"
require_relative "../../void_origin"
require_relative "../../optimistic_origin"
require_relative "../lazy_enumerator_result"
require_relative "reach"
require_relative "type_var_binding"
require_relative "enumerable_sum"

module Rigor
  module Inference
    module MethodDispatcher
      module RbsDispatch
        # ADR-116 WD14 (#3487, slice P1) — the return path's consumer of what {Reach.return_reach} reached: the
        # selected candidates joined (#521), each distributed list's overloads joined by its distribution's rule
        # (#1746, #2379), and the two provenance side-tables (ADR-100's void recovery, #286's optimistic nil-freeness)
        # recorded only when one overload was reached. {.merged_return_type} is the `RBS::Extended` return override each
        # caller reads before it builds `Resolved`. It names {Reach}, {TypeVarBinding} and {EnumerableSum} of the tier,
        # never {RbsDispatch} itself.
        module ReturnTranslation
          class << self
            # The return of the call `resolved` reads with `args` and the call's block, through the overloads
            # {Reach.return_reach} reached for it: the selected candidates joined, or each distributed list's overloads
            # joined by the distribution's own rule. The return-type override (ADR-7 § "Slice 4-A/4-B") is read by the
            # caller before it builds `resolved`, so an override allocates none.
            def translate_return_type(resolved, args, block_type)
              translate_reached(Reach.return_reach(resolved, args, !block_type.nil?), resolved, args, block_type)
            end

            # ADR-7 § "Slice 4-A/4-B" — folds the `RBS::Extended` `return:` directive (and any other
            # `return_type`-bearing contribution future slices add at this call site) through the merger
            # before consuming. Returns the merged return type or nil when no contribution overrides the
            # RBS-declared return.
            def merged_return_type(method_definition, environment: nil, scope: nil)
              contribution = RbsExtended.read_flow_contribution(method_definition, environment: environment,
                                                                                   scope: scope)
              return nil if contribution.nil?

              Rigor::FlowContribution::Merger.merge([contribution]).return_type
            end

            private

            # The return of what {Reach.return_reach} answered for `args`.
            def translate_reached(reached, resolved, args, block_type)
              return Type::Combinator.untyped if reached.equal?(Reach::OVER_LIMIT)
              # Nothing reached: the tier declines, so a later tier, such as the project's own definition, answers.
              return nil if reached.equal?(Reach::UNMATCHED)

              call_site = [resolved.class_name, resolved.method_name, resolved.kind]
              return selected_return(reached, resolved, args, block_type, call_site) if reached.is_a?(Array)
              return readings_return(reached, resolved, block_type) if reached.is_a?(Reach::Readings)
              return distributed_keyword_return(reached, resolved, args, block_type, call_site) if reached.keyword?

              distributed_argument_return(reached, resolved, block_type, call_site)
            end

            # Issue #3651 — each list a `**` hash stands for answers as the call written with it. Nothing says which one
            # runs, so differing returns join as `Dynamic`, as the #521 join does.
            def readings_return(readings, resolved, block_type)
              returns = readings.lists.map do |arg_types, reached|
                translate_reached(reached, resolved, arg_types, block_type)
              end
              return nil if returns.any?(&:nil?)

              distinct = returns.uniq
              return distinct.first if distinct.size == 1

              DynamicOrigin.dynamic(Type::Combinator.union(*distinct), DynamicOrigin::INFERRED_RETURN_UNTYPED)
            end

            # The return of the overloads the call selected as given: their join.
            def selected_return(candidates, resolved, args, block_type, call_site)
              record_dispatch_provenance(resolved, candidates.first, call_site)
              join_candidate_returns(candidates, resolved, args, block_type, call_site)
            end

            # Issue #1746 — a keyword hash holding a union value reads one overload per distributed list
            # ({Reach.return_reach}), and the lists' returns join. A precise union value joins the returns as a union; a
            # `Dynamic` value keeps the answer `Dynamic`, as the #521 join does, since the split dropped the value's
            # `nil` and the untyped input behind it.
            def distributed_keyword_return(distributed, resolved, args, block_type, call_site)
              per_list = distributed.lists
              overloads = per_list.flat_map(&:last).uniq
              record_dispatch_provenance(resolved, overloads.first, call_site) if overloads.size == 1
              returns = per_list.map do |arg_types, matches|
                join_candidate_returns(matches, resolved, arg_types, block_type, call_site)
              end
              join_distributed_returns(returns, args.last)
            end

            # Issue #2379 — a positional argument that selects its overload per runtime value ({Reach.return_reach}).
            # Each list's overloads read their return one by one, and the returns join as a plain union; a return that
            # does not translate declines the call (nil), as the #521 join does.
            def distributed_argument_return(distributed, resolved, block_type, call_site)
              per_list = distributed.lists
              overloads = per_list.flat_map(&:last).uniq
              record_dispatch_provenance(resolved, overloads.first, call_site) if overloads.size == 1
              returns = per_list.flat_map do |arg_types, matches|
                matches.map do |method_type|
                  join_candidate_returns([method_type], resolved, arg_types, block_type, call_site)
                end
              end
              returns.any?(&:nil?) ? nil : Type::Combinator.union(*returns.uniq)
            end

            def join_distributed_returns(returns, keywords)
              return nil if returns.any?(&:nil?)

              joined = Type::Combinator.union(*returns.uniq)
              dynamic_value = keywords.pairs.any? { |_name, value| value.is_a?(Type::Dynamic) }
              dynamic_value && !joined.is_a?(Type::Dynamic) ? Type::Combinator.dynamic(joined) : joined
            end

            # The two provenance side-tables the return-typing tier is the last place able to populate, recorded
            # together because they share one gate (`scope` && `call_node`) and one call site.
            #
            # ADR-100 WD2/WD3 — the return-typing tier is where `void → top` widens, so it is the one place that
            # still knows the RBS return was an author-declared `-> void` before the translator erases it to a
            # plain `top`. The recovery lands on the scope's `void_origins` side-table, keyed by the call node,
            # so the `static.value-use.void` check rule can fire when this `top` is used in value context. The
            # gate naturally scopes it to the *direct*-RBS dispatch (the receiver's own resolvable class): the
            # user-class / Object ancestor fallback nils both out (WD4 defers that, murkier, surface).
            #
            # Issue #286 — the same call site is the one place that still knows the selected overload spelled
            # its miss as `%a{implicitly-returns-nil}` rather than as `?`; the translator reads the return type
            # only, by the deliberate choice the spec records. Mark the result so a certainty judgment
            # downstream can tell "nil-free because of its class" from "nil-free because we bet".
            def record_dispatch_provenance(resolved, method_type, call_site)
              scope = resolved.scope
              call_node = resolved.call_node
              record_void_recovery(method_type, scope, call_node, call_site)
              record_optimistic_nil_free(resolved.definition, method_type, scope, call_node)
            end

            # Issue #521 — more than one candidate means a `Dynamic[Top]` argument made the overloads
            # indistinguishable; pinning the first answered a wrong precise type the runtime can contradict
            # (`[true] * n` read as String). The join is the candidates' return union wrapped in `Dynamic`,
            # not the bare union: the untyped argument may satisfy constraints (kwarg shapes, value pins)
            # that exclude arms statically-indistinguishable here, so a bare union licenses the negative
            # rules to fire on arms the runtime never takes — measured immediately as three false positives
            # on this repository's own `lib` (`Integer(v)` joining the `exception: bool` nil arm). The
            # `Dynamic[T]` carrier keeps the candidate set visible without that license (ADR-5).
            # A candidate whose return does not translate leaves the join incomplete — decline (fail-soft
            # to Dynamic downstream) rather than answer a join missing an arm the runtime can take.
            #
            # `args` is the list that selected `candidates`: the call's own, or one distributed list of it.
            def join_candidate_returns(candidates, resolved, args, block_type, call_site)
              returns = candidates.map do |method_type|
                # An overload that takes the keyword hash as its keywords binds no positional parameter to it.
                positional = KeywordArguments.positional(method_type, args, resolved.keywords_last)
                full_type_vars = overload_type_vars(method_type, resolved, args, positional, block_type, call_site)
                returned = RbsTypeTranslator.translate(
                  method_type.type.return_type,
                  self_type: resolved.self_type,
                  instance_type: resolved.instance_type,
                  type_vars: full_type_vars,
                  alias_expander: resolved.environment.rbs_loader
                )
                returned = LazyEnumeratorResult.lift(returned, method_type, resolved)
                next returned unless EnumerableSum.combining_overload?(resolved.definition, method_type, call_site)

                EnumerableSum.class_level_sum(returned, method_type, positional)
              end
              return returns.first if returns.size == 1
              return nil if returns.any?(&:nil?)

              distinct = returns.uniq
              return distinct.first if distinct.size == 1

              Type::Combinator.dynamic(Type::Combinator.union(*distinct))
            end

            # The type variables `method_type`'s return translates under: the receiver's, less the names the overload
            # shadows (#4027), then the block-return and argument bindings.
            def overload_type_vars(method_type, resolved, args, positional, block_type, call_site)
              receiver_vars = TypeVarBinding.receiver_variables_shadowed(resolved.definition, method_type,
                                                                         resolved.type_vars)
              TypeVarBinding.compose_type_vars(method_type, receiver_vars, args, positional, block_type,
                                               resolved.scope, resolved.call_node, call_site)
            end

            # Record the `void → top` recovery when the selected overload declares `-> void` and both `scope` and
            # `call_node` are present (the direct-dispatch path). `void_site` is the `[class_name, method_name,
            # kind]` triple the {VoidOrigin} carries.
            def record_void_recovery(method_type, scope, call_node, void_site)
              return unless scope && call_node && void_return?(method_type)

              class_name, method_name, kind = void_site
              scope.record_void_origin(
                call_node,
                VoidOrigin.new(class_name: class_name, method_name: method_name, kind: kind)
              )
            end

            # Issue #286 — record that this value's nil-freeness is a bet rather than a class property. Gated on
            # `scope` && `call_node` exactly as {#record_void_recovery} is, which scopes it to the direct-RBS
            # dispatch path.
            def record_optimistic_nil_free(method_definition, method_type, scope, call_node)
              return unless scope && call_node
              return unless OptimisticOrigin.optimistic_overload?(method_definition, method_type)

              scope.record_optimistic_origin(call_node, OptimisticOrigin::IMPLICITLY_RETURNS_NIL)
            end

            def void_return?(method_type)
              fun = method_type.type
              fun.respond_to?(:return_type) && fun.return_type.is_a?(RBS::Types::Bases::Void)
            end
          end
        end
      end
    end
  end
end
