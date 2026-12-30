# frozen_string_literal: true

require_relative "../type"
require_relative "../source/utf8_text"
require_relative "range_constant"
require_relative "content_join"
require_relative "../typing_state"
require_relative "../environment/member_consistency"

module Rigor
  module Inference
    # Shared dispatch table for `Rigor::Type#accepts(other, mode:)`.
    #
    # The acceptance query answers "is `other` passable to `self` at a method-parameter or assignment
    # boundary?". It uses gradual-typing rules from docs/type-specification/value-lattice.md and the
    # acceptance contract in docs/internal-spec/internal-type-api.md.
    #
    # Each concrete type's `accepts` method delegates here so the case-analysis stays in one place. Type
    # instances remain thin value objects; routing logic lives in the inference layer.
    #
    # Slice 4 phase 2c implements the `:gradual` mode in full and reserves `:strict` for later slices (the
    # entry point raises ArgumentError on strict for now). The table covers the leaf and combinator types
    # added through phase 2b: Top, Bot, Dynamic, Nominal, Singleton, Constant, and Union.
    #
    # Slice 5 registers the shape carriers `Tuple` and `HashShape`. Tuple/HashShape acceptance compares
    # per-position element types (covariant) and per-key entry types (depth covariant), including HashShape
    # required/optional/closed-extra-key policy. When the receiver side is a generic `Nominal[Array, [E]]` or
    # `Nominal[Hash, [K, V]]` the shape is projected to its underlying nominal so the existing
    # generic-acceptance pipeline continues to apply; the converse direction (a Tuple receiver accepting a
    # generic Array) stays conservative because the analyzer cannot verify arity from a raw nominal alone.
    # rubocop:disable-next Metrics/ModuleLength
    module Acceptance
      module_function

      MODES = %i[gradual declared].freeze
      private_constant :MODES

      # @param mode — `:gradual` (default), or `:declared` for a reader that reports a value against a declared type.
      #   `:declared` answers as `:gradual` does, except that a `method(:sym)` value is a `Method` there (#4424).
      #   Overload selection and the container readers ask `:gradual`, so the binding does not move them.
      def accepts(self_type, other_type, mode: :gradual)
        raise ArgumentError, "Acceptance mode #{mode.inspect} is not implemented yet" unless MODES.include?(mode)

        return Type::AcceptsResult.yes(mode: mode, reasons: "Bot is the empty type") if other_type.is_a?(Type::Bot)
        if other_type.is_a?(Type::Dynamic)
          return Type::AcceptsResult.yes(mode: mode, reasons: "gradual: Dynamic[T] passes any boundary")
        end

        # Structural equality short-circuit. Two identical carriers describe the same value set, so they always
        # accept each other. This is sound for any mode and covers cases where neither side has a per-class rule
        # for the other's exact carrier kind (the canonical example is `Intersection.accepts(Intersection)`,
        # where the disjunction rule below would otherwise reject equal-but-narrow LHSes).
        return Type::AcceptsResult.yes(mode: mode, reasons: "structural equality") if self_type == other_type

        return accepts_union_other(self_type, other_type, mode) if other_type.is_a?(Type::Union)
        return accepts_intersection_other(self_type, other_type, mode) if other_type.is_a?(Type::Intersection)

        accepts_one(self_type, other_type, mode)
      end

      # Hash dispatch keeps `accepts_one` linear and lets future shape carriers register their handlers
      # without re-tripping the cyclomatic budget on a growing `case` arm. Anonymous Type subclasses are not
      # expected.
      TYPE_HANDLERS = {
        Type::Top => :accepts_top,
        Type::Bot => :accepts_bot,
        Type::Dynamic => :accepts_dynamic,
        Type::Union => :accepts_union_self,
        Type::Singleton => :accepts_singleton,
        Type::Nominal => :accepts_nominal,
        Type::Constant => :accepts_constant,
        Type::IntegerRange => :accepts_integer_range,
        Type::FloatRange => :accepts_float_range,
        Type::Difference => :accepts_difference,
        Type::Refined => :accepts_refined,
        Type::Intersection => :accepts_intersection,
        Type::Tuple => :accepts_tuple,
        Type::HashShape => :accepts_hash_shape,
        Type::Result => :accepts_result,
        Type::Maybe => :accepts_maybe,
        Type::StructClass => :accepts_class_factory,
        Type::DataClass => :accepts_class_factory
      }.freeze
      private_constant :TYPE_HANDLERS

      # ADR-129 WD1 — a Frame: {#refusing_unread} installs the kind of unread shape that answers `no` for one block
      # and restores the previous one on the way out. It changes answers (`unread_shape_maybe` reads it), and the
      # installed value is a Symbol (`:all`, `:array`) or nil.
      UNREAD_SHAPE_REFUSED = TypingState.frame(
        :acceptance_unread_shape_refused,
        reason: "installed around a block by refusing_unread; read by unread_shape_maybe, which answers no for " \
                "the refused kind of unread shape instead of maybe",
        witness: "spec/fixtures/typing_state_witnesses/acceptance_unread_shape_refused.rb"
      )
      private_constant :UNREAD_SHAPE_REFUSED

      # Whether a `maybe` for `param` against `arg` rests on a shape that could not read its argument: a record
      # against a `Hash` with a gradual arm ({#gradual_hash?}) or an open `HashShape`, or a tuple against an
      # `Array` of unknown arity ({#array_carrier?}). The shape cannot prove the key set or the length, and its
      # `maybe` climbs through whatever holds it. `OverloadSelector`'s strict pass reads that `maybe` as no
      # evidence for the overload, so this re-asks with each such shape answering `no` and reports whether the
      # pair then fails. A `maybe` from anywhere else (a subclass only the Ruby source declares, a splat under a
      # parameter that is no shape) survives the re-ask and still counts.
      def maybe_rests_on_unread_shape?(param, arg)
        return false unless rests_on_unread_hash?(param, arg) || rests_on_unread_array?(param, arg)

        refusing_unread(:all) { accepts(param, arg, mode: :gradual).no? }
      end

      # Whether any of `types` holds an `Array` a tuple cannot read ({#array_carrier?}), so a match may rest on
      # the tuple's `maybe`. `OverloadSelector`'s gradual pass asks before re-matching under
      # {#refusing_unread_arrays}.
      def unread_array_in?(types)
        types.any? { |type| contains_type?(type) { |inner| array_carrier?(inner) } }
      end

      # Runs the block with each tuple answering `no`, not `maybe`, for an `Array` of unknown arity. A record's
      # `maybe` for an unread hash is untouched.
      def refusing_unread_arrays(&) = refusing_unread(:array, &)

      # rubocop:disable-next Metrics/ClassLength
      class << self
        private

        def rests_on_unread_hash?(param, arg)
          contains_type?(param) { |type| type.is_a?(Type::HashShape) } &&
            contains_type?(arg) { |type| unread_hash?(type) }
        end

        def rests_on_unread_array?(param, arg)
          contains_type?(param) { |type| type.is_a?(Type::Tuple) } &&
            contains_type?(arg) { |type| array_carrier?(type) }
        end

        # The flag lives on the thread, not on a parameter, because the shape may sit any number of `accepts`
        # calls below the one asked (a tuple element, a `Hash` value, a union member), and those calls go
        # through each carrier's `Type#accepts`. It is set only for the duration of the block. `kind` is `:all`
        # (records and tuples) or `:array` (tuples only).
        def refusing_unread(kind, &)
          TypingState.current.with(UNREAD_SHAPE_REFUSED, kind, &)
        end

        # The `maybe` a shape of `kind` (`:hash` or `:array`) answers for an argument it cannot read, or `no`
        # inside {#refusing_unread} for that kind.
        def unread_shape_maybe(mode, reason, kind)
          refused = TypingState.current[UNREAD_SHAPE_REFUSED]
          if refused == :all || refused == kind
            return Type::AcceptsResult.no(mode: mode, reasons: "#{reason} (refused as evidence)")
          end

          Type::AcceptsResult.maybe(mode: mode, reasons: reason)
        end

        def unread_hash?(type)
          gradual_hash?(type) || (type.is_a?(Type::HashShape) && type.open?)
        end

        def contains_type?(type, &)
          return true if yield(type)

          components =
            case type
            when Type::Union then type.members
            when Type::Nominal then type.type_args
            when Type::Tuple then type.elements
            when Type::HashShape then type.pairs.values
            when Type::Difference then [type.base]
            else return false
            end
          components.any? { |component| contains_type?(component, &) }
        end

        def accepts_one(self_type, other_type, mode)
          handler = TYPE_HANDLERS[self_type.class]
          return send(handler, self_type, other_type, mode) if handler

          Type::AcceptsResult.maybe(mode: mode, reasons: "no rule for self=#{self_type.class}")
        end

        def accepts_top(_self_type, _other_type, mode)
          Type::AcceptsResult.yes(mode: mode, reasons: "Top is the universal type")
        end

        def accepts_bot(_self_type, other_type, mode)
          # Other is not Bot here (handled in {.accepts}), so Bot rejects it.
          Type::AcceptsResult.no(
            mode: mode,
            reasons: "Bot accepts only Bot, got #{other_type.class}"
          )
        end

        # Dynamic[T] in gradual mode is liberally inhabited; any concrete other type is accepted because
        # gradual consistency permits the crossing. (Other being Dynamic was handled in {.accepts}.)
        def accepts_dynamic(_self_type, _other_type, mode)
          Type::AcceptsResult.yes(
            mode: mode,
            reasons: "gradual: Dynamic[T] accepts any concrete type"
          )
        end

        # Union[A,B].accepts(X) iff some member accepts X. Yes wins as soon as we find one; otherwise we
        # surface "maybe" only when at least one member returned maybe (cannot rule out coverage), else "no".
        def accepts_union_self(union, other_type, mode)
          results = union.members.map { |m| accepts(m, other_type, mode: mode) }

          if results.any?(&:yes?)
            return Type::AcceptsResult.yes(
              mode: mode,
              reasons: "union has a member that accepts"
            )
          end

          if results.any?(&:maybe?)
            Type::AcceptsResult.maybe(mode: mode, reasons: "no union member proved acceptance")
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "no union member accepts #{other_type.class}"
            )
          end
        end

        # self.accepts(Intersection[Y, Z]) iff self accepts at least one Y_i. Disjunction across members
        # because the intersection is the meet of its members' value sets, so containment in any one member
        # implies containment of the whole intersection. Symmetric counterpart to `accepts_union_other`.
        #
        # A union or intersection self is also split first and each of its members asked for the whole
        # intersection (#3515): `Integer | non-empty-lowercase-string` holds `non-empty-lowercase-string`, yet no
        # union member accepts either of its members alone, and `non-empty-lowercase-string` holds
        # `lowercase-string & non-empty-string & numeric-string` though neither of its members holds one of those
        # alone. Each reading is a sufficient condition for containment, so the strongest answer wins.
        def accepts_intersection_other(self_type, intersection, mode)
          results = intersection.members.map { |m| accepts(self_type, m, mode: mode) }
          results << accepts_one(self_type, intersection, mode) if compound?(self_type)

          if results.any?(&:yes?)
            Type::AcceptsResult.yes(mode: mode, reasons: "self accepts an intersection member")
          elsif results.any?(&:maybe?)
            Type::AcceptsResult.maybe(
              mode: mode,
              reasons: "self could not be proven to accept any intersection member"
            )
          else
            Type::AcceptsResult.no(mode: mode, reasons: "self rejects every intersection member")
          end
        end

        def compound?(type) = type.is_a?(Type::Union) || type.is_a?(Type::Intersection)

        # self.accepts(Union[Y, Z]) iff self accepts every Y_i. Strict AND across members: any "no" turns the
        # whole result no, any "maybe" without a "no" gives maybe, all "yes" gives yes.
        def accepts_union_other(self_type, union, mode)
          results = union.members.map { |m| accepts(self_type, m, mode: mode) }

          if results.any?(&:no?)
            return Type::AcceptsResult.no(
              mode: mode,
              reasons: "a union member is rejected"
            )
          end

          if results.any?(&:maybe?)
            Type::AcceptsResult.maybe(
              mode: mode,
              reasons: "a union member could not be proven accepted"
            )
          else
            Type::AcceptsResult.yes(mode: mode, reasons: "every union member accepted")
          end
        end

        # Singleton[C] only accepts another Singleton[D] (or StructClass / DataClass) where D is a subclass
        # of (or equal to) C. Any other carrier (instance, constant, ...) is no, because the singleton type's
        # inhabitants are the class objects themselves.
        def accepts_singleton(self_type, other_type, mode)
          actual_name =
            case other_type
            when Type::Singleton then other_type.class_name
            when Type::StructClass, Type::DataClass
              return Type::AcceptsResult.yes(mode: mode, reasons: "exact name match") if
                other_type.class_name == self_type.class_name

              class_factory_base_name(other_type)
            else
              return Type::AcceptsResult.no(
                mode: mode,
                reasons: "Singleton[#{self_type.class_name}] does not accept #{other_type.class}"
              )
            end

          class_subtype_result(
            target_name: self_type.class_name,
            actual_name: actual_name,
            mode: mode,
            kind: :singleton
          )
        end

        # Nominal[C] accepts:
        # - Nominal[D] when D <= C (Ruby class subtype) and the `type_args` are compatible (see
        #   {#accepts_nominal_args});
        # - Constant[v] when v.is_a?(klass(C)). The type_args of self are ignored here because a Constant
        #   carries a concrete value, not a generic instantiation, and the analyzer has no way to refute the
        #   args from a literal alone. A Range value is the one exception — see
        #   {#accepts_range_constant_type_arg}.
        # - Tuple[*] when self is the Array (or a supertype) family. The Tuple is projected to
        #   `Nominal[Array, [union(elements)]]` so the existing generic-arg machinery handles it.
        # - HashShape{*} when self is the Hash (or a supertype) family, projected to
        #   `Nominal[Hash, [union(keys), union(values)]]`.
        # - Singleton: never (wrong value kind).
        # - StructClass / DataClass: class-side carriers, accepted when C is a meta nominal (Class, Module, ...).
        def accepts_nominal(self_type, other_type, mode)
          case other_type
          when Type::Nominal then accepts_nominal_from_nominal(self_type, other_type, mode)
          when Type::Constant then accepts_nominal_from_constant(self_type, other_type, mode)
          when Type::Singleton then accepts_nominal_from_singleton(self_type, other_type, mode)
          when Type::StructClass, Type::DataClass then accepts_nominal_from_class_factory(self_type, other_type, mode)
          when Type::IntegerRange then accepts_nominal_from_integer_range(self_type, other_type, mode)
          when Type::FloatRange then accepts_nominal_from_float_range(self_type, other_type, mode)
          else accepts_nominal_from_shape(self_type, other_type, mode)
          end
        end

        # Tail of `accepts_nominal` that handles structural shape carriers (`Tuple` / `HashShape`) and
        # refinement carriers (`Difference` / `Refined`). Each branch projects the other-side carrier to the
        # nominal layer it sits above and re-runs acceptance — soundness follows because the carrier's value
        # set is contained in the projected nominal's value set.
        def accepts_nominal_from_shape(self_type, other_type, mode)
          case other_type
          when Type::Tuple
            accepts(self_type, project_tuple_to_nominal(other_type), mode: mode)
              .with_reason("projected Tuple to Nominal[Array]")
          when Type::HashShape
            accepts(self_type, project_hash_shape_to_nominal(other_type), mode: mode)
              .with_reason("projected HashShape to Nominal[Hash]")
          when Type::DataInstance
            # ADR-48: a class-tagged member instance is exactly one value of its tagging class, so it projects
            # to that class's nominal (the anonymous local-bound form projects to `Data` itself).
            accepts(self_type, project_data_instance_to_nominal(other_type), mode: mode)
              .with_reason("projected DataInstance to Nominal[#{other_type.class_name || 'Data'}]")
          when Type::StructInstance
            # ADR-48 Struct follow-up: same projection as DataInstance — a class-tagged Struct value is exactly
            # one value of its tagging class (the anonymous form projects to `Struct` itself).
            accepts(self_type, project_struct_instance_to_nominal(other_type), mode: mode)
              .with_reason("projected StructInstance to Nominal[#{other_type.class_name || 'Struct'}]")
          when Type::BoundMethod
            accepts_nominal_from_bound_method(self_type, other_type, mode)
          when Type::Difference, Type::Refined
            # A refinement carrier's value set is a subset of its base. So if `self` (Nominal) accepts the
            # base, it also accepts the refinement; if it rejects the base, it cannot accept any subset of
            # it. Forward through to the base nominal so the standard subtype check applies. The recursion
            # is bounded because every refinement carrier's `base` is closer to the nominal layer.
            accepts(self_type, other_type.base, mode: mode)
              .with_reason("projected #{other_type.class.name.split('::').last} to its base")
          when Type::Result, Type::Maybe
            accepts_nominal_from_monad(self_type, other_type, mode)
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "Nominal[#{self_type.class_name}] rejects #{other_type.class}"
            )
          end
        end

        def accepts_nominal_from_bound_method(self_type, other_type, mode)
          if mode == :declared
            method = Type::Combinator.nominal_of("Method")
            return accepts(self_type, method, mode: mode).with_reason("projected BoundMethod to Nominal[Method]")
          end

          Type::AcceptsResult.no(mode: mode, reasons: "Nominal[#{self_type.class_name}] rejects #{other_type.class}")
        end

        def accepts_nominal_from_monad(self_type, other_type, mode)
          cls = self_type.class_name.sub(/\A::/, "")
          case other_type
          when Type::Result
            unless %w[Dry::Monads::Result Result].include?(cls)
              return Type::AcceptsResult.no(mode: mode, reasons: "Nominal[#{self_type.class_name}] rejects Result")
            end

            target = Type::Combinator.nominal_of(
              self_type.class_name,
              type_args: [other_type.ok_type, other_type.err_type]
            )
            accepts(self_type, target, mode: mode).with_reason("projected Result to Nominal")
          when Type::Maybe
            unless %w[Dry::Monads::Maybe Maybe].include?(cls)
              return Type::AcceptsResult.no(mode: mode, reasons: "Nominal[#{self_type.class_name}] rejects Maybe")
            end

            target = Type::Combinator.nominal_of(
              self_type.class_name,
              type_args: [other_type.value_type]
            )
            accepts(self_type, target, mode: mode).with_reason("projected Maybe to Nominal")
          end
        end

        # `Nominal[Integer]` (and anything Integer is-a, like Numeric) accepts any `IntegerRange`; nothing
        # else does. Argument-bearing `Nominal`s never accept `IntegerRange` because IntegerRange has no
        # type args.
        INTEGER_NOMINAL_ANCESTORS = %w[Integer Numeric Comparable Object BasicObject].freeze
        private_constant :INTEGER_NOMINAL_ANCESTORS

        def accepts_nominal_from_integer_range(self_type, _other_type, mode)
          unless self_type.type_args.empty?
            return Type::AcceptsResult.no(
              mode: mode,
              reasons: "Nominal[#{self_type.class_name}] with type args rejects IntegerRange"
            )
          end

          if INTEGER_NOMINAL_ANCESTORS.include?(self_type.class_name)
            Type::AcceptsResult.yes(
              mode: mode,
              reasons: "IntegerRange is-a #{self_type.class_name}"
            )
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "Nominal[#{self_type.class_name}] rejects IntegerRange"
            )
          end
        end

        # ADR-109 WD4 — the Float twin of the IntegerRange rule: `Nominal[Float]` and everything Float
        # is-a accept any `FloatRange`; nothing else does.
        FLOAT_NOMINAL_ANCESTORS = %w[Float Numeric Comparable Object BasicObject].freeze
        private_constant :FLOAT_NOMINAL_ANCESTORS

        def accepts_nominal_from_float_range(self_type, _other_type, mode)
          unless self_type.type_args.empty?
            return Type::AcceptsResult.no(
              mode: mode,
              reasons: "Nominal[#{self_type.class_name}] with type args rejects FloatRange"
            )
          end

          if FLOAT_NOMINAL_ANCESTORS.include?(self_type.class_name)
            Type::AcceptsResult.yes(
              mode: mode,
              reasons: "FloatRange is-a #{self_type.class_name}"
            )
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "Nominal[#{self_type.class_name}] rejects FloatRange"
            )
          end
        end

        # v0.0.2 — meta-type rule. A `Singleton[T]` is the class object for `T`, so it is an instance of
        # `Class` (when `T` is a class) and always an instance of `Module`. Without this rule a method whose
        # parameter is typed `Class | Module` would reject every `is_a?(SomeClass)` call and similar
        # introspection patterns. The rule conservatively answers `:yes` for `Module` (every singleton is at
        # least a Module) and for `Class` / `Object` / `Kernel` / `BasicObject` (the class object inherits from
        # or includes those).
        # Other Nominals fall through to the default `:no`.
        CLASS_OBJECT_NOMINALS = %w[Module Class Object Kernel BasicObject].freeze
        private_constant :CLASS_OBJECT_NOMINALS

        # Issue #2855 — whether `type` is an unparameterised `Class` or `Module` nominal: a class object whose
        # identity inference lost (`const_get` kept by `is_a?(Class)`, an `is_a?(Module)` guard). `Acceptance` still
        # answers `no` for it against a `Singleton` (it is a supertype, not a subtype); `call.argument-type-mismatch`
        # reads it to withhold that verdict. `Object`, `BasicObject` and `Kernel` are left out: they mean "any value",
        # and `Object.new` against `singleton(X)` is a real mismatch.
        CLASS_OR_MODULE_NOMINALS = %w[Class Module].freeze
        private_constant :CLASS_OR_MODULE_NOMINALS

        def class_or_module_nominal?(type)
          type.is_a?(Type::Nominal) && type.type_args.empty? && CLASS_OR_MODULE_NOMINALS.include?(type.class_name)
        end
        public :class_or_module_nominal?

        def accepts_nominal_from_singleton(self_type, other_type, mode)
          class_name = Source::Utf8Text.joinable(self_type.class_name)
          other_name = Source::Utf8Text.joinable(other_type.class_name)
          if CLASS_OBJECT_NOMINALS.include?(self_type.class_name)
            return Type::AcceptsResult.yes(
              mode: mode,
              reasons: "Singleton[#{other_name}] is-a #{class_name}"
            )
          end

          Type::AcceptsResult.no(
            mode: mode,
            reasons: "Nominal[#{class_name}] rejects Singleton[#{other_name}]"
          )
        end

        def accepts_nominal_from_class_factory(self_type, other_type, mode)
          if CLASS_OBJECT_NOMINALS.include?(self_type.class_name) && self_type.type_args.empty?
            return Type::AcceptsResult.yes(
              mode: mode,
              reasons: "#{other_type.describe} is-a #{Source::Utf8Text.joinable(self_type.class_name)}"
            )
          end

          if self_type.class_name == "Class" && self_type.type_args.one?
            return accepts_class_factory_instance_arg(self_type.type_args.first, other_type, mode)
          end

          Type::AcceptsResult.no(
            mode: mode,
            reasons: "Nominal[#{self_type.class_name}] rejects #{other_type.class}"
          )
        end

        def accepts_class_factory_instance_arg(formal, factory, mode)
          if factory.class_name
            named = accepts(formal, Type::Combinator.nominal_of(factory.class_name), mode: mode)
            return named.with_reason("matched the factory class name") if named.yes?
          end

          accepts(formal, Type::Combinator.nominal_of(class_factory_base_name(factory)), mode: mode)
            .with_reason("projected the factory instance type")
        end

        def class_factory_base_name(factory)
          factory.is_a?(Type::StructClass) ? "Struct" : "Data"
        end

        def accepts_nominal_from_nominal(self_type, other_type, mode)
          class_result = class_subtype_result(
            target_name: self_type.class_name,
            actual_name: other_type.class_name,
            mode: mode,
            kind: :instance
          )
          return class_result if class_result.no?

          # Parametrized-ancestor projection. When `actual <:= target` holds at the class level but the
          # type-arg arities differ, the actual's parametrization has to be projected into the target's view
          # before the element-wise covariance check. The canonical case is `Hash[K, V] <:= Enumerable[[K,
          # V]]`: Hash carries two type_args, Enumerable carries one, and the inherited parametrization at
          # the Enumerable boundary is `Tuple[K, V]`. RBS encodes this as `include Enumerable[[K, V]]` in
          # `Hash`'s definition.
          projected_other = project_to_target_arity(self_type, other_type) || other_type
          args_result = accepts_nominal_args(self_type, projected_other, mode)
          combine_results(class_result, args_result, mode)
        end

        # Returns `other_type` rewritten so its type_args have the same arity as `self_type.type_args`, or
        # `nil` if no projection is known. Today the Hash → Enumerable and ArithmeticSequence → Enumerator
        # projections are hand-rolled; a general RBS-driven implementation that consults
        # `definition.ancestors[i].args` for arbitrary subclass / module-include relations is the principled
        # follow-up.
        def project_to_target_arity(self_type, other_type)
          return nil if self_type.type_args.size == other_type.type_args.size
          return nil if self_type.type_args.empty? || other_type.type_args.empty?

          if self_type.class_name == "Enumerable" &&
             other_type.class_name == "Hash" &&
             self_type.type_args.size == 1 &&
             other_type.type_args.size == 2
            return Type::Combinator.nominal_of(
              "Hash",
              type_args: [Type::Combinator.tuple_of(*other_type.type_args)]
            )
          end

          project_sequence_to_enumerator(self_type, other_type)
        end

        # `Enumerator::ArithmeticSequence[E]` carries only the element of its `Enumerator[Numeric, void]` superclass
        # (#1794), so against a two-argument `Enumerator` it projects to `Enumerator[E, top]`, `top` being what RBS
        # `void` translates to: `Enumerator[Integer, void]` and `[Integer, untyped]` accept it, as RBS would.
        def project_sequence_to_enumerator(self_type, other_type)
          return nil unless self_type.class_name == "Enumerator" && self_type.type_args.size == 2
          return nil unless other_type.class_name == "Enumerator::ArithmeticSequence" && other_type.type_args.size == 1

          Type::Combinator.nominal_of("Enumerator", type_args: [other_type.type_args.first, Type::Combinator.top])
        end

        def project_tuple_to_nominal(tuple)
          if tuple.elements.empty?
            Type::Combinator.nominal_of(Array)
          else
            Type::Combinator.nominal_of(
              Array,
              type_args: [Type::Combinator.union(*tuple.elements)]
            )
          end
        end

        def project_data_instance_to_nominal(instance)
          Type::Combinator.nominal_of(instance.class_name || "Data")
        end

        def project_struct_instance_to_nominal(instance)
          Type::Combinator.nominal_of(instance.class_name || "Struct")
        end

        def project_hash_shape_to_nominal(shape)
          return Type::Combinator.nominal_of(Hash) if shape.pairs.empty?

          key_types = shape.pairs.keys.map { |k| Type::Combinator.constant_of(k) }
          value_types = shape.pairs.values
          Type::Combinator.nominal_of(
            Hash,
            type_args: [
              Type::Combinator.union(*key_types),
              Type::Combinator.union(*value_types)
            ]
          )
        end

        # Slice 4 phase 2d generic acceptance. Type arguments are treated covariantly element-wise (gradual
        # default; declared variance lands in Slice 5+). When either side has no type_args we are lenient:
        # the absent side is the "raw" form that historically meant "any instantiation", so we keep backward
        # compatibility for call sites that have not yet learned to carry generics.
        def accepts_nominal_args(self_type, other_type, mode)
          shortcut = nominal_args_shortcut(self_type, other_type, mode)
          return shortcut if shortcut

          per_arg = self_type.type_args.zip(other_type.type_args).map do |formal, actual|
            accepts(formal, actual, mode: mode)
          end
          combine_arg_results(per_arg, mode)
        end

        # Returns an `AcceptsResult` for the universal short-circuits (raw self, raw other, arity mismatch)
        # or `nil` when the full element-wise check still has to run.
        def nominal_args_shortcut(self_type, other_type, mode)
          return Type::AcceptsResult.yes(mode: mode, reasons: "self has no type_args") if self_type.type_args.empty?
          if other_type.type_args.empty?
            return Type::AcceptsResult.maybe(
              mode: mode,
              reasons: "other has no type_args; assuming compatible (raw)"
            )
          end

          return nil if self_type.type_args.size == other_type.type_args.size

          Type::AcceptsResult.no(
            mode: mode,
            reasons: "type_args arity mismatch: #{self_type.type_args.size} vs #{other_type.type_args.size}"
          )
        end

        def combine_arg_results(per_arg, mode)
          if per_arg.any?(&:no?)
            return Type::AcceptsResult.no(mode: mode, reasons: "a type_arg is rejected (covariant)")
          end

          if per_arg.any?(&:maybe?)
            Type::AcceptsResult.maybe(mode: mode, reasons: "a type_arg could not be proven accepted")
          else
            Type::AcceptsResult.yes(mode: mode, reasons: "every type_arg accepted (covariant)")
          end
        end

        def combine_results(class_result, args_result, mode)
          combined_trinary = class_result.trinary.and(args_result.trinary)
          Type::AcceptsResult.new(combined_trinary, mode: mode, reasons: class_result.reasons + args_result.reasons)
        end

        def accepts_nominal_from_constant(self_type, constant, mode)
          ruby_class = resolve_class(self_type.class_name)
          return accepts_loaded_class_from_constant(ruby_class, constant, self_type, mode) if ruby_class

          # The host process may not have required the constant's declared self_type (e.g. `BigDecimal`
          # since Ruby 3.4 is no longer a default gem). Fall back to inspecting the value's own class
          # ancestor chain — always loadable because the value already exists. Required for OverloadSelector
          # to reject `Integer#+(BigDecimal) -> BigDecimal` overloads contributed by `bigdecimal`'s RBS
          # reopening when the actual arg is a Constant<Integer>.
          ancestor_names = constant.value.class.ancestors.map(&:name)
          if ancestor_names.include?(self_type.class_name)
            Type::AcceptsResult.yes(
              mode: mode,
              reasons: "Constant value class ancestors include #{self_type.class_name}"
            )
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "Constant value class ancestors exclude #{self_type.class_name}"
            )
          end
        end

        def subtype_result_via_ancestors(actual_class, target_name, mode)
          if actual_class.ancestors.map(&:name).include?(target_name)
            Type::AcceptsResult.yes(
              mode: mode,
              reasons: "#{actual_class.name} ancestors include #{target_name}"
            )
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "#{actual_class.name} ancestors exclude #{target_name} (target unloadable)"
            )
          end
        end

        def accepts_loaded_class_from_constant(ruby_class, constant, self_type, mode)
          result = constant_is_a_result(ruby_class, constant, self_type, mode)
          return result unless result.yes?

          accepts_range_constant_type_arg(self_type, constant, mode) || result
        end

        def constant_is_a_result(ruby_class, constant, self_type, mode)
          if constant.value.is_a?(ruby_class)
            Type::AcceptsResult.yes(mode: mode, reasons: "Constant value is_a?(#{self_type.class_name})")
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "Constant value is not a #{self_type.class_name}"
            )
          end
        end

        # Issue #833 — the single exception to "the type_args of self are ignored for a Constant".
        #
        # A `Constant<Range>` is the one literal that does pin a generic instantiation: the engine
        # builds it only when both endpoints are static, so `Range[T]` CAN be refuted from the literal.
        # Without this, `Nominal[Range, [Integer]]` accepted `0.0...1.0` and `OverloadSelector` pass 1
        # pinned whichever `Range[…]` arm came first in declaration order — for `Kernel#rand` that is
        # `(::Range[Integer]) -> Integer?`, ahead of every Float arm.
        #
        # Returns nil — "no opinion, keep the class-level answer" — outside the envelope: a raw `Range`
        # or any other arity of type_args, and a range the shared reader cannot read endpoints from.
        # A missing endpoint contributes nothing, because a beginless or endless literal inhabits
        # `Range[T]` for every T (`Range[Integer?]` is the common core spelling of the slicing param).
        #
        # Known coarse spot, deliberately not special-cased: a mixed-endpoint literal (`1.0..2`) is
        # rejected by `Range[Integer]` and by `Range[Float]` alike, so overload selection falls through
        # to its gradual pass and then to the first-overload fallback exactly as it did before.
        def accepts_range_constant_type_arg(self_type, constant, mode)
          return nil unless self_type.type_args.size == 1

          endpoints = RangeConstant.literal_endpoints(constant)
          return nil if endpoints.nil?

          element = self_type.type_args.first
          combine_range_endpoint_results(
            endpoints.map { |endpoint| accepts(element, Type::Combinator.constant_of(endpoint), mode: mode) },
            element,
            mode
          )
        end

        def combine_range_endpoint_results(per_endpoint, element, mode)
          if per_endpoint.any?(&:no?)
            Type::AcceptsResult.no(mode: mode, reasons: "a Range endpoint is rejected by #{element.describe}")
          elsif per_endpoint.any?(&:maybe?)
            Type::AcceptsResult.maybe(
              mode: mode,
              reasons: "a Range endpoint could not be proven accepted by #{element.describe}"
            )
          else
            Type::AcceptsResult.yes(mode: mode, reasons: "every Range endpoint accepted by #{element.describe}")
          end
        end

        # IntegerRange[a..b] accepts:
        # - Constant[n] where n is an Integer covered by [a..b];
        # - IntegerRange[c..d] where [c..d] ⊆ [a..b];
        # - Nominal[Integer] only when self is the universal range (`Integer[min..max]`), since otherwise an
        #   arbitrary Integer could fall outside the bound.
        # Anything else is rejected.
        def accepts_integer_range(self_type, other_type, mode)
          case other_type
          when Type::Constant
            accepts_integer_range_from_constant(self_type, other_type, mode)
          when Type::IntegerRange
            accepts_integer_range_from_integer_range(self_type, other_type, mode)
          when Type::Nominal
            accepts_integer_range_from_nominal(self_type, other_type, mode)
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "IntegerRange rejects #{other_type.class}"
            )
          end
        end

        def accepts_integer_range_from_constant(self_type, constant, mode)
          unless constant.value.is_a?(Integer)
            return Type::AcceptsResult.no(
              mode: mode,
              reasons: "IntegerRange rejects non-Integer Constant"
            )
          end

          if self_type.covers?(constant.value)
            Type::AcceptsResult.yes(
              mode: mode,
              reasons: "Constant[#{constant.value}] is in #{self_type.describe}"
            )
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "Constant[#{constant.value}] outside #{self_type.describe}"
            )
          end
        end

        def accepts_integer_range_from_integer_range(self_type, other_range, mode)
          if self_type.lower <= other_range.lower && other_range.upper <= self_type.upper
            Type::AcceptsResult.yes(
              mode: mode,
              reasons: "#{other_range.describe} ⊆ #{self_type.describe}"
            )
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "#{other_range.describe} not contained in #{self_type.describe}"
            )
          end
        end

        def accepts_integer_range_from_nominal(self_type, nominal, mode)
          unless nominal.class_name == "Integer"
            return Type::AcceptsResult.no(
              mode: mode,
              reasons: "IntegerRange rejects Nominal[#{nominal.class_name}]"
            )
          end

          if self_type.universal?
            Type::AcceptsResult.yes(
              mode: mode,
              reasons: "universal IntegerRange accepts Nominal[Integer]"
            )
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "non-universal IntegerRange rejects Nominal[Integer] (could fall outside #{self_type.describe})"
            )
          end
        end

        # ADR-109 WD4 — `FloatRange` accepts:
        # - Constant[f] where f is a Float the range covers (never NaN: `cover?` compares);
        # - FloatRange[c..d] whose canonical closed bounds sit inside self's.
        # `Nominal[Float]` is never accepted, not even by the universal range: an arbitrary Float may be
        # NaN, and the universal range is exactly "every Float except NaN".
        def accepts_float_range(self_type, other_type, mode)
          case other_type
          when Type::Constant
            accepts_float_range_from_constant(self_type, other_type, mode)
          when Type::FloatRange
            accepts_float_range_from_float_range(self_type, other_type, mode)
          when Type::Nominal
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "#{self_type.describe} rejects Nominal[#{other_type.class_name}] (could be NaN or fall outside)"
            )
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "FloatRange rejects #{other_type.class}"
            )
          end
        end

        def accepts_float_range_from_constant(self_type, constant, mode)
          unless constant.value.is_a?(Float)
            return Type::AcceptsResult.no(
              mode: mode,
              reasons: "FloatRange rejects non-Float Constant"
            )
          end

          if self_type.covers?(constant.value)
            Type::AcceptsResult.yes(
              mode: mode,
              reasons: "Constant[#{constant.value}] is in #{self_type.describe}"
            )
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "Constant[#{constant.value}] outside #{self_type.describe}"
            )
          end
        end

        def accepts_float_range_from_float_range(self_type, other_range, mode)
          if self_type.min <= other_range.min && other_range.canonical_max <= self_type.canonical_max
            Type::AcceptsResult.yes(
              mode: mode,
              reasons: "#{other_range.describe} ⊆ #{self_type.describe}"
            )
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "#{other_range.describe} not contained in #{self_type.describe}"
            )
          end
        end

        # `Difference[base, removed]` accepts another type X when the base accepts X *and* X's value set is
        # provably disjoint from `removed`. The disjointness test is the subtle part — it is NOT the same as
        # `removed.accepts(X)`, because `Nominal[String]` includes `""` even though `Constant[""]` does not
        # "accept" `Nominal[String]`. The conservative rule here: we can prove disjointness only when X is a
        # carrier whose value set is visibly apart from `removed` — a `Constant` (compare values directly),
        # another `Difference` with the same removed value (already exhibits the disjointness), an
        # `IntegerRange` that skips an Integer removed value, a `Tuple` whose fixed arity differs from a
        # removed `Tuple`, a `HashShape` with a required key a closed removed `HashShape` cannot hold, or a
        # `Refined` whose predicate recogniser rejects the removed `Constant`. The range, tuple and shape
        # arms cover the empty witnesses of `non-zero-int`, `non-empty-array[T]` and
        # `non-empty-hash[K, V]`; the `Refined` arm is what lets `non-empty-string` accept
        # `decimal-int-string`, which can never hold `""`. Any other carrier — a Nominal above all — is no
        # proof and the difference rejects it under gradual mode, even where its values happen to exclude
        # `removed`. A Union or Intersection argument never reaches this rule whole: `accepts` splits it
        # into members first.
        def accepts_difference(self_type, other_type, mode)
          base_result = accepts(self_type.base, other_type, mode: mode)
          return base_result if base_result.no?

          unless provably_disjoint_from_removed?(other_type, self_type.removed)
            return Type::AcceptsResult.no(
              mode: mode,
              reasons: "#{self_type.describe} cannot prove #{other_type.class} excludes the removed value"
            )
          end

          base_result.with_reason("#{self_type.describe}: base accepts and removed is disjoint")
        end

        def provably_disjoint_from_removed?(other_type, removed)
          case other_type
          when Type::Constant
            !(removed.is_a?(Type::Constant) && removed.value == other_type.value)
          when Type::Difference
            # `Difference[A, R].accepts(Difference[B, R])`: the other carrier already excludes `R` at its
            # difference layer, so the disjointness is exhibited regardless of how `B` (its base) relates to
            # `R`. We do NOT recurse into `other_type.base` because that would always fail (a Nominal base
            # contains the removed value).
            other_type.removed == removed
          when Type::Intersection
            # Disjointness is monotonic over Intersection: if any member is provably disjoint from
            # `removed`, the meet is too.
            other_type.members.any? { |m| provably_disjoint_from_removed?(m, removed) }
          when Type::IntegerRange
            integer_range_excludes_removed?(other_type, removed)
          when Type::Tuple
            # A Tuple's arity is fixed, so it shares no inhabitant with a Tuple of another arity — the
            # zero-arity witness `non-empty-array[T]` removes included.
            removed.is_a?(Type::Tuple) && removed.elements.size != other_type.elements.size
          when Type::HashShape
            hash_shape_excludes_removed?(other_type, removed)
          when Type::Refined
            refined_excludes_removed?(other_type, removed)
          end
        end

        def integer_range_excludes_removed?(range, removed)
          removed.is_a?(Type::Constant) && removed.value.is_a?(Integer) && !range.covers?(removed.value)
        end

        # A predicate refinement excludes the removed value when its recogniser rejects the removed
        # constant outright — `decimal-int-string` can never hold `""`. `matches?` answers nil for a
        # predicate the registry does not know, and nil is no proof, so the comparison is `== false`
        # rather than `!`.
        def refined_excludes_removed?(refined, removed)
          removed.is_a?(Type::Constant) && refined.matches?(removed.value) == false
        end

        # Every inhabitant of `shape` holds each of its required keys, and a closed `removed` shape holds no
        # key outside its pairs, so one required key `removed` does not list makes the two disjoint. Against
        # the closed `{}` witness `non-empty-hash[K, V]` removes, that is any required key; an optional key
        # proves nothing, since the shape is inhabited without it.
        def hash_shape_excludes_removed?(shape, removed)
          return false unless removed.is_a?(Type::HashShape) && removed.closed?

          shape.required_keys.any? { |key| !removed.pairs.key?(key) }
        end

        # `Refined[base, predicate]` accepts another type X when the base accepts the *base* of X *and* X is
        # provably contained in the predicate's value set. The base check is delegated to
        # `accepts(self.base, X.base)` so handlers like `accepts_nominal` see Nominal-vs-Nominal and return
        # their normal answer (`accepts_nominal` projects a `Refined` / `Difference` other onto its base,
        # which is what makes the comparison meaningful).
        #
        # Provability rules in gradual mode (the conservative analogue of `accepts_difference`):
        #
        # - X is a `Refined` with the *same* predicate_id — exact predicate match, accept.
        # - X is a `Constant` whose value the predicate's recogniser accepts — the value is statically
        #   contained, accept. A recognised non-match is `:no`.
        # - Anything else (Nominal, Union, IntegerRange, Difference) — predicate-subset cannot be proven
        #   without a runtime test, so reject under gradual mode rather than degrade to `:maybe`. Mirrors the
        #   `accepts_difference` policy.
        def accepts_refined(self_type, other_type, mode)
          case other_type
          when Type::Refined then accepts_refined_from_refined(self_type, other_type, mode)
          when Type::Constant then accepts_refined_from_constant(self_type, other_type, mode)
          else accepts_refined_other_shape(self_type, other_type, mode)
          end
        end

        def accepts_refined_from_refined(self_type, other_type, mode)
          base_result = accepts(self_type.base, other_type.base, mode: mode)
          return base_result if base_result.no?

          if other_type.predicate_id == self_type.predicate_id
            base_result.with_reason("matching predicate :#{self_type.predicate_id}")
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "predicate mismatch: :#{self_type.predicate_id} vs :#{other_type.predicate_id}"
            )
          end
        end

        def accepts_refined_from_constant(self_type, constant, mode)
          base_result = accepts(self_type.base, constant, mode: mode)
          return base_result if base_result.no?

          case self_type.matches?(constant.value)
          when true
            base_result.with_reason("Constant value satisfies :#{self_type.predicate_id}")
          when false
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "Constant value fails :#{self_type.predicate_id}"
            )
          else
            Type::AcceptsResult.maybe(
              mode: mode,
              reasons: "predicate :#{self_type.predicate_id} not in registry"
            )
          end
        end

        def accepts_refined_other_shape(self_type, other_type, mode)
          base_result = accepts(self_type.base, other_type, mode: mode)
          return base_result if base_result.no?

          Type::AcceptsResult.no(
            mode: mode,
            reasons: "#{self_type.describe} cannot prove #{other_type.class} satisfies " \
                     ":#{self_type.predicate_id}"
          )
        end

        # `Intersection[M1, M2, …]` accepts X iff *every* member accepts X — the meet of value sets is
        # contained iff the candidate is contained in each. Conjunctive combine: any `:no` makes the result
        # `:no`, any `:maybe` without a `:no` makes the result `:maybe`, all `:yes` makes the result `:yes`.
        # The 0-member case is unreachable because `Combinator.intersection` collapses empty intersections
        # to `Top`.
        def accepts_intersection(self_type, other_type, mode)
          per_member = self_type.members.map { |m| accepts(m, other_type, mode: mode) }

          if per_member.any?(&:no?)
            return Type::AcceptsResult.no(
              mode: mode,
              reasons: "an intersection member rejected #{other_type.class}"
            )
          end

          if per_member.any?(&:maybe?)
            Type::AcceptsResult.maybe(
              mode: mode,
              reasons: "an intersection member could not be proven accepted"
            )
          else
            Type::AcceptsResult.yes(
              mode: mode,
              reasons: "every intersection member accepted #{other_type.class}"
            )
          end
        end

        # Constant[v] accepts Constant[v'] with structurally equal value, and the plain nominal of a class whose
        # only instance is `v`. Any other type is rejected (modulo the universal Bot/Dynamic short-circuits
        # already applied upstream).
        def accepts_constant(self_type, other_type, mode)
          if other_type.is_a?(Type::Constant) && self_type == other_type
            Type::AcceptsResult.yes(mode: mode, reasons: "structural literal match")
          elsif sole_instance_nominal?(self_type, other_type)
            Type::AcceptsResult.yes(mode: mode, reasons: "#{other_type.class_name} has no instance but the literal")
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "Constant[#{self_type.value.inspect}] rejects #{other_type.class}"
            )
          end
        end

        # `true`, `false` and `nil` are the only instances of their classes, so `FalseClass` holds exactly the
        # values `false` holds. Read apart, `Array.new(n, false)`, typed `Array[FalseClass]` through the
        # `[T] (Integer, T)` binding, failed a declared `-> Array[bool]` and fired `def.return-type-mismatch` on
        # correct code.
        SOLE_INSTANCE_CLASSES = { true => "TrueClass", false => "FalseClass", nil => "NilClass" }.freeze
        private_constant :SOLE_INSTANCE_CLASSES

        def sole_instance_nominal?(constant, other_type)
          other_type.is_a?(Type::Nominal) && other_type.type_args.empty? &&
            SOLE_INSTANCE_CLASSES.key?(constant.value) && SOLE_INSTANCE_CLASSES[constant.value] == other_type.class_name
        end

        # Tuple[A1..An] accepts:
        # - Tuple[B1..Bn] when arities match and each Ai accepts Bi (covariant per-position).
        # - An `Array[E]` (see {#array_element_verdict}): maybe, or no on an element contradiction.
        # - Anything else: no.
        def accepts_tuple(self_type, other_type, mode)
          unless other_type.is_a?(Type::Tuple)
            return array_element_verdict(self_type, other_type, mode) if array_carrier?(other_type)

            return Type::AcceptsResult.no(
              mode: mode,
              reasons: "Tuple does not accept #{other_type.class}"
            )
          end

          if self_type.elements.size != other_type.elements.size
            return Type::AcceptsResult.no(
              mode: mode,
              reasons: "tuple arity mismatch: #{self_type.elements.size} vs #{other_type.elements.size}"
            )
          end

          per_element = self_type.elements.zip(other_type.elements).map do |formal, actual|
            accepts(formal, actual, mode: mode)
          end
          combine_arg_results(per_element, mode)
        end

        # An `Array` nominal, directly or as the base of a `Difference` (`non-empty-array[E]`). Its arity is
        # unknown, so a tuple cannot reject it on length: `URI.encode_www_form` takes
        # `Enumerable[[_ToS, _ToS]]` and is handed the `Array[Array[String]]` that `URI.decode_www_form`
        # answers. An `Array` subclass is not read, as {#gradual_hash?} does not read a `Hash` subclass.
        def array_carrier?(type)
          nominal = type.is_a?(Type::Difference) ? type.base : type
          nominal.is_a?(Type::Nominal) && nominal.class_name == "Array"
        end

        # `maybe`, unless the element type rules the tuple out at any length: some position accepts no member
        # of `E` (`[Integer, Integer]` never takes an `Array[String]`). A raw `Array` stays `maybe`, and so does
        # an element with a gradual arm, since no position rejects a `Dynamic` member. The accepted cost (ADR-5)
        # is that a wrong-length `Array[E]` passed or returned where a tuple is declared goes unreported.
        def array_element_verdict(self_type, other_type, mode)
          nominal = other_type.is_a?(Type::Difference) ? other_type.base : other_type
          element = nominal.type_args.first
          unless element.nil?
            members = ContentJoin.union_members(element)
            refused = self_type.elements.find do |formal|
              members.all? { |member| accepts(formal, member, mode: mode).no? }
            end
            if refused
              return Type::AcceptsResult.no(
                mode: mode,
                reasons: "tuple member #{refused.describe(:short)} rejects #{element.describe(:short)}"
              )
            end
          end

          unread_shape_maybe(mode, "tuple arity unknown for #{other_type.describe(:short)}", :array)
        end

        # HashShape{k1: T1, ...} accepts another HashShape when every required key of self is required on
        # the other side and Ti accepts Ui (depth covariant). Optional keys may be absent on the other side;
        # when present, their values are checked. A closed self rejects known extra keys, and answers at most
        # `maybe` for an open source: `h = { a: 1 }; h.default = 0` reopens a shape whose key set is still
        # exactly the literal's. Other types are rejected, except a `Hash` with a gradual arm (see
        # {#gradual_hash?}); the converse direction (a Nominal accepting a HashShape) is handled by
        # `accepts_nominal` via projection.
        def accepts_hash_shape(self_type, other_type, mode)
          unless other_type.is_a?(Type::HashShape)
            return gradual_hash_verdict(self_type, other_type, mode) if gradual_hash?(other_type)

            return Type::AcceptsResult.no(
              mode: mode,
              reasons: "HashShape does not accept #{other_type.class}"
            )
          end

          missing = self_type.required_keys.reject { |key| other_type.required_key?(key) }
          return hash_shape_no(mode, "HashShape missing required keys: #{missing.inspect}") unless missing.empty?

          if self_type.closed?
            extra = other_type.pairs.keys - self_type.pairs.keys
            unless extra.empty?
              return hash_shape_no(mode, "HashShape closed target rejects extra keys: #{extra.inspect}")
            end
          end

          per_entry = hash_shape_entry_results(self_type, other_type, mode)
          result = combine_arg_results(per_entry, mode)
          return result unless result.yes? && self_type.closed? && other_type.open?

          unread_shape_maybe(mode, "HashShape closed target cannot check open source", :hash)
        end

        # A `Hash` nominal — directly or as the base of a `Difference` (`non-empty-hash[K, V]`) — that is raw or
        # carries a `Dynamic` arm in a type argument. A hash literal with a `**splat` entry carries the arm by
        # design, `Hash.new` filled key by key reads as the raw `Hash`, and a declared `Hash[Symbol, untyped]`
        # is the author saying the hash may hold anything (the reading `MutationRejoin#regrowable_carrier?`
        # gives a declared gradual arm). The runtime value may then hold exactly the record's keys, so a shape
        # cannot reject it on the arm's account, the way `Hash[K, V]` accepts a raw `Hash` as maybe. A `Hash`
        # subclass is not read: its entries need not be the record's (`HashWithIndifferentAccess` stores String
        # keys).
        def gradual_hash?(type)
          nominal = type.is_a?(Type::Difference) ? type.base : type
          nominal.is_a?(Type::Nominal) && nominal.class_name == "Hash" &&
            (nominal.type_args.empty? || nominal.type_args.any? { |arg| gradual_arm?(arg) })
        end

        # `maybe`, unless an argument without a gradual arm already rules the record out: a precise `K` that
        # rejects a required key (`Hash[String, untyped]` never holds `:a`), or a precise `V` none of whose
        # members a required key's type accepts.
        def gradual_hash_verdict(self_type, other_type, mode)
          nominal = other_type.is_a?(Type::Difference) ? other_type.base : other_type
          key_type, value_type = nominal.type_args
          missing = unholdable_keys(self_type, key_type, mode)
          return hash_shape_no(mode, "Hash key type cannot hold required keys: #{missing.inspect}") if missing.any?

          refused = refused_value_keys(self_type, value_type, mode)
          return hash_shape_no(mode, "Hash value type refused for required keys: #{refused.inspect}") if refused.any?

          unread_shape_maybe(mode, "HashShape cannot check #{other_type.describe(:short)}", :hash)
        end

        def unholdable_keys(self_type, key_type, mode)
          return [] if key_type.nil? || gradual_arm?(key_type)

          self_type.required_keys.select { |key| key_type.accepts(Type::Combinator.constant_of(key), mode: mode).no? }
        end

        def refused_value_keys(self_type, value_type, mode)
          return [] if value_type.nil? || gradual_arm?(value_type)

          members = ContentJoin.union_members(value_type)
          self_type.required_keys.select do |key|
            formal = self_type.pairs.fetch(key)
            members.all? { |member| accepts(formal, member, mode: mode).no? }
          end
        end

        def gradual_arm?(type) = ContentJoin.union_members(type).any?(Type::Dynamic)

        def hash_shape_entry_results(self_type, other_type, mode)
          self_type.pairs.filter_map do |key, formal|
            next unless other_type.pairs.key?(key)

            accepts(formal, other_type.pairs.fetch(key), mode: mode)
          end
        end

        def hash_shape_no(mode, reason)
          Type::AcceptsResult.no(mode: mode, reasons: reason)
        end

        def accepts_result(self_type, other_type, mode)
          case other_type
          when Type::Result
            combine_arg_results(
              [
                accepts(self_type.ok_type, other_type.ok_type, mode: mode),
                accepts(self_type.err_type, other_type.err_type, mode: mode)
              ],
              mode
            )
          when Type::Nominal
            cls = other_type.class_name.sub(/\A::/, "")
            if %w[Dry::Monads::Result Result].include?(cls) && other_type.type_args.size == 2
              combine_arg_results(
                [
                  accepts(self_type.ok_type, other_type.type_args[0], mode: mode),
                  accepts(self_type.err_type, other_type.type_args[1], mode: mode)
                ],
                mode
              )
            else
              Type::AcceptsResult.no(mode: mode, reasons: "Result does not accept Nominal[#{other_type.class_name}]")
            end
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "Result does not accept #{other_type.class}"
            )
          end
        end

        def accepts_maybe(self_type, other_type, mode)
          case other_type
          when Type::Maybe
            accepts(self_type.value_type, other_type.value_type, mode: mode)
          when Type::Nominal
            cls = other_type.class_name.sub(/\A::/, "")
            if %w[Dry::Monads::Maybe Maybe].include?(cls) && other_type.type_args.size == 1
              accepts(self_type.value_type, other_type.type_args[0], mode: mode)
            else
              Type::AcceptsResult.no(mode: mode, reasons: "Maybe does not accept Nominal[#{other_type.class_name}]")
            end
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "Maybe does not accept #{other_type.class}"
            )
          end
        end

        def accepts_class_factory(self_type, other_type, mode)
          Type::AcceptsResult.no(
            mode: mode,
            reasons: "#{self_type.describe} rejects #{other_type.class}"
          )
        end

        # Uses Ruby's actual class hierarchy via Object.const_get to answer "is D a subclass of C?" for core,
        # stdlib, and application classes. When either name fails to resolve we surface "maybe": the caller
        # (overload selector) treats yes/maybe identically, so the conservative answer keeps overload
        # coverage intact. RbsHierarchy exists but this path does not yet consult it; migration to an
        # RBS-driven lookup is deferred. A `:no` against an ancestor only RBS declares (`RBS_ONLY_ANCESTORS`) is
        # withheld as `:maybe` (#3321).
        def class_subtype_result(target_name:, actual_name:, mode:, kind:)
          return Type::AcceptsResult.yes(mode: mode, reasons: "exact name match") if target_name == actual_name

          result = host_class_subtype_result(target_name: target_name, actual_name: actual_name, mode: mode, kind: kind)
          return result unless result.no? && rbs_only_ancestor?(actual_name, target_name)

          # #3321 — the analyzer process's own hierarchy cannot refute an ancestor RBS declares and Ruby's hierarchy
          # lacks: `rigor check` requires `tempfile`, whose `Tempfile < Delegator`, while the RBS declares
          # `class Tempfile < File`. A `:no` here would report a `Tempfile` passed where `IO` is declared.
          Type::AcceptsResult.maybe(
            mode: mode,
            reasons: "RBS declares #{Source::Utf8Text.joinable(target_name)} an ancestor of " \
                     "#{Source::Utf8Text.joinable(actual_name)}; the host hierarchy does not (#{kind})"
          )
        end

        def rbs_only_ancestor?(actual_name, target_name)
          ancestors = Environment::MemberConsistency::RbsProof::RBS_ONLY_ANCESTORS[actual_name.to_s.delete_prefix("::")]
          !ancestors.nil? && ancestors.include?(target_name.to_s.delete_prefix("::"))
        end

        def host_class_subtype_result(target_name:, actual_name:, mode:, kind:)
          target_class = resolve_class(target_name)
          actual_class = resolve_class(actual_name)
          # When only `actual` resolves, we can still rule out `actual <:= target` by inspecting `actual`'s
          # ancestor chain. The canonical case: `target=BigDecimal` is not loadable in the host process (no
          # `require` in rigor's own runtime), but `actual=Integer` IS, and Integer's ancestors do not
          # include `BigDecimal`, so the subtype relation MUST be `:no` rather than the conservative
          # `:maybe`. The reverse asymmetry (target resolves, actual doesn't) does not let us conclude
          # anything — the unloaded `actual` could be an unrelated class or a subclass of `target` we can't
          # see, so we still answer `:maybe` there.
          return subtype_result_via_ancestors(actual_class, target_name, mode) if target_class.nil? && actual_class

          actual = Source::Utf8Text.joinable(actual_name)
          target = Source::Utf8Text.joinable(target_name)
          if target_class.nil? || actual_class.nil?
            return Type::AcceptsResult.maybe(
              mode: mode,
              reasons: "subtype check unresolved (#{kind}: #{actual} <= #{target})"
            )
          end

          if actual_class <= target_class
            Type::AcceptsResult.yes(
              mode: mode,
              reasons: "#{actual} <= #{target} via Ruby hierarchy"
            )
          else
            Type::AcceptsResult.no(
              mode: mode,
              reasons: "#{actual} is not a subclass of #{target}"
            )
          end
        end

        # Resolves a class name taken from the analysed program without triggering `const_missing`
        # or executing a pending autoload.
        #
        # `const_defined?(part, false)` answers true for a REGISTERED-BUT-NOT-YET-TRIGGERED autoload,
        # so on its own it does not mean "already in memory" and `const_get` would execute the target
        # file inside the analyzer. `Module#autoload?` separates the two: it returns the registered
        # path while the autoload is pending and nil once it has run, so declining on it declines
        # exactly the dangerous case and still resolves a class genuinely loaded ([#680], [#689]).
        #
        # The rescue catches `StandardError`, `ScriptError` and `SystemExit`. `Interrupt`,
        # `SignalException` and `NoMemoryError` stay uncaught on purpose.
        def resolve_class(name)
          return nil unless name.is_a?(::String)

          parts = class_name_parts(name)
          return nil if parts.empty?

          mod = ::Object
          parts.each do |part|
            return nil unless mod.is_a?(::Module) && mod.const_defined?(part, false)
            return nil if mod.autoload?(part)

            mod = mod.const_get(part, false)
          end
          mod.is_a?(::Module) ? mod : nil
        rescue ::StandardError, ::ScriptError, ::SystemExit
          nil
        end

        # #775 — the split of a class name is a pure function of the string, and the subtype check asks it
        # twice per Nominal-vs-Nominal comparison (~370k times on the lib self-check) for the same few
        # hundred names. Only the split is memoised; the constant walk above still runs every time, so a
        # class loaded (or a spec constant removed) after the first ask is answered by the live tree.
        def class_name_parts(name)
          @class_name_parts[name] ||= name.delete_prefix("::").split("::").freeze
        end
      end
      @class_name_parts = {}
    end
  end
end
