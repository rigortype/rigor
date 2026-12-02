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
      #   {compose_block_type_vars}).
      #
      # See docs/adr/4-type-inference-engine.md for the broader plan.
      # rubocop:disable-next Metrics/ModuleLength
      module RbsDispatch
        module_function

        # Issue #1094 — the methods through which a value can answer Ruby's implicit `to_ary` conversion.
        # Multiple assignment and block auto-splat convert through `rb_check_array_type`, which calls
        # `to_ary` when defined and otherwise asks `respond_to_missing?`, dispatching to `method_missing`
        # when that answers true — so a `Delegator` destructures its target without defining `to_ary`.
        ARRAY_CONVERSION_HOOKS = %i[to_ary method_missing respond_to_missing?].freeze

        # The owners whose declarations of those hooks are the defaults rather than an override:
        # `BasicObject#method_missing` raises and `Kernel#respond_to_missing?` answers false.
        ARRAY_CONVERSION_DEFAULT_OWNERS = %w[::BasicObject ::Object ::Kernel].freeze

        # Core value classes whose instances never convert — the answer with no RBS environment to hand.
        ARRAY_CONVERSION_FREE_CORE_CLASSES = %w[
          Integer Float Symbol String Hash Range Regexp Proc NilClass TrueClass FalseClass
        ].freeze

        # The classes `Array` itself inherits from. A `Nominal[Object]` is routinely an array at runtime, so
        # the RBS walk below, which reads the named class's own ancestry, cannot vouch for them.
        ARRAY_SUPERCLASSES = %w[Object BasicObject].freeze

        # Issue #1094 — whether an instance of `class_name` provably has no implicit array conversion, so
        # `a, b = value` binds `a` to the value and `b` to `nil` rather than splatting it. Shares ADR-43's
        # rationale for when an RBS ancestry is closed: the RBS of a class the environment KNOWS is the method
        # set every other negative rule already trusts (`call.undefined-method` fires on it), while a class the
        # environment does not know — a Ruby-source class, whatever it inherits — is an open hierarchy and
        # declines, exactly as ADR-43 keeps it on the Dynamic fallback. Modules and `Array`'s own superclasses
        # decline because a value of those types is routinely something else. A project `def` of any hook on
        # the class, its source ancestors, or the default owners declines too: the project's source outranks
        # the RBS it did not write. Without a `scope` only the core list answers.
        def array_conversion_free?(class_name, scope)
          name = class_name.to_s.delete_prefix("::")
          return false if project_defines_array_conversion?(name, scope)
          return true if ARRAY_CONVERSION_FREE_CORE_CLASSES.include?(name)
          return false if scope.nil? || ARRAY_SUPERCLASSES.include?(name)

          rbs_ancestry_array_conversion_free?(name, scope.environment)
        end

        # ADR-17's boundary for what the project's source can add to a class: a `def` in the analysed file
        # (`Scope#discovered_method*`, walked through the source ancestry) or in a `pre_eval:` file
        # (`Environment#project_patched_methods`). Both are asked about the class, its RBS ancestors and the
        # default owners, because a hook added to any of them reaches the instance.
        def project_defines_array_conversion?(name, scope)
          return false if scope.nil?

          owners = [name, *MethodLookup.rbs_instance_ancestor_names(name, scope.environment),
                    *ARRAY_CONVERSION_DEFAULT_OWNERS.map { |owner| owner.delete_prefix("::") }].uniq
          patched = scope.environment&.project_patched_methods
          patched = nil if patched && patched.empty?
          ARRAY_CONVERSION_HOOKS.any? do |hook|
            scope.discovered_method_through_ancestors?(name, hook, :instance) ||
              owners.any? do |owner|
                scope.discovered_method?(owner, hook, :instance) ||
                  !patched&.lookup(class_name: owner, method_name: hook, kind: :instance).nil?
              end
          end
        end

        def rbs_ancestry_array_conversion_free?(name, environment)
          return false if environment.nil?
          return false unless Rigor::Reflection.rbs_class_known?(name, environment: environment)
          return false if environment.rbs_module?(name)

          definition = Rigor::Reflection.instance_definition(name, environment: environment)
          return false if definition.nil?

          ARRAY_CONVERSION_HOOKS.none? do |hook|
            method = definition.methods[hook]
            method && !ARRAY_CONVERSION_DEFAULT_OWNERS.include?(method.defined_in.to_s)
          end
        end

        # Shared empty returns for the argument-position type-variable binding (issue #303). The
        # no-candidate answer is by far the common case — every non-generic overload takes it — so it must
        # not allocate.
        EMPTY_TYPE_VARS = {}.freeze
        private_constant :EMPTY_TYPE_VARS
        EMPTY_TYPE_PARAM_NAMES = [].freeze
        private_constant :EMPTY_TYPE_PARAM_NAMES
        NO_BINDING = [nil, nil].freeze
        private_constant :NO_BINDING
        EMPTY_ARGUMENT_NODES = [].freeze
        private_constant :EMPTY_ARGUMENT_NODES

        # The classes {#shared_value_class} admits. Given an argument of the same class, each one's `+`
        # answers that class for every receiver, subclass instances included (`String#+` answers a String;
        # the numeric classes have no instances of a subclass). `class Name < String` is left out, since the
        # `+` it inherits answers a plain String, and so is any class whose `coerce` may make `+` answer a
        # third one.
        CLOSED_VALUE_CLASSES = Set["Integer", "Float", "Rational", "Complex", "String"].freeze
        private_constant :CLOSED_VALUE_CLASSES

        # Both spellings a resolved `RBS::Types::ClassInstance#name` — or a `Nominal#class_name` built
        # from one — may carry for `Range`; core signatures absolutise, but a plugin-contributed one
        # need not.
        RANGE_TYPE_NAMES = ["::Range", "Range"].freeze
        private_constant :RANGE_TYPE_NAMES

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

          dispatch_for(
            receiver: context.receiver,
            method_name: context.method_name,
            args: context.args,
            environment: environment,
            block_type: context.block_type,
            self_type_override: context.self_type_override,
            public_only: context.public_only,
            scope: context.scope,
            call_node: context.call_node
          )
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

          probe_block_param_types(
            receiver: context.receiver,
            method_name: context.method_name,
            args: context.args,
            environment: environment,
            scope: context.scope,
            call_node: context.call_node,
            signature: signature
          )
        end

        # Issue #3265 — a block's declared positional parameters by kind, each translated: the `required`, `optional`
        # and `trailing` lists, the `rest` element type (nil when the block declares no rest), and whether it declares a
        # keyword (`keywords`). {#block_param_types} answers `required + optional` alone, which a block literal binds by
        # position; a `for` index binds the values the block receives as one array, keywords included as a Hash.
        BlockSignature = Data.define(:required, :optional, :rest, :trailing, :keywords) do
          # Whether the block always receives exactly the required positionals.
          def fixed_arity? = optional.empty? && rest.nil? && trailing.empty?
        end

        # The {BlockSignature} the probe {#block_param_types} reads, or nil when it has none.
        def block_signature(context)
          answer = block_param_types(context, signature: true)
          answer.is_a?(BlockSignature) ? answer : nil
        end

        # A class object carries no type arguments, so a singleton declaration binds none from the receiver.
        NO_RECEIVER_TYPE_VARS = {}.freeze
        private_constant :NO_RECEIVER_TYPE_VARS

        # Issue #2884 — the return of a call on `Singleton[class_name]` through `method_definition`, a singleton
        # declaration {DeclaredConstructor} found on `class_name` or an ancestor, so `instance` and `self` read
        # `class_name` whichever class wrote it. Nil when the declaration states no return
        # (`%a{rigor:v1:inferred-return}`).
        def declared_singleton_return(context, method_definition, class_name)
          return nil if RbsExtended.inferred_return?(method_definition)

          translate_return_type(
            method_definition,
            class_name: class_name, kind: :singleton, method_name: context.method_name, args: context.args || [],
            type_vars: NO_RECEIVER_TYPE_VARS, block_type: context.block_type, environment: context.environment,
            scope: context.scope, call_node: context.call_node
          )
        end

        # rubocop:disable-next Metrics/ClassLength
        class << self
          private

          def dispatch_for(receiver:, method_name:, args:, environment:, block_type:, self_type_override: nil, # rubocop:disable Metrics/ParameterLists
                           public_only: false, scope: nil, call_node: nil)
            args ||= []
            case receiver
            when Type::Union
              dispatch_union(receiver, method_name, args, environment, block_type, self_type_override,
                             public_only: public_only, scope: scope, call_node: call_node)
            else
              dispatch_one(receiver, method_name, args, environment, block_type, self_type_override,
                           public_only: public_only, scope: scope, call_node: call_node)
            end
          end

          # Issue #3320 — on a literal key read, each `HashShape` / `Tuple` member is first offered to
          # {ShapeDispatch}, which is what answers that member when it is the lone receiver. Without it every shape
          # member projected to `Hash[K, V]` / `Array[E]` in {#dispatch_one}, so
          # `({ a: 1, b: "s" } | { a: 2, b: :t })[:a]` answered every value of every key. A member the shape tier
          # declines, and every other member, keeps its `dispatch_one` answer, so the result is the lone answers
          # joined and no member is dispatched twice.
          def dispatch_union(receiver, method_name, args, environment, block_type, self_type_override = nil, # rubocop:disable Metrics/ParameterLists
                             public_only: false, scope: nil, call_node: nil)
            shape_read = shape_key_read?(method_name, args)
            results = receiver.members.map do |member|
              (shape_read && shape_member_read(member, method_name, args, block_type)) ||
                dispatch_one(member, method_name, args, environment, block_type, self_type_override,
                             public_only: public_only, scope: scope, call_node: call_node)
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

          def dispatch_one(receiver, method_name, args, environment, block_type, self_type_override = nil, # rubocop:disable Metrics/ParameterLists
                           public_only: false, scope: nil, call_node: nil)
            # Issue #1794 — a sequence's inherited Enumerable surface reads its Rigor-private element argument, with
            # `self` still the sequence.
            element = ArithmeticSequenceElements.element_receiver(receiver, method_name, environment)
            self_type_override = sequence_self(element, receiver, self_type_override)
            receiver = element || receiver
            descriptor = receiver_descriptor(receiver)
            return nil unless descriptor

            class_name, kind, receiver_args = descriptor
            if kind == :interface
              return dispatch_interface(receiver, class_name, receiver_args, method_name, args, environment, block_type,
                                        scope: scope, call_node: call_node)
            end
            method_definition = MethodLookup.lookup_method(environment, class_name, kind, method_name, scope,
                                                           call_node: call_node)
            return nil unless method_definition
            return nil if public_only && method_private?(method_definition)
            # Issue #823 — a declaration that states the member's presence and parameters but not its
            # return (`%a{rigor:v1:inferred-return}`, written by `rigor-rbs-inline` on every type slot it
            # DEFAULTED). Declining here is the whole mechanism: this tier's product IS the return type, so
            # withholding it routes the call down the same tiers an undeclared method takes and the body
            # gets typed. Everything the declaration DOES say survives, because the rules that read it —
            # `call.undefined-method`, `call.wrong-arity`, argument-type checking — look the method up in
            # the environment themselves rather than reading this tier's answer.
            return nil if RbsExtended.inferred_return?(method_definition)
            return SPACESHIP_ENVELOPE if inherited_identity_spaceship?(method_definition, class_name, kind, method_name)

            type_vars = build_type_vars(environment, class_name, receiver_args)
            translate_return_type(
              method_definition,
              class_name: class_name, kind: kind, method_name: method_name, args: args, type_vars: type_vars,
              block_type: block_type, environment: environment,
              self_type_override: self_type_override ||
                                  SelfSubstitute.for(receiver, receiver_args, method_name, args, block_type),
              scope: scope, call_node: call_node
            )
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
          # rubocop:disable-next Metrics/ParameterLists
          def dispatch_interface(receiver, name, receiver_args, method_name, args, environment, block_type, scope:,
                                 call_node:)
            definition = interface_method(environment, name, method_name)
            return nil if definition.nil?

            type_vars = interface_type_vars(environment, name, receiver_args)
            shape = lambda do |shape_block|
              accepted = InterfaceShape.accepting(definition, args, block: !shape_block.nil?, call_node: call_node)
              accepted && translate_return_type(
                accepted, class_name: name, kind: :interface, method_name: method_name, args: args,
                          type_vars: type_vars, block_type: shape_block, environment: environment,
                          self_type_override: receiver, scope: scope, call_node: call_node
              )
            end
            return shape.call(block_type) unless InterfaceShape.nilable_block_pass?(call_node, scope)

            block_less = shape.call(nil)
            block_less if block_less && block_less == shape.call(block_type || Type::Combinator.untyped)
          end

          # The interface's declaration of `method_name`, or nil when it declares none.
          def interface_method(environment, name, method_name)
            environment.rbs_loader.interface_definition(name)&.methods&.[](method_name.to_sym)
          end

          # The interface's own type parameters bound to the value's type arguments, as {#build_type_vars} binds a
          # class's: a parameter left unbound (a defaulted one) reads `Dynamic[top]`.
          def interface_type_vars(environment, name, receiver_args)
            return NO_TYPE_VARS if receiver_args.empty?

            param_names = environment.rbs_loader.interface_definition(name)&.type_params || []
            return NO_TYPE_VARS if param_names.empty? || receiver_args.size > param_names.size

            param_names.first(receiver_args.size).zip(receiver_args).to_h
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

          # Maps a Rigor::Type receiver to a `[class_name, kind, type_args]` triple where `kind` is either
          # `:instance` or `:singleton` and `type_args` carries the receiver's generic instantiation (empty
          # for raw or singleton receivers, since `Singleton[Foo]` carries no generic args today). Returns
          # nil when the receiver does not correspond to a single concrete class.
          #
          # Slice 5 phase 1 projects Tuple/HashShape receivers to their underlying Array/Hash nominal so
          # dispatch reuses the generic-typed pipeline.
          def receiver_descriptor(receiver)
            case receiver
            when Type::Constant
              [receiver.value.class.name, :instance, []]
            when Type::Nominal
              [receiver.class_name, :instance, receiver.type_args]
            when Type::Singleton
              [receiver.class_name, :singleton, []]
            when Type::Tuple
              ["Array", :instance, tuple_type_args(receiver)]
            when Type::HashShape
              ["Hash", :instance, hash_shape_type_args(receiver)]
            when Type::DataInstance, Type::DataClass, Type::StructInstance, Type::StructClass
              member_carrier_descriptor(receiver)
            when Type::BoundMethod
              # `BoundMethod` is a precision-bearing alias for `Nominal[Method]`: it carries the
              # `(receiver, method_name)` binding that `MethodFolding.try_backward` consumes at
              # `.call` / `.()` / `[]`, but every other call site (`.owner` / `.name` / `.arity` / …) must
              # still resolve through Method's RBS contract. Routing here keeps reflective Method methods
              # working without forcing the carrier to collapse to a plain Nominal at construction.
              ["Method", :instance, []]
            when Type::Refined, Type::Difference
              # #533 — a refinement (`Refined`) or subtraction (`Difference` — `non-empty-string` is
              # `String − ""`) is a precision layer over its base; RBS method lookup erases to the base
              # carrier (`RUBY_VERSION != "1.0"` resolves through `String#!=` instead of declining the
              # whole dispatch to Dynamic). The refinement-aware promotions (`String#upcase` →
              # `uppercase-string`, …) run in their own catalog tier ABOVE this one, so they still win.
              receiver_descriptor(receiver.base)
            when Type::FloatRange
              # ADR-109 WD4 — a bounded Float is a Float for every method the fold tiers do not own.
              ["Float", :instance, []]
            when Type::IntegerRange
              # #842 — a bounded Integer is an Integer for every method the fold tiers
              # (ConstantFolding, ShapeDispatch#dispatch_integer_range) do not own.
              ["Integer", :instance, []]
            when Type::Dynamic
              facet_descriptor(receiver.static_facet)
            end
          end

          # A `Dynamic`'s facet names what the facet names, and a `Rigor::Plugin` interface facet names the interface
          # (ADR-130 WD3), unless dispatch is switched off, where it names nothing, as `top` does.
          def facet_descriptor(facet)
            return receiver_descriptor(facet) unless facet.is_a?(Type::Interface)

            [facet.name, :interface, facet.type_args] if interface_dispatch?
          end

          # ADR-48 — project a `Data`/`Struct` member carrier to its tagging class (or the `Data`/`Struct`
          # supertype) so non-member calls (`inspect`, `==`, `frozen?`, ...) resolve through RBS rather
          # than mis-firing undefined-method. Precise member reads were already folded by DataFolding /
          # StructFolding above this tier.
          def member_carrier_descriptor(receiver)
            case receiver
            when Type::DataInstance then [receiver.class_name || "Data", :instance, []]
            when Type::DataClass then [receiver.class_name || "Data", :singleton, []]
            when Type::StructInstance then [receiver.class_name || "Struct", :instance, []]
            when Type::StructClass then [receiver.class_name || "Struct", :singleton, []]
            end
          end

          def tuple_type_args(tuple)
            return [] if tuple.elements.empty?

            [Type::Combinator.union(*tuple.elements)]
          end

          # An open shape's unseen keys may hold any value (rbs-erasure.md § *Open shapes with extra-value
          # bounds*), so its projection carries a `Dynamic[top]` arm on both sides. Without it every read the
          # shape tier does not answer — a non-literal key, a `Union` member it defers on — took the known values
          # for a key outside them: `h = { a: 1 }; h.default = 0 if flag; h[:b] == 1` folded always-truthy.
          def hash_shape_type_args(shape)
            return [] if shape.pairs.empty?

            key_types = shape.pairs.keys.map { |k| Type::Combinator.constant_of(k) }
            value_types = shape.pairs.values
            if shape.open?
              key_types += [Type::Combinator.untyped]
              value_types += [Type::Combinator.untyped]
            end
            [
              Type::Combinator.union(*key_types),
              Type::Combinator.union(*value_types)
            ]
          end

          # True when the RBS method definition is `private`. A call with an explicit, non-`self` receiver
          # cannot reach a private method (Ruby raises `NoMethodError`), so the explicit-receiver
          # user-class fallback uses this to reject private signatures rather than return a wrong type.
          def method_private?(method_definition)
            method_definition.respond_to?(:accessibility) &&
              method_definition.accessibility == :private
          end

          # Slice 4 phase 2d substitution map. Zips the class's declared type-parameter names against the
          # receiver's `type_args`. Returns an empty hash when either side is empty or when the receiver
          # carries MORE arguments than the class declares -- in every such case free variables in the
          # method's return type degrade to `Dynamic[Top]` per the translator's contract.
          #
          # Issue #1121 -- FEWER arguments than parameters is not a disagreement, it is the partial
          # application RBS itself licenses for a class whose trailing parameters declare a default:
          # `Enumerator::Lazy[out E, out R = void]` is spelled `Enumerator::Lazy[Elem]` by the very
          # signature that hands one back (`Enumerable#lazy: () -> Enumerator::Lazy[Elem]`). Withholding
          # the whole map there dropped the element binding on every lazy-enumerator receiver, so the
          # block parameter of `lazy.map { |x| … }` was `Dynamic[top]` and the chain could not recover the
          # element type. The supplied prefix MUST bind in declaration order and the omitted trailing names
          # stay unbound (`Dynamic[top]`), exactly as any other free variable does.
          def build_type_vars(environment, class_name, receiver_args)
            return NO_TYPE_VARS if receiver_args.empty?

            param_names = Rigor::Reflection.class_type_param_names(class_name, environment: environment)
            return NO_TYPE_VARS if param_names.empty?
            return NO_TYPE_VARS if receiver_args.size > param_names.size

            param_names.first(receiver_args.size).zip(receiver_args).to_h
          end

          # The shared empty substitution map: most receivers carry no type arguments, and the translator
          # only ever reads the map (#775).
          NO_TYPE_VARS = {}.freeze
          private_constant :NO_TYPE_VARS

          # rubocop:disable Metrics/ParameterLists
          def translate_return_type(method_definition, class_name:, kind:, args:, type_vars:, block_type:,
                                    method_name: nil, environment: nil, self_type_override: nil,
                                    scope: nil, call_node: nil)
            # rubocop:enable Metrics/ParameterLists
            # Slice 4b-3 (ADR-7 § "Slice 4-A/4-B") — read the return-type override through the merger so
            # future plugin / `:rbs_extended` bundles that also assert a `return_type` slot at this call
            # site compose with the RBS::Extended directive instead of silently racing it.
            override = merged_return_type(method_definition, environment: environment)
            return override if override

            instance_type = Type::Combinator.nominal_of(class_name)
            # `self_type_override` lets the user-class fallback path preserve the ORIGINAL receiver as the
            # substitute for `Bases::Self` — so `Kernel#dup: () -> self` resolved through the Object
            # fallback returns the caller's type, not Object. `dispatch_one` also routes the receiver's
            # type-argument-bearing projection through it ({SelfSubstitute}, #1092).
            self_type = self_type_override ||
                        (kind == :singleton ? Type::Combinator.singleton_of(class_name) : instance_type)

            keywords_last = ArgumentNodes.keyword_hash_last?(call_node, args)
            call_site = [class_name, method_name, kind]
            if keywords_last && args.last.is_a?(Type::HashShape)
              distributed = distributed_keyword_return(method_definition, self_type, instance_type, type_vars, args,
                                                       block_type, scope, call_node, call_site, environment)
              return distributed unless distributed.equal?(NOT_DISTRIBUTED)
            end

            candidates = OverloadSelector.select_candidates(
              method_definition,
              arg_types: args,
              keywords_last: keywords_last, splats: splat_indices(call_node, args),
              # A `Dynamic` self (#1092) is a return-side answer; overload selection and ReceiverAffinity
              # read the static facet, as they did before the substitute carried the wrapping.
              self_type: self_type.is_a?(Type::Dynamic) ? self_type.static_facet : self_type,
              instance_type: instance_type, type_vars: type_vars,
              block_required: !block_type.nil?,
              environment: environment
            )
            if candidates.empty?
              return unselected_return(method_definition, self_type, instance_type, type_vars, args, block_type,
                                       scope, call_node, call_site, environment, keywords_last)
            end

            selected_return(candidates, method_definition, self_type, instance_type, type_vars, args, block_type, scope,
                            call_node, call_site, environment, keywords_last)
          end

          # Issue #2429 — a block call no overload matches, whose block overloads the arity fallback cannot decide
          # between, selects nothing. An argument union may still select per value (#2379): `S.h(flag ? "s" : 1) { }`
          # takes the `String` arm for `"s"` and the `Integer` arm for `1`. Otherwise the tier declines (nil), so a
          # later tier, such as the project's own definition of the method, answers.
          # rubocop:disable Metrics/ParameterLists
          def unselected_return(method_definition, self_type, instance_type, type_vars, args, block_type, scope,
                                call_node, call_site, environment, keywords_last)
            # rubocop:enable Metrics/ParameterLists
            return nil if keywords_last

            distributed = distributed_argument_return(method_definition, nil, self_type, instance_type, type_vars, args,
                                                      block_type, scope, call_node, call_site, environment)
            distributed.equal?(NOT_DISTRIBUTED) ? nil : distributed
          end

          # The return of the overloads the call selected: per argument value where a union or supertype argument
          # selects more than `candidates` ({#distributed_argument_return}), else their join.
          # rubocop:disable Metrics/ParameterLists
          def selected_return(candidates, method_definition, self_type, instance_type, type_vars, args, block_type,
                              scope, call_node, call_site, environment, keywords_last)
            # rubocop:enable Metrics/ParameterLists
            if candidates.size == 1 && !keywords_last
              distributed = distributed_argument_return(method_definition, candidates.first, self_type, instance_type,
                                                        type_vars, args, block_type, scope, call_node, call_site,
                                                        environment)
              return distributed unless distributed.equal?(NOT_DISTRIBUTED)
            end

            record_dispatch_provenance(method_definition, candidates.first, scope, call_node, call_site)
            join_candidate_returns(
              candidates,
              method_definition: method_definition,
              self_type: self_type, instance_type: instance_type, type_vars: type_vars,
              args: args, block_type: block_type, scope: scope, call_node: call_node, call_site: call_site,
              alias_expander: environment.rbs_loader, keywords_last: keywords_last
            )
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

          # rubocop:disable Metrics/ParameterLists
          def distributed_keyword_return(method_definition, self_type, instance_type, type_vars, args, block_type,
                                         scope, call_node, call_site, environment)
            # rubocop:enable Metrics/ParameterLists
            # One overload is the only one any member can select, and a wide union value (`receiver_type: Type::t`)
            # spelled out member by member would only pass the distribution limit.
            method_types = method_definition.method_types
            return NOT_DISTRIBUTED if method_types.size < 2
            # A keyword hash no overload takes as keywords is a positional `Hash` throughout (#1737).
            return NOT_DISTRIBUTED unless KeywordArguments.any_declares?(method_types)

            keywords = args.last
            return NOT_DISTRIBUTED if keywords.pairs.none? { |_name, value| KeywordArguments.union_members(value) }

            selector_self = self_type.is_a?(Type::Dynamic) ? self_type.static_facet : self_type
            per_list = distributed_keyword_matches(method_definition, args, selector_self, instance_type, type_vars,
                                                   !block_type.nil?, environment, splat_indices(call_node, args))
            return NOT_DISTRIBUTED if per_list.equal?(NOT_DISTRIBUTED)
            return Type::Combinator.untyped if per_list.nil?

            overloads = per_list.flat_map(&:last).uniq
            if overloads.size == 1
              record_dispatch_provenance(method_definition, overloads.first, scope, call_node, call_site)
            end
            returns = per_list.map do |arg_types, matches|
              join_candidate_returns(
                matches,
                method_definition: method_definition,
                self_type: self_type, instance_type: instance_type, type_vars: type_vars,
                args: arg_types, block_type: block_type, scope: scope, call_node: call_node, call_site: call_site,
                alias_expander: environment.rbs_loader, keywords_last: true
              )
            end
            join_distributed_returns(returns, keywords)
          end

          # Each distribution list with its genuine matches, or nil past the distribution limit or when a list has
          # none. When no value split (no union value's key discriminates between the overloads, #1779), the one list
          # is the call as given, and one with no genuine match answers {NOT_DISTRIBUTED}: the call then selects as it
          # did before #1746, first-overload fallback included (`1.step(10, by: (c ? 1 : 2.0))` is
          # `Enumerator::ArithmeticSequence` through the incomplete stdlib RBS).
          # rubocop:disable Metrics/ParameterLists
          def distributed_keyword_matches(method_definition, args, selector_self, instance_type, type_vars,
                                          block_required, environment, splats)
            # rubocop:enable Metrics/ParameterLists
            distributions = keyword_distributions(method_definition, args, selector_self, instance_type, type_vars,
                                                  environment, splats)
            return nil if distributions.nil?

            distributions.map do |arg_types|
              matches = keyword_matches(method_definition, arg_types, selector_self, instance_type, type_vars,
                                        block_required, environment, splats)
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
          # rubocop:disable Metrics/ParameterLists
          def distributed_argument_return(method_definition, chosen, self_type, instance_type, type_vars, args,
                                          block_type, scope, call_node, call_site, environment)
            # rubocop:enable Metrics/ParameterLists
            return NOT_DISTRIBUTED unless distributable_arguments?(method_definition, args, call_node)

            selector = { self_type: self_type.is_a?(Type::Dynamic) ? self_type.static_facet : self_type,
                         instance_type: instance_type, type_vars: type_vars, block_required: !block_type.nil?,
                         environment: environment }
            lists = ArgumentDistribution.lists(args)
            return Type::Combinator.untyped if lists.equal?(ArgumentDistribution::OVER_LIMIT)

            per_list = argument_distribution_matches(method_definition, chosen, args, lists, selector)
            return NOT_DISTRIBUTED if per_list.nil?

            overloads = per_list.flat_map(&:last).uniq
            if overloads.size == 1
              record_dispatch_provenance(method_definition, overloads.first, scope, call_node, call_site)
            end
            returns = per_list.flat_map do |arg_types, matches|
              matches.map do |method_type|
                join_candidate_returns(
                  [method_type],
                  method_definition: method_definition,
                  self_type: self_type, instance_type: instance_type, type_vars: type_vars,
                  args: arg_types, block_type: block_type, scope: scope, call_node: call_node, call_site: call_site,
                  alias_expander: environment.rbs_loader
                )
              end
            end
            returns.any?(&:nil?) ? nil : Type::Combinator.union(*returns.uniq)
          end

          # Each argument list (`lists`, from {ArgumentDistribution.lists}, or the call's own) with the overloads it
          # selects, or nil when every list selects `chosen` alone. `selector` holds {OverloadSelector}'s keyword
          # inputs.
          def argument_distribution_matches(method_definition, chosen, args, lists, selector)
            return nil if lists.nil? && args.none?(Type::Nominal)

            per_list = (lists || [args]).map do |arg_types|
              picked = chosen if arg_types.equal?(args)
              picked ||= OverloadSelector.select(method_definition, arg_types:, **selector)
              # #2429's block fallback may answer no overload; the call then reads as it did undistributed.
              return nil unless picked

              contested = OverloadSelector.contested_matches(method_definition, picked, arg_types:, **selector)
              [arg_types, contested || [picked]]
            end
            per_list unless per_list.all? { |_, matches| matches.size == 1 && matches.first.equal?(chosen) }
          end

          # Only a call with overloads to choose between and precise arguments it spells out one by one may select
          # differently per argument value: an imprecise argument is the #521 join's, a splat hides the positions.
          def distributable_arguments?(method_definition, args, call_node)
            method_definition.method_types.size > 1 && !args.empty? &&
              !ImpreciseArgument.any_in?(args, false) && !splat_indices(call_node, args)
          end

          def join_distributed_returns(returns, keywords)
            return nil if returns.any?(&:nil?)

            joined = Type::Combinator.union(*returns.uniq)
            dynamic_value = keywords.pairs.any? { |_name, value| value.is_a?(Type::Dynamic) }
            dynamic_value && !joined.is_a?(Type::Dynamic) ? Type::Combinator.dynamic(joined) : joined
          end

          # Issue #1801 — the indices of `args` the call passes as splat arguments (`f(*xs, k: 1)`), whose positional
          # count is not known statically, or nil without one. As for {ArgumentNodes.keyword_hash_last?}, only a call
          # whose node's arguments are exactly `args` answers.
          def splat_indices(call_node, args)
            return nil if args.empty? || !call_node.respond_to?(:arguments)

            arguments = call_node.arguments&.arguments
            return nil if arguments.nil? || arguments.size != args.size || arguments.none?(Prism::SplatNode)

            arguments.each_index.select { |index| arguments[index].is_a?(Prism::SplatNode) }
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
          def record_dispatch_provenance(method_definition, method_type, scope, call_node, call_site)
            record_void_recovery(method_type, scope, call_node, call_site)
            record_optimistic_nil_free(method_definition, method_type, scope, call_node)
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
          # rubocop:disable-next Metrics/ParameterLists
          # rubocop:disable Metrics/ParameterLists
          def join_candidate_returns(candidates, method_definition:, self_type:, instance_type:, type_vars:, args:,
                                     block_type:, scope:, call_node:, call_site:, alias_expander: nil,
                                     keywords_last: false)
            # rubocop:enable Metrics/ParameterLists
            returns = candidates.map do |method_type|
              # An overload that takes the keyword hash as its keywords binds no positional parameter to it.
              positional = KeywordArguments.positional(method_type, args, keywords_last)
              full_type_vars = compose_type_vars(method_type, type_vars, args, positional, block_type, scope,
                                                 call_node, call_site)
              returned = RbsTypeTranslator.translate(
                method_type.type.return_type,
                self_type: self_type,
                instance_type: instance_type,
                type_vars: full_type_vars,
                alias_expander: alias_expander
              )
              next returned unless combining_overload?(method_definition, method_type, call_site)

              class_level_sum(returned, method_type, positional)
            end
            return returns.first if returns.size == 1
            return nil if returns.any?(&:nil?)

            distinct = returns.uniq
            return distinct.first if distinct.size == 1

            Type::Combinator.dynamic(Type::Combinator.union(*distinct))
          end

          # The two method-level type-parameter binding positions, layered in precedence order over the
          # receiver-derived `type_vars`: the block return type first, then the argument positions (which
          # never displace an existing key). See {#compose_arg_type_vars} for the argument envelope.
          #
          # `positional` is `args` less a keyword hash the overload takes as its keywords (#1727). The block-return
          # rule reads every argument, the keyword hash included: a keyword parameter naming the block's variable
          # (`[T] (?default: T) { () -> T } -> T`) is an argument reaching it. The positional binding reads only the
          # arguments that land in positional parameters.
          # rubocop:disable Metrics/ParameterLists
          def compose_type_vars(method_type, type_vars, args, positional, block_type, scope, call_node, call_site)
            # rubocop:enable Metrics/ParameterLists
            vars = compose_block_type_vars(method_type, type_vars, block_type, args,
                                           scope: scope, call_node: call_node, call_site: call_site)
            compose_arg_type_vars(method_type, vars, positional, scope: scope, call_node: call_node,
                                                                 call_site: call_site)
          end

          # Whether the overload is one `Enumerable` declares for `sum`, whose declared return the tier reads
          # at class level ({#class_level_sum}). Every overload spells its return as the sides the method adds
          # together, as a union or as one variable that covers both: `() -> (E | Integer)`,
          # `[T] () { (E) -> T } -> (Integer | T)`, `[T] (?T) -> (E | T)` and `[U] (?U) { (E) -> U } -> U`.
          # A value is not closed under that addition, so the value-pinned bindings of `E` (from the
          # receiver), `T` (from the argument, issue #303) and the block's type do not describe the result:
          # `[1, 2].each.sum(0.0)` is `3.0`, which `0.0 | 1 | 2` misses. `Array#fetch: [T] (int, T default)
          # -> (E | T)` is spelled the same way but
          # returns the default object itself, so the signature alone cannot tell the two apart and the
          # declaring module does. A class that declares its own `sum` states its own contract and keeps it.
          def combining_overload?(method_definition, method_type, call_site)
            return false unless call_site[1] == :sum

            type_def = OptimisticOrigin.matching_type_def(method_definition, method_type)
            !type_def.nil? && type_def.defined_in.to_s.delete_prefix("::") == "Enumerable"
          end

          # Apart from the range shortcut ({#range_coerced_seed?}), CRuby's `enum_sum` adds each value to an
          # accumulator that starts at the seed. Between two of these classes `+` answers the later one
          # (`1 + 0.5` and `0.5 + 1` are Floats, `1 + 1r` is a Rational), so the accumulator's class only ever
          # moves up this order.
          SUM_PROMOTION_RANKS = { "Integer" => 0, "Rational" => 1, "Float" => 2, "Complex" => 3 }.freeze
          private_constant :SUM_PROMOTION_RANKS

          # CRuby's seed when the call passes none.
          SUM_DEFAULT_SEED = ["Integer"].freeze
          private_constant :SUM_DEFAULT_SEED

          # The seeds CRuby's integer-range shortcut adds to with plain `+` ({#range_coerced_seed?}).
          RANGE_ADDED_SEEDS = Set["Integer", "Float"].freeze
          private_constant :RANGE_ADDED_SEEDS

          # The class-level reading of a `sum` overload's translated return, or `Dynamic[top]` when a member
          # widens to none of the value classes {#value_classes} admits. A class, not a value, is what the
          # addition keeps closed: `sum` over `0.0` and `1 | 2` is `3.0`, a Float, and over `1.5 | 2.5` is
          # `4.0`.
          #
          # The union of the members' classes would still read wider than the runtime, because the seed
          # promotes every value it absorbs: `ints.each.sum(0.0)` is always a Float, and `Float | Integer`
          # fires `def.return-type-mismatch` against a declared `-> Float` on correct code. So each class is
          # taken as the class the accumulator reaches from each seed class ({#promoted_class}), and the seed
          # itself stays for a receiver that yields nothing: `ints.each.sum(0.0)` reads `Float`, and
          # `floats.each.sum(0)` reads `Float | Integer`, whose Integer is the empty receiver's `0`.
          def class_level_sum(type, method_type, args)
            return nil if type.nil?

            members = value_classes(type)
            return Type::Combinator.untyped if members.nil?

            seeds = sum_seed_classes(method_type, args)
            return Type::Combinator.untyped if seeds.nil? || range_coerced_seed?(method_type, seeds)

            reached = seeds.flat_map { |seed| members.map { |member| promoted_class(seed, member) } }
            Type::Combinator.union(*(seeds | reached).map { |name| Type::Combinator.nominal_of(name) })
          end

          # Whether CRuby may skip the accumulator and read the seed as a Float. With no block and a seed that
          # is not a Float, `enum_sum` sums a range with Integer endpoints by Gauss's formula and adds the
          # result to the seed. An Integer seed takes plain `+`; any other goes through `Integer#coerce`, which
          # converts it with `Float()`: `(1..3).sum(0r)` is `6.0` and `(1..3).sum("1.5")` is `7.5`. Any object
          # that answers `begin`, `end` and `exclude_end?` takes the same path, so the receiver's class cannot
          # rule it out.
          def range_coerced_seed?(method_type, seeds)
            method_type.block.nil? && seeds.any? { |seed| !RANGE_ADDED_SEEDS.include?(seed) }
          end

          # The classes of the value `sum` starts from: the argument when the overload takes one and the call
          # passes it, and CRuby's `0` otherwise.
          def sum_seed_classes(method_type, args)
            fun = method_type.type
            return SUM_DEFAULT_SEED if args.empty? || !fun.respond_to?(:required_positionals)
            return SUM_DEFAULT_SEED if fun.required_positionals.empty? && fun.optional_positionals.empty?

            value_classes(args.first)
          end

          # The class the accumulator reaches when a `member` value is added to a `seed`-class one. `+` does not
          # add a String and a number (`"" + 1` and `1 + ""` raise), so such a pair keeps the member's class,
          # which reads wider than the runtime rather than narrower. The range shortcut that does convert a
          # String seed never reaches here ({#range_coerced_seed?}).
          def promoted_class(seed, member)
            seed_rank = SUM_PROMOTION_RANKS[seed]
            member_rank = SUM_PROMOTION_RANKS[member]
            return member if seed_rank.nil? || member_rank.nil?

            seed_rank > member_rank ? seed : member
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

          # When a block type is supplied, locate the method-level type parameter that the selected
          # overload's block return type references and bind it to `block_type`. The contribution layers
          # on top of the receiver-derived `type_vars` so a method like
          # `def map[U] { (Elem) -> U } -> Array[U]` resolves `Elem` from the receiver and `U` from the
          # block return type at the same call site. Anything outside this exact shape (no block clause,
          # an `untyped` block, a non-variable block return type, a variable not declared in
          # `type_params`) returns the original `type_vars` so fallbacks stay consistent.
          #
          # The block alone does not decide a variable that a parameter's type also names once the call
          # passes an argument. `Enumerable#sum: [U] (?U) { (E) -> U } -> U` adds the block's values to the
          # argument, `Enumerable#inject: [A] (A initial) { (A, E) -> A } -> A` returns the argument for an
          # empty receiver, and `Hash#transform_keys: [K2] (hash[_Key, K2]) { (K) -> K2 } -> Hash[K2, V]`
          # takes a mapping hit's value without yielding. `Dynamic[block_type]` would not do: a `Dynamic`
          # receiver dispatches through its static facet and answers exactly, so a facet that misses the
          # runtime value is wrong one call later (`(h.sum(0.0) { |_k, v| v } / h.size).nan?` read
          # `Integer#nan?`). Nor would joining in the argument as it stands, since
          # `[1, 2].each.sum(0.0) { |x| x }` is `3.0`, which neither side contains. The variable is bound
          # to {#shared_value_class} where both sides have one, and to `Dynamic[top]` otherwise. The key
          # stays in the map either way so {#compose_arg_type_vars} does not bind the variable from the
          # argument alone.
          #
          # A block return spelled as the variable beside falsey arms (`(nil | false | U)`, `U?`) solves the
          # variable from the block's type less those arms ({#strip_falsey_arms}): `filter_map` keeps only
          # the block's truthy values, so a block answering `String | nil` binds `U` to `String`. The strip
          # trusts the declared method to discard those values, so a receiver class whose Ruby source
          # defines the method itself leaves the variable unbound: `def filter_map(&b) = map(&b).compact`
          # under an `include Enumerable[Integer]` declaration keeps `false`, and `Array[true]` would fold
          # `b.last == false` always-falsey on correct code.
          def compose_block_type_vars(method_type, type_vars, block_type, args, scope:, call_node:, call_site:)
            return type_vars if block_type.nil?

            block_var_name = method_type_block_return_variable(method_type)
            return type_vars if block_var_name.nil?

            arms = block_return_falsey_arms(method_type)
            return type_vars if arms.any? && project_redefined?(scope, call_site)

            block_type = strip_falsey_arms(block_type, arms)
            return type_vars.merge(block_var_name => block_type) unless
              argument_reaches_variable?(method_type, block_var_name, args)

            shared = shared_value_class(method_type, block_var_name, args, block_type, call_node)
            bound = shared && arg_binding_permitted?(scope, call_node, call_site) ? shared : Type::Combinator.untyped
            type_vars.merge(block_var_name => bound)
          end

          # Whether an argument the call passes may land in a parameter whose type names `name`, anywhere
          # inside it (`hash[_Key, K2]` names `K2`). The argument count is not matched against the
          # parameter list: a `*splat` argument stands for any number of arguments, and keyword arguments
          # arrive as one more entry in `args` (untrimmed, #1727), so any argument counts as reaching every
          # parameter.
          def argument_reaches_variable?(method_type, name, args)
            return false if args.empty?

            method_type.type.each_param.any? { |param| mentions_variable?(param.type, name) }
          end

          # The one value class that the arguments landing in `name`'s parameters and the block's type all
          # share, or nil to leave the variable `Dynamic[top]`. A class, not a value, because a combining
          # method keeps a class closed and not a value: `[1, 2].each.sum(1) { |x| -x }` is `-2`, which
          # neither `1` nor `-1 | -2` contains. RBS reads `[U] (?U) { (E) -> U } -> U` the same way, as a
          # `U` that covers the argument and the block alike. One class and not a union of several, because
          # `sum` absorbs: over Integers, `sum(0.0)` answers a Float every time, and `Float | Integer` would
          # fire `def.return-type-mismatch` against a declared `-> Float`.
          #
          # The block's type is one typing of its body, so it covers every call only when nothing the block
          # receives depends on the variable ({#block_receives_variable?}). The argument binding's gate
          # applies ({#arg_binding_permitted?}), since this reads the argument. The positions must be static
          # ({#arguments_at_variable}), and every side must widen to a class ({#value_classes}). The block's
          # type is trusted as far as the engine trusts it, so a hash filled through an alias, which reads
          # narrower than it is, binds its narrower class here too.
          def shared_value_class(method_type, name, args, block_type, call_node)
            return nil if block_receives_variable?(method_type.block, name)

            reaching = arguments_at_variable(method_type, name, args, call_node)
            return nil if reaching.nil?

            sides = [*reaching, block_type].map { |type| value_classes(type) }
            return nil unless sides.all?

            classes = sides.flatten(1).uniq
            classes.size == 1 ? Type::Combinator.nominal_of(classes.first) : nil
          end

          # Whether the block's parameters or its `self` name the variable, as `inject`'s accumulator
          # (`{ (A, E) -> A }`) and `produce`'s previous element (`{ (T prev) -> T }`) do. Such a parameter
          # holds the argument on the first call and the block's own result after it, and the pass that
          # typed the block typed it once, as whatever reached it: the RBS probe leaves it untyped, but
          # `IteratorDispatch` hands an Array receiver's `inject` the seed, and a `&:+` block then reads
          # `0.+`, so `[1.5, 2].inject(0, &:+)`, which is `3.5`, would bind `Integer`.
          def block_receives_variable?(block, name)
            return true if block.self_type && mentions_variable?(block.self_type, name)

            block.type.each_param.any? { |param| mentions_variable?(param.type, name) }
          end

          # The arguments that land in a positional parameter whose whole type is `name`, or nil when the
          # call's positions or the signature's shape leave that open. The call must pass plain positional
          # arguments: after a `*splat` that turns out empty, the next argument lands one parameter earlier,
          # and a forwarded `...` or keyword arguments may land anywhere. The signature must name `name` only
          # as a whole leading positional parameter's type, and have no trailing positional parameter at
          # all. One that names the variable takes its argument from the end of the list, which pairing the
          # leading parameters with the arguments in order would miss; one that does not is declined too,
          # conservatively.
          def arguments_at_variable(method_type, name, args, call_node)
            return nil unless plain_positional_arguments?(call_node, args.size)

            fun = method_type.type
            return nil unless fun.respond_to?(:trailing_positionals) && fun.trailing_positionals.empty?
            return nil if named_outside_positionals?(fun, name)

            positionals = fun.required_positionals + fun.optional_positionals
            positionals.zip(args).each_with_object([]) do |(param, arg), reaching|
              type = param.type
              next unless mentions_variable?(type, name)
              return nil unless type.is_a?(RBS::Types::Variable)

              reaching << arg unless arg.nil?
            end
          end

          def plain_positional_arguments?(call_node, count)
            return false unless call_node.is_a?(Prism::CallNode)

            arguments = call_node.arguments&.arguments || EMPTY_ARGUMENT_NODES
            arguments.size == count && arguments.none? do |argument|
              case argument
              when Prism::SplatNode, Prism::ForwardingArgumentsNode, Prism::KeywordHashNode then true
              else false
              end
            end
          end

          def named_outside_positionals?(fun, name)
            others = [fun.rest_positionals, fun.rest_keywords].compact +
                     fun.required_keywords.values + fun.optional_keywords.values
            others.any? { |param| mentions_variable?(param.type, name) }
          end

          # The class names `type`'s union members widen to, or nil when a member widens to none of
          # {CLOSED_VALUE_CLASSES}.
          def value_classes(type)
            members = type.is_a?(Type::Union) ? type.members : [type]
            classes = members.map { |member| value_class(member) }
            classes.all? ? classes : nil
          end

          # A literal widens to its value's class, a bounded number to `Integer` or `Float`, and a refinement
          # or a difference to its base's class. Everything else declines: a generic class (`[] + [:a]`
          # concatenates elements rather than keeping either side's), a carrier with no class (a tuple, a
          # hash shape, `Dynamic`), and `nil` or `NilClass`, whose arm would fire
          # `call.possible-nil-receiver` where `Array#max` and `#first` bet on a non-empty receiver.
          def value_class(type)
            case type
            when Type::Nominal then closed_value_class(type.class_name)
            when Type::Constant then closed_value_class(type.value.class.name)
            when Type::IntegerRange then "Integer"
            when Type::FloatRange then "Float"
            when Type::Refined, Type::Difference then value_class(type.base)
            end
          end

          def closed_value_class(class_name)
            name = class_name&.delete_prefix("::")
            CLOSED_VALUE_CLASSES.include?(name) ? name : nil
          end

          # A guard against a pathological or cyclic signature, not a semantic limit: real return types
          # nest a level or two (`Array[Pathname]`, `Hash[Symbol, Array[String]]`).
          RETURN_TYPE_UNWRAP_DEPTH = 8
          private_constant :RETURN_TYPE_UNWRAP_DEPTH

          # A signature nested past {RETURN_TYPE_UNWRAP_DEPTH} counts as naming the variable, which is the
          # untyped answer.
          def mentions_variable?(type, name, depth = 0)
            return true if depth > RETURN_TYPE_UNWRAP_DEPTH
            return type.name == name if type.is_a?(::RBS::Types::Variable)
            return false unless type.respond_to?(:each_type)

            type.each_type.any? { |child| mentions_variable?(child, name, depth + 1) }
          end

          # Issue #303 — bind method-level type parameters from ARGUMENT positions, layering on top of the
          # receiver-derived and block-derived `type_vars` exactly as {#compose_block_type_vars} does, so
          # `Ractor.make_shareable("x")` (`[T] (T) -> T`) answers `"x"` instead of `Dynamic[top]`.
          #
          # Envelope, deliberately the narrowest sound shape:
          #
          # * only a positional parameter (required or optional) whose declared type is EXACTLY
          #   `RBS::Types::Variable`, plus the one container shape issue #834 admits (see
          #   {#range_element_binding}) and the class-object shape issue #2828 admits ({#singleton_param_binding}) —
          #   no general container walk, so `(Array[T]) -> T` still degrades;
          # * only names the SELECTED overload declares in its own `type_params` (a class-level variable
          #   keeps its receiver-derived binding);
          # * an existing key wins, so the receiver and the block return type both outrank an argument;
          # * a `Dynamic[Top]` argument carries no evidence and contributes nothing;
          # * repeated occurrences of one variable union their arguments.
          #
          # See {#arg_binding_permitted?} for why the contribution is gated on the call site.
          def compose_arg_type_vars(method_type, type_vars, args, scope:, call_node:, call_site:)
            bindings = arg_type_var_bindings(method_type, type_vars, args, scope&.environment, call_node)
            return type_vars if bindings.empty?
            return type_vars unless arg_binding_permitted?(scope, call_node, call_site)

            type_vars.merge(bindings)
          end

          # The candidate bindings, computed before the guard so a non-generic overload (the overwhelming
          # majority) never pays for the `scope` probes.
          def arg_type_var_bindings(method_type, type_vars, args, environment = nil, call_node = nil)
            declared = declared_type_param_names(method_type)
            return EMPTY_TYPE_VARS if declared.empty? || args.empty?

            fun = method_type.type
            return EMPTY_TYPE_VARS unless fun.respond_to?(:required_positionals)

            positionals = fun.required_positionals + fun.optional_positionals
            positionals.zip(args).each_with_object({}) do |(param, arg), bindings|
              next if arg.nil?

              name, bound = param_binding(param, arg, declared, type_vars)
              if name.nil?
                name, bound = singleton_param_binding(method_type, param, arg, declared, type_vars,
                                                      environment)
                next if name && class_factory_argument?(call_node)
              end
              next if name.nil?

              bound = Type::Combinator.widen_value_pinned(bound) if upper_bounded?(method_type, name)
              bindings[name] = bindings.key?(name) ? Type::Combinator.union(bindings[name], bound) : bound
            end
          end

          # Issue #1347 — a variable that declares an upper bound (`[T < X]`) binds the argument widened off its
          # value-pinned members. The bound constrains a class, and `Rational#*: [T < Numeric](T) -> T` returns a
          # value of the argument's class, not the argument, so `r * 0.5` read the literal `0.5`. An unbounded
          # variable keeps the literal (`Ractor.make_shareable("x")` is `"x"`); a bounded identity return
          # (`String#setbyte`) gives its literal up. Any bound counts: `upper_bound` answers only a class, singleton
          # or interface bound, so an alias, union, intersection or optional bound is read through
          # `upper_bound_type` where the rbs version has it.
          def upper_bounded?(method_type, name)
            method_type.type_params.any? do |type_param|
              type_param.name == name &&
                (type_param.respond_to?(:upper_bound_type) ? type_param.upper_bound_type : type_param.upper_bound)
            end
          end

          # The `(variable name, bound type)` a positional parameter contributes, or {NO_BINDING} when it
          # contributes none. The bare-variable shape is tried first because it is the overwhelmingly
          # common one; the `Range[A]` shape is reached only when the parameter is not a bare variable.
          def param_binding(param, arg, declared, type_vars)
            name = variable_param_name(param, declared, type_vars)
            unless name.nil?
              return NO_BINDING if no_static_evidence?(arg)

              return [name, arg]
            end

            range_element_binding(param, arg, declared, type_vars)
          end

          # Issue #2828 — a positional parameter spelled `singleton(T)` for a method-level variable `T` binds `T`
          # to the instance type of the class object the call passes: `Resolv::DNS#getresources: [T < Resource]
          # (dns_name, singleton(T)) -> Array[T]` answers `Array[Resolv::DNS::Resource::IN::MX]` for an
          # `IN::MX` argument. A union of class objects binds the union of their instances, as a bare `T` binds
          # its argument union. Every other argument — `Dynamic`, an instance, a union with a non-class member —
          # binds nothing, and neither does a class the declared upper bound does not provably admit: an
          # interface, alias or other non-class bound, or a class the environment cannot order below the bound.
          def singleton_param_binding(method_type, param, arg, declared, type_vars, environment)
            name = singleton_variable_name(param, declared, type_vars)
            return NO_BINDING if name.nil?

            members = arg.is_a?(Type::Union) ? arg.members : [arg]
            return NO_BINDING unless members.all?(Type::Singleton)

            within = members.all? { |member| within_upper_bound?(method_type, name, member, environment) }
            return NO_BINDING unless within

            instances = members.map { |member| Type::Combinator.nominal_of(member.class_name) }
            [name, instances.size == 1 ? instances.first : Type::Combinator.union(*instances)]
          end

          # RBS parses `singleton(T)` as a class singleton whose type name is the bare, unqualified `T`; the
          # parameter names a variable when that name is one the overload declares and has not yet bound.
          def singleton_variable_name(param, declared, type_vars)
            declared_type = param.type
            return nil unless declared_type.is_a?(RBS::Types::ClassSingleton)

            type_name = declared_type.name
            return nil unless type_name.namespace.empty?

            name = type_name.name
            return nil unless declared.include?(name)
            return nil if type_vars.key?(name)

            name
          end

          # Whether the call passes, as any positional argument, a class built by `Class.new`, `Struct.new` or
          # `Data.define` with a block. The engine types `Class.new(Widget) { def extra = 1 }` as `singleton(Widget)`,
          # so binding `T` from it would read the instance as a plain `Widget` and report `extra` as undefined. The
          # argument node is visible here; a local the class was assigned to is not, and still binds.
          def class_factory_argument?(call_node)
            arguments = call_node.respond_to?(:arguments) ? call_node.arguments&.arguments : nil
            return false if arguments.nil?

            arguments.any? { |argument| class_factory_call?(argument) }
          end

          CLASS_FACTORIES = { new: %w[Class Struct].freeze, define: %w[Data].freeze }.freeze
          private_constant :CLASS_FACTORIES

          def class_factory_call?(node)
            return false unless node.is_a?(Prism::CallNode) && node.block.is_a?(Prism::BlockNode)

            receivers = CLASS_FACTORIES[node.name]
            return false if receivers.nil?

            receiver = node.receiver
            name = case receiver
                   when Prism::ConstantReadNode then receiver.name.to_s
                   when Prism::ConstantPathNode then receiver.parent.nil? ? receiver.name.to_s : nil
                   end
            receivers.include?(name)
          end

          def within_upper_bound?(method_type, name, singleton, environment)
            type_param = method_type.type_params.find { |tp| tp.name == name }
            bound = type_param.respond_to?(:upper_bound_type) ? type_param.upper_bound_type : type_param.upper_bound
            return true if bound.nil?
            return false unless bound.is_a?(RBS::Types::ClassInstance) && environment

            %i[equal subclass].include?(environment.class_ordering(singleton.class_name, bound.name.to_s))
          end

          def declared_type_param_names(method_type)
            params = method_type.respond_to?(:type_params) ? method_type.type_params : nil
            return EMPTY_TYPE_PARAM_NAMES if params.nil? || params.empty?

            params.map(&:name)
          end

          # The parameter's binding name when it is spelled as a bare method-level type variable that is
          # still unbound; nil for every other shape.
          def variable_param_name(param, declared, type_vars)
            declared_type = param.type
            return nil unless declared_type.is_a?(RBS::Types::Variable)

            name = declared_type.name
            return nil unless declared.include?(name)
            return nil if type_vars.key?(name)

            name
          end

          # Issues #834 / #862 — the one container position the envelope admits: a `Range[A]` parameter
          # against a Range argument that names its own element. `Comparable#clamp: [A] (Range[A]) ->
          # (self | A)` otherwise leaves `A` unbound and `i.clamp(1..9)` answers `Dynamic[top] | Integer`,
          # even though the argument names the element outright. It stays Range-only because the
          # justification does not generalise: a Range is immutable and its element type is fixed at
          # construction, whereas an `Array[T]` argument's carrier may have been widened long before the
          # call reached here.
          def range_element_binding(param, arg, declared, type_vars)
            declared_type = param.type
            return NO_BINDING unless declared_type.is_a?(RBS::Types::ClassInstance)
            return NO_BINDING unless RANGE_TYPE_NAMES.include?(declared_type.name.to_s)
            return NO_BINDING unless declared_type.args.size == 1

            element = declared_type.args.first
            return NO_BINDING unless element.is_a?(RBS::Types::Variable)
            return NO_BINDING unless declared.include?(element.name)
            return NO_BINDING if type_vars.key?(element.name)

            bound = range_argument_element(arg)
            bound.nil? ? NO_BINDING : [element.name, bound]
          end

          # The element a Range argument names, or nil when it names none.
          #
          # Two carriers qualify. A `Constant<Range>` contributes its endpoints lifted to their classes
          # ({RangeConstant.element_type}), not the two values, so `clamp(1..9)` answers `Integer` rather
          # than a `1 | 9` the runtime contradicts for every receiver already inside the bracket. A
          # `Nominal[Range, [T]]` (issue #862 — `1..ARGV.size` has no literal endpoint to read, so
          # `ExpressionTyper` hands back the nominal carrier) contributes `T` itself.
          #
          # A nominal carrier qualifies only when `T` is a Nominal or a union of Nominals. `untyped`, a
          # `Dynamic`, or a still-unbound type variable would launder an unknown into the result — the
          # caller's `self | A` would read as `self | unknown` while claiming to be inferred — so those
          # keep degrading as an unbound variable does.
          def range_argument_element(arg)
            return RangeConstant.element_type(arg) unless arg.is_a?(Type::Nominal)
            return nil unless RANGE_TYPE_NAMES.include?(arg.class_name)
            return nil unless arg.type_args.size == 1

            element = arg.type_args.first
            nominal_only?(element) ? element : nil
          end

          def nominal_only?(type)
            case type
            when Type::Nominal then true
            when Type::Union then type.members.all?(Type::Nominal)
            else false
            end
          end

          # `Dynamic[top]` is the engine's "we could not tell" answer, so binding a variable to it would
          # dress up an absence of evidence as an inference. The variable stays unbound and degrades as it
          # did before, which is the same value anyway.
          def no_static_evidence?(arg)
            Type::Combinator.untyped?(arg)
          end

          # Issue #303 — the FP guard on the argument-position binding.
          #
          # Binding an argument makes the RESULT precise, which turns a benign mis-resolution into a
          # confidently wrong type. The shape that matters is a user method shadowing the RBS method this
          # dispatch resolved: `spec/integration/fixtures/kernel_functions.rb`'s `def p(node)` self-send
          # resolves through `Kernel#p: [T] (T) -> T`, and binding `T` would type `p(1)` as `1` when the
          # real method returns a String.
          #
          # Two gates, cheapest first.
          #
          # 1. `scope` && `call_node` present, the same evidence surface {#record_void_recovery} reads.
          #    DIAGNOSED, not assumed: that fixture's `p(1)` reaches here through
          #    `UserClassFallback.try_dispatch`, which dispatches with `scope: nil, call_node:
          #    nil` — so the presence gate alone already declines every call routed through the Object /
          #    Kernel ancestor fallback, the path a class with no RBS of its own always takes.
          # 2. The explicit redefinition probe, in the shape `KernelDispatch#user_redefined?` established.
          #    The presence gate does NOT cover the direct-dispatch spelling of the same hazard — a
          #    top-level `def p(x)` called from the top level resolves `Nominal[Object]` DIRECTLY, with
          #    scope and call node both live — so a discovered top-level def, or a discovered method on the
          #    resolved class itself, declines too. Over-wide by construction (a project class that also
          #    has RBS declines for its own self-sends, losing precision it could have kept), and
          #    deliberately so: the cost is a `Dynamic[top]` that was already there.
          def arg_binding_permitted?(scope, call_node, call_site)
            return false if scope.nil? || call_node.nil?

            class_name, method_name, kind = call_site
            return false if method_name.nil?
            return false if scope.top_level_def_for(method_name)

            !scope.discovered_method?(class_name, method_name, kind)
          end

          def method_type_block_return_variable(method_type)
            return_variable = block_return_variable(method_type)
            return nil if return_variable.nil?

            params = method_type.respond_to?(:type_params) ? method_type.type_params : []
            return nil if params.nil?
            return nil unless params.any? { |tp| tp.name == return_variable.name }

            return_variable.name
          end

          def block_return_variable(method_type)
            return_type = block_return_type(method_type)
            return return_type if return_type.is_a?(RBS::Types::Variable)

            falsey_armed_variable(return_type)&.first
          end

          def block_return_type(method_type)
            block = method_type.respond_to?(:block) ? method_type.block : nil
            return nil if block.nil?

            fun = block.type
            fun.respond_to?(:return_type) ? fun.return_type : nil
          end

          # The falsey arms ({#falsey_armed_variable}) the block's declared return spells beside its variable;
          # empty for a bare variable.
          def block_return_falsey_arms(method_type)
            falsey_armed_variable(block_return_type(method_type))&.last || EMPTY_FALSEY_ARMS
          end

          EMPTY_FALSEY_ARMS = [].freeze
          private_constant :EMPTY_FALSEY_ARMS

          # A block return that is one type variable beside `nil` and/or `false` and nothing else —
          # `Enumerable#filter_map`'s `(nil | false | U)`, or `U?` — as `[variable, arms]`, the arms a subset
          # of `[:nil, :false]`. Anything else, `bool` among them, is nil: a block return must only lose
          # values the method itself discards, and a `false`-only arm has no carrier that removes `false`
          # alone from a `Dynamic` block type, so it declines too.
          def falsey_armed_variable(return_type)
            members =
              case return_type
              when RBS::Types::Optional then [return_type.type, RBS::Types::Bases::Nil.new(location: nil)]
              when RBS::Types::Union then return_type.types
              else return nil
              end
            variables, arms = members.partition { |member| member.is_a?(RBS::Types::Variable) }
            return nil unless variables.size == 1

            arm_names = arms.map { |arm| falsey_arm_name(arm) }
            return nil if arm_names.include?(nil) || !arm_names.include?(:nil)

            [variables.first, arm_names.uniq]
          end

          def falsey_arm_name(arm)
            case arm
            when RBS::Types::Bases::Nil then :nil
            when RBS::Types::Literal then arm.literal == false ? :false : nil # rubocop:disable Lint/BooleanSymbol
            end
          end

          # Whether the receiver class's Ruby source defines the dispatched method, the probe
          # {#arg_binding_permitted?} also reads. Without a scope there is no discovery to consult.
          def project_redefined?(scope, call_site)
            return false if scope.nil?

            class_name, method_name, kind = call_site
            return false if method_name.nil?

            scope.discovered_method?(class_name, method_name, kind)
          end

          # The block's type less the falsey values the declared return spells beside the variable: its
          # truthy fragment for `nil | false`, its non-nil fragment for `nil` alone. A `Dynamic` block type
          # passes through unchanged, so an untyped block still binds `Dynamic[top]`. A block that answers
          # only the stripped values binds `bot`, so `filter_map { nil }` is `Array[bot]`: an Array that
          # holds no element.
          def strip_falsey_arms(block_type, arms)
            return block_type if arms.empty?
            return Narrowing.narrow_truthy(block_type) if arms.include?(:false) # rubocop:disable Lint/BooleanSymbol

            Narrowing.narrow_non_nil(block_type)
          end

          # ----- block parameter probe (Phase C sub-phase 1) -----

          # `signature:` answers the whole {BlockSignature} instead of the positional list (issue #3265); a probe with
          # no information answers `[]` either way.
          def probe_block_param_types(receiver:, method_name:, args:, environment:, scope: nil, call_node: nil,
                                      signature: false)
            args ||= []
            case receiver
            when Type::Union
              probe_block_param_types_union(receiver, method_name, args, environment, scope, call_node, signature)
            else
              probe_block_param_types_one(receiver, method_name, args, environment, scope, call_node, signature)
            end
          end

          # For a union receiver we keep the conservative answer: only return block param types when every
          # member resolves the same arity and types (otherwise the call sites would have to thread
          # per-member binders, which the slice does not support yet). Mismatches degrade to the empty
          # array so the binder defaults all params to Dynamic[Top].
          def probe_block_param_types_union(receiver, method_name, args, environment, scope, call_node, signature)
            results = receiver.members.map do |member|
              probe_block_param_types_one(member, method_name, args, environment, scope, call_node, signature)
            end
            return [] if results.empty?
            return [] unless results.all? { |r| r == results.first }

            results.first
          end

          def probe_block_param_types_one(receiver, method_name, args, environment, scope, call_node, signature)
            receiver = ArithmeticSequenceElements.element_receiver(receiver, method_name, environment, block: true) ||
                       receiver
            descriptor = receiver_descriptor(receiver)
            return [] unless descriptor

            class_name, kind, receiver_args = descriptor
            method_definition = probe_definition(environment, class_name, kind, method_name, args, scope, call_node)
            return [] unless method_definition

            type_vars =
              if kind == :interface
                interface_type_vars(environment, class_name, receiver_args)
              else
                build_type_vars(environment, class_name, receiver_args)
              end
            params = extract_block_param_types(
              method_definition,
              class_name: class_name, kind: kind, args: args, type_vars: type_vars, environment: environment,
              receiver: receiver, receiver_args: receiver_args, method_name: method_name,
              keywords_last: ArgumentNodes.keyword_hash_last?(call_node, args),
              positional_splat: splat_indices(call_node, args), scope: scope, call_node: call_node,
              signature: signature
            )
            return params if signature

            ClassKeyedBlockParams.rebind(method_definition, method_name, args, params)
          rescue StandardError
            []
          end

          # The declaration the block-parameter probe reads. On an interface value a block literal binds its parameters
          # through the overloads that take the call's shape, as the call's return does (ADR-130 WD3,
          # {#dispatch_interface}).
          def probe_definition(environment, class_name, kind, method_name, args, scope, call_node)
            unless kind == :interface
              return MethodLookup.lookup_method(environment, class_name, kind, method_name, scope)
            end

            declared = interface_method(environment, class_name, method_name)
            declared && InterfaceShape.accepting(declared, args, block: true, call_node: call_node)
          end

          # rubocop:disable Metrics/ParameterLists
          def extract_block_param_types(method_definition, class_name:, kind:, args:, type_vars:,
                                        environment: nil, receiver: nil, receiver_args: [],
                                        method_name: nil, keywords_last: false, positional_splat: nil,
                                        scope: nil, call_node: nil, signature: false)
            # rubocop:enable Metrics/ParameterLists
            instance_type = Type::Combinator.nominal_of(class_name)
            self_type = block_self_type(kind, class_name, instance_type, receiver)

            # Issue #1130 — a block parameter that receives `self` (`Object#tap` yields it) must see the
            # receiver's type arguments through the SAME {SelfSubstitute} verdict the return path applies
            # (#1092), so `ints.tap { |a| }` binds `a` to `Array[Integer]` rather than the raw `Array`.
            # The block path reuses only the keep-vs-degrade verdict, NOT the return path's value-pin
            # widening: the block parameter is a destructure source, so the receiver's OWN type arguments
            # (pinned constants included — `[1, 2].tap { |a, b| }` auto-splats the element union
            # `1 | 2` per slot, the parity an explicit `a, b = [1, 2]` gets) are the substitution the
            # binder should see. A verdict decline (an element-changing mutator like `map!`) keeps the
            # raw nominal, so that receiver's block parameter still arrives without its type arguments.
            substitute = SelfSubstitute.for(receiver, receiver_args, method_name, args, nil)
            self_type = Type::Combinator.nominal_of(class_name, type_args: receiver_args) if substitute

            selector_self = self_type.is_a?(Type::Dynamic) ? self_type.static_facet : self_type
            if keywords_last
              return agreed_keyword_block_params(method_definition, args, self_type, selector_self, instance_type,
                                                 type_vars, environment, positional_splat, signature: signature)
            end

            # A splat (#1801) leaves the positional count open, so every overload some count reaches must agree.
            if positional_splat || FacetDistribution.faceted?(args)
              matches = facet_matches(method_definition, args, selector_self, instance_type, type_vars, true,
                                      environment, false, positional_splat)
              return agreed_block_params(matches, self_type, instance_type, type_vars, environment, signature:)
            end

            method_type = OverloadSelector.select(
              method_definition,
              arg_types: args,
              # Overload selection reads a `Dynamic` self's static facet, mirroring the return path;
              # the substitution verdict here is built from the receiver's type arguments alone.
              self_type: selector_self,
              instance_type: instance_type,
              type_vars: type_vars,
              block_required: true,
              environment: environment,
              # A call no overload matches binds no block parameter from the return path's block fallback (#2429).
              block_fallback: false
            )
            return [] unless method_type

            type_vars = compose_singleton_arg_type_vars(method_type, type_vars, args, environment,
                                                        scope: scope, call_node: call_node,
                                                        call_site: [class_name, method_name, kind])
            block_params_of(method_type, self_type, instance_type, type_vars, environment, signature: signature) || []
          end

          # Issue #2828 — the block-parameter twin of {#compose_arg_type_vars}, for the `singleton(T)` shape alone
          # ({#singleton_param_binding}): `Resolv::DNS#each_resource: [T < Resource] (dns_name, singleton(T))
          # { (T) -> void } -> void` yields the typeclass's instances. A bare `T` parameter stays out of the block
          # path: it binds the argument's own (possibly value-pinned) type, and `each_with_object([])`'s memo
          # would read as the empty tuple the block then appends to.
          def compose_singleton_arg_type_vars(method_type, type_vars, args, environment, scope:, call_node:, call_site:)
            declared = declared_type_param_names(method_type)
            return type_vars if declared.empty? || args.empty?

            fun = method_type.type
            return type_vars unless fun.respond_to?(:required_positionals)

            bindings = singleton_bindings(method_type, fun, args, declared, type_vars, environment)
            return type_vars if bindings.empty? || class_factory_argument?(call_node)
            return type_vars unless arg_binding_permitted?(scope, call_node, call_site)

            type_vars.merge(bindings)
          end

          def singleton_bindings(method_type, fun, args, declared, type_vars, environment)
            positionals = fun.required_positionals + fun.optional_positionals
            positionals.zip(args).each_with_object({}) do |(param, arg), bindings|
              next if arg.nil?

              name, bound = singleton_param_binding(method_type, param, arg, declared, type_vars, environment)
              next if name.nil?

              bindings[name] = bindings.key?(name) ? Type::Combinator.union(bindings[name], bound) : bound
            end
          end

          # What RBS `self` reads in a block parameter of the member: the class's instance or singleton, and inside an
          # interface member the receiver (ADR-130 WD1).
          def block_self_type(kind, class_name, instance_type, receiver)
            case kind
            when :singleton then Type::Combinator.singleton_of(class_name)
            when :interface then receiver
            else instance_type
            end
          end

          # The block parameters every overload in `matches` declares alike, or no information (`[]`).
          def agreed_block_params(matches, self_type, instance_type, type_vars, environment, signature: false)
            answers = matches.uniq.map do |method_type|
              block_params_of(method_type, self_type, instance_type, type_vars, environment, signature: signature)
            end
            answers.uniq.size == 1 && answers.first ? answers.first : []
          end

          def block_params_of(method_type, self_type, instance_type, type_vars, environment, signature: false)
            block = method_type.respond_to?(:block) ? method_type.block : nil
            return nil unless block

            translate = signature ? :translate_block_signature : :translate_block_positional_params
            send(
              translate,
              block,
              self_type: self_type,
              instance_type: instance_type,
              type_vars: type_vars,
              alias_expander: environment.rbs_loader
            )
          end

          # {KeywordArguments.distributions} for the call's keyword hash. An overload that declares no keywords may read
          # the hash as a positional `Hash`, and then every union value splits: with
          # `(a: Integer) -> Integer | (Hash[Symbol, String]) -> String`, `a: Integer | String`'s `String` member takes
          # the second overload and its `Integer` member the first. A parameter that cannot take a `Hash` (`(String)`)
          # leaves the split to the keyword declarations.
          # `splats`: a splat argument hides how many positional arguments precede the hash.
          def keyword_distributions(method_definition, args, selector_self, instance_type, type_vars, environment,
                                    splats)
            hash = Type::Combinator.nominal_of("Hash")
            count = splats ? nil : args.size
            KeywordArguments.distributions(args, true, method_definition.method_types, count) do |param|
              param_type = RbsTypeTranslator.translate(
                param.type, self_type: selector_self, instance_type: instance_type, type_vars: type_vars,
                            alias_expander: environment.rbs_loader
              )
              !param_type.accepts(hash, mode: :gradual).no?
            end
          end

          # rubocop:disable Metrics/ParameterLists
          def agreed_keyword_block_params(method_definition, args, self_type, selector_self, instance_type, type_vars,
                                          environment, splats, signature: false)
            # rubocop:enable Metrics/ParameterLists
            distributions = keyword_distributions(method_definition, args, selector_self, instance_type, type_vars,
                                                  environment, splats)
            return [] if distributions.nil?

            candidates = []
            distributions.each do |arg_types|
              # Genuine matches only (`member` true): a member no overload takes must not lend the first-overload
              # fallback to the agreement, which bound `headers: (true | nil)`'s block to the `true` arm.
              matches = keyword_matches(method_definition, arg_types, selector_self, instance_type, type_vars, true,
                                        environment, splats)
              return [] if matches.empty?

              candidates.concat(matches)
            end
            agreed_block_params(candidates, self_type, instance_type, type_vars, environment, signature: signature)
          end

          # One distribution's genuine matches. A faceted positional argument (a `Dynamic` with sealed facet members) is
          # read member-wise as `OverloadSelector.select_candidates` reads it, but every list answers only a genuine
          # match: the first-overload fallback must not count toward the block probe's agreement or the return path's
          # join.
          # rubocop:disable Metrics/ParameterLists
          def keyword_matches(method_definition, arg_types, selector_self, instance_type, type_vars, block_required,
                              environment, splats)
            # rubocop:enable Metrics/ParameterLists
            unless FacetDistribution.faceted?(arg_types)
              return OverloadSelector.select_declared(method_definition, arg_types, selector_self, instance_type,
                                                      type_vars, block_required, environment, true, true, splats, false)
            end

            facet_matches(method_definition, arg_types, selector_self, instance_type, type_vars, block_required,
                          environment, true, splats)
          end

          # Issue #1750 — the overloads a faceted argument list may reach, read member-wise with genuine matches only.
          # Where `FacetDistribution.select` falls back to the arguments as given (overloads not provable, more lists
          # than its cap, or a member no overload takes), the bare `Dynamic` gradually matches every arm and the
          # strict pass's pick is the first by position, so the answer is every gradual match
          # (`OverloadSelector.select_declared`'s `:gradual`) and the caller binds only what they all agree on.
          # rubocop:disable Metrics/ParameterLists
          def facet_matches(method_definition, arg_types, selector_self, instance_type, type_vars, block_required,
                            environment, keywords_last, splats = nil)
            # rubocop:enable Metrics/ParameterLists
            FacetDistribution.select(arg_types, method_definition, member_wise: true, environment:) do |list, member|
              # The fallback list (`member` false) answers every gradual match rather than the strict pass's pick.
              OverloadSelector.select_declared(method_definition, list, selector_self, instance_type, type_vars,
                                               block_required, environment, member || :gradual, keywords_last,
                                               splats, false)
            end
          end

          # `RBS::Types::Block#type` is normally an `RBS::Types::Function` carrying the block's parameter
          # list; some signatures use `RBS::Types::UntypedFunction` (a `(?)` block) which exposes no
          # parameter types -- we treat it as "no information" and return an empty array so the binder
          # defaults every slot.
          def translate_block_positional_params(block, self_type:, instance_type:, type_vars:, alias_expander: nil)
            fun = block.type
            return [] unless fun.respond_to?(:required_positionals)

            translate = lambda do |param|
              RbsTypeTranslator.translate(param.type, self_type:, instance_type:, type_vars:, alias_expander:)
            end
            (fun.required_positionals + fun.optional_positionals).map(&translate)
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
