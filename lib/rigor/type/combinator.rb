# frozen_string_literal: true

require_relative "top"
require_relative "bot"
require_relative "dynamic"
require_relative "nominal"
require_relative "singleton"
require_relative "constant"
require_relative "integer_range"
require_relative "float_range"
require_relative "tuple"
require_relative "hash_shape"
require_relative "data_class"
require_relative "data_instance"
require_relative "union"
require_relative "difference"
require_relative "refined"
require_relative "intersection"
require_relative "bound_method"
require_relative "../inference/budget_trace"
require_relative "../inference/flow_tracer"

module Rigor
  module Type
    # Factory entry point that routes every public construction through the deterministic normalization
    # rules. Production code paths MUST go through Rigor::Type::Combinator. Direct constructor calls are
    # an internal escape hatch for tests and for combinator's own implementation.
    #
    # See docs/internal-spec/internal-type-api.md and docs/type-specification/normalization.md.
    module Combinator # rubocop:disable Metrics/ModuleLength
      module_function

      def top
        Top.instance
      end

      def bot
        Bot.instance
      end

      # ADR-15 Phase 4b.x — read the eagerly-allocated `@untyped` ivar instead of `||=`. The
      # singleton-class `@untyped = Dynamic.new(top)` initializer runs at module body (below) on the main
      # Ractor at load time. Workers READ the populated ivar without performing the lazy write that
      # non-main Ractors are forbidden from doing.
      def untyped
        @untyped
      end

      # ADR-130 WD2 — the parity predicate. Every site that keys a leniency on `untyped` asks this instead of testing
      # a `Dynamic`'s facet for `Top` or comparing with {untyped}, so a value whose facet parity erases
      # ({erased_facet?}) reads as `untyped` everywhere but member dispatch. `spec/rigor/type/untyped_parity_spec.rb`
      # flags the raw spellings it knows outside this module. True for `Dynamic[top]` and for a plugin-interface
      # value, `Dynamic[Rigor::Plugin::_Scope]`.
      def untyped?(type)
        return false unless type.is_a?(Dynamic)

        facet = type.static_facet
        facet.is_a?(Top) || erased_facet?(facet)
      end

      # ADR-130 WD1 — true for a `Dynamic` facet that parity reads as `top`: the `Rigor::Plugin` interface carrier
      # ({Interface}). {untyped?} answers true for it, and {merge_erased_members} merges it with `Dynamic[top]`.
      # `spec/rigor/type/combinator_facet_erasure_spec.rb` also drives the merge through a stub facet. An engine
      # hook, not public API.
      def erased_facet?(facet)
        facet.is_a?(Interface)
      end
      private_class_method :erased_facet?

      # Wraps the static facet in a Dynamic[T] carrier. Idempotent on the static facet so
      # Dynamic[Dynamic[T]] collapses to Dynamic[T] per the value-lattice algebra.
      def dynamic(static_facet)
        return untyped if static_facet.equal?(top)

        facet = static_facet.is_a?(Dynamic) ? static_facet.static_facet : static_facet
        return untyped if facet.is_a?(Top)

        Dynamic.new(facet)
      end

      # Constructs a Nominal type. Slice 4 phase 2d accepts an optional `type_args:` array, an ordered
      # list of Rigor::Type values that carry the receiver's generic instantiation (`Array[Integer]` is
      # `Nominal["Array", [Nominal["Integer"]]]`). Omitting the keyword produces the raw form
      # `Nominal["Array"]`, which is structurally distinct from any applied form.
      def nominal_of(class_name_or_object, type_args: Nominal::EMPTY_TYPE_ARGS)
        Nominal.new(resolve_class_name(class_name_or_object), type_args)
      end

      # Issue #3847 — `nominal` as a value whose singleton may hold methods its class does not declare.
      def singleton_opened(nominal)
        OpenedNominal.new(nominal.class_name, nominal.type_args)
      end

      def singleton_of(class_name_or_object)
        Singleton.new(resolve_class_name(class_name_or_object))
      end

      # #775 — `nil`, `true` and `false` are interned: a Constant is an immutable value, and these three
      # are built on every optional translation, nil check and predicate fold (~200k of the ~210k Constant
      # constructions on the lib self-check), so one shared instance each is unobservable and free.
      def constant_of(value)
        case value
        when nil then NIL_CONSTANT
        when true then TRUE_CONSTANT
        when false then FALSE_CONSTANT
        else Constant.new(value)
        end
      end

      # Widens every value-pinned (`Constant`) constituent of `type` to its nominal base (`Constant[1]` ->
      # `Nominal["Integer"]`), recursing through unions and leaving non-pinned constituents untouched.
      # `Constant[nil]` is preserved (no nominal base of interest). Shared by the ADR-55 recursive-return
      # fixpoint and the ADR-56 block / loop-body fixpoint (`BodyFixpoint`) to force convergence on the
      # final permitted iteration.
      def widen_value_pinned(type)
        case type
        when Constant
          type.value.nil? ? type : nominal_of(type.value.class.name)
        when Refined
          # A refinement (`non-empty-string`) is a value-narrowed nominal; widen it to its base so an
          # accumulator whose per-pass result is a bounded refinement converges on the final iteration
          # rather than flooring to `Dynamic[top]` (ADR-56).
          widen_value_pinned(type.base)
        when IntegerRange
          # `Integer[1..6]` is likewise a value-narrowed `Integer` (it erases to `Integer` in RBS); widen it
          # so a bounded-int accumulator converges (ADR-56).
          nominal_of("Integer")
        when FloatRange
          nominal_of("Float")
        when Union
          union(*type.members.map { |member| widen_value_pinned(member) })
        else
          type
        end
      end

      # `Object#method(:name)` carrier. Stores the bound `(receiver, method_name)` pair so the dispatcher
      # can substitute the original dispatch at `.call` / `.()` / `[]` time. See {Type::BoundMethod}.
      def bound_method_of(receiver_type, method_name)
        BoundMethod.new(receiver_type: receiver_type, method_name: method_name)
      end

      # Bounded-integer carrier. Each bound is either an `Integer` or one of `:neg_infinity` /
      # `:pos_infinity` (sentinels exposed as `IntegerRange::NEG_INFINITY` / `POS_INFINITY`).
      def integer_range(min, max)
        IntegerRange.new(min, max)
      end

      # Convenience aliases for the most common bounded shapes. The named alias survives roundtrip
      # through `describe` for nicer human-facing output.
      def positive_int
        IntegerRange.new(1, IntegerRange::POS_INFINITY)
      end

      def non_negative_int
        IntegerRange.new(0, IntegerRange::POS_INFINITY)
      end

      def negative_int
        IntegerRange.new(IntegerRange::NEG_INFINITY, -1)
      end

      def non_positive_int
        IntegerRange.new(IntegerRange::NEG_INFINITY, 0)
      end

      def universal_int
        IntegerRange.new(IntegerRange::NEG_INFINITY, IntegerRange::POS_INFINITY)
      end

      # ADR-109 WD4 — `Float[min..max]` / `Float[min...max]`. Bounds are non-NaN Floats; the infinities
      # are ordinary bounds. Raises on an empty range (the payload builder declines before reaching
      # here).
      def float_range(min, max, exclude_end: false)
        FloatRange.new(min, max, exclude_end: exclude_end)
      end

      # Every Float except NaN: `Float[-Float::INFINITY..]`.
      def non_nan_float
        FloatRange.new(-Float::INFINITY, Float::INFINITY)
      end

      # Every Float except NaN and the infinities: `Float[-Float::MAX..Float::MAX]`.
      def finite_float
        FloatRange.new(-Float::MAX, Float::MAX)
      end

      # Point-removal refinement carrier (ADR-3 OQ3 Option C). Use `non_empty_string` / `non_zero_int` /
      # `non_empty_array` / `non_empty_hash` for the imported built-in shapes; raw `difference(base,
      # removed)` for ad-hoc refinements an `RBS::Extended` annotation introduces.
      def difference(base, removed)
        Difference.new(base, removed)
      end

      def non_empty_string
        Difference.new(nominal_of("String"), constant_of(""))
      end

      def non_zero_int
        Difference.new(nominal_of("Integer"), constant_of(0))
      end

      # `non-empty-array[T]` requires the element type so the `Nominal[Array, [T]]` projection through
      # Array#first / #last keeps element precision intact. The default `Top` admits any array element
      # when the caller does not have a more specific element type.
      def non_empty_array(element = top)
        Difference.new(
          nominal_of("Array", type_args: [element]),
          tuple_of
        )
      end

      def non_empty_hash(key = top, value = top)
        Difference.new(
          nominal_of("Hash", type_args: [key, value]),
          hash_shape_of({})
        )
      end

      # Predicate-subset refinement carrier (ADR-3 OQ3 Option C, second half). Use `lowercase_string` /
      # `uppercase_string` / `numeric_string` for the imported built-in shapes; raw `refined(base,
      # predicate_id)` for ad-hoc refinements introduced by an `RBS::Extended` annotation or a
      # plugin-contributed predicate.
      def refined(base, predicate_id)
        Refined.new(base, predicate_id)
      end

      def lowercase_string
        Refined.new(nominal_of("String"), :lowercase)
      end

      # Complement of `lowercase-string`: a `String` with at least one non-lowercase character (i.e. `v !=
      # v.downcase`). Registered as the paired complement of `:lowercase` in {Refined::COMPLEMENT_PAIRS}
      # so `~lowercase-string` narrows to this carrier instead of falling back to `Difference[String,
      # lowercase-string]`.
      def non_lowercase_string
        Refined.new(nominal_of("String"), :not_lowercase)
      end

      def uppercase_string
        Refined.new(nominal_of("String"), :uppercase)
      end

      # Complement of `uppercase-string`: a `String` with at least one non-uppercase character. Paired
      # with `:uppercase` in {Refined::COMPLEMENT_PAIRS}.
      def non_uppercase_string
        Refined.new(nominal_of("String"), :not_uppercase)
      end

      def numeric_string
        Refined.new(nominal_of("String"), :numeric)
      end

      # Complement of `numeric-string`: a `String` that is not accepted by Rigor's Ruby numeric-string
      # predicate (contains at least one non-digit, has a malformed numeric form, etc.). Paired with
      # `:numeric` in {Refined::COMPLEMENT_PAIRS}.
      def non_numeric_string
        Refined.new(nominal_of("String"), :not_numeric)
      end

      def decimal_int_string
        Refined.new(nominal_of("String"), :decimal_int)
      end

      def octal_int_string
        Refined.new(nominal_of("String"), :octal_int)
      end

      def hex_int_string
        Refined.new(nominal_of("String"), :hex_int)
      end

      # `literal-string` — a `String` that is statically known to come from a source-code literal (or a
      # composition of literals). Interpolation `"#{...}"` and `+` / `*` composition keep
      # the flow (see {literal_string_compatible?}). Every `Constant<String>` is implicitly
      # literal-string-compatible; the carrier exists for cases where the concrete value is unknown but
      # literal-ness has been established (an RBS::Extended `return: literal-string` annotation, or
      # interpolation over literal-bearing parts).
      def literal_string
        Refined.new(nominal_of("String"), :literal_string)
      end

      # `non-empty-literal-string` = `non-empty-string ∩ literal-string`. Composes the point-removal half
      # (`Difference[String, ""]`) with the predicate-subset half. Both members erase to `String`.
      def non_empty_literal_string
        intersection(non_empty_string, literal_string)
      end

      # Recognises the carriers that participate in literal-string flow tracking: any `Constant<String>`
      # (constants are literal by construction), the `literal-string` Refined carrier, an `Intersection`
      # containing `literal-string`, or a `Union` whose every member qualifies. Used by
      # `ExpressionTyper::Composites.type_of_interpolated_string` and the `LiteralStringFolding` dispatcher tier so
      # propagation through interpolation and `+`/`*` composition stays consistent.
      def literal_string_compatible?(type)
        case type
        when Constant then type.value.is_a?(String)
        when Refined then literal_string_carrier?(type)
        when Intersection then type.members.any? { |m| literal_string_compatible?(m) }
        when Union then type.members.all? { |m| literal_string_compatible?(m) }
        else false
        end
      end

      def literal_string_carrier?(refined)
        refined.predicate_id == :literal_string &&
          refined.base.is_a?(Nominal) &&
          refined.base.class_name == "String"
      end

      # Returns true when `type` is statically known to be a non-empty String — i.e. its value can never
      # be `""`. Used at String binary-operator dispatch sites to propagate the non-empty guarantee
      # through `+` and `*`.
      #
      # - `Constant[s]` where `s != ""` — a concrete non-empty literal.
      # - `Difference[Nominal[String], Constant[""]]` — the canonical `non-empty-string` carrier.
      # - `Intersection[…]` — any member suffices (set-theoretic subset).
      # - `Union[…]` — all members must qualify (the join may include "").
      def non_empty_string_compatible?(type)
        case type
        when Constant then type.value.is_a?(String) && !type.value.empty?
        when Difference then non_empty_string_difference?(type)
        when Intersection then type.members.any? { |m| non_empty_string_compatible?(m) }
        when Union then !type.members.empty? && type.members.all? { |m| non_empty_string_compatible?(m) }
        else false
        end
      end

      def non_empty_string_difference?(diff)
        return false unless diff.base.is_a?(Nominal) && diff.base.class_name == "String"
        return false unless diff.removed.is_a?(Constant)

        diff.removed.value == ""
      end

      # Returns true when `type` is statically known to be a non-zero Integer — i.e. its value can never
      # be `0`. Used at Integer arithmetic dispatch sites to propagate the non-zero guarantee through `*`
      # and identity methods.
      #
      # - `Constant[n]` where `n != 0` — a concrete non-zero literal.
      # - `Difference[Nominal[Integer], Constant[0]]` — the canonical `non-zero-int` carrier.
      # - `IntegerRange` that does not cover 0 — both `positive-int` ([1,+∞)) and `negative-int` ([-∞,-1])
      #   qualify.
      # - `Intersection[…]` — any member suffices.
      # - `Union[…]` — all members must qualify.
      def non_zero_int_compatible?(type)
        case type
        when Constant then type.value.is_a?(Integer) && !type.value.zero?
        when Difference then non_zero_int_difference?(type)
        when IntegerRange then !type.covers?(0)
        when Intersection then type.members.any? { |m| non_zero_int_compatible?(m) }
        when Union then !type.members.empty? && type.members.all? { |m| non_zero_int_compatible?(m) }
        else false
        end
      end

      def non_zero_int_difference?(diff)
        return false unless diff.base.is_a?(Nominal) && diff.base.class_name == "Integer"
        return false unless diff.removed.is_a?(Constant)

        diff.removed.value.zero?
      end

      # Normalised intersection. Flattens nested Intersections, drops `Top` members, collapses to `Bot` if
      # any member is `Bot`, deduplicates structurally-equal members, sorts the survivors by
      # `describe(:short)`, and collapses 0-/1-member results so a degenerate intersection never reaches
      # the carrier. See ADR-3 OQ3 for the rationale; the lattice algebra is in
      # [`value-lattice.md`](docs/type-specification/value-lattice.md).
      def intersection(*members)
        collapse_intersection(normalised_intersection_members(members))
      end

      # `non-empty-lowercase-string` = non-empty-string ∩ lowercase-string. Composes the point-removal
      # half (`Difference[String, ""]`) with the predicate-subset half (`Refined[String, :lowercase]`).
      # Both members erase to `String` so the carrier's RBS erasure is unambiguous.
      def non_empty_lowercase_string
        intersection(non_empty_string, lowercase_string)
      end

      def non_empty_uppercase_string
        intersection(non_empty_string, uppercase_string)
      end

      # Constructs a heterogeneous, fixed-arity Tuple from positional element types. `tuple_of()`
      # produces the empty tuple `Tuple[]`, which is structurally distinct from the raw `Nominal[Array]`.
      def tuple_of(*elements)
        Tuple.new(elements)
      end

      # Constructs a HashShape from an ordered (Symbol|String) -> type map. The argument is duped and
      # frozen by the carrier; callers MUST NOT rely on later mutation.
      def hash_shape_of(pairs = nil, **options)
        if pairs.nil?
          pairs = options
          options = {}
        end

        HashShape.new(pairs, **options)
      end

      # ADR-48 — the class object produced by `Data.define(:x, :y)`. `members` is the ordered Symbol
      # member-name list; `class_name` tags the class when known (the named-subclass form) and is nil for
      # the anonymous `Data.define(...)` result.
      def data_class_of(members:, class_name: nil)
        DataClass.new(members, class_name)
      end

      # ADR-48 — a `Data.define` value instance. `members` is the ordered member-name -> value-type map;
      # `class_name` tags the instance's class when known.
      def data_instance_of(members:, class_name: nil)
        DataInstance.new(members, class_name)
      end

      # ADR-48 Struct follow-up — the class object produced by `Struct.new(:x, :y)`. `members` is the
      # ordered Symbol member-name list; `keyword_init` records the `keyword_init:` flag; `class_name`
      # tags the class when known (the named-subclass form).
      def struct_class_of(members:, class_name: nil, keyword_init: false)
        StructClass.new(members, class_name, keyword_init: keyword_init)
      end

      # ADR-48 Struct follow-up — a `Struct.new` value instance. `members` is the ordered member-name ->
      # value-type map; `class_name` tags the instance's class when known.
      def struct_instance_of(members:, class_name: nil)
        StructInstance.new(members, class_name)
      end

      # ADR-3 amendment (ADR-20 slice 4) — generic Result[T, E] carrier constructor.
      def result_of(ok_type, err_type)
        Result.new(ok_type, err_type)
      end

      # ADR-3 amendment (ADR-20 slice 4) — generic Maybe[T] carrier constructor.
      def maybe_of(value_type)
        Maybe.new(value_type)
      end

      # Normalized union. Flattens nested Unions, deduplicates structurally equal members, drops Bot, and
      # collapses 0/1-member results.
      def union(*types)
        # #775 — the same carrier on both sides of a join is already its own union. With the closed-alias
        # translation memo every `Rigor::Type::t` reader shares one 21-member Union, so a control-flow join of
        # an untouched binding would otherwise re-flatten and re-unique 42 members to rebuild an equal object.
        # `rigor trace` still sees the merge (the tracer records degenerate merges).
        first = types.first
        return first if types.size == 2 && first.equal?(types[1]) && !Inference::FlowTracer.active?

        result = collapse_union(normalized_union_members(types))
        if Inference::BudgetTrace.enabled? && result.is_a?(Union)
          Inference::BudgetTrace.observe(Inference::BudgetTrace::UNION_ARITY, result.members.size)
        end
        # `rigor trace` — degenerate merges (`1 | 1 → 1`, Dynamic absorption) are recorded too; the
        # collapse itself is the teachable moment.
        Inference::FlowTracer.union(types, result) if Inference::FlowTracer.active? && types.size >= 2
        result
      end

      # `key_of[T]` type function — projects the type-level union of `T`'s known keys. Recognised shapes:
      #
      # - `Type::HashShape{a: A, b: B}` → `Constant<:a> | Constant<:b>`.
      # - `Type::Tuple[A, B, C]` → `Constant<0> | Constant<1> | Constant<2>`.
      # - `Type::Nominal["Hash", [K, V]]` → `K` (untyped if absent).
      # - `Type::Nominal["Array", [E]]` → `non-negative-int`.
      # - `Type::Constant` wrapping a Range with an Integer begin — `non-negative-int`.
      #
      # Other inputs (`Top`, `Dynamic`, untyped Nominals, `Union`, `Refined`, `Difference`,
      # `Intersection`) project to `top` so the type function always returns a value — callers may narrow
      # further when they know more.
      def key_of(type)
        case type
        when HashShape then hash_shape_keys(type)
        when Tuple then tuple_indices(type)
        when Nominal then nominal_keys(type)
        when Constant then constant_keys(type.value)
        else top
        end
      end

      # `value_of[T]` type function — projects the type-level union of `T`'s known values. Mirror of
      # `key_of`:
      #
      # - `Type::HashShape{a: A, b: B}` → `A | B`.
      # - `Type::Tuple[A, B, C]` → `A | B | C`.
      # - `Type::Nominal["Hash", [K, V]]` → `V` (untyped if absent).
      # - `Type::Nominal["Array", [E]]` → `E` (untyped if absent).
      # - `Type::Constant` wrapping an integer Range — the `IntegerRange` it spans.
      def value_of(type)
        case type
        when HashShape then hash_shape_values(type)
        when Tuple then tuple_values(type)
        when Nominal then nominal_values(type)
        when Constant then constant_values(type.value)
        else top
        end
      end

      # `int_mask[1, 2, 4]` type function — every Integer representable by a bitwise OR over the listed
      # flags, including 0. The closure of `[1, 2, 4]` is `{0, 1, 2, 3, 4, 5, 6, 7}`. Returns a
      # `Union[Constant…]` for small closures and a covering `IntegerRange` once the cardinality exceeds
      # `INT_MASK_UNION_LIMIT`. Returns `nil` when the input is malformed (non-integer flag, negative
      # flag, or too many flags to compute the closure cheaply).
      INT_MASK_FLAG_LIMIT = 6
      INT_MASK_UNION_LIMIT = 16
      private_constant :INT_MASK_FLAG_LIMIT, :INT_MASK_UNION_LIMIT

      def int_mask(flags)
        return nil unless flags.is_a?(Array) && flags.all?(Integer)
        return nil if flags.any?(&:negative?)
        return nil if flags.size > INT_MASK_FLAG_LIMIT

        values = compute_int_mask_closure(flags)
        return nil if values.nil?

        if values.size <= INT_MASK_UNION_LIMIT
          union(*values.map { |v| constant_of(v) })
        else
          integer_range(values.min, values.max)
        end
      end

      # `int_mask_of[T]` — derives the int_mask closure from a finite integer-literal type: `Constant<n>`
      # (single flag), `Union[Constant…]` (every member must be a `Constant<Integer>`). Returns nil for
      # incompatible inputs (Top, Dynamic, IntegerRange, mixed member shapes).
      def int_mask_of(type)
        flags = extract_constant_int_set(type)
        return nil if flags.nil?

        int_mask(flags)
      end

      # `T[K]` indexed-access type operator — extracts the type at index / key `K` from a structured `T`:
      #
      # - `Tuple[A, B, C][Constant<i>]` → `A` / `B` / `C` (out-of-range indices return `Top` for safety).
      # - `HashShape{a: A, b: B}[Constant<:a>]` → `A`.
      # - `Nominal[Hash, [K, V]][_]` → `V` (untyped if absent).
      # - `Nominal[Array, [E]][_]` → `E` (untyped if absent).
      #
      # Other shapes (`Top`, `Dynamic`, untyped Nominals, `Union`, `Refined`, `Difference`,
      # `Intersection`) project to `Top`. The key argument is itself a `Type::t`; only `Type::Constant`
      # keys produce a precise answer.
      def indexed_access(type, key)
        case type
        when Tuple then tuple_indexed_access(type, key)
        when HashShape then hash_shape_indexed_access(type, key)
        when Nominal then nominal_indexed_access(type)
        when Constant then constant_indexed_access(type.value, key)
        else top
        end
      end

      # `pick_of[T, K]` shape-projection — keeps only the entries of `T` whose key is in the literal-key
      # set extracted from `K`. ADR-13 § "Shape projection / Restriction and removal".
      #
      # Phase A handles `Type::HashShape` (literal-key K). Phase B (slice 5) extends to `Type::Tuple`
      # (integer-index K) — `pick_of[Tuple[A, B, C], 0 | 2]` evaluates to `Tuple[A, C]`. Non-shape inputs
      # (`Type::Nominal`, etc.) return `type` unchanged ("lossy degradation"; the
      # `dynamic.shape.lossy-projection` diagnostic that flags the boundary).
      def pick_of(type, keys)
        case type
        when HashShape then hash_shape_pick(type, keys)
        when Tuple     then tuple_pick(type, keys)
        else type
        end
      end

      # `omit_of[T, K]` shape-projection — dual of {pick_of}. Drops the entries / positions whose key (or
      # index, for a `Tuple`) is in the literal-key set extracted from `K`.
      def omit_of(type, keys)
        case type
        when HashShape then hash_shape_omit(type, keys)
        when Tuple     then tuple_omit(type, keys)
        else type
        end
      end

      # `partial_of[T]` shape-projection — flips every required entry of `T` to optional. ADR-13 §
      # "Required-ness flips". Does NOT add `nil` to value types — Rigor's HashShape distinguishes "key
      # absent" from "key present with nil value", so flipping required-ness is sufficient.
      def partial_of(type)
        return type unless type.is_a?(HashShape)

        HashShape.new(
          type.pairs,
          required_keys: [],
          optional_keys: type.pairs.keys,
          read_only_keys: type.read_only_keys,
          extra_keys: type.extra_keys
        )
      end

      # `required_of[T]` shape-projection — inverse of {partial_of}; flips every optional entry to
      # required.
      def required_of(type)
        return type unless type.is_a?(HashShape)

        HashShape.new(
          type.pairs,
          required_keys: type.pairs.keys,
          optional_keys: [],
          read_only_keys: type.read_only_keys,
          extra_keys: type.extra_keys
        )
      end

      # `readonly_of[T]` shape-projection — marks every entry of `T` as read-only in the current view.
      # View-level only — does NOT prove the underlying Ruby Hash is frozen.
      def readonly_of(type)
        return type unless type.is_a?(HashShape)

        HashShape.new(
          type.pairs,
          required_keys: type.required_keys,
          optional_keys: type.optional_keys,
          read_only_keys: type.pairs.keys,
          extra_keys: type.extra_keys
        )
      end

      # Predicate that a shape-projection (`pick_of`, `omit_of`, `partial_of`, `required_of`,
      # `readonly_of`) would degrade to "input unchanged" on this carrier. Callers consult this BEFORE
      # invoking the projection so they can emit a `dynamic.shape.lossy-projection` diagnostic at the
      # site where the projection was authored.
      #
      # `HashShape` and `Tuple` carry shape-level information the projections honour; every other carrier
      # is lossy.
      def shape_projection_lossy?(type)
        !type.is_a?(HashShape) && !type.is_a?(Tuple)
      end

      class << self # rubocop:disable Metrics/ClassLength
        private

        def hash_shape_keys(shape)
          return Bot.instance if shape.pairs.empty?

          union(*shape.pairs.keys.map { |k| constant_of(k) })
        end

        def hash_shape_values(shape)
          return Bot.instance if shape.pairs.empty?

          union(*shape.pairs.values)
        end

        def tuple_indices(tuple)
          return Bot.instance if tuple.elements.empty?

          union(*tuple.elements.each_index.map { |i| constant_of(i) })
        end

        def tuple_values(tuple)
          return Bot.instance if tuple.elements.empty?

          union(*tuple.elements)
        end

        def nominal_keys(nominal)
          case nominal.class_name
          when "Hash"
            nominal.type_args.first || untyped
          when "Array"
            non_negative_int
          else
            top
          end
        end

        def nominal_values(nominal)
          case nominal.class_name
          when "Hash"
            nominal.type_args[1] || untyped
          when "Array"
            nominal.type_args.first || untyped
          else
            top
          end
        end

        def compute_int_mask_closure(flags)
          unique = flags.uniq
          return [0] if unique.empty?

          # Closure under bitwise OR over a set of non-negative integers is `0..(max_or_value)` only when
          # the flags are bit-disjoint; otherwise it's a strict subset. Enumerate every subset's OR.
          closure = Set.new([0])
          unique.each do |flag|
            closure |= closure.map { |c| c | flag }
          end
          closure.to_a.sort
        end

        def extract_constant_int_set(type)
          case type
          when Constant
            type.value.is_a?(Integer) ? [type.value] : nil
          when Union
            type.members.all?(Constant) ? type.members.map(&:value).grep(Integer) : nil
          end
        end

        # Literal-key set extraction for {pick_of} / {omit_of}. Accepts `Constant<Symbol|String>` or
        # `Union[Constant…]` where every member is such a Constant. Returns `nil` when the shape can't be
        # reduced to a finite key set (untyped, Top, Difference, Refined, mixed-kind union, etc.) —
        # callers degrade to "input unchanged" per ADR-13's lossy-projection rule.
        def extract_constant_key_set(type)
          case type
          when Constant then constant_key_set(type)
          when Union    then union_key_set(type)
          end
        end

        def constant_key_set(type)
          literal_key?(type.value) ? [type.value] : nil
        end

        def union_key_set(type)
          return nil unless type.members.all?(Constant)

          values = type.members.map(&:value)
          values.all? { |v| literal_key?(v) } ? values : nil
        end

        def literal_key?(value)
          value.is_a?(Symbol) || value.is_a?(String)
        end

        # Rebuild a {HashShape} from the subset of `keys` the caller decided to keep. Preserves required /
        # optional / read-only classification AND the extra-keys policy of the source shape; entries
        # dropped from `pairs` also drop from each policy list. Used by both {pick_of} (intersection with
        # K) and {omit_of} (set difference).
        def rebuild_hash_shape_with_keys(shape, kept_keys)
          HashShape.new(
            shape.pairs.slice(*kept_keys),
            required_keys: shape.required_keys.select { |k| kept_keys.include?(k) },
            optional_keys: shape.optional_keys.select { |k| kept_keys.include?(k) },
            read_only_keys: shape.read_only_keys.select { |k| kept_keys.include?(k) },
            extra_keys: shape.extra_keys
          )
        end

        def hash_shape_pick(type, keys)
          key_set = extract_constant_key_set(keys)
          return type if key_set.nil?

          rebuild_hash_shape_with_keys(type, type.pairs.keys & key_set)
        end

        def hash_shape_omit(type, keys)
          key_set = extract_constant_key_set(keys)
          return type if key_set.nil?

          rebuild_hash_shape_with_keys(type, type.pairs.keys - key_set)
        end

        # ADR-13 slice 5 — Tuple support. `K` MUST be a `Constant<Integer>` or `Union[Constant<Integer>,
        # …]`; other K shapes (or non-integer Constants in a Union) return the input unchanged. Negative
        # or out-of-range indices are dropped silently per slice 5's permissive take — surface
        # diagnostics are slice 5b material.
        def tuple_pick(type, keys)
          index_set = extract_tuple_index_set(keys, type.elements.size)
          return type if index_set.nil?

          Tuple.new(index_set.map { |i| type.elements[i] })
        end

        def tuple_omit(type, keys)
          index_set = extract_tuple_index_set(keys, type.elements.size)
          return type if index_set.nil?

          dropped = index_set.to_a
          Tuple.new(type.elements.each_with_index.reject { |_, i| dropped.include?(i) }.map(&:first))
        end

        # Extracts a sorted, deduplicated set of in-range integer indices from a `Constant<Integer>` /
        # `Union[Constant<Integer>, …]` carrier. Out-of-range indices are dropped silently; the caller
        # decides whether an empty result still means "lossy projection" (current pick / omit just
        # produce an empty Tuple).
        def extract_tuple_index_set(type, size)
          flags = extract_constant_int_set(type)
          return nil if flags.nil?

          flags.uniq.select { |i| i >= 0 && i < size }.sort
        end

        def tuple_indexed_access(tuple, key)
          return top unless key.is_a?(Constant) && key.value.is_a?(Integer)

          index = key.value
          return top if index.negative? || index >= tuple.elements.size

          tuple.elements[index]
        end

        def hash_shape_indexed_access(shape, key)
          return top unless key.is_a?(Constant)

          shape.pairs[key.value] || top
        end

        def nominal_indexed_access(nominal)
          case nominal.class_name
          when "Hash" then nominal.type_args[1] || untyped
          when "Array" then nominal.type_args.first || untyped
          else top
          end
        end

        def constant_indexed_access(value, key)
          return top unless key.is_a?(Constant)

          if value.is_a?(Range) && key.value.is_a?(Integer)
            element = value.to_a[key.value]
            return constant_of(element) unless element.nil?
          end

          top
        end

        # `Type::Constant` only carries scalar literals (`Constant::SCALAR_CLASSES`); Array and Hash literals
        # become Tuple / HashShape carriers earlier in the typer. Range is the only scalar with meaningful
        # key/value projections.
        def constant_keys(value)
          return non_negative_int if value.is_a?(Range) && value.begin.is_a?(Integer)

          top
        end

        def constant_values(value)
          return range_value_of(value) if value.is_a?(Range)

          top
        end

        def range_value_of(range)
          beg = range.begin
          en  = range.end
          return top unless beg.is_a?(Integer) && en.is_a?(Integer)

          upper = range.exclude_end? ? en - 1 : en
          return Bot.instance if upper < beg

          integer_range(beg, upper)
        end

        def normalized_union_members(types)
          flattened = []
          types.each { |t| flatten_into(flattened, t) }
          flattened.reject! { |t| t.is_a?(Bot) }

          return [top] if flattened.any?(Top)

          absorb_contained_members(merge_erased_members(unique_members(flattened)))
        end

        # ADR-130 WD1 — a facet parity erases ({erased_facet?}) must not give a join a shape master's dedup would
        # not: `Dynamic[_A] | Dynamic[top]` is `Dynamic[top]`, and so are the same members anywhere inside a carrier
        # that holds a type ({TYPE_CHILDREN}). Members equal after {erase_facets} merge into the erased form, at the
        # first one's position; a member no other matches keeps its facet, and {absorb_contained_members} compares
        # the erased forms too. The facet scan runs on every join and allocates nothing (no enumerator, no array),
        # so the merge costs only where a facet is present.
        def merge_erased_members(members)
          return members if members.size < 2
          return members unless members.any? { |member| facet_bearing?(member) }

          erased = members.map { |member| erase_facets(member) }
          counts = Hash.new(0)
          erased.each { |type| counts[type] += 1 }
          merged = {}
          result = []
          members.each_with_index do |member, index|
            type = erased[index]
            if counts[type] == 1
              result << member
            elsif !merged.key?(type)
              merged[type] = true
              result << type
            end
          end
          result
        end

        def facet_bearing?(type)
          return erased_facet?(type.static_facet) || facet_bearing?(type.static_facet) if type.is_a?(Dynamic)

          readers = TYPE_CHILDREN[type.class]
          return false if readers.nil?

          readers.each { |reader| return true if child_facet_bearing?(type.public_send(reader)) }
          false
        end

        def child_facet_bearing?(child)
          case child
          when Array then child.any? { |type| facet_bearing?(type) }
          when Hash
            child.each_value { |type| return true if facet_bearing?(type) }
            false
          else facet_bearing?(child)
          end
        end

        # `type` with every facet {erased_facet?} accepts rewritten to `top`, through every carrier
        # {TYPE_CHILDREN} lists. The identity, by reference, on a type that bears none. A facet-bearing `Dynamic`
        # is never `Dynamic[top]`, so {untyped?} answers the hook for it here.
        def erase_facets(type)
          return type unless facet_bearing?(type)

          case type
          when Dynamic then untyped?(type) ? untyped : dynamic(erase_facets(type.static_facet))
          when Union then union(*erase_each(type.members))
          when Intersection then intersection(*erase_each(type.members))
          when Tuple then tuple_of(*erase_each(type.elements))
          when Nominal then nominal_of(type.class_name, type_args: erase_each(type.type_args))
          when HashShape then erase_shape_facets(type)
          else erase_wrapper_facets(type)
          end
        end

        def erase_wrapper_facets(type)
          case type
          when Difference then Difference.new(erase_facets(type.base), erase_facets(type.removed))
          when Refined then Refined.new(erase_facets(type.base), type.predicate_id)
          when Maybe then Maybe.new(erase_facets(type.value_type))
          when Result then Result.new(erase_facets(type.ok_type), erase_facets(type.err_type))
          else erase_bearer_facets(type)
          end
        end

        def erase_bearer_facets(type)
          case type
          when App then App.new(type.uri, erase_each(type.args), bound: erase_facets(type.bound))
          when BoundMethod
            BoundMethod.new(receiver_type: erase_facets(type.receiver_type), method_name: type.method_name)
          when DataInstance then DataInstance.new(erase_values(type.members), type.class_name)
          when StructInstance then StructInstance.new(erase_values(type.members), type.class_name)
          # The facet itself, erased apart from its `Dynamic` (which erases whole, to `untyped`).
          when Interface then Interface.new(type.name, erase_each(type.type_args))
          else type
          end
        end

        def erase_each(types) = types.map { |type| erase_facets(type) }

        def erase_values(pairs) = pairs.transform_values { |type| erase_facets(type) }

        def erase_shape_facets(shape)
          HashShape.new(erase_values(shape.pairs),
                        required_keys: shape.required_keys, optional_keys: shape.optional_keys,
                        read_only_keys: shape.read_only_keys, extra_keys: shape.extra_keys)
        end

        # Drops every member another member already contains, so the join after a guard names one set
        # instead of several readings of it. The normative relation is
        # docs/type-specification/normalization.md § "Member absorption"; {absorbed_by?} is that list.
        #
        # Only a `FloatRange`, `Tuple`, `HashShape` or element-carrying `Enumerator::ArithmeticSequence` member
        # can be dropped (the last also joins with its kind, {join_sequence_elements}), so the O(n²) scan is
        # skipped for every union that carries none of them — this runs on the hot path of every join.
        #
        # The `!absorbed_by?(other, member)` re-check costs one predicate call per pair that absorbed
        # at all, and it is what makes "both arms dropped" unrepresentable should a future clause make
        # the relation symmetric on a pair of distinct members.
        #
        # ADR-130 WD1 — the relation reads each member's erased form ({erase_facets}), so a facet does not keep an
        # arm master absorbs: `[Dynamic[_A]] | [Dynamic[top] | Integer]` drops the first arm as master's
        # `[Dynamic[top]] | [Dynamic[top] | Integer]` does. Without a facet the readings are the members themselves.
        def absorb_contained_members(members)
          return members unless members.any? { |m| absorbable_member?(m) }

          members = join_sequence_elements(members)
          readings = members.any? { |member| facet_bearing?(member) } ? members.map { |m| erase_facets(m) } : members
          # `each_index`, not `each_with_index`: the Enumerable form allocates an iterator object on every join.
          kept = []
          members.each_index do |index|
            member = members[index]
            kept << member unless absorbable_member?(member) && absorbed_reading?(readings, index)
          end
          kept
        end

        # `any?` rather than an early `return` from an `each` block: a non-local return allocates on every absorbed
        # member. Readings are distinct objects (the members were made unique, and an erased form is a new object).
        def absorbed_reading?(readings, index)
          reading = readings[index]
          readings.any? do |wider|
            !wider.equal?(reading) && absorbed_by?(reading, wider) && !absorbed_by?(wider, reading)
          end
        end

        def absorbable_member?(type)
          type.is_a?(FloatRange) || type.is_a?(Tuple) || type.is_a?(HashShape) || element_sequence?(type)
        end

        ARITHMETIC_SEQUENCE = "Enumerator::ArithmeticSequence"
        private_constant :ARITHMETIC_SEQUENCE

        # Issue #1794 — the `Enumerator::ArithmeticSequence[E]` block-less `Integer#step` returns, whose element is
        # a Rigor-private type argument (`Nominal::RIGOR_PRIVATE_TYPE_ARGS`).
        def element_sequence?(type)
          type.is_a?(Nominal) && type.class_name == ARITHMETIC_SEQUENCE && type.type_args.size == 1
        end

        def plain_sequence?(type)
          type.is_a?(Nominal) && type.class_name == ARITHMETIC_SEQUENCE && type.type_args.empty?
        end

        # Two element-carrying sequences join into one over the union of their elements, so a join of
        # `1.step(10, 2)` and `1.step(10, 3)` stays one sequence whose block reads `Integer`, the answer each arm
        # gives. (A plain sequence absorbing one with an element is the {absorbed_by?} clause.)
        def join_sequence_elements(members)
          sequences = members.select { |member| element_sequence?(member) }
          return members if sequences.size < 2

          joined = nominal_of(ARITHMETIC_SEQUENCE, type_args: [union(*sequences.map { |seq| seq.type_args.first })])
          first = sequences.first
          members.filter_map do |member|
            if member.equal?(first) then joined
            elsif !sequences.include?(member) then member
            end
          end
        end

        # `narrower`'s inhabitants are a subset of `wider`'s under a rule the union already applies to
        # a direct member. The structural clauses only lift that same relation element-wise over a
        # fixed spine; none of them introduces an absorption the flat union does not already perform,
        # which is why a value-pinned element never collapses (normalization.md keeps `1 | Integer`,
        # so `[1, String] | [Integer, String]` keeps both arms) and an `IntegerRange` or `Refined`
        # element never does either.
        def absorbed_by?(narrower, wider)
          return true if wider.is_a?(Top) || narrower.is_a?(Bot)
          return true if listed_in_union?(narrower, wider)

          case narrower
          when Nominal then element_sequence?(narrower) && plain_sequence?(wider)
          when FloatRange then float_range_absorbed_by?(narrower, wider)
          when Tuple then wider.is_a?(Tuple) && tuple_absorbed_by?(narrower, wider)
          when HashShape then wider.is_a?(HashShape) && hash_shape_absorbed_by?(narrower, wider)
          when Union then union_absorbed_by?(narrower, wider)
          else false
          end
        end

        # Flatten-and-dedupe read one level down: the member is already one of the arms `wider` lists.
        def listed_in_union?(narrower, wider)
          wider.is_a?(Union) && wider.members.any? { |member| element_absorbed_or_equal?(narrower, member) }
        end

        def union_absorbed_by?(narrower, wider)
          narrower.members.all? { |member| element_absorbed_or_equal?(member, wider) }
        end

        def element_absorbed_or_equal?(narrower, wider)
          narrower.equal?(wider) || narrower == wider || absorbed_by?(narrower, wider)
        end

        # ADR-109 WD5 — a `FloatRange` is absorbed by a bare `Nominal[Float]` or by a `FloatRange` that
        # contains it. The truthy edge of `x > c` is a range and the falsy edge keeps `Float`, so the
        # join after every Float guard would otherwise carry both and every later guard would narrow
        # member by member into a growing union (`Float[...1.0] | Float[0.0...1.0]`) that names one set.
        # `IntegerRange` keeps its pre-ADR-109 behaviour (`Integer | Integer[0..5]` stays as written)
        # because both of its edges narrow.
        def float_range_absorbed_by?(range, other)
          case other
          when Nominal then other.class_name == "Float" && other.type_args.empty?
          when FloatRange then other != range && other.accepts(range).yes?
          else false
          end
        end

        # Differing arity is never absorbed: `[A]` and `[A, B]` have disjoint inhabitants, so neither
        # arm is a reading of the other.
        def tuple_absorbed_by?(narrower, wider)
          return false unless narrower.elements.size == wider.elements.size

          narrower.elements.each_with_index.all? do |element, index|
            element_absorbed_or_equal?(element, wider.elements[index])
          end
        end

        def hash_shape_absorbed_by?(narrower, wider)
          return false unless hash_shape_spine_equal?(narrower, wider)

          narrower.pairs.all? { |key, value| element_absorbed_or_equal?(value, wider.pairs[key]) }
        end

        # The spine is everything but the value types: the key set and the openness / optionality /
        # read-only policy. Two shapes that disagree on any of it describe differently-shaped hashes,
        # and an element-wise reading of their values would not be a containment.
        def hash_shape_spine_equal?(narrower, wider)
          narrower.pairs.size == wider.pairs.size &&
            narrower.extra_keys == wider.extra_keys &&
            narrower.required_keys == wider.required_keys &&
            narrower.optional_keys == wider.optional_keys &&
            narrower.read_only_keys == wider.read_only_keys &&
            narrower.pairs.each_key.all? { |key| wider.pairs.key?(key) }
        end

        def unique_members(types)
          types.each_with_object([]) do |type, unique|
            unique << type unless unique.any? { |member| member.equal?(type) || member == type }
          end
        end

        def collapse_union(types)
          case types.size
          when 0 then bot
          when 1 then types.first
          else Union.new(sort_members(types))
          end
        end

        # Symmetric counterparts to the Union normalisers. The absorbing element is `Bot` (anything
        # intersected with nothing is nothing) and the identity element is `Top` (intersecting with the
        # universal type is a no-op).
        def normalised_intersection_members(types)
          flattened = []
          types.each { |t| flatten_intersection_into(flattened, t) }
          return [bot] if flattened.any?(Bot)

          flattened.reject! { |t| t.is_a?(Top) }
          unique_members(flattened)
        end

        def collapse_intersection(types)
          case types.size
          when 0 then top
          when 1 then types.first
          else Intersection.new(sort_members(types))
          end
        end

        def flatten_intersection_into(acc, type)
          if type.is_a?(Intersection)
            type.members.each { |m| flatten_intersection_into(acc, m) }
          else
            acc << type
          end
        end

        def resolve_class_name(class_name_or_object)
          name =
            case class_name_or_object
            when Module then class_name_or_object.name
            when String then class_name_or_object
            else
              raise ArgumentError, "expected Class/Module or String, got #{class_name_or_object.class}"
            end

          raise ArgumentError, "anonymous class has no name" if name.nil? || name.empty?

          name
        end

        def flatten_into(acc, type)
          if type.is_a?(Union)
            type.members.each { |m| flatten_into(acc, m) }
          else
            acc << type
          end
        end

        # The order a new union or intersection keeps: by each member's `describe(:short)`, which is
        # observable in messages and in cache fingerprints, so it must not move. Two members, the common
        # case, compare directly instead of paying `sort_by`'s work arrays; `sort_by` keeps an equal pair in
        # place as well ([#1505](https://github.com/rigortype/rigor/issues/1505)).
        def sort_members(members)
          if members.size == 2
            first, second = members
            return sort_key(second) < sort_key(first) ? [second, first] : members
          end

          members.sort_by { |member| sort_key(member) }
        end

        # A member's `describe(:short)`, rendered at most once per type instance between garbage collections.
        # No type carrier has a method that changes it once built (a built type is frozen; one `Marshal.load`
        # restores is not, but nothing mutates it either), so a memoised key cannot go stale. The memo is weak
        # in both key and value: it keeps neither the type nor the string alive, and an entry whose string
        # nothing else holds is dropped at the next GC. It is keyed by identity on purpose: two equal members
        # need not render alike (`Constant[1..2]` and `Constant[1..2.0]`), so equality is not a safe key. A
        # non-main Ractor may not read the module's ivar, so a pool worker renders the key every time, as every
        # run did before.
        #
        # ADR-130 WD1 — a member bearing a facet sorts by its erased form's rendering, so a facet does not move it:
        # `Dynamic[_A] | Dynamic[String]` keeps master's `Dynamic[String] | Dynamic[top]` order. The facet scan runs
        # only when a key is rendered, and a member without a facet renders as it always did.
        def sort_key(member)
          return render_sort_key(member) unless Ractor.main?

          @sort_keys[member] ||= render_sort_key(member)
        end

        def render_sort_key(member)
          (facet_bearing?(member) ? erase_facets(member) : member).describe(:short)
        end
      end

      # Eager-allocated at load time; see `untyped` method comment above.
      @untyped = Dynamic.new(Top.instance)
      # The main Ractor's {sort_key} memo, allocated here for the same reason.
      @sort_keys = ObjectSpace::WeakMap.new

      # ADR-130 WD1 — the readers of every type a carrier holds, which facet erasure walks. A leaf lists none.
      # `spec/rigor/type/combinator_facet_erasure_spec.rb` fails on a `Rigor::Type` carrier missing here, and on a
      # listed carrier whose erasure leaves a facet in any of its type slots.
      TYPE_CHILDREN = Ractor.make_shareable(
        {
          Top => [], Bot => [], Constant => [], IntegerRange => [], FloatRange => [], Singleton => [],
          DataClass => [], StructClass => [],
          Dynamic => %i[static_facet], Nominal => %i[type_args], OpenedNominal => %i[type_args], Tuple => %i[elements], HashShape => %i[pairs],
          Union => %i[members], Intersection => %i[members], Difference => %i[base removed], Refined => %i[base],
          Maybe => %i[value_type], Result => %i[ok_type err_type], App => %i[args bound],
          BoundMethod => %i[receiver_type], DataInstance => %i[members], StructInstance => %i[members],
          Interface => %i[type_args]
        }
      )

      NIL_CONSTANT = Constant.new(nil)
      TRUE_CONSTANT = Constant.new(true)
      FALSE_CONSTANT = Constant.new(false)
      private_constant :NIL_CONSTANT, :TRUE_CONSTANT, :FALSE_CONSTANT
    end
  end
end
