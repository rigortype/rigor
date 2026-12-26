# frozen_string_literal: true

require_relative "../../reflection"
require_relative "../../type"
require_relative "../../rbs_extended"
require_relative "../range_constant"
require_relative "../rbs_type_translator"
require_relative "../external_ancestor_resolution"
require_relative "../void_origin"
require_relative "../optimistic_origin"
require_relative "../../environment/skeleton_classes"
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
require_relative "rbs_dispatch/reach"
require_relative "rbs_dispatch/return_translation"
require_relative "rbs_dispatch/block_probe"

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
      #   such as `-> Array[T]`), plus a `Range[A]` element (#834), a `singleton(T)` class object (#2828) and a
      #   variable nested in a generic application (`Array[T] arg`, `Hash[K, V] arg`, #1795).
      #   A variable reachable only through an interface (`_Each[T]`), a proc, a rest positional (`*T`), or a
      #   keyword parameter is still unbound and degrades to `Dynamic[Top]`.
      #   A block-return variable that a parameter also names takes the value class the argument and the
      #   block share once the call passes an argument, or stays unbound when they share none (see
      #   {TypeVarBinding.compose_type_vars}).
      #
      # See docs/adr/4-type-inference-engine.md for the broader plan.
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

          BlockProbe.probe_block_param_types(context, signature)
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

          override = ReturnTranslation.merged_return_type(method_definition, environment: context.environment,
                                                                             scope: context.scope)
          return override if override

          args = selection_args(context)
          descriptor = [class_name, :singleton, NO_RECEIVER_ARGS]
          resolved = Resolved.for_return(method_definition, descriptor, context.receiver, NO_RECEIVER_TYPE_VARS,
                                         context, args, nil)
          ReturnTranslation.translate_return_type(resolved, args, context.block_type)
        end

        class << self
          private

          # Issue #1813 — the argument list overload selection reads: the call's own, with each splat of a known
          # tuple spelled out ({SplatArity.tuple_expansion}). An interface member reads the call as given
          # ({InterfaceShape.accepting} reads its shape off the call node).
          def selection_args(context)
            args = context.args || []
            SplatArity.tuple_expansion(context.call_node, args, context.scope) || args
          end

          # The tier reads `context`'s method name, block, environment, scope, call node and `public_only` as given;
          # the receiver, the argument list and the `self` override are passed on their own, since a union member, a
          # sequence's element and a nil argument list each replace them.
          def dispatch_for(context)
            args = selection_args(context)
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
            return dispatch_interface(receiver, descriptor, context.args || [], context) if kind == :interface

            method_definition = MethodLookup.lookup_method(environment, class_name, kind, method_name, context.scope,
                                                           call_node: context.call_node)
            return nil unless method_definition
            return nil if beyond_call?(method_definition, class_name, context)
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
            override = ReturnTranslation.merged_return_type(method_definition, environment: environment,
                                                                               scope: context.scope)
            return override if override

            resolved = Resolved.for_return(method_definition, descriptor, receiver, type_vars, context, args,
                                           self_type_override)
            ReturnTranslation.translate_return_type(resolved, args, context.block_type)
          rescue StandardError
            # Defensive: if RBS' definition builder raises on a broken hierarchy (e.g., partially loaded
            # user signatures), the dispatcher MUST stay fail-soft.
            nil
          end

          # A private method that does not answer the call: one found for an explicit receiver by `public_only`, or
          # one a skeleton class or its subclass only inherits (#4310 — `Gem::Package.open` found `Kernel#open`).
          def beyond_call?(method_definition, class_name, context)
            (context.public_only && method_private?(method_definition)) ||
              Environment::SkeletonClasses.unreachable_inherited?(method_definition, class_name, context.call_node,
                                                                  context.environment.rbs_loader)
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
                ReturnTranslation.merged_return_type(accepted, environment: environment, scope: context.scope) ||
                ReturnTranslation.translate_return_type(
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
        end
      end
    end
  end
end
