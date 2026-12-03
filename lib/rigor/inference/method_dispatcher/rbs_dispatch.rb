# frozen_string_literal: true

require_relative "../../reflection"
require_relative "../../type"
require_relative "../../rbs_extended"
require_relative "../range_constant"
require_relative "../rbs_type_translator"
require_relative "../external_ancestor_resolution"
require_relative "../void_origin"
require_relative "../optimistic_origin"
require_relative "argument_distribution"
require_relative "interface_shape"
require_relative "class_keyed_block_params"
require_relative "overload_selector"
require_relative "self_substitute"
require_relative "../../typing_state"
require_relative "rbs_dispatch/method_lookup"
require_relative "rbs_dispatch/type_var_binding"
require_relative "rbs_dispatch/enumerable_sum"
require_relative "rbs_dispatch/receiver_projection"
require_relative "rbs_dispatch/resolved"
require_relative "../block_signature"

module Rigor
  module Inference
    module MethodDispatcher
      # Slice 4 dispatch tier that consults RBS method signatures. Sits behind {ConstantFolding}, so
      # anything the constant folder already proves (e.g., `1 + 2 == 3`) keeps its full Constant precision;
      # only the calls the folder cannot prove fall through to RBS.
      #
      # Phase 2b extends the dispatcher to recognise `Singleton[Foo]` receivers, routing those calls
      # through `singleton_method` instead of `instance_method`. The constant `Foo` therefore now resolves
      # to `Singleton[Foo]`, and `Foo.new` / `Foo.bar` look up the corresponding *class* methods.
      #
      # Phase 2c adds argument-typed overload selection: instead of always returning `method_types.first`,
      # the dispatcher delegates to {OverloadSelector} which filters overloads by positional arity and
      # consults `Rigor::Type#accepts` for each parameter. When no overload accepts the actual argument
      # types, the selector falls back to the first overload so the existing phase-1/2b behavior is
      # preserved.
      #
      # Phase 2d adds generics instantiation. Receivers carry an ordered `type_args` array on
      # `Rigor::Type::Nominal`. The dispatcher zips the receiver's `type_args` against the class's declared
      # type-parameter names (`Array` -> `[:Elem]`, `Hash` -> `[:K, :V]`, ...) to build a substitution map;
      # that map is then threaded through {RbsTypeTranslator} so a return type like `::Array[Elem]`
      # resolves to `Nominal["Array", [Integer]]` rather than degrading the variable to `Dynamic[Top]`.
      # A raw receiver, or one with more arguments than the class declares, leaves the map empty and free
      # variables degrade as before; fewer arguments bind the declared prefix (#1121).
      #
      # Slice 5 phase 1 projects shape-carrying receivers onto their underlying nominal so the existing
      # dispatch + substitution machinery works without duplication: `Tuple[Integer, String]` dispatches as
      # `Array[Integer | String]`, and `HashShape{a: Integer}` dispatches as `Hash[Symbol, Integer]`.
      # Tuple/HashShape element precision (e.g., `tuple[0]` returning the precise member) is handled by the
      # preceding `ShapeDispatch` tier.
      #
      # Remaining limitations:
      #
      # * Keyword arguments reach `args` as one trailing hash entry; the selector matches it against keyword
      #   parameters when the call's last argument is a keyword hash (#1727).
      # * Method-level type parameters bind from the block return type (Slice 6 phase C) and from a
      #   positional parameter whose declared type is EXACTLY a type variable (issue #303 —
      #   `def foo[T]: (T) -> T` binds `T` from the first argument, and carries it into a generic return
      #   such as `-> Array[T]`), plus a `Range[A]` element (#834) and a `singleton(T)` class object (#2828).
      #   A variable reachable only through other container positions (`Array[T] arg`), a rest positional
      #   (`*T`), or a keyword parameter is still unbound and degrades to `Dynamic[Top]`.
      #   A block-return variable that a parameter also names takes the value class the argument and the
      #   block share once the call passes an argument, or stays unbound when they share none (see
      #   {TypeVarBinding.compose_type_vars}).
      #
      # See docs/adr/4-type-inference-engine.md for the broader plan.
      # rubocop:disable-next Metrics/ModuleLength
      module RbsDispatch
        module_function

        # Four fields of `context` shape the answer beyond receiver, method name and arguments.
        #
        # `block_type` is the inferred block return type propagated from `MethodDispatcher.dispatch`; when
        # non-nil, the selector prefers a block-bearing overload and binds the method-level type parameter
        # that the block's return type references to it (Slice 6 phase C sub-phase 2).
        #
        # `self_type_override`, when set, is the substitution for `Bases::Self` in the method's return type.
        # `UserClassFallback.try_dispatch` uses it to preserve the ORIGINAL receiver as the
        # substitute for `self` even though the dispatch is routed through `Nominal[Object]` — so that
        # `Bundler::URI::Generic.dup` (which resolves through the `Object` fallback because
        # `Bundler::URI::Generic` lacks RBS) returns `Bundler::URI::Generic` per `Kernel#dup: () -> self`
        # rather than `Object`. Nil computes self from the resolved class_name as before.
        #
        # `public_only`, when true, keeps a method whose RBS accessibility is `:private` from resolving (the
        # call yields `nil`, i.e. "no rule"). Set by the explicit-non-`self`-receiver user-class fallback so
        # a call like `Favourite.select(...)` does not adopt the private `Kernel#select` signature.
        #
        # `scope`, when supplied, enables ADR-43 RBS-complete-ancestor resolution against
        # `MethodLookup::ALLOWED_RBS_COMPLETE_ANCESTORS`; `nil` keeps inherited calls unresolved (`Dynamic[Top]`) — the
        # FP-safe default for open hierarchies (`< ActionController::Base`, …).
        #
        # @return inferred return type, or `nil` when no rule resolves (no class name,
        #   no method, dispatch on a Top/Dynamic[Top] receiver, etc.).
        def try_dispatch(context)
          environment = context.environment
          return nil if environment.nil?
          return nil unless environment.rbs_loader

          dispatch_for(context)
        end

        # ADR-130 WD5 — interface dispatch switched off. Inside the block a `Rigor::Plugin` interface value keeps its
        # carrier, but no call on it resolves through the interface's members: the receiver names no class, as
        # `Dynamic[top]` names none. `rigor sig-gen` analyses here, so it writes no RBS from an interface a plugin
        # author did not write against, and the behavioural parity gate's `:dispatch_off` mode runs here
        # (`spec/integration/interface_parity_spec.rb`). The switch is a per-thread `TypingState` frame
        # ({InterfaceShape.without_dispatch}), so a run under it is sequential: a pooled run raises (`PoolCoordinator`).
        # No CLI flag or configuration key sets it.
        def without_interface_dispatch(&) = InterfaceShape.without_dispatch(&)

        def interface_dispatch? = InterfaceShape.dispatch?

        # Slice 6 (Phase C sub-phase 1) probe: returns the positional block-parameter types declared by
        # the receiving method's selected RBS overload, translated into `Rigor::Type`. Used by the
        # StatementEvaluator to bind block parameter names before evaluating the block body.
        #
        # The probe shares the receiver descriptor / overload selector plumbing with `try_dispatch`; only
        # the projection at the end differs (the block's positional params instead of the return type).
        # Returns an empty array when:
        #
        # - the environment / RBS loader is missing,
        # - the receiver does not project to a known class,
        # - the method has no signature in RBS,
        # - the selected overload has no `block:` clause, or
        # - the block is `untyped` / `UntypedFunction` (no statically declared parameter types).
        #
        # This deliberately does NOT differentiate "no overload had a block" from "the block is untyped";
        # the binder treats both the same way (every parameter defaults to `Dynamic[Top]`).
        # @return positional block parameter types.
        def block_param_types(context, signature: false)
          environment = context.environment
          return [] if environment.nil?
          return [] unless environment.rbs_loader

          probe_block_param_types(context, signature)
        end

        # The {BlockSignature} the probe {#block_param_types} reads, or nil when it has none.
        def block_signature(context)
          answer = block_param_types(context, signature: true)
          answer.is_a?(BlockSignature) ? answer : nil
        end

        # A class object carries no type arguments, so a singleton declaration binds none from the receiver.
        NO_RECEIVER_TYPE_VARS = {}.freeze
        private_constant :NO_RECEIVER_TYPE_VARS
        NO_RECEIVER_ARGS = [].freeze
        private_constant :NO_RECEIVER_ARGS

        # Issue #2884 — the return of a call on `Singleton[class_name]` through `method_definition`, a singleton
        # declaration {DeclaredConstructor} found on `class_name` or an ancestor, so `instance` and `self` read
        # `class_name` whichever class wrote it. Nil when the declaration states no return
        # (`%a{rigor:v1:inferred-return}`).
        def declared_singleton_return(context, method_definition, class_name)
          return nil if RbsExtended.inferred_return?(method_definition)

          override = merged_return_type(method_definition, environment: context.environment)
          return override if override

          args = context.args || []
          descriptor = [class_name, :singleton, NO_RECEIVER_ARGS]
          resolved = Resolved.for_return(method_definition, descriptor, context.receiver, NO_RECEIVER_TYPE_VARS,
                                         context, args, nil)
          translate_return_type(resolved, args, context.block_type)
        end

        # rubocop:disable-next Metrics/ClassLength
        class << self
          private

          # The tier reads `context`'s method name, block, environment, scope, call node and `public_only` as given;
          # the receiver, the argument list and the `self` override are passed on their own, since a union member, a
          # sequence's element and a nil argument list each replace them.
          def dispatch_for(context)
            args = context.args || []
            receiver = context.receiver
            case receiver
            when Type::Union
              dispatch_union(receiver, args, context)
            else
              dispatch_one(receiver, args, context, context.self_type_override)
            end
          end

          # Issue #3320 — on a literal key read, each `HashShape` / `Tuple` member is first offered to
          # {ShapeDispatch}, which is what answers that member when it is the lone receiver. Without it every shape
          # member projected to `Hash[K, V]` / `Array[E]` in {#dispatch_one}, so
          # `({ a: 1, b: "s" } | { a: 2, b: :t })[:a]` answered every value of every key. A member the shape tier
          # declines, and every other member, keeps its `dispatch_one` answer, so the result is the lone answers
          # joined and no member is dispatched twice.
          def dispatch_union(receiver, args, context)
            method_name = context.method_name
            shape_read = shape_key_read?(method_name, args)
            results = receiver.members.map do |member|
              (shape_read && shape_member_read(member, method_name, args, context.block_type)) ||
                dispatch_one(member, args, context, context.self_type_override)
            end
            return nil if results.any?(&:nil?)

            Type::Combinator.union(*results)
          end

          # The key positions — every argument of `dig`, the first of `[]` / `fetch` — are each a value-pinned
          # `Constant` or a union of them. A computed key (`Symbol`) keeps the projection's answer: a lone shape
          # answers it with every value plus `nil`, which would widen today's answer for the union.
          def shape_key_read?(method_name, args)
            case method_name
            when :dig then !args.empty? && args.all? { |arg| literal_key?(arg) }
            when :[], :fetch then !args.empty? && literal_key?(args.first)
            when :first, :last then true
            else false
            end
          end

          def literal_key?(arg)
            case arg
            when Type::Constant then true
            when Type::Union then arg.members.all?(Type::Constant)
            else false
            end
          end

          # `first` / `last` (with or without a count) are element reads on a Tuple; on a HashShape they are not key
          # reads and keep the projection. The block goes to the shape tier as the lone receiver passes it, so a
          # block-form call defers there (ADR-78 WD1) and the member keeps its `dispatch_one` answer.
          def shape_member_read(member, method_name, args, block_type)
            unless member.is_a?(Type::Tuple) || (member.is_a?(Type::HashShape) && hash_key_read?(method_name))
              return nil
            end

            ShapeDispatch.try_dispatch(
              CallContext.build(receiver: member, method_name: method_name, args: args, block_type: block_type)
            )
          end

          def hash_key_read?(method_name)
            method_name != :first && method_name != :last
          end

          def dispatch_one(receiver, args, context, self_type_override)
            method_name = context.method_name
            environment = context.environment
            # Issue #1794 — a sequence's inherited Enumerable surface reads its Rigor-private element argument, with
            # `self` still the sequence.
            element = ArithmeticSequenceElements.element_receiver(receiver, method_name, environment)
            self_type_override = sequence_self(element, receiver, self_type_override)
            receiver = element || receiver
            descriptor = ReceiverProjection.receiver_descriptor(receiver)
            return nil unless descriptor

            class_name, kind, receiver_args = descriptor
            return dispatch_interface(receiver, descriptor, args, context) if kind == :interface

            method_definition = MethodLookup.lookup_method(environment, class_name, kind, method_name, context.scope,
                                                           call_node: context.call_node)
            return nil unless method_definition
            return nil if context.public_only && method_private?(method_definition)
            # Issue #823 — a declaration that states the member's presence and parameters but not its
            # return (`%a{rigor:v1:inferred-return}`, written by `rigor-rbs-inline` on every type slot it
            # DEFAULTED). Declining here is the whole mechanism: this tier's product IS the return type, so
            # withholding it routes the call down the same tiers an undeclared method takes and the body
            # gets typed. Everything the declaration DOES say survives, because the rules that read it —
            # `call.undefined-method`, `call.wrong-arity`, argument-type checking — look the method up in
            # the environment themselves rather than reading this tier's answer.
            return nil if RbsExtended.inferred_return?(method_definition)
            return SPACESHIP_ENVELOPE if inherited_identity_spaceship?(method_definition, class_name, kind, method_name)

            type_vars = ReceiverProjection.build_type_vars(environment, class_name, receiver_args)
            # Slice 4b-3 (ADR-7 § "Slice 4-A/4-B") — the return-type override, read through the merger.
            override = merged_return_type(method_definition, environment: environment)
            return override if override

            resolved = Resolved.for_return(method_definition, descriptor, receiver, type_vars, context, args,
                                           self_type_override)
            translate_return_type(resolved, args, context.block_type)
          rescue StandardError
            # Defensive: if RBS' definition builder raises on a broken hierarchy (e.g., partially loaded
            # user signatures), the dispatcher MUST stay fail-soft.
            nil
          end

          # The `self` a call on a sequence's element keeps: the sequence (#1794), unless the caller already set one.
          # A method rather than a two-value return, which would allocate an Array on every dispatch.
          def sequence_self(element, receiver, self_type_override)
            element ? (self_type_override || receiver) : self_type_override
          end

          # ADR-130 WD3 — a call on a `Rigor::Plugin` interface value (`Dynamic[Interface]`). A member the interface
          # does not declare declines, so the call falls through the later tiers as one on `Dynamic[top]` does:
          # the value's class is wider than the interface, and reporting such a call is #2686's opt-in rule. A
          # declared member answers through the overloads that take the call's shape ({InterfaceShape}), with
          # `self` the receiver and `instance` untyped. A block-pass that may be nil may run the call block-less, so
          # it answers only when both shapes are taken and their returns agree.
          def dispatch_interface(receiver, descriptor, args, context)
            name, _kind, receiver_args = descriptor
            environment = context.environment
            definition = ReceiverProjection.interface_method(environment, name, context.method_name)
            return nil if definition.nil?

            type_vars = ReceiverProjection.interface_type_vars(environment, name, receiver_args)
            shape = lambda do |shape_block|
              accepted = InterfaceShape.accepting(definition, args, block: !shape_block.nil?,
                                                                    call_node: context.call_node)
              accepted && (
                merged_return_type(accepted, environment: environment) ||
                translate_return_type(
                  Resolved.for_return(accepted, descriptor, receiver, type_vars, context, args, receiver), args,
                  shape_block
                )
              )
            end
            block_type = context.block_type
            return shape.call(block_type) unless InterfaceShape.nilable_block_pass?(context.call_node, context.scope)

            block_less = shape.call(nil)
            block_less if block_less && block_less == shape.call(block_type || Type::Combinator.untyped)
          end

          # Issue #661 — `Kernel#<=>: (untyped other) -> 0?` is the IDENTITY comparison: `0` when the two
          # are the same object, `nil` otherwise, and correct as written for a bare `Object`. Reached by
          # inheritance it stops being a statement about the call. `1.day <=> 2.days` typed as `0?`, and a
          # `Money` whose signature says `include Comparable` — whose whole contract is that the includer
          # defines `<=>` — typed the same, because neither declares `<=>` of its own and every class
          # inherits Kernel's.
          #
          # `0?` is a VALUE claim, so the cost is not confined to the expression: narrowing
          # `n = a <=> b; n.negative? if n` reads the truthy arm as the literal `0`, folds `0.negative?`
          # to false, and answers `bot` for a branch the runtime takes on every ordered pair. That is one
          # `clause.unreachable` away from a false positive on correct code.
          #
          # Widened rather than declined: `Integer?` is the envelope Ruby's own `<=>` convention states and
          # the one upstream rbs writes wherever a class DOES declare the operator (`Array`, `Module`,
          # `Complex`). It is a supertype of `0?`, so this only ever removes a conclusion — and it removes
          # exactly the conclusions that rested on the receiver not overriding an operator its signature
          # was never required to mention (ADR-5: a partially-declared class is not a closed world).
          #
          # Bounded to the three classes that OWN the identity comparison, where the claim is the truth
          # about the receiver rather than an artifact of inheritance, and to `<=>` alone — the general
          # question of what an inherited Object/Kernel signature may assert about a subclass is much
          # larger, and `to_s` / `hash` / `inspect` do not carry a value-precise return to lose.
          SPACESHIP_IDENTITY_OWNERS = %w[Kernel Object BasicObject].to_set.freeze
          private_constant :SPACESHIP_IDENTITY_OWNERS

          SPACESHIP_ENVELOPE = Type::Combinator.union(
            Type::Combinator.nominal_of("Integer"),
            Type::Combinator.constant_of(nil)
          ).freeze
          private_constant :SPACESHIP_ENVELOPE

          def inherited_identity_spaceship?(method_definition, class_name, kind, method_name)
            return false unless method_name == :<=>
            return false unless kind == :instance
            return false if SPACESHIP_IDENTITY_OWNERS.include?(class_name.to_s.delete_prefix("::"))
            return false unless method_definition.respond_to?(:defined_in)

            SPACESHIP_IDENTITY_OWNERS.include?(method_definition.defined_in.to_s.delete_prefix("::"))
          end

          # True when the RBS method definition is `private`. A call with an explicit, non-`self` receiver
          # cannot reach a private method (Ruby raises `NoMethodError`), so the explicit-receiver
          # user-class fallback uses this to reject private signatures rather than return a wrong type.
          def method_private?(method_definition)
            method_definition.respond_to?(:accessibility) &&
              method_definition.accessibility == :private
          end

          # The return of the call `resolved` reads with `args` and the call's block. The return-type override
          # (ADR-7 § "Slice 4-A/4-B") is read by the caller before it builds `resolved`, so an override allocates none.
          def translate_return_type(resolved, args, block_type)
            call_site = [resolved.class_name, resolved.method_name, resolved.kind]
            if resolved.keywords_last && args.last.is_a?(Type::HashShape)
              distributed = distributed_keyword_return(resolved, args, block_type, call_site)
              return distributed unless distributed.equal?(NOT_DISTRIBUTED)
            end

            candidates = OverloadSelector.select_candidates(
              resolved.definition,
              arg_types: args,
              keywords_last: resolved.keywords_last, splats: resolved.splats,
              self_type: resolved.selector_self,
              instance_type: resolved.instance_type, type_vars: resolved.type_vars,
              block_required: !block_type.nil?,
              environment: resolved.environment
            )
            return unselected_return(resolved, args, block_type, call_site) if candidates.empty?

            selected_return(candidates, resolved, args, block_type, call_site)
          end

          # Issue #2429 — a block call no overload matches, whose block overloads the arity fallback cannot decide
          # between, selects nothing. An argument union may still select per value (#2379): `S.h(flag ? "s" : 1) { }`
          # takes the `String` arm for `"s"` and the `Integer` arm for `1`. Otherwise the tier declines (nil), so a
          # later tier, such as the project's own definition of the method, answers.
          def unselected_return(resolved, args, block_type, call_site)
            return nil if resolved.keywords_last

            distributed = distributed_argument_return(resolved, nil, args, block_type, call_site)
            distributed.equal?(NOT_DISTRIBUTED) ? nil : distributed
          end

          # The return of the overloads the call selected: per argument value where a union or supertype argument
          # selects more than `candidates` ({#distributed_argument_return}), else their join.
          def selected_return(candidates, resolved, args, block_type, call_site)
            if candidates.size == 1 && !resolved.keywords_last
              distributed = distributed_argument_return(resolved, candidates.first, args, block_type, call_site)
              return distributed unless distributed.equal?(NOT_DISTRIBUTED)
            end

            record_dispatch_provenance(resolved, candidates.first, call_site)
            join_candidate_returns(candidates, resolved, args, block_type, call_site)
          end

          # Issue #1746 — a keyword hash holding a union value (`headers: flag` with `flag : bool`) selects per member
          # at runtime, so the return reads one overload per {KeywordArguments.distributions} list and joins their
          # returns, as the block probe does for its parameters (#1737). Selecting once for the whole value took one
          # member's overload (`Symbol` for `(headers: true) -> Symbol | (?headers: false) -> Integer`). Each list
          # counts only a genuine match: a member no overload takes, or more lists than the limit, answers
          # `Dynamic[top]` rather than lend the first-overload fallback to the join. A precise union value joins the
          # returns as a union; a `Dynamic` value keeps the answer `Dynamic`, as the #521 join does, since the split
          # dropped the value's `nil` and the untyped input behind it. A keyword hash with no union value answers
          # {NOT_DISTRIBUTED}, and the call selects as before; so does one whose values do not split (#1779) and that no
          # overload genuinely takes.
          NOT_DISTRIBUTED = Object.new.freeze
          private_constant :NOT_DISTRIBUTED

          def distributed_keyword_return(resolved, args, block_type, call_site)
            # One overload is the only one any member can select, and a wide union value (`receiver_type: Type::t`)
            # spelled out member by member would only pass the distribution limit.
            method_types = resolved.definition.method_types
            return NOT_DISTRIBUTED if method_types.size < 2
            # A keyword hash no overload takes as keywords is a positional `Hash` throughout (#1737).
            return NOT_DISTRIBUTED unless KeywordArguments.any_declares?(method_types)

            keywords = args.last
            return NOT_DISTRIBUTED if keywords.pairs.none? { |_name, value| KeywordArguments.union_members(value) }

            per_list = distributed_keyword_matches(resolved, args, !block_type.nil?)
            return NOT_DISTRIBUTED if per_list.equal?(NOT_DISTRIBUTED)
            return Type::Combinator.untyped if per_list.nil?

            overloads = per_list.flat_map(&:last).uniq
            record_dispatch_provenance(resolved, overloads.first, call_site) if overloads.size == 1
            returns = per_list.map do |arg_types, matches|
              join_candidate_returns(matches, resolved, arg_types, block_type, call_site)
            end
            join_distributed_returns(returns, keywords)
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
          # overlaps ({OverloadSelector.contested_matches}). The returns join as a plain union, and a return that does
          # not translate declines the call (nil), as the #521 join does. Union arguments that combine past the list
          # limit answer `Dynamic[top]`: neither the first overload nor any narrower reading is sound there. When
          # every list selects `chosen` alone the call answers {NOT_DISTRIBUTED} and reads as before, so a precise
          # argument keeps its answer; so does a call holding an imprecise argument (the #521 join owns it) or a splat.
          def distributed_argument_return(resolved, chosen, args, block_type, call_site)
            return NOT_DISTRIBUTED unless distributable_arguments?(resolved, args)

            lists = ArgumentDistribution.lists(args)
            return Type::Combinator.untyped if lists.equal?(ArgumentDistribution::OVER_LIMIT)

            per_list = argument_distribution_matches(resolved, chosen, args, lists, !block_type.nil?)
            return NOT_DISTRIBUTED if per_list.nil?

            overloads = per_list.flat_map(&:last).uniq
            record_dispatch_provenance(resolved, overloads.first, call_site) if overloads.size == 1
            returns = per_list.flat_map do |arg_types, matches|
              matches.map do |method_type|
                join_candidate_returns([method_type], resolved, arg_types, block_type, call_site)
              end
            end
            returns.any?(&:nil?) ? nil : Type::Combinator.union(*returns.uniq)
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
              full_type_vars = TypeVarBinding.compose_type_vars(method_type, resolved.type_vars, args, positional,
                                                                block_type, resolved.scope, resolved.call_node,
                                                                call_site)
              returned = RbsTypeTranslator.translate(
                method_type.type.return_type,
                self_type: resolved.self_type,
                instance_type: resolved.instance_type,
                type_vars: full_type_vars,
                alias_expander: resolved.environment.rbs_loader
              )
              next returned unless EnumerableSum.combining_overload?(resolved.definition, method_type, call_site)

              EnumerableSum.class_level_sum(returned, method_type, positional)
            end
            return returns.first if returns.size == 1
            return nil if returns.any?(&:nil?)

            distinct = returns.uniq
            return distinct.first if distinct.size == 1

            Type::Combinator.dynamic(Type::Combinator.union(*distinct))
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

          # ADR-7 § "Slice 4-A/4-B" — folds the `RBS::Extended` `return:` directive (and any other
          # `return_type`-bearing contribution future slices add at this call site) through the merger
          # before consuming. Returns the merged return type or nil when no contribution overrides the
          # RBS-declared return.
          def merged_return_type(method_definition, environment: nil)
            contribution = RbsExtended.read_flow_contribution(method_definition, environment: environment)
            return nil if contribution.nil?

            Rigor::FlowContribution::Merger.merge([contribution]).return_type
          end

          # ----- block parameter probe (Phase C sub-phase 1) -----

          # `signature` answers the whole {BlockSignature} instead of the positional list (issue #3265); a probe with
          # no information answers `[]` either way. As on the return path, `context` supplies the method name,
          # environment, scope and call node, and the receiver and argument list are passed on their own.
          def probe_block_param_types(context, signature)
            args = context.args || []
            receiver = context.receiver
            case receiver
            when Type::Union
              probe_block_param_types_union(receiver, args, context, signature)
            else
              probe_block_param_types_one(receiver, args, context, signature)
            end
          end

          # For a union receiver we keep the conservative answer: only return block param types when every
          # member resolves the same arity and types (otherwise the call sites would have to thread
          # per-member binders, which the slice does not support yet). Mismatches degrade to the empty
          # array so the binder defaults all params to Dynamic[Top].
          def probe_block_param_types_union(receiver, args, context, signature)
            results = receiver.members.map do |member|
              probe_block_param_types_one(member, args, context, signature)
            end
            return [] if results.empty?
            return [] unless results.all? { |r| VaryingBlockSupply.agree?(r, results.first) }

            results.first
          end

          def probe_block_param_types_one(receiver, args, context, signature)
            method_name = context.method_name
            environment = context.environment
            receiver = ArithmeticSequenceElements.element_receiver(receiver, method_name, environment, block: true) ||
                       receiver
            descriptor = ReceiverProjection.receiver_descriptor(receiver)
            return [] unless descriptor

            class_name, kind, receiver_args = descriptor
            method_definition = probe_definition(environment, class_name, kind, method_name, args, context)
            return [] unless method_definition

            type_vars =
              if kind == :interface
                ReceiverProjection.interface_type_vars(environment, class_name, receiver_args)
              else
                ReceiverProjection.build_type_vars(environment, class_name, receiver_args)
              end
            resolved = Resolved.for_block(method_definition, descriptor, receiver, type_vars, context, args)
            params = extract_block_param_types(resolved, args, signature)
            return params if signature

            ClassKeyedBlockParams.rebind(method_definition, method_name, args, params)
          rescue StandardError
            []
          end

          # The declaration the block-parameter probe reads. On an interface value a block literal binds its parameters
          # through the overloads that take the call's shape, as the call's return does (ADR-130 WD3,
          # {#dispatch_interface}). The lookup is not given the call node, as the return path's is (Q5).
          def probe_definition(environment, class_name, kind, method_name, args, context)
            unless kind == :interface
              return MethodLookup.lookup_method(environment, class_name, kind, method_name, context.scope)
            end

            declared = ReceiverProjection.interface_method(environment, class_name, method_name)
            declared && InterfaceShape.accepting(declared, args, block: true, call_node: context.call_node)
          end

          def extract_block_param_types(resolved, args, signature)
            return agreed_keyword_block_params(resolved, args, signature) if resolved.keywords_last

            # A splat (#1801) leaves the positional count open, so every overload some count reaches must agree.
            if resolved.splats || FacetDistribution.faceted?(args)
              return agreed_block_params(facet_matches(resolved, args, true), resolved, signature)
            end

            method_type = OverloadSelector.select(
              resolved.definition,
              arg_types: args,
              # Overload selection reads a `Dynamic` self's static facet, mirroring the return path;
              # the substitution verdict here is built from the receiver's type arguments alone.
              self_type: resolved.selector_self,
              instance_type: resolved.instance_type,
              type_vars: resolved.type_vars,
              block_required: true,
              environment: resolved.environment,
              # A call no overload matches binds no block parameter from the return path's block fallback (#2429).
              block_fallback: false
            )
            return [] unless method_type

            type_vars = TypeVarBinding.compose_singleton_arg_type_vars(
              method_type, resolved.type_vars, args, resolved.environment,
              scope: resolved.scope, call_node: resolved.call_node,
              call_site: [resolved.class_name, resolved.method_name, resolved.kind]
            )
            block_params_of(method_type, resolved, type_vars, signature) || []
          end

          # The block parameters every overload in `matches` declares alike, or no information (`[]`).
          def agreed_block_params(matches, resolved, signature)
            answers = matches.uniq.map do |method_type|
              block_params_of(method_type, resolved, resolved.type_vars, signature)
            end
            first = answers.first
            first && answers.all? { |answer| VaryingBlockSupply.agree?(answer, first) } ? first : []
          end

          def block_params_of(method_type, resolved, type_vars, signature)
            block = method_type.respond_to?(:block) ? method_type.block : nil
            return nil unless block

            translate = signature ? :translate_block_signature : :translate_block_positional_params
            send(
              translate,
              block,
              self_type: resolved.self_type,
              instance_type: resolved.instance_type,
              type_vars: type_vars,
              alias_expander: resolved.environment.rbs_loader
            )
          end

          # {KeywordArguments.distributions} for the call's keyword hash. An overload that declares no keywords may read
          # the hash as a positional `Hash`, and then every union value splits: with
          # `(a: Integer) -> Integer | (Hash[Symbol, String]) -> String`, `a: Integer | String`'s `String` member takes
          # the second overload and its `Integer` member the first. A parameter that cannot take a `Hash` (`(String)`)
          # leaves the split to the keyword declarations.
          # A splat argument (`resolved.splats`) hides how many positional arguments precede the hash.
          def keyword_distributions(resolved, args)
            hash = Type::Combinator.nominal_of("Hash")
            count = resolved.splats ? nil : args.size
            selector_self = resolved.selector_self
            KeywordArguments.distributions(args, true, resolved.definition.method_types, count) do |param|
              param_type = RbsTypeTranslator.translate(
                param.type, self_type: selector_self, instance_type: resolved.instance_type,
                            type_vars: resolved.type_vars, alias_expander: resolved.environment.rbs_loader
              )
              !param_type.accepts(hash, mode: :gradual).no?
            end
          end

          def agreed_keyword_block_params(resolved, args, signature)
            distributions = keyword_distributions(resolved, args)
            return [] if distributions.nil?

            candidates = []
            distributions.each do |arg_types|
              # Genuine matches only (`member` true): a member no overload takes must not lend the first-overload
              # fallback to the agreement, which bound `headers: (true | nil)`'s block to the `true` arm.
              matches = keyword_matches(resolved, arg_types, true)
              return [] if matches.empty?

              candidates.concat(matches)
            end
            agreed_block_params(candidates, resolved, signature)
          end

          # One distribution's genuine matches. A faceted positional argument (a `Dynamic` with sealed facet members) is
          # read member-wise as `OverloadSelector.select_candidates` reads it, but every list answers only a genuine
          # match: the first-overload fallback must not count toward the block probe's agreement or the return path's
          # join.
          def keyword_matches(resolved, arg_types, block_required)
            unless FacetDistribution.faceted?(arg_types)
              return OverloadSelector.select_declared(
                resolved.definition, arg_types, resolved.selector_self, resolved.instance_type, resolved.type_vars,
                block_required, resolved.environment, true, true, resolved.splats, false
              )
            end

            facet_matches(resolved, arg_types, block_required)
          end

          # Issue #1750 — the overloads a faceted argument list may reach, read member-wise with genuine matches only.
          # Where `FacetDistribution.select` falls back to the arguments as given (overloads not provable, more lists
          # than its cap, or a member no overload takes), the bare `Dynamic` gradually matches every arm and the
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

          # `RBS::Types::Block#type` is normally an `RBS::Types::Function` carrying the block's parameter
          # list; some signatures use `RBS::Types::UntypedFunction` (a `(?)` block) which exposes no
          # parameter types -- we treat it as "no information" and return an empty array so the binder
          # defaults every slot.
          #
          # The answer is the `required + optional` list. A block type with an optional, rest or trailing
          # positional is yielded a varying number of values, which that list's size does not state, so it answers
          # a {VaryingBlockSupply} carrying the interval (issue #3533).
          def translate_block_positional_params(block, self_type:, instance_type:, type_vars:, alias_expander: nil)
            fun = block.type
            return [] unless fun.respond_to?(:required_positionals)

            translate = lambda do |param|
              RbsTypeTranslator.translate(param.type, self_type:, instance_type:, type_vars:, alias_expander:)
            end
            types = (fun.required_positionals + fun.optional_positionals).map(&translate)
            mandatory = fun.required_positionals.size + fun.trailing_positionals.size
            return types if types.size == mandatory && fun.rest_positionals.nil?

            most = fun.rest_positionals ? nil : mandatory + fun.optional_positionals.size
            VaryingBlockSupply.new(types, fewest: mandatory, most: most)
          end

          # Issue #3265 — the block's whole positional list, for a caller that binds by how many values the block
          # receives (`for a, *s in e`), which the required-and-optional list above cannot tell.
          def translate_block_signature(block, self_type:, instance_type:, type_vars:, alias_expander: nil)
            fun = block.type
            return [] unless fun.respond_to?(:required_positionals)

            translate = lambda do |param|
              RbsTypeTranslator.translate(param.type, self_type:, instance_type:, type_vars:, alias_expander:)
            end
            BlockSignature.new(
              required: fun.required_positionals.map(&translate),
              optional: fun.optional_positionals.map(&translate),
              rest: fun.rest_positionals && translate.call(fun.rest_positionals),
              trailing: fun.trailing_positionals.map(&translate),
              keywords: !(fun.required_keywords.empty? && fun.optional_keywords.empty? && fun.rest_keywords.nil?)
            )
          end
        end
      end
    end
  end
end
