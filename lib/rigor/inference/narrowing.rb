# frozen_string_literal: true

require "prism"

require_relative "../reflection"
require_relative "../source/constant_path"
require_relative "../type"
require_relative "../environment"
require_relative "../rbs_extended"
require_relative "../analysis/fact_store"
require_relative "../builtins/regex_refinement"
require_relative "certainty_gate"
require_relative "guard_rebinding"
require_relative "intervening_ivar_reset"
require_relative "last_line"
require_relative "match_rebinding"
require_relative "narrowing/class_dispatch"
require_relative "narrowing/complements"
require_relative "narrowing/case_literals"
require_relative "narrowing/case_miss_verdict"
require_relative "narrowing/presence_predicates"
require_relative "narrowing/regex_match"
require_relative "operand_effects"
require_relative "optimistic_origin"
require_relative "project_method_ownership"
require_relative "receiver_alias"

module Rigor
  module Inference
    # Control-flow predicate narrowing and type-lattice narrowing primitives.
    #
    # `Rigor::Inference::Narrowing` answers two related questions:
    #
    # 1. Type-level narrowing: given a `Rigor::Type` value, what is its truthy fragment, its
    #    falsey fragment, its nil fragment, and its non-nil fragment? These primitives
    #    understand the value-lattice algebra (`Constant`, `Nominal`, `Singleton`, `Tuple`,
    #    `HashShape`, `Union`) and stay conservative on `Top` and `Dynamic[T]`.
    # 2. Predicate-level narrowing: given a Prism predicate node and an entry scope, what are the
    #    truthy-edge scope and the falsey-edge scope? The catalogue covers truthiness, `nil?`,
    #    `!`, `&&`/`||`, class-membership (`is_a?`, `kind_of?`, `instance_of?`), trusted
    #    equality/inequality against static literals, `case`/`when`, regex match globals, string
    #    predicates (`start_with?` etc.), key-presence, array emptiness, numeric comparison, and
    #    `respond_to?`.
    #
    # Consumed by `Rigor::Inference::StatementEvaluator` to refine `then`/`else` scopes of
    # `IfNode`/`UnlessNode` and `case`/`when` branches.
    #
    # The module is pure: every public function returns fresh values and MUST NOT mutate its
    # inputs. Unrecognised predicate shapes degrade silently to "no narrowing" by returning
    # `nil` from the internal analyser; the public `predicate_scopes` always returns an
    # `[truthy_scope, falsey_scope]` pair (the entry scope twice when no rule matches).
    #
    # See docs/internal-spec/inference-engine.md (Narrowing) and
    # docs/type-specification/control-flow-analysis.md for the binding contract.
    # rubocop:disable-next Metrics/ModuleLength
    module Narrowing
      # `scope` is the analysed file's seeded scope where the caller has one, and nil otherwise (the
      # Fact-shaped and RSpec-matcher entries hold an environment but no scope). Only the #898 singleton
      # path reads it, and only to withhold a `Bot`, so a nil scope is the pre-#898 answer exactly.
      ClassNarrowingContext = Data.define(:exact, :polarity, :environment, :scope)
      # Issue #1429 — a predicate receiver whose binding an edge can narrow ({.receiver_slot}): a local, an instance
      # variable or a global (`name` its Symbol), or a constant reference (`name` its {.constant_key}). `current` is
      # the type the receiver reads before the predicate, a global's read type when the scope does not bind it.
      ReceiverSlot = Data.define(:kind, :name, :current)
      # The globals a guard narrows without a record ({Scope#with_guarded_global}): `$_` and `$~` live in the frame's
      # special-variable slot, which a called method does not reach and their own machinery forgets
      # (`Scope#forget_last_line`, `Scope#forget_match_globals`), and `$!` / `$@` read the rescue clause that is
      # running, which a call that returns leaves as it was.
      UNRECORDED_GUARD_GLOBALS = %i[$_ $~ $! $@].freeze
      # Issue #1429 — the value-pinned classes: a `Nominal` of one of them is the single value itself, which no
      # program replaces with another class's instance, so it counts with the literal carriers
      # ({.disjoint_nominal_guard?}, `respond_to?`'s edge).
      VALUE_PINNED_CLASSES = %w[NilClass TrueClass FalseClass].freeze
      private_constant :ClassNarrowingContext, :ReceiverSlot, :UNRECORDED_GUARD_GLOBALS, :VALUE_PINNED_CLASSES

      # Issue #1017 — the tallest stack of conditionals a condition may carry and still contribute facts. A
      # conditional guard analyses its predicate and both arms, so each level can triple the analysis; past this
      # height the guard declines to "no narrowing". Height counts conditionals reached through the shapes the
      # analyser walks (parentheses, a body's last statement, `&&` / `||`, `!`, a predicate, an arm).
      CONDITIONAL_GUARD_DEPTH = 2

      module_function

      # Truthy fragment of `type`: the subset whose inhabitants are truthy in Ruby's sense
      # (anything other than `nil` and `false`).
      #
      # `Top`, `Dynamic[T]`, `Bot`, `Singleton[C]`, `Tuple[*]`, and `HashShape{*}` flow through
      # unchanged: Top/Dynamic stay conservative because the analyzer cannot express the
      # difference type without a richer carrier and Dynamic must preserve its provenance under
      # the value-lattice algebra; the remaining carriers are already truthy by inhabitance.
      def narrow_truthy(type)
        case type
        when Type::Constant
          Complements.falsey_value?(type.value) ? Type::Combinator.bot : type
        when Type::Nominal
          Complements.falsey_nominal?(type) ? Type::Combinator.bot : type
        when Type::Union
          Type::Combinator.union(*type.members.map { |m| narrow_truthy(m) })
        when Type::Difference
          # The truthy fragment of `B - S` is `truthy(B) - S` exactly; re-subtracting keeps the arm a
          # subset of the whole difference (review round 2, m2).
          truthy_base = narrow_truthy(type.base)
          truthy_base.is_a?(Type::Bot) ? Type::Combinator.bot : Type::Combinator.difference(truthy_base, type.removed)
        when Type::Refined
          # Round 6 (N2) -- a refined carrier inhabits only its base's values, so its fragments are the
          # base's fragments re-refined (`Bot` when the base fragment is).
          truthy_base = narrow_truthy(type.base)
          truthy_base.is_a?(Type::Bot) ? Type::Combinator.bot : Type::Refined.new(truthy_base, type.predicate_id)
        else
          type
        end
      end

      # Falsey fragment of `type`: the subset whose inhabitants are `nil` or `false`. Carriers
      # that cannot inhabit a falsey value collapse to `Bot`.
      def narrow_falsey(type)
        case type
        when Type::Constant then Complements.falsey_value?(type.value) ? type : Type::Combinator.bot
        when Type::Nominal then Complements.falsey_nominal?(type) ? type : Type::Combinator.bot
        when Type::Union then Type::Combinator.union(*type.members.map { |m| narrow_falsey(m) })
        else Complements.narrow_falsey_other(type)
        end
      end

      # Nil fragment of `type`: the subset whose inhabitants are `nil`. Used by `nil?` predicate
      # narrowing. `Top`/`Dynamic` narrow to the canonical `Constant[nil]` so downstream
      # dispatch resolves through `NilClass`; carriers that never inhabit `nil` (`Singleton`,
      # `Tuple`, `HashShape`) collapse to `Bot`. `Bot` is its own nil fragment.
      def narrow_nil(type)
        case type
        when Type::Constant then type.value.nil? ? type : Type::Combinator.bot
        when Type::Nominal then type.class_name == "NilClass" ? type : Type::Combinator.bot
        when Type::Union then Type::Combinator.union(*type.members.map { |m| narrow_nil(m) })
        else Complements.narrow_nil_other(type)
        end
      end

      # Non-nil fragment of `type`: the subset whose inhabitants are not `nil`. Mirror of
      # {.narrow_nil} for the falsey edge of `x.nil?`.
      def narrow_non_nil(type)
        case type
        when Type::Constant
          type.value.nil? ? Type::Combinator.bot : type
        when Type::Nominal
          type.class_name == "NilClass" ? Type::Combinator.bot : type
        when Type::Union
          Type::Combinator.union(*type.members.map { |m| narrow_non_nil(m) })
        else
          # Top, Dynamic, Singleton, Tuple, HashShape, Bot: there is no nil contribution to
          # remove, so the type is its own non-nil fragment.
          type
        end
      end

      # Three-valued truthiness certainty of a predicate's type, derived from the truthy /
      # falsey fragments above: `:truthy` when no inhabitant is falsey (the falsey fragment is
      # `Bot`), `:falsey` when no inhabitant is truthy, nil when both fragments are inhabited —
      # or when the type itself is nil / `Bot` (dead code is not a certainty claim). Raw: it reads a
      # type and no doubt, so its one caller is {CertaintyGate.truthiness}, which every reader asks
      # (docs/internal-spec/inference-engine.md § "One certainty gate").
      def predicate_certainty(type)
        return nil if type.nil? || type.is_a?(Type::Bot)

        truthy_bot = narrow_truthy(type).is_a?(Type::Bot)
        falsey_bot = narrow_falsey(type).is_a?(Type::Bot)

        return :falsey if truthy_bot && !falsey_bot
        return :truthy if !truthy_bot && falsey_bot

        nil
      end

      # Three-valued certainty of `C === subject` for a class / module `when` pattern, derived
      # from {.narrow_class} / {.narrow_not_class}: `:no` when no inhabitant of the subject
      # matches, `:yes` when every inhabitant matches, `:maybe` otherwise. The value-side
      # counterpart of the scope narrowing {.case_when_scopes} performs for the same condition
      # shape, kept here so the branch a `case` expression's type drops and the clause whose
      # body scope goes dead derive from one judgment.
      def class_pattern_certainty(subject_type, class_name, environment:, scope: nil)
        truthy_bot = narrow_class(subject_type, class_name, environment: environment,
                                                            scope: scope).is_a?(Type::Bot)
        falsey_bot = narrow_not_class(subject_type, class_name, environment: environment,
                                                                scope: scope).is_a?(Type::Bot)

        return :no if truthy_bot && !falsey_bot
        return :yes if !truthy_bot && falsey_bot

        :maybe
      end

      # Classes whose `===` is plain value equality, so a literal `when` pattern against a
      # pinned `Constant` subject is exact in both directions. Anything else keeps custom-`===`
      # semantics and stays `:maybe` in {.value_pattern_certainty}.
      VALUE_EQUALITY_CLASSES = [Integer, Float, Rational, Complex, String, Symbol,
                                TrueClass, FalseClass, NilClass].freeze

      # Three-valued certainty of `<literal> === subject` for a value-equality literal pattern:
      # exact (`:yes` / `:no`) only when the subject is itself a pinned `Constant` of a
      # value-equality class; `:maybe` otherwise (the runtime value isn't pinned, or `===` may
      # be user-defined).
      def value_pattern_certainty(subject_type, pattern_value)
        return :maybe unless subject_type.is_a?(Type::Constant)
        return :maybe unless VALUE_EQUALITY_CLASSES.any? { |klass| subject_type.value.is_a?(klass) }

        pattern_value == subject_type.value ? :yes : :no
      end

      # Equality fragment of `type` against a trusted literal.
      #
      # String/Symbol/Integer equality narrows only when the current domain is already a
      # finite union of trusted literals. Nil and booleans are singleton values, so they can be
      # extracted from a mixed union such as `Integer | nil` without manufacturing a new
      # positive domain from the comparison alone.
      def narrow_equal(type, literal)
        return type unless Complements.trusted_equality_literal?(literal)

        if Complements.singleton_literal?(literal)
          Complements.narrow_singleton_equal(type, literal)
        elsif Complements.finite_trusted_literal_domain?(type)
          Complements.narrow_finite_equal(type, literal)
        else
          type
        end
      end

      # Complement of {.narrow_equal}. Negative facts are domain-relative: they remove a literal
      # from an already-known domain but do not create an unbounded difference type when the
      # domain is broad or dynamic.
      def narrow_not_equal(type, literal)
        return type unless Complements.trusted_equality_literal?(literal)

        if Complements.singleton_literal?(literal)
          Complements.narrow_singleton_not_equal(type, literal)
        elsif Complements.finite_trusted_literal_domain?(type)
          Complements.narrow_finite_not_equal(type, literal)
        else
          type
        end
      end

      # Integer-comparison fragment of `type` against an Integer literal `bound`. Narrows the
      # receiver of `x < n`, `x <= n`, `x > n`, `x >= n` (and the reversed forms) to the subset
      # of the existing domain that satisfies the comparison. Hooks in:
      # - `Constant<Integer>` is preserved when it satisfies the comparison, otherwise collapsed
      #   to `Bot`.
      # - `IntegerRange[a..b]` becomes the intersection with the half-line implied by the
      #   comparison; an empty intersection collapses to `Bot`, a single-point intersection
      #   collapses to `Constant<Integer>`.
      # - `Nominal[Integer]` becomes the half-line itself (e.g. `x > 0` on `Nominal[Integer]` is
      #   `positive_int`).
      # - `Union` narrows each member independently.
      # - Other carriers (Float, String, Top, Dynamic) flow through unchanged: the analyzer does
      #   not have a Float-range carrier today, and no other carrier participates in numeric
      #   ordering.
      def narrow_integer_comparison(type, comparator, bound)
        return type unless bound.is_a?(Integer) && %i[< <= > >=].include?(comparator)

        narrow_integer_comparison_dispatch(type, comparator, bound)
      end

      # Float-comparison fragment of `type` against a numeric literal `bound` (ADR-109 WD5). This
      # is a TRUTHY-EDGE rule only: `x > c` is false for NaN, so the set that satisfies it is the
      # range `Float[c..]`, but the set that fails it is that range's complement PLUS NaN, which no
      # range spells. Callers apply it to the truthy edge and keep the entry type on the falsy edge.
      # `x > c` narrows to the closed envelope `Float[c..]` rather than the exact `(c, ∞]` (one
      # double wider; the exact form is deferred until a rule demands the removed point), `x < c`
      # to the exact `Float[...c]`. Hooks in:
      # - `Constant<Float>` is preserved when it satisfies the comparison, otherwise collapsed to
      #   `Bot` (a NaN constant satisfies nothing);
      # - `FloatRange` becomes its intersection with the half-line, `Bot` when empty;
      # - `Nominal[Float]` becomes the half-line itself;
      # - `Union` narrows each member independently; Integer-rooted and other carriers flow
      #   through unchanged (the Integer rule above owns them).
      def narrow_float_comparison(type, comparator, bound)
        return type unless (bound.is_a?(Integer) || bound.is_a?(Float)) && %i[< <= > >=].include?(comparator)

        bound = bound.to_f
        return type if bound.nan? || bound.infinite?

        narrow_float_comparison_dispatch(type, comparator, bound)
      end

      # The truthy edge of a numeric comparison: the Integer rule for Integer-rooted members, then
      # the Float rule for Float-rooted ones. Never apply this to a falsy edge (see
      # {.narrow_float_comparison}).
      def narrow_numeric_comparison_truthy(type, comparator, bound)
        narrow_float_comparison(narrow_integer_comparison(type, comparator, bound), comparator, bound)
      end

      # Intersects the Float-rooted members of `type` with `range` (a `FloatRange`), leaving every
      # other member unchanged. `x.nan?` narrows its FALSY edge with `non_nan_float`; `x.finite?`
      # narrows its TRUTHY edge with `finite_float`; the other edge of each keeps the entry type
      # (NaN is truthy for `nan?` and nothing else is known there; `!finite?` admits NaN and ±∞).
      def narrow_float_to_range(type, range)
        case type
        when Type::Constant
          type.value.is_a?(Float) && !range.covers?(type.value) ? Type::Combinator.bot : type
        when Type::FloatRange
          intersect_float_bounds(type, range.min, range.max, range.exclude_end?)
        when Type::Nominal
          float_nominal?(type) ? range : type
        when Type::Union
          Type::Combinator.union(*type.members.map { |m| narrow_float_to_range(m, range) })
        else
          type
        end
      end

      # Equality fragment of `type` against an Integer `value`. `Constant<Integer>` is preserved
      # when it equals `value`, otherwise collapses to `Bot`. `IntegerRange` covers? `value`
      # narrows to `Constant[value]`; an out-of-range comparison collapses to `Bot`.
      # `Nominal[Integer]` narrows to `Constant[value]`. `Union` narrows each member.
      def narrow_integer_equal(type, value)
        return type unless value.is_a?(Integer)

        narrow_integer_equal_dispatch(type, value)
      end

      # Complement of {.narrow_integer_equal}. Removes a single integer value from the domain
      # when one endpoint of an `IntegerRange` is exactly that value (so the result stays a
      # contiguous range). Domains where the value sits strictly between the endpoints stay
      # unchanged: punching a hole would require a two-piece carrier the lattice does not yet
      # model.
      def narrow_integer_not_equal(type, value)
        return type unless value.is_a?(Integer)

        case type
        when Type::Constant
          type.value == value ? Type::Combinator.bot : type
        when Type::IntegerRange
          narrow_integer_range_not_equal(type, value)
        when Type::Union
          Type::Combinator.union(*type.members.map { |m| narrow_integer_not_equal(m, value) })
        else
          type
        end
      end

      # Class-membership fragment of `type`: the subset whose inhabitants are instances of
      # `class_name` (or its subclasses when `exact: false`). `class_name` is the qualified name
      # of the class as it appears in source (`"Integer"`, `"Foo::Bar"`). Slice 6 phase 2
      # sub-phase 1 narrows the `if x.is_a?(C)` / `if x.kind_of?(C)` / `if x.instance_of?(C)`
      # truthy edge.
      #
      # Nominal narrowing is hierarchy-aware through the analyzer environment: when the bound
      # type is a supertype of `class_name` the result narrows DOWN to `Nominal[class_name]`
      # (e.g., `Numeric & Integer = Integer`); when the bound type is already a subtype it is
      # preserved; disjoint hierarchies collapse to `Bot`. Classes the environment cannot
      # resolve fall back to the conservative answer (the type unchanged) so the analyzer never
      # asserts narrowing it cannot prove.
      def narrow_class(type, class_name, exact: false, environment: Environment.default, scope: nil)
        context = ClassNarrowingContext.new(exact: exact, polarity: :positive, environment: environment,
                                            scope: scope)
        ClassDispatch.narrow_class_dispatch(type, class_name, context)
      end

      # Issue #1429 — true when `type` holds a member whose `Bot` under `is_a?(class_name)` rests only on Rigor's
      # reading of its type: a `Nominal`, other than the value-pinned `nil` / `true` / `false` classes, whose class
      # the environment orders `:disjoint` from `class_name`. A `Nominal` is a type Rigor inferred or read from a
      # signature, and a program can hold another object there: `$stdout` is typed `IO`, and a test runs it with a
      # `StringIO`, which is not an `IO` subclass. The narrowing still reads such a guard's edge as `Bot`, so the
      # arm is not checked; what this answers is whether the `Bot` may stand as a verdict that the code is dead
      # (`flow.unreachable-clause`). The carriers that record what the file literally shows (`Constant`, `Tuple`,
      # `HashShape`, `Singleton`) and the value-pinned classes do not count, so their verdicts stand.
      def disjoint_nominal_guard?(type, class_name, environment: Environment.default)
        members = type.is_a?(Type::Union) ? type.members : [type]
        members.any? do |member|
          member.is_a?(Type::Nominal) && !VALUE_PINNED_CLASSES.include?(member.class_name) &&
            member.class_name != class_name && environment.class_ordering(member.class_name, class_name) == :disjoint
        end
      end

      # Mirror of {.narrow_class} for the falsey edge of `is_a?`/`kind_of?`/`instance_of?`.
      # Inhabitants that DO satisfy the predicate are removed; inhabitants that do not are
      # preserved. Conservative on Top/Dynamic/Bot (preserved unchanged) because the analyzer
      # cannot prove the negative without a richer carrier.
      def narrow_not_class(type, class_name, exact: false, environment: Environment.default, scope: nil)
        context = ClassNarrowingContext.new(exact: exact, polarity: :negative, environment: environment,
                                            scope: scope)
        ClassDispatch.narrow_class_dispatch(type, class_name, context)
      end

      # Negation pair for `assert_value is ~refinement` / `predicate-if-* … is ~refinement`
      # directives. Computes the complement of `refinement` within the current local's domain
      # `current_type`.
      #
      # Carrier-by-carrier rules:
      #
      # - `Difference[base, Constant[v]]`. Complement of `base \ {v}` within `current_type`.
      #   Walk the current type's union members, keep each part disjoint from `base`, and add
      #   the removed-value Constant once when any current member covers it. `assert s is
      #   ~non-empty-string` over `s: String | nil` narrows to `Constant[""] | NilClass`.
      # - `IntegerRange[a, b]` (v0.0.5+ slice). Complement is the two open halves
      #   `Integer[..a-1]` and `Integer[b+1..]`, each intersected with the integer-domain parts of
      #   `current_type`. Non-integer parts (nil, String, …) of a Union receiver survive
      #   unchanged. `assert n is ~Integer[5..10]` over `n: Integer | nil` narrows to `Integer[..4] |
      #   Integer[11..] | NilClass`.
      # - `Type::Intersection[M1, M2, …]` (v0.0.5+ slice). De Morgan: `D \ (M1 ∩ M2) = (D \ M1)
      #   ∪ (D \ M2)`. Each member's complement is computed independently within
      #   `current_type` and the results are unioned. Members the algebra cannot complement
      #   (Refined, non-Constant Difference, …) contribute `current_type` itself, so the union
      #   widens the answer to `current_type` — sound but imprecise.
      # - `Refined[base, predicate]`. Predicate complements are not reducible to a finite
      #   carrier without a richer shape (e.g. `~lowercase-string` is "uppercase OR
      #   mixed-case"); `current_type` is returned unchanged.
      def narrow_not_refinement(current_type, refinement_type)
        case refinement_type
        when Type::Difference
          return current_type unless refinement_type.removed.is_a?(Type::Constant)

          Complements.complement_difference(current_type, refinement_type)
        when Type::IntegerRange
          Complements.complement_integer_range(current_type, refinement_type)
        when Type::Intersection
          Complements.complement_intersection(current_type, refinement_type)
        when Type::Refined
          Complements.complement_refined(current_type, refinement_type)
        else
          current_type
        end
      end

      # ADR-7 § "Slice 4-A" — public Fact-shaped narrowing entry. Distinguishes a
      # `Nominal[<class>]`-typed Fact (uses `narrow_class` / `narrow_not_class` for
      # hierarchy-aware narrowing) from a refinement-shaped Fact (refined types, IntegerRange,
      # Difference, …). The implementation lives next to its sibling helpers `narrow_class` and
      # `narrow_not_refinement`; consumers outside `Narrowing` (today:
      # `StatementEvaluator`'s post-return assertion path) reach for it via
      # `Rigor::Inference::Narrowing.narrow_for_fact`.
      def narrow_for_fact(current, fact, environment)
        if fact.type.is_a?(Type::Nominal) && fact.type.type_args.empty?
          class_name = fact.type.class_name
          return narrow_not_class(current, class_name, exact: false, environment: environment) if fact.negative?

          return narrow_class(current, class_name, exact: false, environment: environment)
        end

        return narrow_not_refinement(current, fact.type) if fact.negative?

        fact.type
      end

      # Issue #1429 — the key a constant reference's guard narrowing is recorded under ({Scope#constant_narrowing}):
      # its spelling, with a leading `::` kept, since `::Foo` and `Foo` may name two constants. nil for a path on a
      # dynamic base (`expr::Foo`) and for any other node.
      def constant_key(node)
        name = Source::ConstantPath.qualified_name_or_nil(node)
        return nil if name.nil?

        Source::ConstantPath.rooted?(node) ? "::#{name}" : name
      end

      # Issue #1446 — the classes a class guard narrowed the receiver `node` to where the guard left it `bot`
      # ({Scope#bot_guard_classes_for}), or nil: a node that is not a local, instance-variable, global or constant
      # read, or one no such guard narrowed.
      def bot_guard_classes_of(node, scope)
        case node
        when Prism::LocalVariableReadNode then scope.bot_guard_classes_for(:local, node.name)
        when Prism::InstanceVariableReadNode then scope.bot_guard_classes_for(:ivar, node.name)
        when Prism::GlobalVariableReadNode then scope.bot_guard_classes_for(:global, node.name)
        when Prism::ConstantReadNode, Prism::ConstantPathNode
          key = constant_key(node)
          key && scope.bot_guard_classes_for(:constant, key)
        end
      end

      # Public predicate analyser. Returns `[truthy_scope, falsey_scope]`, always; when no
      # narrowing rule matches the predicate node both entries are the receiver scope unchanged.
      def predicate_scopes(node, scope)
        return [scope, scope] if node.nil?

        edges = analyse(node, scope)
        return [scope, scope] if edges.nil?

        # Issue #3773 S5 — applied once to the whole predicate (never inside {.analyse}) so k marks cost k probes.
        OptimisticOrigin.keep_narrowed_marks(scope, edges) { |probe, kind, name| analyse(node, probe, [kind, name]) }
      end

      # Issue #1468 — the scope the arguments and block of a safe-navigation call `recv&.m(…)` run under. Ruby
      # evaluates them only once `recv` is known non-nil, so `klass&.new(klass.flag?)` reads `klass` without its
      # `nil`, as `if klass then klass.new(klass.flag?) end` does. Only `nil` is removed: `false&.m(x)` still calls
      # `m`. The call's own value keeps its skipped-call `nil` (`ExpressionTyper#safe_navigation_call_type`).
      #
      # The receiver is one a guard narrows ({.receiver_slot}: a local, instance variable, global or constant), or a
      # safe-navigation call on such a receiver whose own arguments and block hold no write or jump
      # ({OperandEffects}): `a&.b(a.c)&.d(a.e)` runs `d` only when `a&.b(…)` answered non-nil, which it cannot on a
      # nil `a`, and nothing between the two reads rebinds `a`. `scope` itself when nothing narrows, and for a call
      # that is not `&.`.
      def safe_navigation_scope(call_node, scope)
        return scope unless call_node.safe_navigation?

        non_nil_receiver_scope(call_node.receiver, scope) || scope
      end

      # The scope the block of a safe-navigation call is entered from: {.safe_navigation_scope}, unless the narrowing
      # may not hold for the whole body. An argument that writes may rebind the receiver before the block runs
      # (`f&.two(f = nil) { f.run }`), and a block that writes the receiver hands the next iteration what it wrote
      # (`a&.each { a.size; a = nil }`); either keeps `scope`.
      def safe_navigation_block_scope(call_node, scope)
        return scope unless call_node.safe_navigation?
        return scope if OperandEffects.any?(call_node.arguments)

        root = call_node.receiver
        root = root.receiver while root.is_a?(Prism::CallNode) && root.safe_navigation?
        return scope if root.respond_to?(:name) && OperandEffects.written_variables(call_node.block).include?(root.name)

        safe_navigation_scope(call_node, scope)
      end

      # Slice 7 phase 5 — `case`/`when` narrowing.
      #
      # Given the subject of a `case` (the expression after the `case` keyword) and an array of
      # `when`-clause condition nodes (`when_clause.conditions`), returns a pair of scopes:
      #
      # - `body_scope`: the scope under which the body of the `when` clause MUST be evaluated.
      #   The subject local is narrowed by the union of every condition's truthy edge so the
      #   body sees the most specific type compatible with "any of the conditions matched".
      # - `falsey_scope`: the scope under which the next branch (the next `when` or the `else`)
      #   MUST be evaluated. The subject is narrowed by the conjunction of every condition's
      #   falsey edge.
      #
      # The narrowing is best-effort: if the subject is not a slot a guard narrows
      # ({.case_subject_slot}: a local, instance variable, global or constant read, or a write to a
      # local or instance variable) or none of the condition shapes are recognised, both returned
      # scopes equal the input scope. The catalogue mirrors {.case_equality_target_class}: static class/module
      # constants narrow as `is_a?`; integer/float-endpoint ranges narrow to `Numeric`;
      # string-endpoint ranges narrow to `String`; regexp literals narrow as
      # {.regexp_case_equality_type} says; a `nil`, `true` or `false` literal narrows as its
      # class does ({.when_condition_class}).
      # Issue #3773 S5 — keeps the subject's optimistic mark per {CaseMissVerdict.clause}'s three-valued verdict.
      def case_when_scopes(subject, conditions, scope)
        edges = case_clause_edges(subject, conditions, scope)
        OptimisticOrigin.keep_narrowed_marks(scope, edges) do |probe, kind, name|
          CaseMissVerdict.clause_probe(conditions, probe, kind, name)
        end
      end

      def case_clause_edges(subject, conditions, scope)
        # Applied even when the subject is not a narrowable local read.
        body_scope, tested = when_regex_globals_scopes(conditions, scope)

        # Issue #1429 — a global or constant subject (`case $stdout when StringIO`) narrows as a local does, and so
        # does an instance variable (#1446).
        slot = case_subject_slot(subject, scope)
        return [body_scope, tested] if slot.nil?

        truthy_type, falsey_type = case_when_types(scope, slot.current, conditions)
        classes = conditions.map do |condition|
          lexical_class_name(condition, scope) || case_equality_target_class(condition)
        end
        body_scope = record_bot_guard(narrow_guarded_slot(body_scope, slot, truthy_type), slot, truthy_type, classes)
        body_scope = CaseLiterals.mark_range_numeric(body_scope, slot, conditions)
        marked = unwrap_case_subject(subject).is_a?(Prism::LocalVariableReadNode) && scope.gradual_narrowing?(slot.name)
        # A marked subject keeps its mark under any `when` (`when "r"` narrows it without writing it); an unmarked one
        # is stamped only under class conditions.
        if marked || classes.none?(&:nil?)
          static = gradual_union_slot?(slot) ? gradual_static_part(slot.current) : nil
          static &&= case_when_types(scope, static, conditions).first
          body_scope = mark_gradual_narrowing(body_scope, slot, truthy_type, marked: marked, narrowed_static: static)
        end
        falsey_scope = case_when_falsey_scope(tested, slot, falsey_type, marked)
        CaseLiterals.keep_range_marks(scope, [body_scope, falsey_scope])
      end

      # The scope past a `when` clause none of whose conditions matched: `tested` with the subject narrowed to
      # `falsey_type`, keeping a marked subject's mark.
      def case_when_falsey_scope(tested, slot, falsey_type, marked)
        falsey_scope = narrow_guarded_slot(tested, slot, falsey_type)
        marked ? falsey_scope.with_gradual_narrowing_mark(slot.name) : falsey_scope
      end
      private_class_method :case_when_falsey_scope

      # `[body_scope, falsey_scope]` for the match globals of a `when` clause. C1 — `case x when /re/` runs
      # `/re/ === x`, which sets the regex match-data globals exactly as a successful `=~` does, so the body binds
      # `$~`/`$&`/`$1..$N` as the match edge does ({.apply_when_regex_globals}). Issues #3147, #1372 — the next
      # clause, the `else` and the code after the `case` are reached only once every condition's `===` ran and
      # failed, so they forget what an earlier match bound ({.forget_when_regex_globals}).
      def when_regex_globals_scopes(conditions, scope)
        # Issue #4085 — but for a regex literal, whose groups the body reads, what a `===` leaves is not known.
        scope = scope.untyped_match_globals if conditions.none?(Prism::RegularExpressionNode)
        [apply_when_regex_globals(conditions, scope), forget_when_regex_globals(conditions, scope)]
      end

      # Issues #3147, #1372 — `scope` as the path where every condition of a `when` clause failed leaves it: the match
      # globals forgotten when a condition is known to be a Regexp ({MatchRebinding::Operands.known_regexp_operand?})
      # or may run a match ({MatchRebinding.may_match?}), since its `===` rebound `$~`. Forgotten rather than bound to
      # the failed match's `nil`, and kept past a condition the analyzer cannot type, so correct code is not reported.
      def forget_when_regex_globals(conditions, scope)
        return scope unless scope.match_globals_bound?
        return scope unless conditions.any? { |condition| known_regexp_condition?(condition, scope) }

        scope.forget_match_globals
      end

      def known_regexp_condition?(condition, scope)
        MatchRebinding::Operands.known_regexp_operand?(condition, scope) || MatchRebinding.may_match?(condition, scope)
      end
      private_class_method :known_regexp_condition?

      # Issue #1372 — `[body_scope, falsey_scope]` for an `in` clause that is not a bare class pattern: `scope` for both
      # unless the pattern holds a value known to be a Regexp ({MatchRebinding::Operands.known_regexp_pattern?}). Then
      # both forget the match globals, except the body of a bare regex literal, which reads its match edge.
      def in_pattern_regex_scopes(pattern, scope)
        return [scope, scope] unless MatchRebinding::Operands.known_regexp_pattern?(pattern, scope)

        forgotten = scope.forget_match_globals
        body = pattern.is_a?(Prism::RegularExpressionNode) ? apply_when_regex_globals([pattern], scope) : forgotten
        [body, forgotten]
      end
      private_class_method :case_clause_edges

      # Issue #3445 — whether a `case`/`when` with no `else` has no "nothing matched" path: its subject reads `Bot` in
      # `scope`, the falsey scope after the last clause. An inferred parameter's `Bot` proves nothing (ADR-67).
      #
      # The one certainty reader that does not ask {CertaintyGate}: over a subject that may be the `nil` its type omits
      # the verdict stands, and a miss no clause takes is not typed. Asking the gate was built and withdrawn (#3988):
      # the marks are kept on values that cannot miss (`h[k] || raise`, a `key?`-guarded read, `[1, 'a'].sample`), so
      # it reported `call.possible-nil-receiver` on correct programs. Asked again when the marks are exact (#1299,
      # #3830) and the gate knows a miss's answer (#3773 S8).
      def exhausted_when_case?(node, scope)
        return false unless node.is_a?(Prism::CaseNode) && node.else_clause.nil? && node.conditions.any?

        slot = case_subject_slot(node.predicate, scope)
        slot&.current.is_a?(Type::Bot) && !(%i[local ivar].include?(slot.kind) && scope.inferred_param?(slot.name))
      end

      CASE_SUBJECT_KINDS = %i[local ivar global constant].freeze
      private_constant :CASE_SUBJECT_KINDS

      # The slot a `case` subject narrows. Issue #2211 — a subject that writes a local or instance variable
      # (`case (x = v)`, `case x = v`) tests the value it stores, which the variable holds in every clause, so the
      # clauses narrow the variable as they narrow a bare read of it: `case (x = s ? String(s) : nil) when String then
      # x.upcase end` reads `x` as `String`. A single-statement `(…)` is unwrapped.
      def case_subject_slot(subject, scope)
        subject = unwrap_case_subject(subject)
        case subject
        when Prism::LocalVariableWriteNode
          variable_slot(:local, subject.name, scope.local(subject.name), CASE_SUBJECT_KINDS)
        when Prism::InstanceVariableWriteNode
          variable_slot(:ivar, subject.name, scope.ivar(subject.name), CASE_SUBJECT_KINDS)
        else receiver_slot(subject, scope, kinds: CASE_SUBJECT_KINDS)
        end
      end
      private_class_method :case_subject_slot

      # The type `scope` binds the variable a `case` subject narrows to, or nil for a subject no guard narrows.
      def case_subject_type(subject, scope) = case_subject_slot(subject, scope)&.current

      # `subject` with each single-statement `(…)` around it removed: the node {.case_subject_slot} narrows through,
      # which `StatementEvaluator#when_test_rebinds_subject?` reads the same way.
      def unwrap_case_subject(subject)
        while subject.is_a?(Prism::ParenthesesNode) && subject.body.is_a?(Prism::StatementsNode) &&
              subject.body.body.size == 1
          subject = subject.body.body.first
        end
        subject
      end

      # Returns `[body_scope, falsey_scope]` for one clause of a `case` with a subject: a `when` clause narrows
      # through {.case_when_scopes}, and an `in` clause only for a bare class pattern ({.bare_class_pattern_node}),
      # which matches exactly when `subject.is_a?(C)`. Every other pattern can fail to match where a class test
      # passes (deconstruction arity, hash keys, a guard), so it narrows neither edge. The pattern's bindings are
      # the caller's to apply.
      def case_clause_scopes(subject, clause, scope)
        return case_when_scopes(subject, clause.conditions, scope) if clause.is_a?(Prism::WhenNode)

        class_node = bare_class_pattern_node(clause.pattern)
        return case_when_scopes(subject, [class_node], scope) if class_node

        literal_pattern_scopes(subject, clause.pattern, scope) || in_pattern_regex_scopes(clause.pattern, scope)
      end

      # The `[body_scope, falsey_scope]` of a literal `in` clause, or nil where it narrows nothing; the marks are kept
      # as {.case_when_scopes} and {.predicate_scopes} keep them.
      def literal_pattern_scopes(subject, pattern, scope)
        edges = analyse_literal_pattern(subject, pattern, scope)
        return nil if edges.nil?

        edges = keep_gradual_marks(pattern, scope, edges)
        OptimisticOrigin.keep_narrowed_marks(scope, edges) do |probe, kind, name|
          analyse_literal_pattern(subject, pattern, probe, [kind, name])
        end
      end
      private_class_method :literal_pattern_scopes

      # Whether the unmatched edge of a literal pattern removes a member of `type`.
      def literal_pattern_removes?(pattern, type, scope)
        nodes = literal_pattern_nodes(pattern)
        return false if nodes.nil?

        _, falsey = literal_pattern_types(type, nodes.map { |node| scope.type_of(node) })
        !falsey.nil? && falsey != type
      end

      # The literal nodes of a pattern made of literals alone (`lit`, `lit | lit`, `(lit)`, `lit => x`), or nil.
      def literal_pattern_nodes(pattern)
        case pattern
        when Prism::ParenthesesNode then literal_pattern_nodes(pattern.body)
        when Prism::IntegerNode, Prism::StringNode, Prism::SymbolNode, Prism::TrueNode, Prism::FalseNode, Prism::NilNode
          [pattern]
        when Prism::CapturePatternNode then literal_pattern_nodes(pattern.value)
        when Prism::AlternationPatternNode
          left = literal_pattern_nodes(pattern.left)
          right = literal_pattern_nodes(pattern.right)
          left && right && (left + right)
        end
      end

      # ADR-47 WD3a — the class-constant node of a `in C` / `in C => x` pattern (the only `in` shapes whose match is
      # pure `is_a?`), or nil for any pattern that deconstructs, binds, or matches a value.
      def bare_class_pattern_node(pattern)
        case pattern
        when Prism::ConstantReadNode, Prism::ConstantPathNode
          pattern
        when Prism::CapturePatternNode
          value = pattern.value
          value if value.is_a?(Prism::ConstantReadNode) || value.is_a?(Prism::ConstantPathNode)
        end
      end

      # When every condition is a `RegularExpressionNode` literal, the body edge narrows the
      # match-data globals as `RegexMatch.analyse_regex_match_predicate`'s truthy edge does. With multiple
      # regex conditions (`when /a/, /b/`) the body is reachable through any of them, so only
      # `$~`/`$&` are safely non-nil; numbered groups whose presence differs per alternative stay
      # `String | nil`. With no regex condition the entry scope passes through unchanged.
      #
      # Issue #1474 — a clause that mixes a regex literal with another condition (`when /(a)/,
      # "lit"`) is also entered through the other conditions: each regex literal before them ran
      # its `===` and failed, leaving the globals nil, and a condition before any regex leaves
      # them as they were. The body scope then joins the match globals of every way in rather
      # than claiming the regex matched: each condition contributes the scope its own `===`
      # leaves — a regex literal's truthy edge, the falsey edge of the regex literals that
      # failed before it, the entry state where none ran, and the unknown-match edges for a
      # condition that may itself be or run a Regexp ({MatchRebinding::Operands.pattern_value?},
      # {MatchRebinding.may_match?}).
      def apply_when_regex_globals(conditions, scope)
        regexes = conditions.grep(Prism::RegularExpressionNode)
        return scope if regexes.empty?

        analysis = RegexGroups.analyze(regexes.first.unescaped, extended: regexes.first.extended?) if regexes.size == 1
        groups = RegexGroups.required_indices(analysis)
        truthy, falsey = RegexMatch.regex_match_predicate_scopes(scope, groups, analysis)
        return truthy if regexes.size == conditions.size

        empty_truthy, empty_falsey = RegexMatch.regex_match_predicate_scopes(scope, Set.new)
        failed = scope
        paths = conditions.map do |condition|
          kind = when_regex_condition_kind(condition, scope)
          path, failed = when_regex_condition_scopes(kind, failed, truthy, falsey, empty_truthy, empty_falsey)
          path
        end
        paths.reduce(:join)
      end

      # How a `when` condition's `===` can touch the match globals, for {#apply_when_regex_globals}:
      # `:literal` a `RegularExpressionNode`, whose match the clause's shared unconditional groups
      # describe; `:interpolated` an interpolated regex literal, a definite match whose groups are
      # unknown; `:may_match` any other condition that may be a Regexp or run one, whose `===`
      # outcome for the globals is unknown; `:neutral` a condition whose `===` and evaluation run
      # no match, leaving the globals as the earlier conditions left them.
      def when_regex_condition_kind(condition, scope)
        return :literal if condition.is_a?(Prism::RegularExpressionNode)
        return :interpolated if condition.is_a?(Prism::InterpolatedRegularExpressionNode)
        if MatchRebinding::Operands.pattern_value?(condition, scope) ||
           MatchRebinding.may_match?(condition, scope)
          return :may_match
        end

        :neutral
      end

      # `[body_path_scope, failed_scope]` for one `when` condition of a mixed clause, `failed`
      # being the globals state the conditions before it left. On the path where this condition's
      # `===` matched the body reads the truthy edge (`:literal`), the ungrouped truthy edge
      # (`:interpolated`), the join of that edge with `failed` (`:may_match` — it may not have
      # been a match at all), or `failed` itself (`:neutral`). On the path where it failed the
      # next conditions read the matching falsey edge, the ungrouped one, the join of it with
      # `failed`, or `failed`.
      def when_regex_condition_scopes(kind, failed, truthy, falsey, empty_truthy, empty_falsey)
        case kind
        when :literal then [truthy, falsey]
        when :interpolated then [empty_truthy, empty_falsey]
        when :may_match then [empty_truthy.join(failed), failed.join(empty_falsey)]
        else [failed, failed]
        end
      end

      # Issue #2443, #1371 — the scope the block of a call that yields only after it has matched in the caller's frame
      # enters with ({MatchRebinding::YieldingMatch}): the match edge of `pattern`, the call's pattern argument, over
      # `scope` with the match globals forgotten. `$~` is a `MatchData`, `$&` and the pre- and post-match a `String`,
      # and so is each numbered group {#yielded_capture_analysis} vouches for; every other group is unbound, so it
      # reads the RBS `String?` whatever an earlier match in the method bound it to.
      def yielded_match_scope(scope, pattern)
        analysis = yielded_capture_analysis(pattern)
        RegexMatch.regex_match_predicate_scopes(scope, RegexGroups.required_indices(analysis), analysis).first
      end

      # The pattern sources {#yielded_capture_analysis} reads groups from: literal characters, `.`, the anchors, the
      # quantifiers, `|`, plain and `(?:…)` groups, the class escapes, `\n`, `\r` and `\t`, an escaped punctuation
      # character, and a bracket class holding only those with no bracket inside it. The group walk
      # ({RegexGroups}) reads these right; it misreads sources outside them (#2472, #1476).
      PLAIN_PATTERN_ATOM = %r{[A-Za-z0-9 _\-.,:;=<>!@%&~'"`/^$+*?|(){}#]|\\[wWdDsShHnrt]|\\[^A-Za-z0-9\s]}
      PLAIN_PATTERN_CLASS =
        %r{\[\^?(?:[A-Za-z0-9 _\-.,:;=<>!@%~'"`/^$+*?|(){}#]|\\[wWdDsShHnrt]|\\[^A-Za-z0-9\s])+\]}
      PLAIN_PATTERN = /\A(?:#{PLAIN_PATTERN_CLASS}|#{PLAIN_PATTERN_ATOM}|\\[bBAzZG])*\z/
      OTHER_GROUP_FORM = /\(\?(?!:)/
      private_constant :PLAIN_PATTERN_ATOM, :PLAIN_PATTERN_CLASS, :PLAIN_PATTERN, :OTHER_GROUP_FORM

      # Issue #1371 — the {RegexGroups::Analysis} of `pattern`, read only from a regex literal written between
      # slashes, without interpolation or the `x` flag, whose source is a {PLAIN_PATTERN} with no `(?` form but `(?:`
      # (and which {RegexGroups} reads: no stacked quantifier). Any other pattern, a String one included, is nil and
      # vouches for no group: declining costs precision, while a misread group would read `String` where Ruby has nil. A
      # `%r` literal is declined because its source escapes the delimiter, which hides a quantifier from the walk:
      # `%r,(a){\,1}b,` is `/(a){,1}b/`.
      def yielded_capture_analysis(pattern)
        return nil unless pattern.is_a?(Prism::RegularExpressionNode) && !pattern.extended?
        return nil unless pattern.opening == "/"

        RegexGroups.analyze(pattern.content) if plain_pattern_source?(pattern.content)
      end

      def plain_pattern_source?(source)
        source.ascii_only? && PLAIN_PATTERN.match?(source) && !OTHER_GROUP_FORM.match?(source)
      end
      private_class_method :yielded_capture_analysis, :plain_pattern_source?

      # Issue #2443 — true when every member of `type` is a String (a project subclass included) or a `Dynamic` that
      # is untyped or may hold only Strings, Symbols and nil ({RegexMatch.match_member_kind}). A `nil` member never runs
      # the block, so it counts neither way.
      def string_match_receiver?(type, scope)
        kinds = RegexMatch.match_member_kinds(type, scope) - [:nil]
        !kinds.empty? && kinds.all? { |kind| %i[string string_subclass dynamic].include?(kind) }
      end

      # Internal analyser. Returns `[truthy_scope, falsey_scope]` when the predicate shape is
      # recognised, or `nil` to signal "no narrowing" so the public surface can fall back to the
      # entry scope. Issue #1359 — a condition whose value is a `gets`-family reader's, the bare call
      # or a variable written with it (`while gets`, `if (line = gets)`), also binds `$_` on each edge
      # to the line the reader returned ({LastLine.predicate_scopes}).
      def analyse(node, scope, miss_target = nil)
        edges = analyse_shape(node, scope, miss_target)
        reader = last_line_condition(node)
        edges = LastLine.predicate_scopes(reader, scope, edges) if reader
        keep_gradual_marks(node, scope, edges)
      end

      # Issue #2656 — a guard edge narrows a local; it does not write it. So a local a class guard marked as a gradual
      # narrowing ({Scope#with_gradual_narrowing_mark}) keeps the mark on both edges of every later predicate
      # (`return if x.nil?`, `x != ""`, a second class guard), which bind the narrowed type through `with_local` and
      # drop it. A local the predicate itself writes (`if (x = v)`) loses it, as any write does.
      def keep_gradual_marks(node, scope, edges)
        return edges if edges.nil? || (edges[0].equal?(scope) && edges[1].equal?(scope))

        edges = CaseLiterals.keep_range_marks(scope, edges)
        names = scope.gradual_narrowing_names
        return edges if names.empty?

        # Defensive: the statement walk binds a predicate's own write (`if (x = v)`) before its edges are read, so the
        # mark is already gone there; the exclusion keeps a write that reached here from carrying it.
        names -= OperandEffects.written_variables(node).map(&:to_sym)
        return edges if names.empty?

        edges.map do |edge|
          names.reduce(edge) do |acc, name|
            next acc if acc.local(name).nil?

            acc = acc.with_gradual_narrowing_mark(name)
            scope.declaration_sourced?(:exact_surface, name) ? acc.with_exact_surface(name) : acc
          end
        end
      end

      # The reader call a condition's value is, or nil.
      def last_line_condition(node)
        call =
          case node
          when Prism::CallNode then node
          when Prism::LocalVariableWriteNode, Prism::InstanceVariableWriteNode, Prism::ClassVariableWriteNode,
               Prism::GlobalVariableWriteNode
            node.value
          end
        call if call.is_a?(Prism::CallNode) && LastLine::READERS.include?(call.name)
      end
      private_class_method :last_line_condition

      def analyse_shape(node, scope, miss_target = nil)
        case node
        when Prism::ParenthesesNode then analyse_parentheses(node, scope, miss_target)
        when Prism::StatementsNode then analyse_statements(node, scope, miss_target)
        when Prism::LocalVariableReadNode then analyse_local_read(node, scope)
        when Prism::LocalVariableWriteNode then analyse_local_write(node, scope)
        when Prism::InstanceVariableReadNode, Prism::InstanceVariableWriteNode then analyse_ivar(node, scope)
        when Prism::ClassVariableWriteNode, Prism::GlobalVariableWriteNode
          analyse_cvar_or_global_write(node, scope)
        when Prism::GlobalVariableReadNode, Prism::ConstantReadNode, Prism::ConstantPathNode,
             Prism::NumberedReferenceReadNode, Prism::BackReferenceReadNode
          analyse_slot_read(node, scope)
        when Prism::CallNode then analyse_call(write_receiver_as_read(node) || node, scope, miss_target)
        when Prism::AndNode, Prism::OrNode, Prism::IfNode, Prism::UnlessNode
          analyse_composition(node, scope, miss_target)
        when Prism::MatchWriteNode, Prism::MatchPredicateNode then analyse_match(node, scope, miss_target)
        end
      end
      private_class_method :analyse_shape

      # rubocop:disable-next Metrics/ClassLength
      class << self
        private

        def analyse_parentheses(node, scope, miss_target = nil)
          return nil if node.body.nil?

          analyse(node.body, scope, miss_target)
        end

        # The truthiness of a `StatementsNode` is determined by its last statement
        # (intermediate statements run for effect and then the predicate's value is the
        # tail's). Earlier statements MAY have scope effects, but Slice 6 phase 1 does NOT
        # thread those through the analyser (the StatementEvaluator has already produced
        # `post_pred` for the call site, and narrowing is layered on that scope).
        def analyse_statements(node, scope, miss_target = nil)
          return nil if node.body.empty?

          analyse(node.body.last, scope, miss_target)
        end

        def analyse_local_read(node, scope)
          local_truthiness_edges(node.name, scope)
        end

        # The falsey edge is where an optimistic lookup's miss lands (ADR-101, issue #2306): `Scope#with_local`
        # drops the issue #286 mark as a write does, so the edge re-takes the one `scope` holds. Without it the
        # join after `if v; …; end` with no `else` lost the mark on both arms and read `v` as nil-free, although
        # a miss reaches that join through the implicit else. The truthy edge proves the value non-nil, so it
        # keeps dropping the mark.
        # Both edges keep the groups `m = str.match(re)` records ({RegexMatch.carry_match_facts}, #3735): they describe
        # the value whenever it is a MatchData, so a later join of the two keeps them.
        def local_truthiness_edges(name, scope)
          current = scope.local(name)
          return nil if current.nil?

          falsey = RegexMatch.carry_match_facts(scope, scope.with_local(name, narrow_falsey(current)), name)
          [
            RegexMatch.carry_match_facts(scope, scope.with_local(name, narrow_truthy(current)), name),
            OptimisticOrigin.carry_local_mark(scope, falsey, name, nil)
          ]
        end

        # Assignment-in-condition: `if name = expr` and the more frequent `if cond && (name =
        # expr)` / `if cond && name = expr` Redmine-style guard. By the time narrowing runs,
        # `StatementEvaluator#eval_local_write` has already bound the assigned local in `scope`
        # to the rvalue type. The write's own truthiness IS the assigned value's truthiness, so
        # the truthy edge narrows the local by `narrow_truthy(current)` and the falsey edge by
        # `narrow_falsey(current)`. Mirrors `analyse_local_read` because the only meaningful
        # difference between "predicate is `var`" and "predicate is `var = expr`" is which scope
        # holds the just-bound value; the narrowing contract on the surrounding `if` is the
        # same.
        def analyse_local_write(node, scope)
          local_truthiness_edges(node.name, scope)
        end

        # Truthy guard on an instance variable. Covers both the bare read — `if @ivar`, the
        # left arm of `@ivar && @ivar.foo`, the receiver of `unless @ivar.nil?` once `!`
        # reverses it — and the assignment-in-condition write `if @ivar = expr`. Mirrors
        # `analyse_local_read` / `analyse_local_write`: the truthy edge narrows the ivar by
        # `narrow_truthy` (dropping `nil` / `false`), the falsey edge by `narrow_falsey`. The
        # narrowing is scoped to the guarded branch only, so it is purely additive — it never
        # widens or re-narrows the ivar binding seen elsewhere.
        def analyse_ivar(node, scope)
          current = scope.ivar(node.name)
          return nil if current.nil?

          # The falsey edge keeps the optimistic mark, as {#local_truthiness_edges} explains.
          falsey = scope.with_ivar(node.name, narrow_falsey(current))
          [
            scope.with_ivar(node.name, narrow_truthy(current)),
            OptimisticOrigin.carry_ivar_mark(scope, falsey, node.name, nil)
          ]
        end

        def analyse_cvar_or_global_write(node, scope)
          return analyse_cvar_write(node, scope) if node.is_a?(Prism::ClassVariableWriteNode)

          analyse_global_write(node, scope)
        end

        def analyse_cvar_write(node, scope)
          current = scope.cvar(node.name)
          return nil if current.nil?

          [
            scope.with_cvar(node.name, narrow_truthy(current)),
            scope.with_cvar(node.name, narrow_falsey(current))
          ]
        end

        def analyse_global_write(node, scope)
          current = scope.global(node.name)
          return nil if current.nil?

          [
            scope.with_global(node.name, narrow_truthy(current)),
            scope.with_global(node.name, narrow_falsey(current))
          ]
        end

        # Issue #1429 — `if $g`, `return unless $g`, `if CONFIG`: the truthiness guard on a global or constant
        # read, the counterpart of {#analyse_local_read} ({#narrow_slot}).
        def analyse_slot_read(node, scope)
          slot = receiver_slot(node, scope, kinds: GLOBAL_AND_CONSTANT)
          return nil if slot.nil?

          [
            narrow_slot(scope, slot, narrow_truthy(slot.current)),
            narrow_slot(scope, slot, narrow_falsey(slot.current))
          ]
        end

        GLOBAL_AND_CONSTANT = %i[global constant].freeze
        CLASS_GUARD_SLOT_KINDS = %i[ivar global constant].freeze
        ALL_SLOT_KINDS = %i[local ivar global constant].freeze
        private_constant :GLOBAL_AND_CONSTANT, :CLASS_GUARD_SLOT_KINDS, :ALL_SLOT_KINDS

        # The {ReceiverSlot} `node` reads, among `kinds`, or nil. A local or instance variable needs a binding. A
        # global the scope does not bind is read as it reads unbound, and a constant reference as it resolves
        # (through any narrowing already on it), so a guard narrows it from that type.
        def receiver_slot(node, scope, kinds: ALL_SLOT_KINDS)
          case node
          when Prism::LocalVariableReadNode then variable_slot(:local, node.name, scope.local(node.name), kinds)
          when Prism::InstanceVariableReadNode then variable_slot(:ivar, node.name, scope.ivar(node.name), kinds)
          when Prism::GlobalVariableReadNode then global_slot(node, scope, kinds)
          when Prism::NumberedReferenceReadNode
            reference_slot(:"$#{node.number}", node, scope, kinds)
          when Prism::BackReferenceReadNode then reference_slot(node.name.to_sym, node, scope, kinds)
          when Prism::ConstantReadNode, Prism::ConstantPathNode then constant_slot(node, scope, kinds)
          end
        end

        def variable_slot(kind, name, current, kinds)
          return nil if current.nil? || !kinds.include?(kind)

          ReceiverSlot.new(kind: kind, name: name, current: current)
        end

        def global_slot(node, scope, kinds)
          return nil unless kinds.include?(:global)

          ReceiverSlot.new(kind: :global, name: node.name, current: scope.global(node.name) || scope.type_of(node))
        end

        # Issue #1477 — the {ReceiverSlot} a numbered (`$1`) or back-reference (`$&`) read narrows on: the match
        # global it names, read as the scope binds it or as it reads unbound, as a `GlobalVariableReadNode` is.
        def reference_slot(name, node, scope, kinds)
          return nil unless kinds.include?(:global)

          ReceiverSlot.new(kind: :global, name: name, current: scope.global(name) || scope.type_of(node))
        end

        def constant_slot(node, scope, kinds)
          return nil unless kinds.include?(:constant)

          key = constant_key(node)
          return nil if key.nil?

          ReceiverSlot.new(kind: :constant, name: key, current: scope.type_of(node))
        end

        # `scope` with `slot`'s receiver read as `type` on one edge. A local or instance variable rebinds as its
        # analysers always did. A global or constant is left alone when the edge learns nothing (`type` is what
        # it read), and otherwise narrows with its pre-guard type recorded, so code that may rebind it restores
        # the binding ({Scope#forget_guard_narrowings}); the frame-local specials skip the record.
        def narrow_slot(scope, slot, type)
          case slot.kind
          when :local then scope.with_local(slot.name, type)
          when :ivar then scope.with_ivar(slot.name, type)
          when :global then narrow_global_slot(scope, slot, type)
          else
            type == slot.current ? scope : scope.with_constant_narrowing(slot.name, type, slot.current)
          end
        end

        # Issue #1446 — {#narrow_slot} for a class guard: an instance variable narrows with its pre-guard type
        # recorded, as a global does, since code that may reach `self` may rebind it. The other guards on an instance
        # variable keep {#narrow_slot}'s unrecorded binding.
        def narrow_guarded_slot(scope, slot, type)
          return narrow_slot(scope, slot, type) unless slot.kind == :ivar
          return scope if type == slot.current

          scope.with_guarded_ivar(slot.name, type, slot.current)
        end

        # Issue #1446 — `scope`, the guard's truthy edge, with `class_names` recorded for `slot` when the guard left
        # it `bot` ({Scope#with_bot_guard_classes}): the value that passes it is one of those classes. Nothing is
        # recorded when a condition names no class.
        def record_bot_guard(scope, slot, type, class_names)
          return scope unless type.is_a?(Type::Bot) && !class_names.empty? && class_names.none?(&:nil?)

          scope.with_bot_guard_classes(slot.kind, slot.name, class_names)
        end

        def narrow_global_slot(scope, slot, type)
          return scope if type == slot.current

          record = !UNRECORDED_GUARD_GLOBALS.include?(slot.name) && !scope.match_data_global?(slot.name)
          scope.with_guarded_global(slot.name, type, slot.current, record: record)
        end

        # `if /(?<x>...)/ =~ str` — Prism wraps the `=~` call in a `MatchWriteNode` listing the
        # named-capture targets. The parent `eval_match_write` has already bound each target to
        # `String | nil`; in the truthy branch (the regex matched) each target reads `String` (or its
        # refinement) where every match sets it, `nil` where no match ever sets it (inside a negative
        # lookahead, #4053), and the set-or-nil union where a match may leave it unset or the walk leaves
        # it unstatused (optional, alternation-set, an unmodelled occurrence, #4055, #4058); in the falsey
        # branch (no match) every capture is `nil`. Only an unread pattern keeps the `String`-or-refinement
        # baseline.
        # Subtract the dead half on each edge so callers like `year.upcase` inside the truthy
        # branch no longer fire `possible-nil-receiver`.
        #
        # v0.1.1 Track 1 slice 1 — when the regex source is a statically known
        # `RegularExpressionNode` and a named capture's body matches one of the curated shapes
        # in {Rigor::Builtins::RegexRefinement::RULES}, the truthy branch narrows further than
        # `String` to the matching imported refinement (e.g. `decimal-int-string` for `\d+`).
        # Bodies outside the table fall back to the v0.1.0 baseline (plain `String`).
        #
        # The match rebinds `$~` and the other match globals on both edges, and this rule layers
        # the plain `=~` edges underneath its named locals (#1482), so each edge forgets what an
        # earlier match bound. The statement evaluator's walk already forgets them in the
        # scope the match leaves; the per-node scope walk of a conditional it did not enter narrows from the scope
        # before the match, where the falsey edge of an earlier `=~` had bound `$1` to `nil` (#1495).
        def analyse_match_write(node, scope)
          string_t = Type::Combinator.nominal_of("String")
          nil_t = Type::Combinator.constant_of(nil)
          refinements = match_write_capture_refinements(node)
          name_status = match_write_name_status(node)
          # Issue #1482 — the wrapped `=~` is a match predicate too, so its edges bind the match
          # globals (`$~`, `$1`, ...) and the whole-receiver refinement under the same participation
          # rules; the named locals below overlay them. A `!~` never parses as a `MatchWriteNode`,
          # so the public `=~` entry point is the right one.
          forgotten = scope.forget_match_globals
          edges = RegexMatch.analyse_regex_match_predicate(node.call, scope) || [forgotten, forgotten]
          truthy = edges.first
          falsey = edges.last
          node.targets.each do |target|
            next unless target.is_a?(Prism::LocalVariableTargetNode)

            set_t = refinements[target.name] || string_t
            type = case name_status[target.name]
                   when :never then nil_t
                   when :optional then Type::Combinator.union(set_t, nil_t)
                   else set_t
                   end
            truthy = truthy.with_local(target.name, type)
            falsey = falsey.with_local(target.name, nil_t)
          end
          [truthy, falsey]
        end

        # The group status of each named capture in `node`'s pattern (`:required`, `:never` — inside a negative
        # lookahead, #1476 — or `:optional`), for names the walk can status. A name the pattern carries but the
        # walk leaves unstatused (some occurrence is unmodelled) reads `:optional`: a capture is always `String`
        # or `nil`, so the union is sound where the `String` baseline is not (#4058). Anything else (an unread
        # pattern) keeps the baseline.
        # Issue #4055 — a name a match may leave unset reads the set-or-nil union on the truthy edge.
        def match_write_name_status(node)
          regex = node.call.is_a?(Prism::CallNode) ? node.call.receiver : nil
          return {} unless regex.is_a?(Prism::RegularExpressionNode)

          analysis = RegexGroups.analyze(regex.unescaped, extended: regex.extended?)
          return {} if analysis.nil?

          statused = analysis.statuses.filter_map do |key, status|
            [key.to_sym, status] if key.is_a?(String) && %i[required never optional].include?(status)
          end.to_h
          # A back-reference fails the match where its group is unset, so on the truthy edge a dropped name
          # is set wherever the walk kept it required — filling `:optional` there would false-positive
          # (review of #4059). Only non-back-reference patterns take the union for unstatused names; other
          # unstatused names in a back-reference pattern keep the imprecise baseline.
          unless RegexGroups.backreference?(regex.unescaped, extended: regex.extended?)
            node.targets.each do |target|
              next unless target.is_a?(Prism::LocalVariableTargetNode)

              statused[target.name] ||= :optional
            end
          end
          statused
        end

        NAMED_CAPTURE_BODY_RE = /\(\?<([A-Za-z_][A-Za-z0-9_]*)>([^()|]*)\)/
        private_constant :NAMED_CAPTURE_BODY_RE

        # Extracts `{ capture_name => Refinement }` for every named capture group in the
        # `MatchWriteNode`'s wrapped `=~` call whose body the recogniser table accepts. Bodies
        # that contain nested groups, anchors, alternation, or anything else outside the curated
        # forms drop out and the caller falls back to plain `String`.
        def match_write_capture_refinements(node)
          regex = node.call.is_a?(Prism::CallNode) ? node.call.receiver : nil
          return {} unless regex.is_a?(Prism::RegularExpressionNode)
          # Casefold or extended mode is part of the pattern's meaning (closing flags via
          # `Prism::RegularExpressionNode#options`, inline directives via the source scan), so a
          # pattern compiled with either falls back to the v0.1.0 baseline (plain `String`).
          return {} if ::Rigor::Builtins::RegexRefinement.ignored_flags?(regex.options, regex.unescaped)

          refinements = {}
          regex.unescaped.scan(NAMED_CAPTURE_BODY_RE) do |name, body|
            type = ::Rigor::Builtins::RegexRefinement.for_capture_body(body)
            refinements[name.to_sym] = type if type
          end
          refinements
        end

        # Issue #1223 — `(x = e).nil?`, `(x ||= e).empty?`, `(@x = e).is_a?(C)`. A write's value is the binding
        # it leaves, and a predicate is narrowed in the scope after its receiver ran, so the call narrows the
        # variable exactly as the same call on a read of it would. Every analyser keys its receiver on a read
        # node, so the call is analysed with its receiver replaced by one ({ReceiverAlias.read_of}). Before #1223
        # the statement evaluator did not thread a receiver's write at all, so the local was unbound and there
        # was nothing to narrow; nil when the receiver is not such a write, bare or parenthesised on its own.
        def write_receiver_as_read(node)
          write = written_receiver(node.receiver)
          write && node.copy(receiver: ReceiverAlias.read_of(write))
        end

        def written_receiver(receiver)
          while receiver.is_a?(Prism::ParenthesesNode) && receiver.body.is_a?(Prism::StatementsNode) &&
                receiver.body.body.size == 1
            receiver = receiver.body.body.first
          end
          receiver if ReceiverAlias.variable_write?(receiver)
        end

        def analyse_call(node, scope, miss_target = nil)
          return nil if node.block

          unless node.receiver.nil?
            shape_result = dispatch_call(node, scope, node.name, miss_target)
            return apply_safe_nav_non_nil(node, scope, shape_result) if shape_result

            # v0.1.1 Track 1 slice 4 — String predicate flow facts.
            string_predicate_result = analyse_string_predicate(node, scope)
            return apply_safe_nav_non_nil(node, scope, string_predicate_result) if string_predicate_result

            # A predicate whose RBS says it always returns `false` for one union arm cannot have
            # been called on that arm when it answered truthily. `NilClass#present?: () -> false`
            # (ActiveSupport) is the motivating case: `if login.present?` must narrow `String | nil`
            # to `String`, and nothing else in the catalogue does it — `present?` is a gem method the
            # engine must not hardcode, and `rigor:v1:predicate-if-true` facts never reach a union
            # receiver.
            polarity_result = analyse_union_predicate_polarity(node, scope)
            return polarity_result if polarity_result

            # A safe-navigation call (`v&.foo`) whose result is truthy proves the receiver was
            # non-nil — `&.` returns `nil` when the receiver is nil, so a truthy outcome can
            # only come from a non-nil receiver. Narrow the receiver on the truthy edge even
            # when the call itself carries no other flow fact, so `v&.start_with?('[') &&
            # v.end_with?(']')` sees `v` non-nil in the `&&` right operand. The falsey edge is
            # the conservative no-op (falsey could mean nil receiver OR a falsey method result).
            safe_nav_result = analyse_safe_nav_receiver(node, scope)
            return safe_nav_result if safe_nav_result

            # Issue #606 slice 1 — the same proof one call further out, where the `&.` result is
            # fed to a suffix (`custom&.value.present?`, `backup&.user.nil?`) or compared against
            # a non-nil operand. Sits after every pre-existing NARROWING path so those keep first claim
            # on the node (the RBS-extended contribution hook still runs later and can be pre-empted —
            # no live collision today since arg-free chains carry no argument facts):
            # each of them returns nil for these shapes today (the predicate analysers require a
            # local-read receiver, which a chain is not), so this only ever runs on nodes that
            # were otherwise about to narrow nothing.
            chain_result =
              if %i[== !=].include?(node.name)
                analyse_safe_nav_chain_equality(node, scope)
              else
                analyse_safe_nav_chain(node, scope)
              end
            return chain_result if chain_result

            # Issue #606 slice 2 — membership. Runs after `analyse_string_predicate`, which owns
            # the `str.include?(literal)` shape; this one wants the mirror image (a collection
            # receiver, a bound argument), so the two never contend for the same node.
            if node.name == :include?
              membership_result = analyse_membership_predicate(node, scope)
              return membership_result if membership_result
            end
          end

          # Slice 7 phase 15 — RBS::Extended predicate effects. When the method's RBS signature
          # carries `rigor:v1:predicate-if-true` / `predicate-if-false` annotations, apply them
          # to narrow the corresponding local-variable arguments on each edge. v0.1.1 Track 1
          # slice 3 — implicit-self calls (`recv == nil`, e.g. `admin?` inside an instance
          # method body) flow through here too so `self`-targeted facts can edit
          # `scope.self_type`.
          analyse_rbs_extended_contribution(node, scope)
        end

        # `nil&.pred` is `nil`, so a skipped safe-navigation call takes the falsey edge: a receiver that could be `nil`
        # still can there, whatever the predicate's rule says about the value that answered it (`x&.positive?` on an
        # Integer-range-or-nil `x`). Puts the `nil` back into the falsey edge's binding when the rule removed it.
        def keep_skipped_call_nil(node, scope, edges)
          return edges unless node.safe_navigation? && edges

          truthy, falsey = edges
          before = receiver_slot(node.receiver, scope)
          after = receiver_slot(node.receiver, falsey)
          return edges if before.nil? || after.nil?
          return edges unless names_nil?(before.current)

          [truthy, narrow_slot(falsey, after, Type::Combinator.union(after.current, Type::Combinator.constant_of(nil)))]
        end

        # Whether `type` has a `nil` arm of its own. A `Dynamic` / `Top` has a non-`nil` half too, so it does not
        # count: adding `nil` to it would state a possibility nothing declared.
        def names_nil?(type)
          return type.members.any? { |member| names_nil?(member) } if type.is_a?(Type::Union)

          !narrow_nil(type).is_a?(Type::Bot) && narrow_non_nil(type).is_a?(Type::Bot)
        end

        # v0.1.1 Track 1 slice 4 — `String#start_with?` / `#end_with?` / `#include?` against a
        # `Constant<String>` needle attaches a relational `FactStore::Fact` to the local on
        # each edge. The receiver's type does NOT change — Rigor has no "starts-with-X" carrier
        # today — so the fact carries the predicate semantics for any downstream consumer that
        # wants to read it (e.g. a plugin's `prepare(services)` hook in v0.1.x). Truthy edge:
        # positive polarity. Falsey edge: negative polarity. Mirrors the equality-predicate fact
        # pattern already used by `analyse_equality_predicate`.
        STRING_PREDICATE_NAMES = %i[start_with? end_with? include?].freeze
        private_constant :STRING_PREDICATE_NAMES

        def analyse_string_predicate(node, scope)
          return nil unless string_predicate_call?(node)

          needle = string_predicate_needle(node, scope)
          return nil if needle.nil?

          local_name = node.receiver.name
          return nil if scope.local(local_name).nil?

          [
            scope.with_fact(string_predicate_fact(local_name, node.name, needle, polarity: :positive)),
            scope.with_fact(string_predicate_fact(local_name, node.name, needle, polarity: :negative))
          ]
        end

        def string_predicate_call?(node)
          STRING_PREDICATE_NAMES.include?(node.name) &&
            node.receiver.is_a?(Prism::LocalVariableReadNode) &&
            !node.arguments.nil? &&
            node.arguments.arguments.size == 1
        end

        def string_predicate_needle(node, scope)
          needle_type = static_literal_type(node.arguments.arguments.first, scope)
          return nil unless needle_type.is_a?(Type::Constant) && needle_type.value.is_a?(String)

          needle_type.value
        end

        def string_predicate_fact(name, predicate, needle, polarity:)
          Analysis::FactStore::Fact.new(
            bucket: :relational,
            target: Analysis::FactStore::Target.local(name),
            predicate: predicate,
            payload: needle,
            polarity: polarity,
            stability: :local_binding
          )
        end

        ZERO_CLASS_PREDICATES = %i[positive? negative? zero? nonzero?].freeze
        COMPARISON_OPERATORS = %i[< <= > >=].freeze
        private_constant :ZERO_CLASS_PREDICATES, :COMPARISON_OPERATORS

        def dispatch_call(node, scope, name, miss_target = nil)
          return dispatch_call_simple(node, scope, name, miss_target) if simple_dispatch_name?(name)

          dispatch_call_numeric(node, scope, name)
        end

        def simple_dispatch_name?(name)
          %i[nil? ! is_a? kind_of? instance_of? == != === eql? equal? =~ !~ match? key? has_key? include? member?
             empty? any? none? respond_to? nan? finite?].include?(name)
        end

        def dispatch_call_simple(node, scope, name, miss_target = nil)
          case name
          when :nil?, :! then dispatch_unary_predicate(node, scope, name, miss_target)
          when :is_a?, :kind_of? then analyse_class_predicate(node, scope, exact: false)
          when :instance_of? then analyse_class_predicate(node, scope, exact: true)
          when :==, :!= then analyse_equality_predicate(node, scope, equality: name)
          when :=== then analyse_case_equality_predicate(node, scope, miss_target)
          when :=~, :!~ then dispatch_regex_match_predicate(node, scope, name)
          when :match? then RegexMatch.analyse_whole_regex_match_predicate(node, scope)
          when :key?, :has_key?, :include?, :member? then PresencePredicates.analyse_key_presence_predicate(node, scope)
          when :empty?, :any?, :none? then PresencePredicates.analyse_array_emptiness_predicate(node, scope, name)
          when :respond_to? then analyse_respond_to_predicate(node, scope)
          when :nan?, :finite? then analyse_float_class_predicate(node, scope, name)
          else analyse_literal_test(node, scope, miss_target) # `eql?` and `equal?`, the names left
          end
        end

        def dispatch_regex_match_predicate(node, scope, name)
          if name == :=~
            RegexMatch.analyse_regex_match_predicate(node, scope)
          else
            RegexMatch.analyse_regex_not_match_predicate(node, scope)
          end
        end

        # T3 (template-corpora survey) — `recv.respond_to?(sym)` truthy edge narrows `recv`
        # non-nil. `nil.respond_to?(m)` is `false` for every method `m` that `NilClass` does not
        # define, so a truthy `respond_to?` proves the receiver was not `nil` UNLESS the queried
        # symbol is one of `NilClass`'s own methods (`:to_s`, `:inspect`, `:nil?`, …) — `nil`
        # DOES respond to those, so the truthy edge admits a nil receiver and we narrow nothing.
        #
        # Issue #1429 — the truthy edge also admits `m` itself. `respond_to?` is a guard written in the code
        # (ADR-117 Decision point 3), so a member of the receiver's type whose class Rigor knows to lack `m`
        # is not what the edge holds: members that may respond keep their type, and when no member may, the
        # receiver reads `Dynamic[top]` ({#respond_to_admitted}). `$stdout.respond_to?(:string) ?
        # $stdout.string : ""` on an `IO`-typed `$stdout` therefore does not report `undefined method`.
        # `Dynamic[top]` rather than `Dynamic[IO]`: method availability on a `Dynamic[T]` is checked against
        # `T` (special-types.md), so only the untyped carrier is sure to keep the guarded call quiet.
        #
        # Conservative floor: narrow only on a literal `Symbol`/`String` argument resolved
        # against the RBS environment; a non-literal symbol, a missing argument, or a symbol
        # that IS in `NilClass`'s method set declines. The falsey edge is always the no-op
        # ("does not respond" proves little about the receiver's type). A local, instance variable,
        # global or constant receiver narrows ({#receiver_slot}).
        def analyse_respond_to_predicate(node, scope)
          return nil if node.block
          return nil if node.arguments.nil? || node.arguments.arguments.size != 1

          sym = PresencePredicates.static_hash_key(node.arguments.arguments.first)
          return nil if sym.nil?
          return nil if nilclass_method?(sym, scope)

          slot = receiver_slot(node.receiver, scope)
          return nil if slot.nil?

          admitted = respond_to_admitted(narrow_non_nil(slot.current), sym.to_sym, scope)
          return nil if admitted.equal?(slot.current) || admitted == slot.current

          [narrow_slot(scope, slot, admitted), scope]
        end

        # The members of `type` that may respond to `method_name`, or, when Rigor knows every member lacks it
        # ({#lacks_method?}), `Dynamic[top]`: the members Rigor read the edge from are wrong about the object there,
        # and no class is named to read it as instead. A member Rigor cannot judge (`Dynamic`, `Bot`, a class no
        # signature declares) may respond.
        #
        # When every member lacking `m` records what the file literally shows (a literal, a `Tuple`, a `HashShape`, a
        # class object, `nil` / `true` / `false`), the edge is `Bot`. For a literal value that is exact
        # (`1.respond_to?(:string)` is false in every run); a class object's arm goes unchecked when a gem without a
        # signature adds the method (`Time.respond_to?(:zone)` under ActiveSupport).
        def respond_to_admitted(type, method_name, scope)
          members = type.is_a?(Type::Union) ? type.members : [type]
          kept = members.reject { |member| lacks_method?(member, method_name, scope) }
          return type if kept.size == members.size
          return Type::Combinator.union(*kept) unless kept.empty?
          return Type::Combinator.bot if members.all? { |member| literal_carrier?(member) }

          Type::Combinator.untyped
        end

        LITERAL_CARRIERS = [Type::Constant, Type::Tuple, Type::HashShape, Type::Singleton].freeze
        private_constant :LITERAL_CARRIERS

        def literal_carrier?(member)
          LITERAL_CARRIERS.any? { |carrier| member.is_a?(carrier) } ||
            (member.is_a?(Type::Nominal) && VALUE_PINNED_CLASSES.include?(member.class_name))
        end

        # True only when every class `member` dispatches through is declared in RBS, is not a mixin module or
        # `Object` / `BasicObject` (whose instances may be of any class), is not a plugin's open receiver, and
        # neither its signature nor the project defines `method_name` on it.
        def lacks_method?(member, method_name, scope)
          targets = ProjectMethodOwnership.targets(member)
          return false if targets.nil? || targets.empty?

          targets.all? { |class_name, kind| class_lacks_method?(class_name, method_name, kind, scope) }
        end

        OPEN_SURFACE_CLASSES = %w[Object BasicObject].freeze
        private_constant :OPEN_SURFACE_CLASSES

        def class_lacks_method?(class_name, method_name, kind, scope)
          return false if kind == :instance && OPEN_SURFACE_CLASSES.include?(class_name)
          return false unless Rigor::Reflection.rbs_class_known?(class_name, scope: scope)
          return false if kind == :instance && scope.environment.rbs_module?(class_name)
          return false if scope.environment.plugin_registry&.open_receiver?(class_name)
          return false if ProjectMethodOwnership.defines?(class_name, method_name, kind, scope)

          ExternalAncestorResolution.method_definition(class_name, method_name, kind, scope: scope).nil?
        end

        # True when `nil` responds to `sym` — i.e. `NilClass` (own, inherited
        # Kernel/BasicObject) defines an instance method named `sym`. Resolved against the RBS
        # environment; when the lookup is unavailable the answer is conservatively `true`
        # (decline to narrow) so an unknown environment never manufactures a false non-nil
        # narrowing.
        def nilclass_method?(sym, scope)
          name = sym.respond_to?(:to_sym) ? sym.to_sym : sym
          return true unless name.is_a?(Symbol)

          !Rigor::Reflection.instance_method_definition(
            "NilClass", name, environment: scope.environment
          ).nil?
        rescue StandardError
          true
        end

        def dispatch_call_numeric(node, scope, name)
          if COMPARISON_OPERATORS.include?(name)
            analyse_comparison_predicate(node, scope, comparator: name)
          elsif ZERO_CLASS_PREDICATES.include?(name)
            analyse_zero_class_predicate(node, scope, predicate: name)
          elsif name == :between?
            analyse_between_predicate(node, scope)
          end
        end

        # `:positive?` / `:negative?` / `:zero?` / `:nonzero?` are zero-arg predicates on
        # `Numeric`. We model them as comparisons against the literal 0 so the existing range
        # narrowing handles them uniformly.
        ZERO_CLASS_PREDICATE_RULES = Ractor.make_shareable({
                                                             positive?: { truthy: [:>, 0], falsey: [:<=, 0] },
                                                             negative?: { truthy: [:<, 0], falsey: [:>=, 0] },
                                                             zero?: { truthy: [:eq, 0], falsey: [:ne, 0] },
                                                             nonzero?: { truthy: [:ne, 0], falsey: [:eq, 0] }
                                                           })
        private_constant :ZERO_CLASS_PREDICATE_RULES

        def analyse_zero_class_predicate(node, scope, predicate:)
          return nil unless argument_free?(node)
          return nil unless node.receiver.is_a?(Prism::LocalVariableReadNode)

          local_name = node.receiver.name
          current = scope.local(local_name)
          return nil if current.nil?

          rules = ZERO_CLASS_PREDICATE_RULES[predicate]
          truthy = apply_zero_rule(current, rules[:truthy])
          falsey = apply_zero_rule(current, rules[:falsey])
          [scope.with_local(local_name, truthy), scope.with_local(local_name, falsey)]
        end

        def apply_zero_rule(type, rule)
          case rule[0]
          when :eq then narrow_integer_equal(type, rule[1])
          when :ne then narrow_integer_not_equal(type, rule[1])
          else
            narrow_integer_comparison(type, rule[0], rule[1])
          end
        end

        # `x.between?(a, b)` truthy edge narrows to `narrow_integer_comparison(>=, a)` ∩
        # `narrow_integer_comparison(<=, b)`. The falsey edge is left unchanged because the
        # complement is a two-piece domain (`x < a || x > b`) that the lattice cannot express
        # precisely. `a` and `b` MUST both be integer or float literals.
        def analyse_between_predicate(node, scope)
          return nil unless node.receiver.is_a?(Prism::LocalVariableReadNode)
          return nil if node.arguments.nil?
          return nil unless node.arguments.arguments.size == 2

          low, high = node.arguments.arguments
          return nil unless numeric_literal_node?(low) && numeric_literal_node?(high)

          local_name = node.receiver.name
          current = scope.local(local_name)
          return nil if current.nil?

          # Truthy edge only, for Integer and Float members alike (ADR-109 WD5): a Float literal
          # bound leaves the Integer members untouched, and vice versa.
          truthy = narrow_numeric_comparison_truthy(
            narrow_numeric_comparison_truthy(current, :>=, low.value),
            :<=, high.value
          )
          [scope.with_local(local_name, truthy), scope]
        end

        # `x.nan?` / `x.finite?` (ADR-109 WD5). `nan?` narrows the FALSY edge to the non-NaN Floats
        # and leaves the truthy edge alone (NaN is not a carrier); `finite?` narrows the TRUTHY
        # edge to the finite Floats and leaves the falsy edge alone (it admits NaN and ±∞). A
        # non-Float member is untouched on both edges.
        def analyse_float_class_predicate(node, scope, predicate)
          return nil unless argument_free?(node)
          return nil unless node.receiver.is_a?(Prism::LocalVariableReadNode)

          local_name = node.receiver.name
          current = scope.local(local_name)
          return nil if current.nil?

          case predicate
          when :nan?
            [scope, scope.with_local(local_name, narrow_float_to_range(current, Type::Combinator.non_nan_float))]
          when :finite?
            [scope.with_local(local_name, narrow_float_to_range(current, Type::Combinator.finite_float)), scope]
          end
        end

        # Helper for {.narrow_integer_not_equal}. Only adjusts when the value sits exactly on
        # one endpoint, so the result stays contiguous; otherwise the input range is preserved.
        def narrow_integer_range_not_equal(range, value)
          return range if range.lower > value || range.upper < value
          return Type::Combinator.bot if single_point_range_equal?(range, value)
          return build_narrowing_integer_range(value + 1, range.upper) if range.lower == value
          return build_narrowing_integer_range(range.lower, value - 1) if range.upper == value

          range
        end

        def single_point_range_equal?(range, value)
          range.finite? && range.min == value && range.max == value
        end

        def dispatch_unary_predicate(node, scope, name, miss_target = nil)
          return nil unless argument_free?(node)

          case name
          when :nil? then analyse_nil_predicate(node.receiver, scope)
          when :! then analyse(node.receiver, scope, miss_target)&.reverse
          end
        end

        def argument_free?(node)
          node.arguments.nil? || node.arguments.arguments.empty?
        end

        LOCAL_AND_IVAR = %i[local ivar].freeze
        private_constant :LOCAL_AND_IVAR

        # Issue #4231 — `lit === x`, `x === lit`, `x.eql?(lit)`, `lit.eql?(x)`, `x.equal?(lit)` and
        # `lit.equal?(x)`, where `x` is a local or instance variable read and `lit` a literal:
        # {Complements.literal_test_edges} says what each edge keeps of `x`. A safe-navigation call is left alone,
        # since a `nil` receiver answers `nil` without running the test. An instance variable narrows only where the
        # test holds: a match proves the value whoever wrote it, but a failure proves something only about a closed
        # value set, and a subclass or `instance_variable_set` can write one its class never does. For the same
        # reason a test no member equals says nothing about the variable, except in the miss probe of that variable
        # ({OptimisticOrigin.keep_narrowed_marks}), where `bot` says the miss fails the test.
        def analyse_literal_test(node, scope, miss_target = nil)
          return nil if node.safe_navigation?

          arguments = node.arguments&.arguments
          return nil unless arguments && arguments.size == 1

          slot, literal = literal_test_operands(node.receiver, arguments.first, scope)
          return nil if slot.nil?

          truthy, falsey = Complements.literal_test_edges(slot.current, literal, node.name)
          return nil if truthy.nil?

          literal_slot_edges(scope, slot, truthy, falsey, miss_target)
        end

        # The `[truthy, falsey]` scopes of a literal test of `slot`, under {#analyse_literal_test}'s rule for an
        # instance variable.
        def literal_slot_edges(scope, slot, truthy, falsey, miss_target)
          if slot.kind == :ivar
            falsey = slot.current
            return nil if truthy.is_a?(Type::Bot) && miss_target != [:ivar, slot.name]
          end
          [narrow_guarded_slot(scope, slot, truthy), narrow_guarded_slot(scope, slot, falsey)]
        end

        # `/(?<name>…)/ =~ s`, or `subject in pattern` used as a condition (issue #4255, a pattern of literals).
        def analyse_match(node, scope, miss_target)
          return analyse_match_write(node, scope) if node.is_a?(Prism::MatchWriteNode)

          analyse_literal_pattern(node.value, node.pattern, scope, miss_target)
        end

        # Issue #4255 — a value pattern of literals (`in :add`, `in 1 | 2`, `in nil => x`) runs `literal === subject`,
        # so it narrows a local or instance variable as {#analyse_literal_test} does for the call. Any other pattern,
        # a guarded one included, answers nil, and so does one that binds the subject's own name.
        def analyse_literal_pattern(subject, pattern, scope, miss_target = nil)
          literals = literal_pattern_nodes(pattern)
          return nil if literals.nil?

          slot = case_subject_slot(subject, scope)
          return nil unless slot && LOCAL_AND_IVAR.include?(slot.kind)
          return nil if OperandEffects.written_variables(pattern).map(&:to_sym).include?(slot.name)

          truthy, falsey = literal_pattern_types(slot.current, literals.map { |node| static_literal_type(node, scope) })
          return nil if truthy.nil?

          literal_slot_edges(scope, slot, truthy, falsey, miss_target)
        end

        def literal_pattern_types(current, literals)
          edges = literals.map { |literal| Complements.literal_test_edges(current, literal, :===) }
          return nil if edges.any?(&:nil?)

          falsey = literals.reduce(current) do |rest, literal|
            Complements.literal_test_edges(rest, literal, :===).last
          end
          [Type::Combinator.union(*edges.map(&:first)), falsey]
        end

        # `[slot, literal type]` for the operand pair, whichever side the literal is on, or nil.
        def literal_test_operands(left, right, scope)
          [[left, right], [right, left]].each do |subject, other|
            literal = static_literal_type(other, scope)
            next if literal.nil?

            slot = receiver_slot(subject, scope, kinds: LOCAL_AND_IVAR)
            return [slot, literal] if slot
          end
          nil
        end

        def analyse_equality_predicate(node, scope, equality:)
          return nil if node.arguments.nil?
          return nil unless node.arguments.arguments.size == 1

          match = equality_local_literal(node.receiver, node.arguments.arguments.first, scope)
          return nil if match.nil?

          name, literal = match
          current = scope.local(name)
          return nil if current.nil?

          positive = equality_scope(scope, name, current, literal, predicate: :==)
          negative = equality_scope(scope, name, current, literal, predicate: :!=)
          equality == :== ? [positive, negative] : [negative, positive]
        end

        # Comparison predicate analyser. Recognised shapes:
        #   x  <  Int        x  <=  Int        x  >  Int        x  >=  Int
        #   Int <  x         Int <=  x         Int >  x         Int >=  x
        # The reversed (literal-on-left) form is normalised by transposing the operator so the
        # receiver-local always appears on the left of the rule.
        INVERT_COMPARISON_OP = { :< => :>=, :<= => :>, :> => :<=, :>= => :< }.freeze
        REVERSE_COMPARISON_OP = { :< => :>, :<= => :>=, :> => :<, :>= => :<= }.freeze
        private_constant :INVERT_COMPARISON_OP, :REVERSE_COMPARISON_OP

        def analyse_comparison_predicate(node, scope, comparator:)
          return nil if node.arguments.nil?
          return nil unless node.arguments.arguments.size == 1

          match = comparison_local_literal(node.receiver, node.arguments.arguments.first, comparator)
          return nil if match.nil?

          local_name, normalised_op, bound = match
          current = scope.local(local_name)
          return nil if current.nil?

          # ADR-109 WD5 — the Float rule runs on the truthy edge only: the falsy edge of `x > c`
          # admits NaN, so its Float-rooted members keep the entry type (the Integer rule below
          # leaves them untouched by construction).
          truthy = narrow_numeric_comparison_truthy(current, normalised_op, bound)
          falsey = narrow_integer_comparison(current, INVERT_COMPARISON_OP[normalised_op], bound)
          [scope.with_local(local_name, truthy), scope.with_local(local_name, falsey)]
        end

        # An Integer or Float literal. Prism folds a leading minus into the literal, so `-1.5` is one
        # `FloatNode`.
        def numeric_literal_node?(node)
          node.is_a?(Prism::IntegerNode) || node.is_a?(Prism::FloatNode)
        end

        def comparison_local_literal(left, right, comparator)
          if left.is_a?(Prism::LocalVariableReadNode) && numeric_literal_node?(right)
            return [left.name, comparator, right.value]
          end
          return nil unless right.is_a?(Prism::LocalVariableReadNode) && numeric_literal_node?(left)

          [right.name, REVERSE_COMPARISON_OP[comparator], left.value]
        end

        def narrow_float_comparison_dispatch(type, comparator, bound)
          case type
          when Type::Constant
            # A non-Float constant belongs to another rule and is never dropped here. The test is
            # the positive comparison, negated once: NaN fails every comparison, which is Ruby's
            # answer too, and rewriting `!(v < c)` as `v >= c` would silently let NaN through.
            return type unless type.value.is_a?(Float)

            float_constant_satisfies?(type.value, comparator, bound) ? type : Type::Combinator.bot
          when Type::FloatRange
            lo, hi, hi_exclusive = float_comparison_half_line(comparator, bound)
            intersect_float_bounds(type, lo, hi, hi_exclusive)
          when Type::Nominal
            return type unless float_nominal?(type)

            lo, hi, hi_exclusive = float_comparison_half_line(comparator, bound)
            intersect_float_bounds(Type::Combinator.non_nan_float, lo, hi, hi_exclusive)
          when Type::Union
            Type::Combinator.union(
              *type.members.map { |m| narrow_float_comparison_dispatch(m, comparator, bound) }
            )
          else
            type
          end
        end

        def float_nominal?(nominal)
          nominal.class_name == "Float" && nominal.type_args.empty?
        end

        def float_constant_satisfies?(value, comparator, bound)
          case comparator
          when :<  then value < bound
          when :<= then value <= bound
          when :>  then value > bound
          when :>= then value >= bound
          end
        end

        # `[lo, hi]` with `hi` exclusive or not: `x < c` is `[-∞, c)`, `x <= c` is `[-∞, c]`, and both
        # `x > c` and `x >= c` are the closed envelope `[c, ∞]` (WD5).
        def float_comparison_half_line(comparator, bound)
          case comparator
          when :<  then [-Float::INFINITY, bound, true]
          when :<= then [-Float::INFINITY, bound, false]
          else          [bound, Float::INFINITY, false]
          end
        end

        # Intersects `range` with `[lo, hi]` (`hi` exclusive when `hi_exclusive`), keeping whichever
        # upper bound is tighter on the canonical closed form together with its own exclusivity, so
        # `Float[0.0...1.0] ∩ [-∞, 2.0]` still displays `Float[0.0...1.0]`. Empty is `Bot`.
        def intersect_float_bounds(range, lower, upper, upper_exclusive)
          new_min = [range.min, lower].max
          half_canonical_max = upper_exclusive ? upper.prev_float : upper
          if half_canonical_max < range.canonical_max
            new_max = upper
            exclusive = upper_exclusive
          else
            new_max = range.max
            exclusive = range.exclude_end?
          end
          return Type::Combinator.bot if new_min > (exclusive ? new_max.prev_float : new_max)

          Type::Combinator.float_range(new_min, new_max, exclude_end: exclusive)
        end

        def narrow_integer_equal_dispatch(type, value)
          case type
          when Type::Constant then narrow_integer_equal_constant(type, value)
          when Type::IntegerRange then narrow_integer_equal_range(type, value)
          when Type::Nominal then narrow_integer_equal_nominal(type, value)
          when Type::Union
            Type::Combinator.union(*type.members.map { |m| narrow_integer_equal(m, value) })
          else type
          end
        end

        def narrow_integer_equal_constant(constant, value)
          constant.value == value ? constant : Type::Combinator.bot
        end

        def narrow_integer_equal_range(range, value)
          range.covers?(value) ? Type::Combinator.constant_of(value) : Type::Combinator.bot
        end

        def narrow_integer_equal_nominal(nominal, value)
          return nominal unless nominal.class_name == "Integer" && nominal.type_args.empty?

          Type::Combinator.constant_of(value)
        end

        def narrow_integer_comparison_dispatch(type, comparator, bound)
          case type
          when Type::Constant
            integer_constant_satisfies?(type.value, comparator, bound) ? type : Type::Combinator.bot
          when Type::IntegerRange
            intersect_integer_range(type, comparator, bound)
          when Type::Nominal
            narrow_integer_comparison_nominal(type, comparator, bound)
          when Type::Union
            Type::Combinator.union(
              *type.members.map { |m| narrow_integer_comparison(m, comparator, bound) }
            )
          else
            type
          end
        end

        def narrow_integer_comparison_nominal(nominal, comparator, bound)
          return nominal unless nominal.class_name == "Integer" && nominal.type_args.empty?

          intersect_integer_range(Type::Combinator.universal_int, comparator, bound)
        end

        def integer_constant_satisfies?(value, comparator, bound)
          return false unless value.is_a?(Integer)

          case comparator
          when :<  then value < bound
          when :<= then value <= bound
          when :>  then value > bound
          when :>= then value >= bound
          end
        end

        def intersect_integer_range(range, comparator, bound)
          new_lower, new_upper = comparison_endpoints(range, comparator, bound)
          return Type::Combinator.bot if new_lower > new_upper

          build_narrowing_integer_range(new_lower, new_upper)
        end

        def comparison_endpoints(range, comparator, bound)
          case comparator
          when :<  then [range.lower, [range.upper, bound - 1].min]
          when :<= then [range.lower, [range.upper, bound].min]
          when :>  then [[range.lower, bound + 1].max, range.upper]
          when :>= then [[range.lower, bound].max, range.upper]
          end
        end

        def build_narrowing_integer_range(lower, upper)
          min = lower == -Float::INFINITY ? Type::IntegerRange::NEG_INFINITY : Integer(lower)
          max = upper == Float::INFINITY ? Type::IntegerRange::POS_INFINITY : Integer(upper)
          if min.is_a?(Integer) && max.is_a?(Integer) && min == max
            Type::Combinator.constant_of(min)
          else
            Type::Combinator.integer_range(min, max)
          end
        end

        def equality_local_literal(left, right, scope)
          if left.is_a?(Prism::LocalVariableReadNode)
            literal = static_literal_type(right, scope)
            return [left.name, literal] if Complements.trusted_equality_literal?(literal)
          end

          return nil unless right.is_a?(Prism::LocalVariableReadNode)

          literal = static_literal_type(left, scope)
          return [right.name, literal] if Complements.trusted_equality_literal?(literal)

          nil
        end

        def static_literal_type(node, scope)
          case node
          when Prism::IntegerNode,
               Prism::StringNode,
               Prism::SymbolNode,
               Prism::TrueNode,
               Prism::FalseNode,
               Prism::NilNode
            scope.type_of(node)
          end
        end

        def equality_scope(scope, name, current, literal, predicate:)
          narrowed =
            if predicate == :==
              narrow_equal(current, literal)
            else
              narrow_not_equal(current, literal)
            end

          scope
            .with_local(name, narrowed)
            .with_fact(equality_fact(name, current, narrowed, literal, predicate: predicate))
        end

        def equality_fact(name, original, narrowed, literal, predicate:)
          Analysis::FactStore::Fact.new(
            bucket: equality_fact_bucket(original, narrowed),
            target: Analysis::FactStore::Target.local(name),
            predicate: predicate,
            payload: literal,
            polarity: predicate == :== ? :positive : :negative,
            stability: :local_binding
          )
        end

        def equality_fact_bucket(original, narrowed)
          narrowed == original ? :relational : :local_binding
        end

        # `recv.is_a?(C)` / `recv.kind_of?(C)` / `recv.instance_of?(C)` narrowing. The argument
        # MUST be a single static constant reference (`Foo` or `Foo::Bar`) we can resolve to a
        # qualified class name. The receiver is a local, a global, constant or instance variable
        # ({#receiver_slot}) or a single-hop chain; anything else falls through to "no narrowing".
        def analyse_class_predicate(node, scope, exact:)
          return nil if node.arguments.nil?
          return nil unless node.arguments.arguments.size == 1

          argument = node.arguments.arguments.first
          bare_name = static_class_name(argument)
          return nil if bare_name.nil?

          # Resolve `bare_name` through the lexical-scope chain so a name shadowed by the
          # current class / enclosing module wins over the top-level constant. Mirrors Ruby's
          # `Module.nesting`-driven constant lookup. The canonical motivating case: inside
          # `Rigor::Type::Singleton#==`, `is_a?(Singleton)` should resolve to
          # `Rigor::Type::Singleton`, not the top-level stdlib `Singleton` mixin (which would
          # surface as a spurious `undefined-method` on subsequent `other.class_name` calls).
          #
          # A leading `::` opts out of that walk (#614): `static_class_name` de-roots the
          # argument, so without the marker the guard answered the shadow while the READ
          # `::Foo.new` answered the top-level class — the guard and the value it guards
          # disagreeing about the same spelling. When no top-level class owns the name we
          # DECLINE (nil) rather than pass the unknown name down: keeping the pre-state is the
          # conservative answer, and narrowing to the shadow is the one answer that is wrong.
          class_name = rooted_class_predicate_name(argument, bare_name, scope)
          return nil if class_name.nil?

          case node.receiver
          when Prism::LocalVariableReadNode
            analyse_class_predicate_on_local(node, scope, class_name, exact)
          when Prism::CallNode
            analyse_class_predicate_on_chain(node, scope, class_name, exact)
          else
            analyse_class_predicate_on_slot(node.receiver, scope, class_name, exact)
          end
        end

        # Issue #1429 — `$stdout.is_a?(StringIO)`, `STDOUT.kind_of?(StringIO)`: a global or constant receiver
        # narrows as a local does ({#class_predicate_scopes}), with the pre-guard type recorded ({#narrow_slot}). So
        # does an instance variable (#1446, {#narrow_guarded_slot}).
        def analyse_class_predicate_on_slot(receiver, scope, class_name, exact)
          slot = receiver_slot(receiver, scope, kinds: CLASS_GUARD_SLOT_KINDS)
          return nil if slot.nil?

          class_slot_scopes(scope, slot, class_name, exact: exact)
        end

        def class_slot_scopes(scope, slot, class_name, exact:)
          environment = scope.environment
          truthy = narrow_class(slot.current, class_name, exact: exact, environment: environment, scope: scope)
          falsey = narrow_not_class(slot.current, class_name, exact: exact, environment: environment, scope: scope)
          truthy_scope = record_bot_guard(narrow_guarded_slot(scope, slot, truthy), slot, truthy, [class_name])
          static = gradual_union_slot?(slot) ? gradual_static_part(slot.current) : nil
          static &&= narrow_class(static, class_name, exact: exact, environment: environment, scope: scope)
          # Issue #4373 — `instance_of?(Object)` is exact: the value is a plain `Object`, so no mark excuses it.
          truthy_scope = if exact && slot.kind == :local && open_surface_nominal?(truthy)
                           truthy_scope.with_exact_surface(slot.name)
                         else
                           mark_gradual_narrowing(truthy_scope, slot, truthy, narrowed_static: static)
                         end
          [truthy_scope, narrow_guarded_slot(scope, slot, falsey)]
        end

        def open_surface_nominal?(type) = type.is_a?(Type::Nominal) && OPEN_SURFACE_CLASSES.include?(type.class_name)

        # Issue #2656 — a class guard's truthy edge over a local that held a `Dynamic` value marks the narrowed binding
        # ({Scope#with_gradual_narrowing_mark}): the binding keeps the asked class's `Nominal`, which dispatch and the
        # method rules read, while `call.argument-type-mismatch` judges it as the gradual value it came from, which a
        # literal-typed parameter (`("r" | "w")`) accepts. Only a local is marked, and only when the edge left it
        # something other than `Dynamic` or `bot`.
        def mark_gradual_narrowing(scope, slot, narrowed, marked: false, narrowed_static: nil)
          return scope unless slot.kind == :local

          mark_gradual_local(scope, slot.name, slot.current, narrowed, marked: marked, narrowed_static: narrowed_static)
        end

        # {#mark_gradual_narrowing} for the local `name`, which held `current` before the guard and `narrowed` after.
        # `current` is gradual when it is `Dynamic` or a union with a `Dynamic` member (`h[:m] || "r"`, `c ? h[:m] :
        # nil`); `marked` says the local already carried the mark, so a `case` or a capture over it keeps it (a
        # predicate keeps it through {.keep_gradual_marks}).
        def mark_gradual_local(scope, name, current, narrowed, marked: false, narrowed_static: nil)
          return scope unless marked || gradual_bearing?(current)
          return scope if narrowed.nil? || narrowed.is_a?(Type::Dynamic) || narrowed.is_a?(Type::Bot)
          return scope unless marked || literal_or_empty?(narrowed_static || gradual_static_part(current))

          scope.with_gradual_narrowing_mark(name)
        end
        public :mark_gradual_local

        def gradual_bearing?(type)
          type.is_a?(Type::Dynamic) || (type.is_a?(Type::Union) && type.members.any?(Type::Dynamic))
        end

        # Issue #2656 — the non-`Dynamic` members of a union `current` (nil for any other type). A union is stamped
        # only when that part, narrowed by the guard (`narrowed_static`, or the part itself where the caller cannot
        # narrow it), is literals or nothing: the rule judges a literal member as written, so the mark then withholds
        # only for what came from the gradual member. A static member that narrows to a class (`d = "a" + s.to_s;
        # x = h[:m] || d`) would be read past as if it were gradual, so such a union is not stamped.
        def gradual_static_part(current)
          return nil unless current.is_a?(Type::Union)

          Type::Combinator.union(*current.members.grep_v(Type::Dynamic))
        end

        # Whether `slot` is a local holding a union with a `Dynamic` member, the one case {.gradual_static_part}
        # answers for; checked first so a class guard on any other slot builds nothing.
        def gradual_union_slot?(slot)
          slot.kind == :local && slot.current.is_a?(Type::Union) && slot.current.members.any?(Type::Dynamic)
        end

        def literal_or_empty?(type)
          return true if type.nil?

          members = type.is_a?(Type::Union) ? type.members : [type]
          members.all? { |member| member.is_a?(Type::Bot) || member.is_a?(Type::Constant) }
        end

        # The class name a `is_a?` / `kind_of?` / `instance_of?` argument denotes: the top-level
        # `bare_name` when the reference is written `::Foo` (nil when nothing declares it there),
        # the lexical resolution otherwise.
        def rooted_class_predicate_name(argument, bare_name, scope)
          return resolve_class_name_lexically(bare_name, scope) unless Source::ConstantPath.rooted?(argument)

          class_known_to_scope?(scope, bare_name) ? bare_name : nil
        end

        def analyse_class_predicate_on_local(node, scope, class_name, exact)
          current = scope.local(node.receiver.name)
          return nil if current.nil?

          class_predicate_scopes(scope, node.receiver.name, current, class_name, exact: exact)
        end

        # Stable single-hop method-chain narrowing. When the predicate's receiver is
        # `<local/ivar>.<method>` with no args and no block, record the truthy / falsey
        # narrowing in `Scope#method_chain_narrowings` keyed on the chain address. The
        # dominated body's identical chain reads then observe the narrowed type through
        # `ExpressionTyper#call_type_for`'s lookup.
        #
        # Heuristic-by-design: a second call to `x.last` could in
        # principle return a different value than the first. The chain is dropped on (1)
        # receiver variable rebind (handled inside `Scope#with_local` / `#with_ivar`), and (2)
        # any intervening call against the same root receiver that is not a proven repeatable read
        # (`StatementEvaluator#eval_call`'s invalidation step, #3807). The Law of Demeter justifies the
        # single-hop restriction: a single-hop chain is the idiomatic Ruby shape where
        # re-evaluation soundness is the strongest.
        def analyse_class_predicate_on_chain(node, scope, class_name, exact)
          address = stable_chain_address(node.receiver)
          return nil if address.nil?

          current = scope.type_of(node.receiver)
          return nil if current.nil?

          truthy_type = narrow_class(current, class_name, exact: exact, environment: scope.environment,
                                                          scope: scope)
          falsey_type = narrow_not_class(current, class_name, exact: exact, environment: scope.environment,
                                                              scope: scope)

          [
            scope.with_method_chain_narrowing(*address, truthy_type),
            scope.with_method_chain_narrowing(*address, falsey_type)
          ]
        end

        # Returns `[receiver_kind, receiver_name, method_name]` iff `chain_call` is a stable
        # single-hop chain whose root is a local / ivar read and whose own call shape has no
        # positional arguments and no block. Other shapes (multi-hop, args, block,
        # method-defined-on-arbitrary-receiver) lose stability for one of the reasons
        # enumerated in the slice's design notes.
        def stable_chain_address(chain_call)
          return nil unless chain_call.is_a?(Prism::CallNode)
          return nil unless chain_call.block.nil?

          args = chain_call.arguments
          return nil unless args.nil? || args.arguments.empty?

          case chain_call.receiver
          when Prism::LocalVariableReadNode
            [:local, chain_call.receiver.name, chain_call.name]
          when Prism::InstanceVariableReadNode
            [:ivar, chain_call.receiver.name, chain_call.name]
          end
        end

        # Walks the lexical-nesting chain derived from `scope.self_type` and returns the first
        # `<prefix>::<bare_name>` (or bare `<bare_name>` at the top level) that the environment
        # recognises. Falls back to `bare_name` itself when nothing in the chain resolves; the
        # downstream `narrow_class` then yields the conservative answer for unknown receivers.
        #
        # A MULTI-SEGMENT spelling is relative too and gets the same walk (#635). `Type::Nominal`
        # written inside `module Rigor` is not "already qualified": Ruby anchors the path's FIRST
        # segment through `Module.nesting`, so the constant it names is `Rigor::Type::Nominal`.
        # Treating any `::` as absolute would narrow every such guard to a name no environment
        # knows, degrading each subsequent reader call on the receiver to
        # `Dynamic[top]`. Trying the whole path under
        # each prefix is the same rule the single-segment case already applies, and it adopts a
        # candidate only when the scope actually knows it, so a genuinely absolute spelling still
        # falls through to `bare_name` unchanged.
        #
        # The chain IS `Module.nesting` wherever a declaration walk recorded one (#652): a COMPACT
        # `class Admin::UsersController` contributes the single entry `["Admin::UsersController"]`, so a
        # bare `User` guard there narrows to the top-level `::User` exactly as Ruby resolves it, while
        # the nested `module Admin; class UsersController` spelling still reaches `Admin::User`. Peeling
        # `scope.self_type.class_name` cannot tell the two apart (the string is identical), so a scope no
        # declaration walk built still falls back to the peel; see {Reflection.lexical_nesting_chain}.
        # `is_a?`, `case`/`when`, `===` and the constant typer share this derivation.
        #
        # A path whose head and tail have DIFFERENT owners is the one shape no `<prefix>::<full path>`
        # candidate can name (#656), so the whole-path loop falls through to the segment-wise walk
        # before it gives up: `A::B` guarded inside `P::Guard` with `P::A < P::Base` is `P::Base::B`,
        # which the loop above only ever reached as the top-level `A::B` — a real but different class,
        # and every reader call on the narrowed receiver was then checked against it. The walk is
        # {Reflection.resolve_constant_path_name}, shared with the constant typer so the guard and the
        # value it guards cannot name two classes, and it takes this scope's acceptance test so a
        # candidate is still adopted only when the environment or discovery knows it as a class.
        def resolve_class_name_lexically(bare_name, scope)
          chain = lexical_nesting_for(scope)
          chain.each do |prefix|
            candidate = "#{prefix}::#{bare_name}"
            return candidate if class_known_to_scope?(scope, candidate)
          end
          walked = Reflection.resolve_constant_path_name(bare_name, scope) do |candidate|
            class_known_to_scope?(scope, candidate)
          end
          walked || bare_name
        end

        # Combines the environment's RBS-known set with the scope's in-source
        # `discovered_classes` table so a lexical-nesting candidate matches a class the project
        # declares but has no RBS for.
        def class_known_to_scope?(scope, candidate)
          return true if scope.environment.class_known?(candidate)

          scope.discovered_classes.key?(candidate)
        end

        # `Module.nesting` for the guard's body, innermost first. Delegates to
        # {Reflection.lexical_nesting_chain} — the SINGLE owner of the question, shared with the constant
        # typer's step-1 ladder, so `User` read as a value and `x.is_a?(User)` written beside it cannot
        # resolve to two different classes ([#652](https://github.com/rigortype/rigor/issues/652)).
        def lexical_nesting_for(scope)
          Reflection.lexical_nesting_chain(scope)
        end

        def class_predicate_scopes(scope, name, current, class_name, exact:)
          slot = ReceiverSlot.new(kind: :local, name: name, current: current)
          class_slot_scopes(scope, slot, class_name, exact: exact)
        end

        # Slice 7 phase 4 — `===`-narrowing. The case-equality predicate `<receiver> === local`
        # is the operator that backs Ruby's `case`/`when` dispatch. A literal test ({.analyse_literal_test}: a value
        # literal on either side of `===`) is read first; otherwise three receiver shapes produce sound narrowing
        # rules:
        #
        # - **Class / Module receiver**: `Foo === x` is isomorphic to `x.is_a?(Foo)` (the
        #   default behaviour of `Module#===`). Reuse `class_predicate_scopes` so the truthy
        #   edge narrows down to `Foo` and the falsey edge subtracts `Foo` from a union.
        # - **Range literal receiver** (`(1..10) === x`): the default `Range#===` includes `x`
        #   iff the endpoints compare it. We conservatively narrow `x` to `Numeric` for
        #   integer- or float-endpoint ranges and to `String` for string-endpoint ranges; other endpoint
        #   types fall through.
        # - **Regexp literal receiver** (`/foo/ === x`): the truthy edge narrows `x` as
        #   {#regexp_case_equality_type} says (its String and Symbol parts, #1955). The falsey edge
        #   keeps the entry type unchanged because `Regexp#===` returns false for non-Strings AND
        #   for Strings that simply do not match.
        #
        # Anything else — an argument that is not a local, a single-hop chain or an instance
        # variable, global or constant read, a dynamic receiver, a custom `===` method — falls
        # through to the no-narrowing branch (nil), preserving the entry scope on both edges.
        def analyse_case_equality_predicate(node, scope, miss_target = nil)
          return nil if node.arguments.nil? || node.arguments.arguments.size != 1

          arg = node.arguments.arguments.first
          if miss_target && CaseMissVerdict.targets_slot?(arg, miss_target)
            return CaseMissVerdict.predicate_probe(node, scope, miss_target)
          end

          literal_edges = analyse_literal_test(node, scope, miss_target)
          return literal_edges if literal_edges

          case arg
          when Prism::LocalVariableReadNode
            current = scope.local(arg.name)
            return nil if current.nil?

            analyse_case_equality_receiver(node.receiver, scope, arg.name, current)
          when Prism::CallNode
            analyse_case_equality_on_chain(node.receiver, arg, scope)
          else
            analyse_case_equality_on_slot(node.receiver, arg, scope)
          end
        end

        # Issue #1429 — `StringIO === $stdout`, `StringIO === STDOUT`: the class-constant receiver form on a global or
        # constant argument, and on an instance variable (#1446). The Range / Regexp receivers stay local-only.
        def analyse_case_equality_on_slot(receiver, arg, scope)
          class_name = lexical_class_name(receiver, scope)
          return nil if class_name.nil?

          slot = receiver_slot(arg, scope, kinds: CLASS_GUARD_SLOT_KINDS)
          return nil if slot.nil?

          class_slot_scopes(scope, slot, class_name, exact: false)
        end

        # `Class === <local/ivar>.<method>` — the case-equality counterpart of
        # {.analyse_class_predicate_on_chain}. The `open3` idiom `if Hash === cmd.last` narrows
        # `cmd.last` to the class inside the branch, recorded as a single-hop method-chain
        # narrowing keyed on the chain address (same stability rules as `is_a?` on a chain).
        # Only static class/module receivers narrow here — the Range / Regexp literal receivers
        # (`(1..10) === x.foo`) are not a common method-chain shape and stay deferred.
        def analyse_case_equality_on_chain(receiver, chain_arg, scope)
          class_name = lexical_class_name(receiver, scope)
          return nil if class_name.nil?

          address = stable_chain_address(chain_arg)
          return nil if address.nil?

          current = scope.type_of(chain_arg)
          return nil if current.nil?

          truthy_type = narrow_class(current, class_name, exact: false, environment: scope.environment,
                                                          scope: scope)
          falsey_type = narrow_not_class(current, class_name, exact: false, environment: scope.environment,
                                                              scope: scope)
          [
            scope.with_method_chain_narrowing(*address, truthy_type),
            scope.with_method_chain_narrowing(*address, falsey_type)
          ]
        end

        def analyse_case_equality_receiver(receiver, scope, local_name, current)
          if (class_name = lexical_class_name(receiver, scope))
            return class_predicate_scopes(scope, local_name, current, class_name, exact: false)
          end
          if regexp_literal?(receiver)
            return [scope.with_local(local_name, regexp_case_equality_type(current, scope)), scope]
          end

          target_class = case_equality_target_class(receiver)
          return nil if target_class.nil?

          narrowed = narrow_class(current, target_class, exact: false, environment: scope.environment,
                                                         scope: scope)
          slot = ReceiverSlot.new(kind: :local, name: local_name, current: current)
          matched = scope.with_local(local_name, narrowed)
          [
            CaseLiterals.mark_range_numeric(matched, slot, [receiver]),
            scope.with_local(local_name, current)
          ]
        end

        # The class a `when` condition narrows the subject to, as `is_a?` would, or nil when the condition is no class
        # test Rigor reads: a class or module constant, a range literal ({.case_equality_target_class}),
        # or (#1925) a `nil` / `true` / `false` literal. `nil === x` runs `NilClass#===`, which holds only for `nil`
        # itself whatever the subject's class defines, and `nil` is `NilClass`'s only instance, so `when nil` is
        # `when NilClass`; `true` and `false` likewise.
        def when_condition_class(condition, scope)
          lexical_class_name(condition, scope) || case_equality_target_class(condition) ||
            SINGLETON_WHEN_LITERAL_CLASSES[unwrap_parens(condition).class]
        end

        SINGLETON_WHEN_LITERAL_CLASSES = {
          Prism::NilNode => "NilClass", Prism::TrueNode => "TrueClass", Prism::FalseNode => "FalseClass"
        }.freeze
        private_constant :SINGLETON_WHEN_LITERAL_CLASSES

        # Maps a case-equality literal receiver to the class whose membership is implied by the
        # truthy edge. `Prism::ParenthesesNode` wrappers are transparently unwrapped (`(1..10)
        # === x` is parsed with the range inside parentheses).  Range literals: integer
        # endpoints → `Numeric`; string endpoints → `String`. Regexp literals → `String`, read only
        # as the class a dead `when` arm names: their narrowing is {#regexp_case_equality_type}'s,
        # which the callers consult first. Other shapes return nil so the caller falls through.
        def case_equality_target_class(receiver)
          receiver = unwrap_parens(receiver)
          case receiver
          when Prism::RangeNode then range_target_class(receiver)
          when Prism::RegularExpressionNode, Prism::InterpolatedRegularExpressionNode then "String"
          end
        end

        def regexp_literal?(node)
          case unwrap_parens(node)
          when Prism::RegularExpressionNode, Prism::InterpolatedRegularExpressionNode then true
          else false
          end
        end

        # Issue #1955 — the subject on the match edge of `/re/ === x` (and of `case x when /re/`). `Regexp#===`
        # matches a String, a Symbol by its name, and an object that converts with `to_str`, and answers false for
        # anything else. A member is kept whole when its class defines `to_str` (#2002) — a String and its
        # subclasses, a class whose signature, ancestry or project source declares it — or when no signature
        # declares the class, and a `Dynamic` member is kept, since it may also be a Symbol at run time. Any other
        # member narrows to its String and Symbol parts, which are only what can match: a `String | nil` subject
        # reads `String`, a Symbol one stays `Symbol`, an Integer one drops out. An `Object`, `BasicObject` or
        # module member narrows too (to `String | Symbol`): its instances may be anything, and reading the edge as
        # the String it most often is keeps `s.length` on it from reporting. The no-match edge keeps the entry type:
        # a String that does not match reaches it too.
        def regexp_case_equality_type(current, scope)
          members = current.is_a?(Type::Union) ? current.members : [current]
          Type::Combinator.union(*members.map { |member| regexp_case_equality_member(member, scope) })
        end

        def regexp_case_equality_member(member, scope)
          return member if member.is_a?(Type::Dynamic)
          return member if converts_with_to_str?(member, scope)

          parts = %w[String Symbol].map do |class_name|
            narrow_class(member, class_name, exact: false, environment: scope.environment, scope: scope)
          end
          Type::Combinator.union(*parts)
        end

        # True when a class `member` dispatches through declares `to_str`, or is declared by no signature
        # ({#class_lacks_method?} answers false for it). `Object`, `BasicObject` and a module String or Symbol
        # includes (`Kernel`, `Comparable`) are read as their String and Symbol parts instead: their instances may be
        # anything, and the String they most often are keeps a String method on the arm from reporting. Any other
        # module is kept whole, since a matching value may include it; so is one of those that declares `to_str`.
        def converts_with_to_str?(member, scope)
          targets = ProjectMethodOwnership.targets(member)
          return false if targets.nil? || targets.empty?

          targets.any? { |class_name, kind| class_converts_with_to_str?(class_name, kind, scope) }
        end

        # The modules String's or Symbol's own ancestry includes, read from the running Ruby.
        STRING_SYMBOL_MODULES = (String.ancestors + Symbol.ancestors).grep_v(Class).filter_map(&:name).uniq.freeze
        private_constant :STRING_SYMBOL_MODULES

        def class_converts_with_to_str?(class_name, kind, scope)
          return false if kind == :instance && OPEN_SURFACE_CLASSES.include?(class_name)
          if kind == :instance && scope.environment.rbs_module?(class_name)
            return module_declares_to_str?(class_name, scope) || !STRING_SYMBOL_MODULES.include?(class_name)
          end

          !class_lacks_method?(class_name, :to_str, kind, scope)
        end

        def module_declares_to_str?(module_name, scope)
          ProjectMethodOwnership.defines?(module_name, :to_str, :instance, scope) ||
            !ExternalAncestorResolution.method_definition(module_name, :to_str, :instance, scope: scope).nil?
        end

        def unwrap_parens(node)
          while node.is_a?(Prism::ParenthesesNode) && node.body.is_a?(Prism::StatementsNode) &&
                node.body.body.size == 1
            node = node.body.body.first
          end
          node
        end

        # Slice 4b-1 (ADR-7 § "Slice 4-A/4-B") — single-point RBS::Extended contribution
        # analyser. One path routes through
        # `RbsExtended.read_flow_contribution` and `Rigor::FlowContribution::Merger.merge`. The
        # bundle's `truthy_facts` slot already includes both the `predicate-if-true` and
        # `assert-if-true` Facts; the
        # `falsey_facts` slot mirrors that. The merger composes any future plugin contribution
        # at the same site alongside the RBS::Extended bundle without changing this analyser.
        #
        # Conservative envelope:
        # - Receiver type must be `Type::Nominal`, `Type::Singleton`, or `Type::Constant`.
        # - The method must be present in the loader.
        # - For each fact, the corresponding positional argument (matched by parameter name in
        #   the selected overload) MUST be a `Prism::LocalVariableReadNode` for narrowing to
        #   apply.
        # - When the target is `self`, narrowing applies to the receiver ({#apply_self_fact}).
        def analyse_rbs_extended_contribution(node, scope)
          method_def = resolve_rbs_extended_method(node, scope)
          return nil if method_def.nil?

          contribution = RbsExtended.read_flow_contribution(method_def, environment: scope.environment, scope: scope)
          return nil if contribution.nil?

          result = Rigor::FlowContribution::Merger.merge([contribution])
          truthy_facts = result.truthy_facts
          falsey_facts = result.falsey_facts
          return nil if truthy_facts.empty? && falsey_facts.empty?

          apply_facts_to_scope_pair(node, scope, truthy_facts, falsey_facts, method_def)
        end

        def apply_facts_to_scope_pair(call_node, entry_scope, truthy_facts, falsey_facts, method_def)
          truthy_scope = entry_scope
          falsey_scope = entry_scope
          truthy_facts.each do |fact|
            truthy_scope = apply_fact_to_scope(fact, call_node, entry_scope, truthy_scope, method_def)
          end
          falsey_facts.each do |fact|
            falsey_scope = apply_fact_to_scope(fact, call_node, entry_scope, falsey_scope, method_def)
          end
          [truthy_scope, falsey_scope]
        end

        def apply_fact_to_scope(fact, call_node, entry_scope, target_scope, method_def)
          target_node = fact_target_node(fact, call_node, method_def)
          return apply_self_fact(fact, target_node, entry_scope, target_scope) if fact.target_kind == :self
          return target_scope unless target_node.is_a?(Prism::LocalVariableReadNode)

          local_name = target_node.name
          current = entry_scope.local(local_name)
          return target_scope if current.nil?

          narrowed = narrow_for_fact(current, fact, entry_scope.environment)
          target_scope.with_local(local_name, narrowed)
        end

        # v0.1.1 Track 1 slice 3 — `target_kind == :self` facts (`predicate-if-true self is T`,
        # `predicate-if-false self is T`) narrow whichever scope binding is bound to the call's
        # receiver. Four receiver shapes participate:
        #
        #   `recv.method?` where recv is...
        #   - `LocalVariableReadNode`            -> narrow that local
        #   - `InstanceVariableReadNode`         -> narrow that ivar
        #   - `Prism::SelfNode` (explicit self)  -> narrow `self_type`
        #   - nil (implicit self call inside a method body)
        #                                        -> narrow `self_type`
        #
        # Other receiver shapes (method chains, expressions) have no scope binding to narrow
        # against and fall through.
        def apply_self_fact(fact, receiver_node, entry_scope, target_scope)
          case receiver_node
          when nil, Prism::SelfNode
            current = entry_scope.self_type
            return target_scope if current.nil?

            narrowed = narrow_for_fact(current, fact, entry_scope.environment)
            target_scope.with_self_type(narrowed)
          when Prism::LocalVariableReadNode
            current = entry_scope.local(receiver_node.name)
            return target_scope if current.nil?

            narrowed = narrow_for_fact(current, fact, entry_scope.environment)
            target_scope.with_local(receiver_node.name, narrowed)
          when Prism::InstanceVariableReadNode
            current = entry_scope.ivar(receiver_node.name)
            return target_scope if current.nil?

            narrowed = narrow_for_fact(current, fact, entry_scope.environment)
            target_scope.with_ivar(receiver_node.name, narrowed)
          else
            target_scope
          end
        end

        # Resolves a Fact's target node from the canonical Fact carrier; `:self` routes to the call receiver, otherwise
        # we look up the matching positional argument by parameter name.
        def fact_target_node(fact, call_node, method_def)
          if fact.target_kind == :self
            call_node.receiver
          else
            lookup_positional_arg(call_node, method_def, fact.target_name)
          end
        end

        def resolve_rbs_extended_method(node, scope)
          receiver_type = receiver_type_for_resolve(node, scope)
          return nil if receiver_type.nil?

          class_name = rbs_extended_class_name(receiver_type)
          return nil if class_name.nil?
          return nil unless Rigor::Reflection.rbs_class_known?(class_name, scope: scope)

          if receiver_type.is_a?(Type::Singleton)
            Rigor::Reflection.singleton_method_definition(class_name, node.name, scope: scope)
          else
            Rigor::Reflection.instance_method_definition(class_name, node.name, scope: scope)
          end
        rescue StandardError
          nil
        end

        # Implicit self call (`admin?` with no receiver inside an instance method body) — read
        # the method definition from `scope.self_type` per v0.1.1 Track 1 slice 3.
        def receiver_type_for_resolve(node, scope)
          node.receiver.nil? ? scope.self_type : scope.type_of(node.receiver)
        end

        def rbs_extended_class_name(receiver_type)
          case receiver_type
          when Type::Nominal, Type::Singleton then receiver_type.class_name
          when Type::Constant then rbs_extended_constant_class(receiver_type.value)
          end
        end

        CONSTANT_CLASSES = {
          Integer => "Integer", Float => "Float", String => "String",
          Symbol => "Symbol",
          TrueClass => "TrueClass", FalseClass => "FalseClass",
          NilClass => "NilClass"
        }.freeze
        private_constant :CONSTANT_CLASSES

        def rbs_extended_constant_class(value)
          CONSTANT_CLASSES.each { |klass, name| return name if value.is_a?(klass) }
          nil
        end

        # Maps the effect's target parameter name to the call site argument by inspecting the
        # selected overload's required-positional parameter list. Returns the Prism arg node at
        # that position, or nil when the overload shape does not allow a precise match.
        def lookup_positional_arg(call_node, method_def, target_name)
          arguments = call_node.arguments&.arguments || []
          # A `(?)` overload (`RBS::Types::UntypedFunction`, #1430) names no parameter and accepts any argument list,
          # so a call may reach it with the target's position holding anything: no overload proves the target.
          return nil unless method_def.method_types.all? { |mt| mt.type.respond_to?(:required_positionals) }

          method_def.method_types.each do |mt|
            params = mt.type.required_positionals + mt.type.optional_positionals
            index = params.find_index { |param| param.name == target_name }
            return arguments[index] if index && arguments[index]
          end
          nil
        end

        # Slice 7 phase 5 — case/when accumulator. Walks each `when` condition, computes the
        # narrowed type for the subject as if `condition === subject`, and accumulates them.
        # The body's narrowed type is the union across all conditions; the falsey type is the
        # running result after subtracting every condition's class. Conditions whose shape we
        # cannot statically classify narrow neither edge: the body reads as
        # {.case_when_body_type} says, and the falsey edge is the entry type.
        #
        # `[body type, next-clause type]` of a `when` clause's conditions over the subject type `current`.
        def case_when_types(scope, current, conditions)
          truthy_members = []
          falsey_type = current
          fully_narrowable = true
          unread = false

          conditions.each do |condition|
            applied = apply_case_when_condition(scope, current, condition, falsey_type)
            if applied
              truthy_members << applied[:truthy]
              falsey_type = applied[:falsey]
              fully_narrowable &&= applied[:fully_narrowable]
            else
              unread = true
              fully_narrowable = false
            end
          end

          [case_when_body_type(current, truthy_members, unread), fully_narrowable ? falsey_type : current]
        end

        # #1925 — the body type of a `when` clause. A clause whose conditions are all unread keeps the entry type. A
        # clause mixing read conditions with an unread one reads `Dynamic[top]`: the body may run because the unread
        # condition matched, so the read conditions' union is unsound (`when nil, ""` is not `nil`), and the entry
        # type is wider than what reaches the body when the unread condition is itself a test
        # (`when /a/, ->(v) { !v.nil? }` never enters with `nil`), so reading it would report a call no `nil` reaches.
        def case_when_body_type(current, truthy_members, unread)
          return current if truthy_members.empty?
          return Type::Combinator.untyped if unread

          Type::Combinator.union(*truthy_members)
        end

        # Per-condition rule. Returns `nil` when the condition shape is not recognised (caller
        # marks `fully_narrowable = false`), or `{truthy:, falsey:, fully_narrowable:}` when it
        # is.
        def apply_case_when_condition(scope, current, condition, falsey_acc)
          int_range = case_equality_integer_range(condition)
          return integer_range_when_result(current, int_range, falsey_acc) if int_range && integer_rooted_type?(current)

          int_literal = case_equality_integer_literal(condition)
          if int_literal && integer_rooted_type?(current)
            return integer_literal_when_result(current, int_literal, falsey_acc)
          end

          # Issue #4207 — the literal leaves the clause body's reading as it was.
          outside = CaseLiterals.integers_beside_untyped(current, falsey_acc, int_range || int_literal) do |member|
            integer_rooted_type?(member)
          end
          return { truthy: current, falsey: outside, fully_narrowable: true } if outside && int_literal

          symbol = CaseLiterals.symbol_when_result(current, unwrap_parens(condition), falsey_acc)
          return symbol if symbol

          if regexp_literal?(condition)
            return { truthy: regexp_case_equality_type(current, scope), falsey: falsey_acc, fully_narrowable: true }
          end

          target = when_condition_class(condition, scope)
          return nil unless target

          result = class_when_result(scope, current, target, falsey_acc)
          return result.merge(falsey: outside) if outside

          CaseLiterals.class_fallback(unwrap_parens(condition), result, falsey_acc)
        end

        def case_equality_integer_literal(condition)
          condition = unwrap_parens(condition)
          condition.is_a?(Prism::IntegerNode) ? condition.value : nil
        end

        def integer_literal_when_result(current, value, falsey_acc)
          # `case n when k` is `k === n` which for Integer is value equality. The truthy edge
          # collapses the local to `Constant[k]`; the falsey edge tightens via
          # `narrow_integer_not_equal` (only effective when k sits at one endpoint of the
          # current range).
          {
            truthy: narrow_integer_equal(current, value),
            falsey: narrow_integer_not_equal(falsey_acc, value),
            fully_narrowable: true
          }
        end

        def integer_range_when_result(current, range_pair, falsey_acc)
          low, high = range_pair
          truthy = narrow_integer_comparison(
            narrow_integer_comparison(current, :>=, low),
            :<=, high
          )
          { truthy: truthy, falsey: CaseLiterals.integer_outside_range(falsey_acc, low, high), fully_narrowable: true }
        end

        def class_when_result(scope, current, target, falsey_acc)
          {
            truthy: narrow_class(current, target, exact: false, environment: scope.environment, scope: scope),
            falsey: narrow_not_class(falsey_acc, target, exact: false, environment: scope.environment,
                                                         scope: scope),
            fully_narrowable: true
          }
        end

        # Returns `[low, high]` for a `Prism::RangeNode` whose endpoints are both
        # `Prism::IntegerNode` literals, with `..`/`...` exclusivity respected. Open-ended
        # ranges use the symbolic infinities so the existing comparison narrowing tier handles
        # them. Returns `nil` for any other shape (Float endpoints, String endpoints, dynamic
        # expressions).
        def case_equality_integer_range(condition)
          condition = unwrap_parens(condition)
          return nil unless condition.is_a?(Prism::RangeNode)

          low = integer_range_endpoint(condition.left, default: Type::IntegerRange::NEG_INFINITY)
          high = integer_range_endpoint(condition.right, default: Type::IntegerRange::POS_INFINITY)
          return nil if low.nil? || high.nil?

          high -= 1 if condition.exclude_end? && high.is_a?(Integer)
          [low, high]
        end

        def integer_range_endpoint(node, default:)
          return default if node.nil?
          return node.value if node.is_a?(Prism::IntegerNode)

          nil
        end

        def integer_rooted_type?(type)
          case type
          when Type::Constant then type.value.is_a?(Integer)
          when Type::IntegerRange then true
          when Type::Nominal then type.class_name == "Integer" && type.type_args.empty?
          when Type::Union then type.members.all? { |m| integer_rooted_type?(m) }
          else false
          end
        end

        def range_target_class(range_node)
          left = range_node.left
          right = range_node.right
          return "Numeric" if integer_endpoint?(left) || integer_endpoint?(right)

          "String" if string_endpoint?(left) || string_endpoint?(right)
        end

        def integer_endpoint?(node)
          node.is_a?(Prism::IntegerNode) || node.is_a?(Prism::FloatNode)
        end

        def string_endpoint?(node)
          node.is_a?(Prism::StringNode)
        end

        # Walks a constant-reference subtree (`Prism::ConstantReadNode`, `Prism::ConstantPathNode`)
        # and renders its qualified name. Returns nil for any non-constant argument shape so the
        # caller can fall through.
        def static_class_name(node)
          case node
          when Prism::ConstantReadNode
            node.name.to_s
          when Prism::ConstantPathNode
            parent = node.parent
            return node.name.to_s if parent.nil?

            parent_name = static_class_name(parent)
            return nil if parent_name.nil?

            "#{parent_name}::#{node.name}"
          end
        end

        # The class a constant reference denotes at THIS point in the source (#635). `case t when
        # Type::Union` inside `module Rigor` names `Rigor::Type::Union`, and narrowing to the
        # source spelling instead left the guarded receiver an unknown nominal whose every reader
        # dispatched to `Dynamic[top]`. The resolution APPROXIMATES Ruby's — see
        # {#resolve_class_name_lexically} for where the derived nesting chain diverges (#652).
        #
        # Shared by the case-equality shapes (`Class === x`, `case/when`) so one spelling narrows
        # to one name whichever guard it is written in; `is_a?` / `kind_of?` / `instance_of?` go
        # through {#rooted_class_predicate_name}, which layers #614's extra decline on top of the
        # same walk. A rooted `::Foo` names the top level and never a lexically nearer shadow, so
        # it keeps the un-walked spelling. nil for any non-constant shape, as before.
        #
        # PUBLIC, unlike nearly every helper in this block (#655): `case`/`when`'s VALUE side lives in
        # `ExpressionTyper` and matched on the as-written spelling, so the two halves of one `case`
        # disagreed — the flow side narrowed through this walk while the value side resolved the
        # pattern against whatever the environment knew under that literal name.
        def lexical_class_name(node, scope)
          bare_name = static_class_name(node)
          return nil if bare_name.nil?
          return bare_name if Source::ConstantPath.rooted?(node)

          resolve_class_name_lexically(bare_name, scope)
        end
        public :lexical_class_name

        # `x.nil?` on a local, instance variable, global or constant (#1429) read.
        def analyse_nil_predicate(receiver, scope)
          slot = receiver_slot(receiver, scope)
          return nil if slot.nil?

          [
            narrow_slot(scope, slot, narrow_nil(slot.current)),
            narrow_slot(scope, slot, narrow_non_nil(slot.current))
          ]
        end

        # The three value-pinned classes a union arm can name whose instances are the single
        # value itself. Their finality is what makes the polarity rule below sound: no subclass
        # can override the predicate, because there is no subclass.
        POLARITY_ARM_CLASSES = { nil => "NilClass", true => "TrueClass", false => "FalseClass" }.freeze
        private_constant :POLARITY_ARM_CLASSES

        # Drops union arms a zero-argument predicate's own signature rules out on each edge.
        #
        # `if x.present?` with `x: String | nil` must see `String` in the body. Rigor could not:
        # `present?` is an ActiveSupport method (so the engine must not join the hardcoded
        # `nil?` / `empty?` catalogue with it), and `resolve_rbs_extended_method` hands a union
        # receiver no `rigor:v1:predicate-if-true` facts, so annotating the RBS would not help
        # either. But the answer is already written down: the bundled ActiveSupport signature
        # declares `NilClass#present?: () -> false`, and a method that always returns `false` for
        # `nil` cannot have answered truthily on a `nil` receiver.
        #
        # Soundness rests on the arm being a value-pinned `nil` / `true` / `false`. For an
        # ordinary `Nominal[Foo]` arm the static type admits Foo's subclasses, any of which may
        # override the predicate and return the other polarity; the three classes here have no
        # subclasses, so the declared return is the runtime return.
        #
        # Safe navigation is excluded: `x&.blank?` yields `nil` (falsey) for a nil receiver
        # rather than `NilClass#blank?`'s declared `true`, so the falsey edge would wrongly drop
        # the nil arm. `analyse_safe_nav_receiver` below handles that shape's truthy edge.
        #
        # Returns `[truthy_scope, falsey_scope]`, or nil when no arm is ruled out, when an edge
        # would be emptied, or when the receiver has no scope binding to narrow.
        def analyse_union_predicate_polarity(node, scope)
          return nil if node.safe_navigation? || !argument_free?(node)
          return nil unless node.name.end_with?("?")

          receiver_type = receiver_binding_type(node.receiver, scope)
          return nil unless receiver_type.is_a?(Type::Union)

          truthy, falsey = partition_arms_by_polarity(receiver_type.members, node.name, scope)
          return nil if truthy.size == receiver_type.members.size && falsey.size == receiver_type.members.size
          return nil if truthy.empty? || falsey.empty?

          [
            narrow_receiver_binding(node.receiver, scope, Type::Combinator.union(*truthy)),
            narrow_receiver_binding(node.receiver, scope, Type::Combinator.union(*falsey))
          ]
        end

        # Splits `members` into the arms that survive the truthy edge and those that survive the
        # falsey edge. An arm whose polarity is unknown survives both.
        def partition_arms_by_polarity(members, method_name, scope)
          truthy = []
          falsey = []
          members.each do |arm|
            case arm_predicate_polarity(arm, method_name, scope)
            when :always_false then falsey << arm
            when :always_true then truthy << arm
            else
              truthy << arm
              falsey << arm
            end
          end
          [truthy, falsey]
        end

        # `:always_false` / `:always_true` when every RBS overload of `method_name` on the arm's
        # class returns that literal; nil for any other arm, signature, or lookup failure.
        def arm_predicate_polarity(arm, method_name, scope)
          returns = arm_predicate_return_types(arm, method_name, scope)
          return nil if returns.nil? || returns.empty?
          return :always_false if returns.all? { |type| literal_boolean?(type, false) }
          return :always_true if returns.all? { |type| literal_boolean?(type, true) }

          nil
        end

        # Declared return type of every RBS overload of `method_name` on the arm's class, or nil
        # when the arm is not one of the three value-pinned classes or the lookup fails.
        def arm_predicate_return_types(arm, method_name, scope)
          return nil unless arm.is_a?(Type::Constant)

          class_name = POLARITY_ARM_CLASSES[arm.value]
          return nil if class_name.nil?

          definition = Rigor::Reflection.instance_method_definition(class_name, method_name, scope: scope)
          definition&.method_types&.map { |method_type| method_type.type.return_type }
        rescue StandardError
          nil
        end

        def literal_boolean?(rbs_type, value)
          rbs_type.is_a?(RBS::Types::Literal) && rbs_type.literal == value
        end

        # The three receiver shapes with a scope binding the edges can rebind, mirroring
        # `apply_self_fact`. A method chain or arbitrary expression has none, so it reads nil and
        # the caller declines.
        def receiver_binding_type(receiver, scope)
          case receiver
          when Prism::LocalVariableReadNode then scope.local(receiver.name)
          when Prism::InstanceVariableReadNode then scope.ivar(receiver.name)
          when Prism::SelfNode then scope.self_type
          end
        end

        def narrow_receiver_binding(receiver, scope, narrowed)
          case receiver
          when Prism::LocalVariableReadNode then scope.with_local(receiver.name, narrowed)
          when Prism::InstanceVariableReadNode then scope.with_ivar(receiver.name, narrowed)
          when Prism::SelfNode then scope.with_self_type(narrowed)
          end
        end

        # Narrows a safe-navigation call's receiver (`v&.foo`) to its non-nil fragment on the
        # truthy edge, returning `[truthy, falsey]` or nil when nothing applies (not safe-nav,
        # opaque receiver, or already non-nil). Used standalone for a bare `v&.foo` truthy edge
        # and as a post-pass over the existing predicate edges.
        def analyse_safe_nav_receiver(node, scope)
          return nil unless node.safe_navigation?

          narrowed = non_nil_slot_scope(node.receiver, scope)
          narrowed && [narrowed, scope]
        end

        # `scope` with the receiver `node` reads (a local, instance variable, global or constant, #1429) narrowed to
        # its non-nil fragment, or nil when there is no such receiver or it holds no `nil` to remove.
        def non_nil_slot_scope(node, scope)
          slot = receiver_slot(node, scope)
          return nil if slot.nil?

          non_nil = narrow_non_nil(slot.current)
          return nil if non_nil.equal?(slot.current)

          narrow_slot(scope, slot, non_nil)
        end

        # The scope {.safe_navigation_scope} answers for a receiver, seen through the `&.` links of a chain whose
        # operands leave the root's binding alone, or nil. Unlike {.non_nil_slot_scope} it compares the fragment
        # structurally: `narrow_non_nil` rebuilds a union it removed nothing from, and a receiver that cannot be nil
        # must leave the call's operands on the scope they are typed from.
        def non_nil_receiver_scope(node, scope)
          if node.is_a?(Prism::CallNode)
            return nil unless node.safe_navigation?
            return nil if OperandEffects.any?(node.arguments) || OperandEffects.any?(node.block)

            return non_nil_receiver_scope(node.receiver, scope)
          end

          slot = receiver_slot(node, scope)
          return nil if slot.nil?

          non_nil = narrow_non_nil(slot.current)
          non_nil == slot.current ? nil : narrow_slot(scope, slot, non_nil)
        end

        # Issue #606 slice 1 — the SAFE-NAV CHAIN forms. {.analyse_safe_nav_receiver} above proves
        # the receiver non-nil when the `&.` call is itself the predicate (`if v&.foo`). It cannot
        # see the far more common shape where the `&.` result is fed to one more call:
        #
        #   if custom&.value.present?          # mastodon extended_description.rb / privacy_policy.rb
        #   return true if backup&.user.nil?   # mastodon backup_worker.rb  (the FALL-THROUGH proves it)
        #
        # Both were measured firing `call.possible-nil-receiver` on correct code (#574's matrix).
        #
        # ## Why a truthy chain proves the root non-nil, and when it does not
        #
        # If the root IS nil, `root&.y` is nil and every suffix runs ON nil. Reaching the guarded
        # branch then requires each of them to have returned — and the outermost to have returned
        # TRUTHY. Two things can stop that, and only these two are sound to rely on:
        #
        # 1. `NilClass` does not define the method. The call raises, so control never reaches the
        #    branch at all, and narrowing the branch body is vacuously correct.
        # 2. The method is defined on `NilClass` and documented falsey there — {NIL_FALSEY_SUFFIXES}.
        #    ActiveSupport's `nil.present?` is `false`, so a truthy answer excludes the nil root.
        #
        # Anything else must decline, and the temptation to wave this through is exactly where the
        # bug would be: most of what `NilClass` DOES define returns something truthy. `nil.to_s` is
        # `""`, `nil.to_a` is `[]`, `nil.to_i` is `0`, `nil.inspect` is `"nil"` — all truthy — and
        # `nil.nil?` and `nil.blank?` are literally `true`. Narrowing on `x&.y.nil?`'s TRUTHY edge
        # would invert the guard's meaning. `nil?` therefore gets the opposite edge instead: a
        # FALSEY `x&.y.nil?` says `x&.y` is not nil, which no nil root can produce.
        #
        # Scoped to chains that actually contain `&.`. The same raise-based argument would license
        # narrowing a plain `x.y.present?` chain, but there `x.y` is itself the latent nil bug this
        # rule exists to report, and suppressing it is the opposite of the intent.
        NIL_FALSEY_SUFFIXES = %i[present?].freeze
        private_constant :NIL_FALSEY_SUFFIXES

        def analyse_safe_nav_chain(node, scope)
          chain = safe_nav_chain(node)
          return nil if chain.nil?

          receiver, suffixes = chain
          edge = safe_nav_chain_edge(suffixes, scope)
          return nil if edge.nil?

          narrowed = safe_nav_chain_narrowed_scope(receiver, scope)
          return nil if narrowed.nil?

          edge == :truthy ? [narrowed, scope] : [scope, narrowed]
        end

        # Walks a call chain down to its `&.` link, collecting the suffix method names applied
        # above it (outermost first). Declines unless the chain bottoms out in a `&.` call on a
        # direct local, instance-variable, global or constant read — the slots a scope can rewrite — and unless
        # every suffix is a bare reader or predicate, since an argument or a block could make the
        # answer depend on something other than the receiver.
        #
        # `allow_bare:` false keeps the zero-suffix case (`if v&.foo`) with
        # {.analyse_safe_nav_receiver}, which already owns it; the equality form passes true
        # because there the `&.` call IS the comparison's receiver.
        def safe_nav_chain(node, allow_bare: false)
          suffixes = []
          current = node
          while current.is_a?(Prism::CallNode) && !current.safe_navigation?
            return nil unless argument_free?(current) && current.block.nil?

            suffixes << current.name
            current = current.receiver
          end
          return nil unless current.is_a?(Prism::CallNode) && current.safe_navigation?
          return nil if suffixes.empty? && !allow_bare

          receiver = current.receiver
          return nil unless SLOT_READ_NODES.any? { |klass| receiver.is_a?(klass) }

          [receiver, suffixes]
        end

        SLOT_READ_NODES = [
          Prism::LocalVariableReadNode, Prism::InstanceVariableReadNode, Prism::GlobalVariableReadNode,
          Prism::ConstantReadNode, Prism::ConstantPathNode
        ].freeze
        private_constant :SLOT_READ_NODES

        # Which edge — if either — a chain's outcome narrows on. The inner suffixes (everything
        # below the outermost) only ever have to NOT return, so they are held to the raise test
        # alone; the outermost decides the edge per the table in {NIL_FALSEY_SUFFIXES}'s comment.
        def safe_nav_chain_edge(suffixes, scope)
          outermost, *inner = suffixes
          return nil unless inner.all? { |name| !nilclass_method?(name, scope) }
          return :falsey if outermost == :nil?
          return :truthy if NIL_FALSEY_SUFFIXES.include?(outermost)
          return :truthy unless nilclass_method?(outermost, scope)

          nil
        end

        def safe_nav_chain_narrowed_scope(receiver, scope)
          non_nil_slot_scope(receiver, scope)
        end

        # Issue #606 slice 1, second form — a safe-nav chain COMPARED to a value that cannot be
        # nil: `next unless status&.account_id == @account.id`. A nil root makes the left side nil,
        # and `nil == <non-nil>` is false, so a true comparison excludes it.
        #
        # The whole form turns on proving the OTHER operand non-nil, and `x&.y == nil` is the
        # counter-example that must never narrow — there a nil root makes the comparison TRUE.
        # {.provably_non_nil_type?} is deliberately a whitelist rather than "not obviously nil":
        # an operand typed `Dynamic` may well be nil at runtime, so it declines. That costs the
        # third corpus site (`@account.id` types opaque there), which is the honest price of not
        # guessing.
        #
        # `!=` takes the opposite edge, for the same reason `nil?` did above: a nil root makes
        # `nil != <non-nil>` true, so it is the FALSEY edge that proves the root non-nil.
        def analyse_safe_nav_chain_equality(node, scope)
          return nil if node.arguments.nil? || node.arguments.arguments.size != 1

          chain = safe_nav_chain(node.receiver, allow_bare: true)
          return nil if chain.nil?

          receiver, suffixes = chain
          return nil unless suffixes.all? { |name| !nilclass_method?(name, scope) }
          return nil unless provably_non_nil_type?(scope.type_of(node.arguments.arguments.first))

          narrowed = safe_nav_chain_narrowed_scope(receiver, scope)
          return nil if narrowed.nil?

          node.name == :== ? [narrowed, scope] : [scope, narrowed]
        end

        # Whitelist: true only for types every inhabitant of which is non-nil. `Dynamic` / `Top`
        # answer FALSE — an untyped operand is exactly the case where nil cannot be excluded —
        # and so does `Bot`, which has no inhabitants to reason about.
        def provably_non_nil_type?(type)
          case type
          when Type::Constant then !type.value.nil?
          when Type::Nominal then type.class_name != "NilClass"
          when Type::Singleton, Type::Tuple, Type::HashShape then true
          when Type::Union then type.members.all? { |member| provably_non_nil_type?(member) }
          end
        end

        # Issue #606 slice 2 — MEMBERSHIP. `collection.include?(x)` answering true proves `x` is one
        # of the collection's elements, so if none of those can be nil, neither can `x`:
        #
        #   unless Redmine::Reaction::REACTABLE_TYPES.include?(object_type)   # redmine reactions_controller.rb
        #     render_403
        #     return
        #   end
        #   @object = object_type.constantize.find(...)                       # ← fired before this
        #
        # The proof lives entirely in the collection, which is why {.nil_free_collection?} answers
        # only for shapes whose element types are actually known — a literal / `Tuple`, or an
        # `Array` / `Set` carrying an element type. An untyped collection declines: `Dynamic` may
        # hold nil, and "we do not know" must not read as "no nil here".
        #
        # Only the truthy edge narrows. A false `include?` says nothing about `x` — a nil `x` is
        # simply not in the list, which is exactly what false means.
        MEMBERSHIP_COLLECTION_CLASSES = %w[Array Set].freeze
        private_constant :MEMBERSHIP_COLLECTION_CLASSES

        def analyse_membership_predicate(node, scope)
          return nil if node.receiver.nil? || node.arguments.nil?
          return nil unless node.arguments.arguments.size == 1

          argument = node.arguments.arguments.first
          reader, writer =
            case argument
            when Prism::LocalVariableReadNode then %i[local with_local]
            when Prism::InstanceVariableReadNode then %i[ivar with_ivar]
            else return nil
            end
          return nil unless nil_free_collection?(scope.type_of(node.receiver))

          current = scope.public_send(reader, argument.name)
          return nil if current.nil?

          non_nil = narrow_non_nil(current)
          return nil if non_nil.equal?(current)

          [scope.public_send(writer, argument.name, non_nil), scope]
        end

        # True only when every inhabitant the collection can yield is non-nil. Restricted to
        # sequence shapes on purpose: `Hash#include?` asks about KEYS and `Range#include?` about
        # bounds, so neither element story is the one this rule reasons about.
        def nil_free_collection?(type)
          case type
          when Type::Tuple
            !type.elements.empty? && type.elements.all? { |element| provably_non_nil_type?(element) }
          when Type::Constant
            type.value.is_a?(Array) && !type.value.empty? && type.value.none?(&:nil?)
          when Type::Nominal
            MEMBERSHIP_COLLECTION_CLASSES.include?(type.class_name) &&
              type.type_args.size == 1 &&
              provably_non_nil_type?(type.type_args.first)
          end
        end

        # Layers the safe-nav non-nil truthy narrowing over the edges an existing predicate path
        # already produced, so a safe-nav string predicate (`v&.start_with?(x)`) keeps its
        # relational fact AND proves `v` non-nil on the truthy edge. Re-runs the predicate's
        # narrowing under the non-nil truthy scope so the fact is attached to the narrowed
        # binding. No-op for non-safe-nav calls.
        def apply_safe_nav_non_nil(node, scope, edges)
          return edges unless node.safe_navigation? && edges

          edges = keep_skipped_call_nil(node, scope, edges)
          truthy, falsey = edges
          slot = receiver_slot(node.receiver, scope)
          return edges if slot.nil?

          non_nil = narrow_non_nil(slot.current)
          return edges if non_nil.equal?(slot.current)

          [narrow_slot(truthy, slot, non_nil), falsey]
        end

        # The predicates composed from other predicates, whose edges are built from their
        # operands' edges.
        def analyse_composition(node, scope, miss_target = nil)
          case node
          when Prism::AndNode then analyse_and(node, scope, miss_target)
          when Prism::OrNode then analyse_or(node, scope, miss_target)
          else analyse_conditional(node, scope, miss_target)
          end
        end

        # `a && b` short-circuits: the truthy edge is the truthy edge of `b` evaluated under
        # `a`'s truthy scope; the falsey edge is the union of `a`'s falsey scope (b skipped) and
        # `b`'s falsey scope (b ran but returned falsey). When a sub-edge cannot be narrowed we
        # fall back to the entry scope so the caller still sees consistent keys across the two
        # output scopes.
        def analyse_and(node, scope, miss_target = nil)
          truthy_a, falsey_a = analyse(node.left, scope, miss_target) || [scope, scope]
          truthy_b, falsey_b = operand_edges(node.right, truthy_a, miss_target)
          [truthy_b, falsey_a.join(falsey_b)]
        end

        # `a || b` short-circuits: the truthy edge is the union of `a`'s truthy scope (b
        # skipped) and `b`'s truthy scope (b ran and was truthy); the falsey edge is `b`'s
        # falsey scope evaluated under `a`'s falsey scope.
        def analyse_or(node, scope, miss_target = nil)
          truthy_a, falsey_a = analyse(node.left, scope, miss_target) || [scope, scope]
          truthy_b, falsey_b = operand_edges(node.right, falsey_a, miss_target)
          [truthy_a.join(truthy_b), falsey_b]
        end

        # The edges of an operand that runs only on one edge of an earlier operand, which is the
        # step `&&` and `||` both take for their right operand. Issue #1359 — the operand runs after
        # that edge, so a `$_` the earlier operand narrowed is forgotten when the operand may set it
        # (`gets && log(items.each { gets })`), before the operand's own edges narrow it again.
        # Issue #1429 — likewise a guard's narrowing of a global or constant the operand may rebind
        # (`$sep && reset_sep && $sep.length`). Issue #1963 — and an instance variable's narrowing an implicit-self
        # or `self.` call in the operand may write ({InterveningIvarReset.after_operand}): `@x.nil? && reset!` does
        # not leave `@x` `nil` when `reset!` assigns it.
        def operand_edges(node, edge_scope, miss_target = nil)
          edge_scope = LastLine.forget_if_set(edge_scope, node)
          edge_scope = InterveningIvarReset.after_operand(node, edge_scope)
          if edge_scope.guard_narrowed? && GuardRebinding.may_rebind?(node, edge_scope)
            edge_scope = edge_scope.forget_guard_narrowings
          end
          # Issue #1477 — a match the operand may run rebinds the match globals, so a guard's narrowing of
          # one (`$1 && s.sub(/x/, "")`) is forgotten the way `$_`'s is, before the operand's own edges narrow
          # it again. The guard leaves no record ({#narrow_global_slot}), so {#forget_guard_narrowings} above
          # cannot see it.
          if edge_scope.match_globals_bound? && MatchRebinding.may_match?(node, edge_scope)
            edge_scope = edge_scope.forget_match_globals
          end
          analyse(node, edge_scope, miss_target) || [edge_scope, edge_scope]
        end

        # Issue #1017 — `p ? q : r` (and `if` / `unless` in condition position) is truthy through
        # `p ∧ q` or `¬p ∧ r` and falsey through `p ∧ ¬q` or `¬p ∧ ¬r`. Each conjunction is the
        # `&&` step — the arm's edges under the predicate's edge ({#operand_edges}) — and each
        # disjunction is the `||` merge (`Scope#join`), so `p ? false : q` narrows as `!p && q`
        # does without a literal-arm rule: an arm whose value is settled contributes only its
        # live edge ({#settled_edges}). Beyond {CONDITIONAL_GUARD_DEPTH} the guard declines.
        #
        # The predicate's own edges are never dropped as settled. `scope` is the scope after the
        # whole conditional ran, so it has already joined the arms, and a carrier every arm
        # narrowed has lost its optimistic mark there (`Scope#with_local` drops it): a
        # `missable.nil?` predicate reads as a proof-looking `false` it is not. An arm is judged
        # under the predicate's edge instead, where a settled value follows from that edge.
        def analyse_conditional(node, scope, miss_target = nil)
          return nil if conditional_guard_height(node) > CONDITIONAL_GUARD_DEPTH

          predicate, then_arm, else_arm = conditional_parts(node)
          truthy_p, falsey_p = operand_edges(predicate, scope, miss_target)
          truthy_q, falsey_q = settled_edges(then_arm, truthy_p, miss_target)
          truthy_r, falsey_r = settled_edges(else_arm, falsey_p, miss_target)
          truthy = join_live_edges(truthy_q, truthy_r)
          falsey = join_live_edges(falsey_q, falsey_r)
          return nil if truthy.nil? && falsey.nil?

          [truthy || scope, falsey || scope]
        end

        # `[predicate, arm run when it is truthy, arm run when it is falsey]`. An arm is a body or
        # `nil` for an absent / empty one; an `elsif` is the nested conditional itself.
        def conditional_parts(node)
          if node.is_a?(Prism::UnlessNode)
            [node.predicate, else_body(node.else_clause), node.statements]
          else
            subsequent = node.subsequent
            [node.predicate, node.statements, subsequent.is_a?(Prism::ElseNode) ? else_body(subsequent) : subsequent]
          end
        end

        def else_body(else_node)
          else_node&.statements
        end

        # An operand's `[truthy, falsey]` edges with a dead edge as `nil`. An absent arm evaluates
        # to `nil`, so only its falsey edge is live. Otherwise the edge the operand's type proves
        # unreachable is dropped — unless that proof rests on an optimistically nil-free lookup
        # (ADR-101, issue #313), which {CertaintyGate} declines as it does for `branch_certainty`.
        def settled_edges(node, scope, miss_target = nil)
          return [nil, scope] if node.nil?

          truthy, falsey = operand_edges(node, scope, miss_target)
          type = scope.type_of(node)
          node = node.body.last while node.is_a?(Prism::StatementsNode) && !node.body.empty?
          case CertaintyGate.truthiness(node, type, scope, declines_on: :carrier)
          when :truthy then [truthy, nil]
          when :falsey then [nil, falsey]
          else [truthy, falsey]
          end
        end

        def join_live_edges(left, right)
          return right if left.nil?
          return left if right.nil?

          left.join(right)
        end

        # The number of conditionals stacked in `node` along the shapes {.analyse} walks.
        def conditional_guard_height(node)
          case node
          when Prism::IfNode, Prism::UnlessNode
            1 + conditional_parts(node).map { |part| conditional_guard_height(part) }.max
          when Prism::ParenthesesNode then conditional_guard_height(node.body)
          when Prism::StatementsNode then conditional_guard_height(node.body.last)
          when Prism::AndNode, Prism::OrNode
            [conditional_guard_height(node.left), conditional_guard_height(node.right)].max
          when Prism::CallNode then node.name == :! ? conditional_guard_height(node.receiver) : 0
          else 0
          end
        end
      end
    end
  end
end
