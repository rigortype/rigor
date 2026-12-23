# frozen_string_literal: true

require_relative "../../type"
require_relative "../builtins/numeric_catalog"
require_relative "../builtins/string_catalog"
require_relative "../builtins/array_catalog"
require_relative "../builtins/hash_catalog"
require_relative "../builtins/range_catalog"
require_relative "../builtins/set_catalog"
require_relative "../builtins/time_catalog"
require_relative "../builtins/date_catalog"
require_relative "../builtins/comparable_catalog"
require_relative "../builtins/enumerable_catalog"
require_relative "../builtins/rational_catalog"
require_relative "../builtins/complex_catalog"
require_relative "../builtins/pathname_catalog"
require_relative "../builtins/random_catalog"
require_relative "../builtins/struct_catalog"
require_relative "../builtins/encoding_catalog"
require_relative "../builtins/re_catalog"
require_relative "../builtins/proc_catalog"
require_relative "../builtins/exception_catalog"
require_relative "../../effects/object_effects"

module Rigor
  module Inference
    module MethodDispatcher
      # Slice 2 rule book that folds method calls on `Rigor::Type::Constant` receivers (and unions of them)
      # into another `Constant` (or a small `Union[Constant, …]`) whenever:
      #
      # * the receiver is a recognised scalar literal, OR a `Union` whose members are all `Constant`,
      # * arguments (zero or one) are likewise `Constant` or `Union[Constant…]`,
      # * the method name is in the curated whitelist for the receiver's class,
      # * the operation cannot accidentally explode the analyzer (we cap string-fold output at
      #   `STRING_FOLD_BYTE_LIMIT` bytes, the input cartesian product at `UNION_FOLD_INPUT_LIMIT`, and the
      #   deduped output union at `UNION_FOLD_OUTPUT_LIMIT`), and
      # * the actual Ruby invocation does not raise on at least one receiver/argument combination.
      #
      # Anything else returns `nil`, signalling "no rule matched" so the caller (`MethodDispatcher`) falls
      # back to `Dynamic[Top]` and records a fail-soft event. Slice 4 (RBS-backed) layers another dispatch
      # tier behind this rule book, but the constant-folding semantics defined here MUST NOT regress: any
      # value reachable by literal arithmetic at parse time is meant to be foldable independent of RBS data.
      module ConstantFolding # rubocop:disable Metrics/ModuleLength
        module_function

        NUMERIC_BINARY = Set[
          :+, :-, :*, :/, :%, :**, :&, :|, :^, :<<, :>>,
          :<, :<=, :>, :>=, :==, :!=, :<=>,
          :gcd, :lcm, :fdiv, :quo, :ceildiv, :[],
          # Integer bit-test predicates (`(self & mask) <=> mask|0`). The catalog marks them `:dispatch` only
          # because a non-Integer mask would route through `to_int`; a concrete Integer literal never does,
          # so the fold is pure here — the sibling of the already-folded bit-reference `:[]`. Integer-only,
          # but Float-safe to list: a Float receiver has no such method, so `invoke_binary` rescues the
          # `NoMethodError` to nil and the RBS tier answers.
          :allbits?, :anybits?, :nobits?
        ].freeze
        STRING_BINARY  = Set[
          :+, :*, :==, :!=, :<, :<=, :>, :>=, :<=>,
          :start_with?, :end_with?, :include?,
          :delete_prefix, :delete_suffix,
          :match?, :index, :rindex, :center, :ljust, :rjust,
          # 1-arg pure transforms/queries whose output never exceeds the input: `delete`/`squeeze` shrink
          # the string, `count` → Integer.
          :delete, :count, :squeeze,
          # ASCII / Unicode-case-fold comparison — deterministic, no locale read: `casecmp` → -1/0/1,
          # `casecmp?` → bool/nil.
          :casecmp, :casecmp?
        ].freeze
        SYMBOL_BINARY  = Set[:==, :!=, :<=>, :<, :<=, :>, :>=].freeze
        BOOL_BINARY    = Set[:&, :|, :^, :==, :!=, :===].freeze
        NIL_BINARY     = Set[:==, :!=].freeze
        # Rational arithmetic / ordering are exact and pure. Division (`/`) and `**` may return a
        # `Float`/`Complex` for some operands, all of which are foldable `Constant` value classes. `==` /
        # `!=` are deliberately EXCLUDED: `Rational#==` (`nurat_eqeq_p`) routes through `rb_funcall(:==)` on
        # the operands — user-redefinable — so the catalog classifies it `:dispatch` and the equality stays
        # the RBS `bool`. (The set would otherwise bypass that gate.)
        RATIONAL_BINARY = Set[
          :+, :-, :*, :/, :**, :<=>, :<, :<=, :>, :>=,
          :div, :modulo, :%, :remainder, :fdiv, :quo
        ].freeze
        # Complex arithmetic. `ops_for` gains a `Complex` branch so these reach the binary fold path
        # (Complex was previously unary-only). `/` and `**` stay foldable (Complex result). `==` / `!=` are
        # excluded for the same reason as Rational (`nucomp_eqeq_p` delegates to operand `==`); ordering is
        # undefined for Complex.
        COMPLEX_BINARY = Set[:+, :-, :*, :/, :**].freeze

        # `Set#&` and its alias `Set#intersection` are leaf-pure for a concrete Set operand exactly like
        # their siblings `|` / `-` / `^` (all `:leaf` in the catalog), but the catalog flags
        # `set_i_intersection`'s C body `block_dependent` — it drives Set's own internal iterator — so the
        # catalog tier declines and the intersection alone fails to fold. A concrete Set argument's `each`
        # is the pure core method, so the fold is sound; the hand-rolled allow-list is the right tool,
        # mirroring the bit-test predicates. (The other binary set ops keep folding through the catalog.)
        SET_BINARY = Set[:&, :intersection].freeze

        # v0.0.3 C — pure unary catalogue. Each method must:
        # - take zero arguments,
        # - have no side effects,
        # - never raise on the type's full domain (or be guarded by `safe?` below),
        # - return a value safe to materialise as a `Constant` (no large strings, no host objects).
        #
        # The catalogue is the prerequisite for aggressive constant folding through user methods: once
        # `Constant[3].odd?` folds to `Constant[true]`, the inter-procedural inference path landed in
        # v0.0.2 #5 carries the constant through the body of a user-defined `def is_odd(n) = n.odd?` so
        # `Parity.new.is_odd(3)` types as `Constant[true]` rather than the RBS-widened `bool`.
        # NOTE: `:hash` is deliberately NOT in any of these sets. `Object#hash` (and the
        # `String`/`Symbol`/`Integer`/`Float` overrides) is salted with a per-process SipHash seed, so
        # `"abc".hash` returns a different Integer in every Ruby process. Folding it to a `Constant` would
        # bake one process's value into the type (and the on-disk cache), making the result
        # non-deterministic across runs — a violation of the purity contract this catalogue rests on. A
        # literal's `.hash` therefore stays the RBS-widened `Integer`. The deterministic siblings
        # `:inspect` / `:to_s` remain folded.
        INTEGER_UNARY = Set[
          :odd?, :even?, :zero?, :positive?, :negative?,
          # `finite?` / `infinite?` are total on Integer (`true` / `nil` always) and round out the numeric
          # predicate family — the Float sibling already folds them. `nonzero?` returns `self` (non-zero)
          # or `nil`, both foldable Constants.
          :finite?, :infinite?, :nonzero?,
          :succ, :pred, :next, :abs, :magnitude,
          :bit_length, :to_s, :to_i, :to_int, :to_f,
          :floor, :ceil, :round, :truncate, :chr,
          :inspect, :-@, :+@, :~, :to_r, :to_c,
          # `rationalize` (no-arg form) is the Integer sibling of the already-folded
          # `Float#rationalize` / `Rational#rationalize` — pure, returns `Rational(self, 1)`. The
          # optional-`eps` binary form is NOT mirrored here: unlike `Rational#rationalize` (which reaches
          # `NUMERIC_BINARY`'s catalog fallback via `numeric.yml`'s `nurat_rationalize` leaf entry),
          # `numeric.yml` carries no `rationalize` entry for Integer/Float, so the 1-arg call declines to
          # the RBS tier exactly as it does today — this only closes the 0-arg gap.
          # `abs2` (`self * self`, always a non-negative Integer) is the Integer sibling of the
          # already-folded `Rational#abs2` / `Complex#abs2`.
          :rationalize, :abs2
        ].freeze
        FLOAT_UNARY = Set[
          :zero?, :positive?, :negative?, :nonzero?,
          :nan?, :finite?, :infinite?, :integer?,
          :abs, :magnitude, :floor, :ceil, :round, :truncate,
          :next_float, :prev_float,
          :to_s, :to_i, :to_int, :to_f, :to_r, :rationalize,
          # `numerator` / `denominator` expose the rational decomposition of the float (`2.5.numerator → 5`,
          # `.denominator → 2`) — pure arithmetic, the Float siblings of the already-folded Rational
          # accessors. The non-finite edges stay sound: `Infinity.numerator → Infinity` /
          # `.denominator → 1` fold to the same value Ruby returns, and `NaN.numerator → NaN` is declined by
          # `foldable_constant_value?`.
          :numerator, :denominator,
          # `arg` / `angle` / `phase` (aliases) return the complex argument of the real number: `0` for
          # `self >= 0`, `Math::PI` for `self < 0`. Pure sign test, deterministic; a NaN receiver yields NaN
          # which `foldable_constant_value?` declines.
          :arg, :angle, :phase,
          :inspect, :-@, :+@,
          # `abs2` (`self * self`) is the Float sibling of the already-folded `Rational#abs2` /
          # `Complex#abs2` / (now) `Integer#abs2`. A non-finite receiver (`Infinity`, `NaN`) still folds
          # via `foldable_constant_value?`'s existing NaN guard — `Infinity.abs2` is `Infinity`
          # (foldable), `NaN.abs2` is `NaN` (declined, same as every other NaN-producing Float unary op).
          :abs2
        ].freeze
        STRING_UNARY = Set[
          :upcase, :downcase, :capitalize, :swapcase,
          :reverse, :length, :size, :bytesize,
          :empty?, :strip, :lstrip, :rstrip, :chomp, :chop, :squeeze,
          :to_s, :to_str, :to_sym, :intern,
          :to_i, :to_f, :ord, :chr, :hex, :oct, :succ, :next,
          :sum, :inspect,
          # `shellescape` is the String-receiver twin of the already-folded `Shellwords.escape` —
          # deterministic shell-quoting, no global state. The `shellwords` library is loaded process-wide
          # via `shellwords_folding`, so the method is always defined here.
          :shellescape
        ].freeze
        SYMBOL_UNARY = Set[
          :to_s, :to_sym, :to_proc, :length, :size,
          :empty?, :upcase, :downcase, :capitalize,
          :swapcase, :succ, :next, :inspect,
          # `name` (the frozen-string accessor), `id2name` (alias of `to_s`), and `intern` (alias of
          # `to_sym`) are pure reads of the symbol's text — siblings of the already-folded `to_s` / `to_sym`.
          :name, :id2name, :intern
        ].freeze
        BOOL_UNARY = Set[:!, :to_s, :inspect, :&, :|, :^].freeze
        NIL_UNARY  = Set[:nil?, :!, :to_s, :to_a, :to_h, :inspect].freeze
        RATIONAL_UNARY = Set[
          :zero?, :integer?, :real, :abs2,
          :conj, :conjugate, :nonzero?,
          :numerator, :denominator, :abs, :magnitude,
          :to_f, :to_i, :to_int, :to_r, :rationalize,
          :floor, :ceil, :round, :truncate,
          :-@, :+@
        ].freeze
        COMPLEX_UNARY = Set[
          :zero?, :nonzero?,
          :abs, :magnitude, :abs2, :arg, :angle, :phase,
          :conjugate, :conj, :real, :imaginary, :imag,
          :to_c, :-@, :+@
        ].freeze

        STRING_FOLD_BYTE_LIMIT = 4096

        # #2115 — the numeric twin of `STRING_FOLD_BYTE_LIMIT`. A folded Integer (and each Integer part of a
        # folded Rational / Complex) is at most this many bits, the largest bit length whose decimal
        # rendering still fits in `STRING_FOLD_BYTE_LIMIT` digits: `2 ** 13_605` folds,
        # `2 ** 13_606` (bit length 13_607) does not. Computing `2 ** 100_000_000` takes Ruby milliseconds, but
        # rendering it in decimal — which describing, sorting and printing the `Constant` does — takes
        # minutes. `**` / `pow` / `<<` / `>>` also check their operands before invoking, so the big value
        # is never computed.
        INTEGER_FOLD_BIT_LIMIT = (STRING_FOLD_BYTE_LIMIT * Math.log2(10)).floor

        # #4195 — the longest year, in bits, a folded `Date` carries (about 900 digits). The host's `date` formats
        # into a buffer it grows to about 1024 bytes per format byte and then raises `Errno::ERANGE`, or aborts the
        # process when `errno` happens to be 0. A year this short, with field widths `strftime_blow_up?` bounds,
        # always fits, and so does the ISO 8601 form `Constant#describe` renders.
        DATE_YEAR_BIT_LIMIT = 3_000
        private_constant :DATE_YEAR_BIT_LIMIT

        # The methods whose Integer argument is a count of decimal digits (#4212): the host raises ten to that
        # power, so a huge count runs for minutes inside one C call no signal interrupts.
        DIGIT_COUNT_METHODS = Set[:floor, :ceil, :round, :truncate].freeze

        # The `Date` / `Time` formatters whose Integer argument is a count of fractional-second digits.
        FRACTION_DIGIT_METHODS = Set[:iso8601, :xmlschema, :rfc3339, :jisx0301].freeze
        private_constant :DIGIT_COUNT_METHODS, :FRACTION_DIGIT_METHODS

        # #2115 — the most elements a fold walks out of a `Constant<Range>` receiver. A method that
        # enumerates the range (`to_a`, `to_set`, `all?`, `include?` on a String range, …) declines when
        # the range holds more elements, or is endless (`1..Float::INFINITY`); a method that reads only
        # the endpoints (`RANGE_ENDPOINT_METHODS`) still folds whatever the range's size.
        RANGE_ENUMERATION_LIMIT = 1024

        # The `Range` methods whose CRuby body reads the endpoints without walking the elements, so they
        # stay foldable on a range past `RANGE_ENUMERATION_LIMIT`. `include?` / `member?` join them on a
        # numeric range, where CRuby answers them by `cover?`.
        RANGE_ENDPOINT_METHODS = Set[
          :begin, :end, :exclude_end?, :cover?, :===, :size, :to_s, :inspect, :==, :eql?, :hash
        ].freeze
        RANGE_COVER_METHODS = Set[:include?, :member?].freeze
        private_constant :RANGE_ENDPOINT_METHODS, :RANGE_COVER_METHODS

        # A result `INTEGER_FOLD_BIT_LIMIT` keeps from becoming a `Constant`: the fold still knows its class,
        # and answers `Nominal[class_name]` for it. Falling through to RBS instead would read `Integer#**`'s
        # declared `Numeric`, on which `(2 ** 20_000).even?` is an undefined method.
        WidenedResult = Data.define(:class_name)

        # #2125 — a String result past `STRING_FOLD_BYTE_LIMIT`, or an operand that would build one. Unlike a
        # `WidenedResult` it declines the WHOLE fold, every other member of a union receiver included: dropping
        # only the oversized member would answer the rest (`(c ? "a" : big) * 2` read `"aa"`). The next tier then
        # answers the call — `LiteralStringFolding`'s `literal-string`, or RBS's `String`, never less than the
        # `Nominal[String]` the fold could have widened to.
        OversizedString = Data.define
        OVERSIZED_STRING = [OversizedString.new].freeze
        private_constant :OversizedString, :OVERSIZED_STRING

        # Input cartesian product hard cap. Keeps fold cost bounded even when the receiver and argument are
        # both `Union[Constant…]`. 5 × 5 = 25 inputs is permitted; 6 × 6 = 36 is not. The user-facing payoff
        # (a precise small enum) drops off fast past this range and CRuby method invocation cost adds up.
        UNION_FOLD_INPUT_LIMIT = 32

        # Output cardinality cap on the deduped result union. A single binary op on a small range can
        # collapse: `[1,2,3] + [2,4,6]` produces 9 raw pairs but only 7 distinct sums. The output cap is
        # what ultimately limits how wide an inferred type gets.
        UNION_FOLD_OUTPUT_LIMIT = 8

        # ADR-78 — reflexive over-fold guard.
        # Reflective dispatch (`public_send` / `send` / `__send__`) must NOT constant-fold unless the
        # method-name argument is itself a value-pinned literal `Constant[Symbol]`. With a runtime-variable
        # method name the dispatched method is not statically determined, so the call degrades to the RBS
        # result (`untyped`) — exactly as it does without the guard, but explicit so a later shape-carrier
        # preservation tier (ADR-76 WD2) cannot surface an over-fold as a spurious
        # `flow.always-truthy-condition`.
        REFLECTIVE_SEND_METHODS = %i[public_send send __send__].to_set.freeze

        # The self-returners, the `Type::Constant` counterpart of `ShapeDispatch`'s `:shape_self` handlers
        # (ADR-76 WD2 / ADR-78 WD3). Each returns the receiver at run time, so the value-pinned carrier
        # survives the call.
        CONSTANT_SELF_RETURNERS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:constant_self_returners))

        def try_dispatch(context)
          receiver = context.receiver
          method_name = context.method_name
          args = context.args

          # Issue #539 — every fold in this tier executes the BLOCKLESS form of the method against the
          # constant value. A call site that passes a block (literal or `&arg`) has different semantics —
          # `SET.any? { |n| lookup(n) }` folded to the blockless `Set#any?`'s `true` on any non-empty set,
          # a wrong type the flow rules then amplified (`flow.always-truthy-condition` on our own lib).
          # The catalog's `block_dependent` classification covers the C body's own iterator, not the call
          # site's block, so the guard belongs here. Internal per-element dispatches hand a non-CallNode
          # (e.g. the `&:sym` BlockArgumentNode) as `call_node` — those carry no call-site block.
          call_node = context.call_node
          return nil if call_node.is_a?(Prism::CallNode) && call_node.block

          if REFLECTIVE_SEND_METHODS.include?(method_name)
            first_arg = args.first
            return nil unless first_arg.is_a?(Type::Constant) && first_arg.value.is_a?(Symbol)
          end
          ahead = try_fold_ahead_of_numeric_path(receiver, method_name, args)
          return ahead if ahead

          receiver_set = numeric_set_of(receiver)
          return nil unless receiver_set

          arg_sets = args.map { |a| numeric_set_of(a) }
          return nil if arg_sets.any?(&:nil?)

          dispatch_by_arity(receiver_set, method_name, arg_sets)
        end

        # The folds that must answer before `numeric_set_of` gets a say, because the receiver or an
        # argument is a carrier it declines:
        #
        # - the self-returners, whose receiver may be any `Constant`;
        # - v0.0.7's `String#%` against a `Tuple` / `HashShape` argument, neither a scalar-Constant
        #   carrier, which runs Ruby's own format-string engine;
        # - #861's `clamp` on a plain `Integer` / `Float` receiver, a `Nominal` that `numeric_set_of`
        #   declines outright.
        def try_fold_ahead_of_numeric_path(receiver, method_name, args)
          try_fold_self_return(receiver, method_name, args) ||
            try_fold_string_format(receiver, method_name, args) ||
            try_fold_unbounded_clamp(receiver, method_name, args)
        end

        # `freeze` / `itself` / `dup` / `clone` on a value-pinned receiver return the receiver carrier.
        #
        # This sits AHEAD of the catalogue path and deliberately bypasses its purity gate, because the gate
        # asks a question that does not apply. `String#freeze` is classified `purity: mutates_self`
        # (`data/builtins/ruby_core/string.yml`) — correctly, since the C body sets `FL_FREEZE` — and the
        # gate then holds it back from the pure-invoke path. But nothing here is invoked: the receiver type
        # is returned unchanged, and freezing mutates an object's flags, not its value. `Type::Constant`
        # pins a value, not an identity, so the mutation it performs is invisible to the carrier.
        #
        # The gap this closes is `FOO = "bar".freeze`, the standard way to write a String constant in
        # Ruby, which lost its value while `%w[a b].freeze` (a Tuple, via `:shape_self`) and `"bar".-@`
        # (classified `purity: leaf`) both kept theirs. Integer / Float / Symbol had the same hole for a
        # different reason — no `Object`/`Kernel` catalogue owns their self-returners at all.
        #
        # `dup` / `clone` return a NEW object at run time, so the carrier is right about the value and
        # silent about the identity — the same trade `shape_self` already makes, and the same one the
        # existing `"x".dup` fold (which reaches the invoke path, `dup` being `leaf`) already makes.
        # A `clone(freeze: false)` carries an argument and declines here.
        def try_fold_self_return(receiver, method_name, args)
          return nil unless args.empty?
          return nil unless CONSTANT_SELF_RETURNERS.include?(method_name)
          return nil unless receiver.is_a?(Type::Constant)

          receiver
        end

        # `Constant<String> % …` — runs the actual `String#%` operation when both sides are statically
        # known. The argument may be:
        # - A `Type::Constant` whose value is a scalar (Integer / Float / String / Symbol). Already handled
        #   by the numeric path; this method declines so the standard binary path picks it up.
        # - A `Type::Tuple` whose elements are all `Constant`. Materialises the elements as a Ruby Array
        #   and runs the format.
        # - A `Type::HashShape` with no optional keys whose values are all `Constant`. Materialises a Ruby
        #   Hash and runs the format. Symbol keys are kept as Symbols (matching Ruby's `%{key}` resolution).
        # Anything else declines so the RBS tier widens.
        def try_fold_string_format(receiver, method_name, args)
          return nil unless method_name == :%
          return nil unless args.size == 1
          return nil unless receiver.is_a?(Type::Constant) && receiver.value.is_a?(String)

          arg = args.first
          ruby_arg = format_argument_value(arg)
          return nil if ruby_arg.nil?
          return nil if format_blow_up?(receiver.value, ruby_arg)

          result = receiver.value % ruby_arg
          return nil unless foldable_constant_value?(result)

          Type::Combinator.constant_of(result)
        rescue StandardError
          nil
        end

        def format_argument_value(arg)
          case arg
          when Type::Tuple
            return nil unless arg.elements.all?(Type::Constant)

            arg.elements.map(&:value)
          when Type::HashShape
            hash_shape_format_value(arg)
          end
        end

        def hash_shape_format_value(shape)
          return nil unless shape.closed?
          return nil unless shape.optional_keys.empty?
          return nil unless shape.pairs.values.all?(Type::Constant)

          shape.pairs.transform_values(&:value)
        end

        def dispatch_by_arity(receiver_set, method_name, arg_sets)
          case arg_sets.size
          when 0 then try_fold_unary(receiver_set, method_name)
          when 1 then try_fold_binary(receiver_set, method_name, arg_sets.first)
          when 2 then try_fold_ternary(receiver_set, method_name, arg_sets)
          end
        end

        # Normalises an input type into one of:
        # - `Array<Object>` for a `Constant` (1-element) or `Union[Constant…]` (n-element) — concrete values
        #   to enumerate.
        # - `Type::IntegerRange` / `Type::FloatRange` — bounded interval.
        # - `nil` — the input shape is not foldable.
        def numeric_set_of(type)
          case type
          when Type::Constant then [type.value]
          when Type::Union
            return type.members.map(&:value) if type.members.all?(Type::Constant)

            # A union that mixes `Constant<Integer>` and `IntegerRange` members (e.g. an accumulator's
            # running fixpoint assumption `1 | Integer[1..6]`) folds as the bounding interval. The
            # range-arithmetic path (`try_fold_binary_range`) then keeps the result an `IntegerRange`
            # instead of bailing to Dynamic.
            union_integer_bounds(type)
          # ADR-109 — a bounded Float folds through its own arms (`try_fold_unary_float_range`,
          # `try_fold_ternary_float_range`, `try_fold_clamp_range`); every other arm declines it.
          when Type::IntegerRange, Type::FloatRange then type
          end
        end

        # Returns the bounding `IntegerRange` over a union whose members are each an Integer `Constant` or
        # an `IntegerRange`; `nil` otherwise (a Float constant or any non-numeric member declines, so
        # precision is never silently lost).
        def union_integer_bounds(union)
          lowers = []
          uppers = []
          union.members.each do |member|
            case member
            when Type::Constant
              return nil unless member.value.is_a?(Integer)

              lowers << member.value
              uppers << member.value
            when Type::IntegerRange
              lowers << member.lower
              uppers << member.upper
            else
              return nil
            end
          end
          # `IntegerRange#lower`/`#upper` surface an unbounded edge as `±Float::INFINITY`; `integer_range`
          # wants the `±∞` *sentinel*, so map the extremum back.
          Type::Combinator.integer_range(infinity_to_sentinel(lowers.min),
                                         infinity_to_sentinel(uppers.max))
        end

        def infinity_to_sentinel(bound)
          case bound
          when -Float::INFINITY then Type::IntegerRange::NEG_INFINITY
          when Float::INFINITY then Type::IntegerRange::POS_INFINITY
          else bound
          end
        end

        def try_fold_unary(set, method_name)
          case set
          when Array              then try_fold_unary_set(set, method_name)
          when Type::IntegerRange then try_fold_unary_range(set, method_name)
          when Type::FloatRange   then try_fold_unary_float_range(set, method_name)
          end
        end

        def try_fold_binary(left, method_name, right)
          return try_fold_divmod(left, right) if method_name == :divmod
          return try_fold_clamp_range(left, right) if method_name == :clamp && bounded_range?(left)
          # ADR-109 — no Float-range arithmetic yet; a bounded Float on either side declines here.
          return nil if left.is_a?(Type::FloatRange) || right.is_a?(Type::FloatRange)

          if left.is_a?(Type::IntegerRange) || right.is_a?(Type::IntegerRange)
            try_fold_binary_range(left, method_name, right)
          else
            try_fold_binary_set(left, method_name, right)
          end
        end

        def bounded_range?(type)
          type.is_a?(Type::IntegerRange) || type.is_a?(Type::FloatRange)
        end

        # #834 — `clamp(range)` on a bounded receiver, the one-argument twin of `range_clamp` /
        # `float_range_clamp`. An exclusive end raises at run time (`cannot clamp with an exclusive
        # range`), so it declines rather than folding a call that does not return; a missing end keeps
        # the receiver's own bound on that side. The bracket's endpoints must be literals of the
        # receiver's class.
        def try_fold_clamp_range(receiver, right)
          bracket = clamp_bracket(right)
          return nil if bracket.nil?

          lower, upper = bracket
          case receiver
          when Type::IntegerRange
            return nil unless clamp_endpoints_are?(Integer, lower, upper)

            range_clamp(receiver, lower || receiver.lower, upper || receiver.upper)
          when Type::FloatRange
            return nil unless clamp_endpoints_are?(Numeric, lower, upper)

            float_range_clamp(receiver, lower, upper)
          end
        end

        # `[lower, upper]` of a single literal, closed, non-reversed `Range` argument (either side may be
        # `nil` for an open range); `nil` for any other shape.
        def clamp_bracket(right)
          return nil unless right.is_a?(Array) && right.size == 1 && right.first.is_a?(Range)

          bracket = right.first
          return nil if bracket.exclude_end? && !bracket.end.nil?

          lower = bracket.begin
          upper = bracket.end
          return nil if lower && upper && lower > upper

          [lower, upper]
        end

        def clamp_endpoints_are?(klass, lower, upper)
          (lower.nil? || lower.is_a?(klass)) && (upper.nil? || upper.is_a?(klass))
        end

        # #861 — `clamp` on a receiver that carries no bracket of its own. `Comparable#clamp` returns a
        # value inside the bracket whatever the receiver's bounds are, so a plain `Integer` / `Float`
        # receiver takes the bracket entire: `i.clamp(1..9)` and `i.clamp(1, 9)` are `Integer[1..9]`
        # where the RBS tier's `self | A` could only say `Integer` (resp. `1 | 9 | Integer`).
        #
        # Endpoints must be literals of the receiver's own class. A mixed bracket is `Comparable`'s
        # business rather than the fold's: `1.clamp(0.5, 2.5)` returns the receiver OR a bound, so the
        # run-time class is a union across `Integer` and `Float`, and it declines here.
        #
        # `Float` covers `NaN` while a `FloatRange` never does — sound in this direction, because
        # `clamp` on a NaN receiver raises (`comparison of Float with Float failed`) and the call that
        # returns is always inside the bracket.
        #
        # The two run-time raisers `clamp_bracket` already declines — an exclusive end (`cannot clamp
        # with an exclusive range`) and a reversed bracket — keep declining here.
        def try_fold_unbounded_clamp(receiver, method_name, args)
          return nil unless method_name == :clamp

          klass = unbounded_clamp_receiver_class(receiver)
          return nil unless klass

          case args.size
          when 1 then fold_unbounded_clamp_range(klass, args.first)
          when 2 then fold_unbounded_clamp_pair(klass, args)
          end
        end

        # `Integer` / `Float` for a bare nominal receiver of that class; `nil` for everything else,
        # the bounded carriers included — those keep their own intersecting folds.
        def unbounded_clamp_receiver_class(receiver)
          return nil unless receiver.is_a?(Type::Nominal) && receiver.type_args.empty?

          case receiver.class_name
          when "Integer" then Integer
          when "Float" then Float
          end
        end

        def fold_unbounded_clamp_range(klass, arg)
          bracket = clamp_bracket(numeric_set_of(arg))
          return nil if bracket.nil?

          lower, upper = bracket
          return nil unless clamp_endpoints_are?(klass, lower, upper)
          return nil if clamp_bound_nan?(lower) || clamp_bound_nan?(upper)

          unbounded_clamp_result(klass, lower, upper)
        end

        def fold_unbounded_clamp_pair(klass, args)
          values = args.map { |arg| single_clamp_bound(klass, numeric_set_of(arg)) }
          lower, upper = values
          return nil if lower.nil? || upper.nil?
          return nil if lower > upper

          unbounded_clamp_result(klass, lower, upper)
        end

        # The two-argument form takes no `nil` bound: `clamp(nil, 9)` is `Comparable`'s own
        # one-sided form, which the catalogue does not route here.
        def single_clamp_bound(klass, values)
          return nil unless values.is_a?(Array) && values.size == 1

          value = values.first
          return nil unless value.is_a?(klass)

          clamp_bound_nan?(value) ? nil : value
        end

        # A NaN bound orders against nothing, so `clamp` raises for it — no bracket to fold to.
        def clamp_bound_nan?(bound)
          bound.is_a?(Float) && bound.nan?
        end

        def unbounded_clamp_result(klass, lower, upper)
          if klass == Integer
            build_integer_range(lower || -Float::INFINITY, upper || Float::INFINITY)
          else
            Type::Combinator.float_range(lower || -Float::INFINITY, upper || Float::INFINITY)
          end
        end

        # `Integer#divmod` and `Float#divmod` return a 2-element array `[quotient, remainder]`. We project
        # that into `Tuple[Constant[q], Constant[r]]` so downstream rules see the precise element types.
        # Union/range receivers are widened per-position: each tuple slot carries the union of quotients
        # (resp. remainders) over every safe input pair. Range inputs are not yet folded — they bail to nil.
        def try_fold_divmod(left, right)
          pairs = collect_divmod_pairs(left, right)
          return nil unless pairs && !pairs.empty?

          q_type = build_constant_type(pairs.map(&:first))
          r_type = build_constant_type(pairs.map(&:last))
          return nil unless q_type && r_type

          Type::Combinator.tuple_of(q_type, r_type)
        end

        def collect_divmod_pairs(left, right)
          return nil unless left.is_a?(Array) && right.is_a?(Array)
          return nil if left.size * right.size > UNION_FOLD_INPUT_LIMIT

          left.flat_map do |lv|
            right.flat_map { |rv| invoke_divmod(lv, rv) || [] }
          end
        end

        # Returns `[[quotient, remainder]]` (single-element array wrapping the tuple) on success; `nil` to
        # signal "skip this pair". The wrapping mirrors `invoke_binary` so we can use `flat_map` and not
        # lose legitimate 0/false elements.
        def invoke_divmod(receiver_value, arg_value)
          return nil unless receiver_value.is_a?(Numeric) && arg_value.is_a?(Numeric)

          result = receiver_value.divmod(arg_value)
          divmod_result_to_pair(result)
        rescue StandardError
          nil
        end

        def divmod_result_to_pair(result)
          return nil unless result.is_a?(Array) && result.size == 2
          return nil unless result.all? { |v| foldable_constant_value?(v) }

          [result]
        end

        def try_fold_unary_set(receiver_values, method_name)
          special = try_fold_unary_special(receiver_values, method_name)
          return special if special

          # Type-level allow check on every receiver. If one member's type does not have the method in its
          # allow list (e.g. `Union[String, nil].nil?` — `:nil?` is not in `STRING_UNARY`), bail the fold so
          # the RBS tier answers. Silently dropping the unsafe member would lie about the remaining
          # receivers' behaviour.
          return nil unless receiver_values.all? { |rv| unary_method_allowed?(rv, method_name) }

          results = receiver_values.flat_map do |rv|
            invoke_unary(rv, method_name) || []
          end
          build_constant_type(results, source: receiver_values)
        end

        # The carrier-specific unary lifts — Range-to-Tuple, the Array-returning String / Pathname / Regexp
        # / Set / Integer / Numeric folds — that produce a precise structural type before the generic
        # scalar `invoke_unary` path. The first match wins; nil means none applied and the caller falls
        # through to the scalar allow-list path.
        def try_fold_unary_special(receiver_values, method_name)
          try_fold_range_constant_unary(receiver_values, method_name) ||
            try_fold_string_array_unary(receiver_values, method_name) ||
            try_fold_pathname_unary(receiver_values, method_name) ||
            try_fold_pathname_array_unary(receiver_values, method_name) ||
            try_fold_regexp_array_unary(receiver_values, method_name) ||
            try_fold_set_array_unary(receiver_values, method_name) ||
            try_fold_integer_array_unary(receiver_values, method_name) ||
            try_fold_numeric_array_unary(receiver_values, method_name)
        end
        # v0.0.7 — `Constant<Range>#to_a` and the no-arg `first` / `last` / `min` / `max` short-circuit
        # through a Range-specific arm that catalog dispatch cannot reach:
        # - `to_a` returns an Array (not foldable through `foldable_constant_value?`) — lift to
        #   `Tuple[Constant…]` when the cardinality fits within `RANGE_TO_A_LIMIT`.
        # - `first` / `last` / `min` / `max` are catalog-classified `:block_dependent` because of the
        #   optional-block forms, but the no-arg form is pure for finite integer ranges.
        #
        # Only fires on a single-receiver Range with finite integer endpoints; mixed unions fall through so
        # the existing union-of-Constants path keeps the rest of the arms.
        RANGE_FOLD_METHODS = Set[:to_a, :first, :last, :min, :max, :count, :size, :length, :entries, :minmax,
                                 :sum].freeze
        # 1-arg head/tail projections on a `Constant<Range>`. `first(n)` / `take(n)` return the first `n`
        # elements, `last(n)` the final `n`, and `min(n)` / `max(n)` the n smallest / largest (for an
        # ascending integer range `min(n) == first(n)` and `max(n) == last(n).reverse`) — each lifts to a
        # per-position `Tuple[Constant[Integer]…]`. The no-arg `first` / `last` / `min` / `max` stay on the
        # unary path (single Integer endpoint).
        RANGE_FOLD_BINARY_METHODS = Set[:first, :last, :take, :min, :max].freeze
        RANGE_TO_A_LIMIT = 16
        private_constant :RANGE_FOLD_METHODS, :RANGE_FOLD_BINARY_METHODS, :RANGE_TO_A_LIMIT

        def try_fold_range_constant_unary(receiver_values, method_name)
          return nil unless RANGE_FOLD_METHODS.include?(method_name)
          return nil unless receiver_values.size == 1

          range = receiver_values.first
          return nil unless range.is_a?(Range)
          return nil unless range.begin.is_a?(Integer) && range.end.is_a?(Integer)

          range_constant_unary(range, method_name)
        end

        def range_constant_unary(range, method_name)
          case method_name
          when :to_a, :entries then range_to_a_tuple(range)
          # #2115 — `Range#min` / `#max` / `#minmax` / `#size` are O(1) on Integer endpoints in CRuby, so
          # none of these materialises the range. The no-arg `first` / `last` read the endpoints, not the
          # elements: `first` is `begin` and `last` is `end` whether the range is empty, reversed or
          # exclusive (`(5..1).first` is 5, `(1...10).last` is 10). Only `min` / `max` depend on emptiness
          # and exclusivity (`(5..1).min` is nil, `(1...10).max` is 9).
          when :first then Type::Combinator.constant_of(range.begin)
          when :last then Type::Combinator.constant_of(range.end)
          when :min then Type::Combinator.constant_of(range.min)
          when :max then Type::Combinator.constant_of(range.max)
          when :count, :size, :length then Type::Combinator.constant_of(range.size)
          when :minmax then Type::Combinator.tuple_of(*range.minmax.map { |v| Type::Combinator.constant_of(v) })
          # `range.sum` is closed-form (Gauss) for an integer range, so a huge range still costs O(1) and
          # yields a single Integer — no materialisation; only `INTEGER_FOLD_BIT_LIMIT` applies. Endless
          # ranges are already excluded by the Integer-endpoint guard in the caller.
          when :sum then range_sum_constant(range)
          end
        end

        # The Gauss sum of a range of large endpoints can still pass `INTEGER_FOLD_BIT_LIMIT`; it is then
        # an `Integer` (both endpoints are).
        def range_sum_constant(range)
          sum = range.sum
          return Type::Combinator.nominal_of("Integer") if oversized_number?(sum)

          Type::Combinator.constant_of(sum)
        end

        def range_to_a_tuple(range)
          # `Range#size` is O(1) on Integer endpoints: check the cardinality before materialising.
          return nil if range.size > RANGE_TO_A_LIMIT

          values = range.to_a
          return Type::Combinator.tuple_of if values.empty?

          Type::Combinator.tuple_of(*values.map { |v| Type::Combinator.constant_of(v) })
        end

        # `(1..10).first(3)` / `.take(3)` / `.last(3)` — the 1-arg head / tail forms. `first`/`last` already
        # fold no-arg through the unary path; this is the n-arg sibling, mirroring the Tuple carrier's
        # `first(n)`/`take(n)` handlers. Lifts to `Tuple[Constant…]`.
        def try_fold_range_constant_binary(receiver_values, method_name, arg_values)
          return nil unless RANGE_FOLD_BINARY_METHODS.include?(method_name)
          return nil unless receiver_values.size == 1 && arg_values.size == 1

          range = receiver_values.first
          return nil unless range.is_a?(Range)
          return nil unless range.begin.is_a?(Integer) && range.end.is_a?(Integer)

          range_take_tuple(range, method_name, arg_values.first)
        rescue StandardError
          nil
        end

        def range_take_tuple(range, method_name, count)
          return nil unless count.is_a?(Integer) && !count.negative?
          # `first(n)`/`last(n)`/`take(n)`/`min(n)`/`max(n)` materialise at most `min(n, size)` elements; cap
          # that count so a huge `n` (or range) never blows up the Constant. `Range#size` and the head/tail
          # projections are O(n) for integer endpoints (no full materialisation).
          return nil if [count, range.size].min > RANGE_TO_A_LIMIT

          values = range_head_tail(range, method_name, count)
          return Type::Combinator.tuple_of if values.empty?

          Type::Combinator.tuple_of(*values.map { |v| Type::Combinator.constant_of(v) })
        end

        # The n elements a head/tail projection selects, in Ruby's order. For an ascending integer range
        # `min(n)` is the leading `n` (`first(n)`) and `max(n)` the trailing `n` reversed (descending), so
        # neither needs the full sort `Array#min`/`#max` would do.
        def range_head_tail(range, method_name, count)
          case method_name
          when :last then range.last(count)
          when :max  then range.last(count).reverse
          else            range.first(count) # :first, :take, :min
          end
        end

        def try_fold_binary_set(receiver_values, method_name, arg_values)
          range_lift = try_fold_range_constant_binary(receiver_values, method_name, arg_values)
          return range_lift if range_lift

          string_lift = try_fold_string_array_binary(receiver_values, method_name, arg_values)
          return string_lift if string_lift

          integer_lift = try_fold_integer_array_binary(receiver_values, method_name, arg_values)
          return integer_lift if integer_lift

          pathname_lift = try_fold_pathname_binary(receiver_values, method_name, arg_values)
          return pathname_lift if pathname_lift

          return nil if receiver_values.size * arg_values.size > UNION_FOLD_INPUT_LIMIT
          return nil unless receiver_values.all? { |rv| binary_method_allowed?(rv, method_name) }

          results = receiver_values.flat_map do |rv|
            arg_values.flat_map { |av| invoke_binary(rv, method_name, av) || [] }
          end
          build_constant_type(results, source: receiver_values + arg_values)
        end
        # v0.0.7 — `Constant<String>#chars` / `bytes` / `codepoints` / `grapheme_clusters` / `lines` /
        # `split` (no-arg) return a Ruby Array of foldable scalars; `foldable_constant_value?` rejects
        # Array results, so the standard unary path declines. Lift the Array to a per-position
        # `Tuple[Constant…]` directly, capped at `STRING_ARRAY_LIFT_LIMIT` to keep the result bounded for
        # long strings. (`codepoints` yields per-character Integer codepoints, the sibling of the
        # byte-valued `bytes`; `grapheme_clusters` is the extended-grapheme sibling of `chars`.)
        # `shellsplit` is the String-receiver twin of the already-folded `Shellwords.split` — lifts the
        # token Array to a Tuple. Raises `ArgumentError` on unmatched quotes, which
        # `try_fold_string_array_unary` rescues to nil (RBS tier widens). `shellwords` is loaded
        # process-wide via `shellwords_folding`.
        STRING_ARRAY_UNARY_METHODS = Set[:chars, :bytes, :codepoints, :grapheme_clusters,
                                         :lines, :split, :shellsplit].freeze
        # `partition` / `rpartition` always return a fixed 3-element `[head, separator, tail]` Array whose
        # members are substrings of the receiver (bounded by the input), so they lift to a precise 3-slot
        # `Tuple[Constant…]`.
        STRING_ARRAY_BINARY_METHODS = Set[:split, :scan, :partition, :rpartition].freeze
        STRING_ARRAY_LIFT_LIMIT = 32
        private_constant :STRING_ARRAY_UNARY_METHODS,
                         :STRING_ARRAY_BINARY_METHODS,
                         :STRING_ARRAY_LIFT_LIMIT

        # `Constant<Regexp>#names` returns an Array of capture-group name strings. Lifted to a Tuple so
        # downstream narrowing can project per-element types. The catalog classifies the C body as `:leaf`
        # so it is safe to evaluate at fold time; no `$~` side effect.
        REGEXP_ARRAY_UNARY_METHODS = Set[:names].freeze
        private_constant :REGEXP_ARRAY_UNARY_METHODS

        # `Constant<Set>#to_a` returns an Array of the set's elements. Ruby 3.2+ Set is C-implemented with a
        # Hash as its backing store, so element ordering is deterministic (insertion order). The catalog
        # marks `to_a` as `:dispatch` (it calls through to the internal hash), so this dedicated handler
        # bypasses the catalog gate.
        SET_ARRAY_UNARY_METHODS = Set[:to_a, :entries].freeze
        private_constant :SET_ARRAY_UNARY_METHODS

        # `Constant<Integer>#digits` returns the base-10 (or base-n with an argument — only the no-arg form
        # is folded here) place values as a little-endian Array of Integers. Lifted to a Tuple so downstream
        # rules see the precise per-position type. `digits` raises `Math::DomainError` on a negative
        # receiver, so the negative case bails to the RBS tier.
        INTEGER_ARRAY_UNARY_METHODS = Set[:digits].freeze
        private_constant :INTEGER_ARRAY_UNARY_METHODS

        # 1-arg Integer methods that return an Array of foldable Integers: `digits(base)` (base-n place
        # values; raises on a negative receiver or base < 2 → declines) and `gcdlcm(other)` (the fixed
        # `[gcd, lcm]` pair). Both are pure arithmetic; the result lifts to a `Tuple[Constant[Integer]…]`.
        INTEGER_ARRAY_BINARY_METHODS = Set[:digits, :gcdlcm].freeze
        private_constant :INTEGER_ARRAY_BINARY_METHODS

        # v0.0.7 — `Constant<Pathname>` delegates to a curated set of pure path-manipulation methods.
        # Pathname is immutable in Ruby (per its docstring) and the catalog classifies most methods
        # `:dispatch` because the C body delegates to File / Dir / FileTest. The methods listed here are
        # filesystem-independent — they read only `@path` — so invoking them at fold time produces a
        # deterministic result regardless of the host filesystem state.
        #
        # Filesystem-touching methods (`exist?`, `file?`, `read`, `stat`, …) are intentionally NOT folded:
        # their answer depends on the analysis machine's filesystem, which is neither stable nor relevant to
        # the analyzed program.
        PATHNAME_PURE_UNARY = Set[
          :to_s, :to_path, :to_str,
          :basename, :dirname, :extname, :cleanpath,
          :parent, :sub_ext, :root?, :absolute?, :relative?,
          :hash, :inspect
        ].freeze
        PATHNAME_PURE_BINARY = Set[
          :+, :join, :sub_ext, :<=>, :==, :eql?, :===,
          :relative_path_from,
          # `/` is the exact alias of `+` (`def /(other) = self + other`), the idiomatic path-join operator
          # (`dir / "file"`). `basename`'s 1-arg suffix-stripping form (`path.basename(".rb")` → the stem)
          # is the binary sibling of the already-folded no-arg `basename` — both are pure `@path` string
          # manipulation, no filesystem read.
          :/, :basename
        ].freeze
        private_constant :PATHNAME_PURE_UNARY, :PATHNAME_PURE_BINARY

        # `Constant<Pathname>#split` returns the fixed 2-element `[dirname, basename]` pair (both Pathname),
        # the path-string split of `File.split`. Lifted to `Tuple[Constant[Pathname], Constant[Pathname]]`.
        # Filesystem-independent — reads only `@path` — so it is deterministic at fold time, the
        # Array-returning sibling of the scalar `basename` / `dirname` folds (which
        # `try_fold_pathname_unary` already covers).
        PATHNAME_ARRAY_UNARY_METHODS = Set[:split].freeze
        private_constant :PATHNAME_ARRAY_UNARY_METHODS

        def try_fold_pathname_unary(receiver_values, method_name)
          return nil unless PATHNAME_PURE_UNARY.include?(method_name)
          return nil unless receiver_values.size == 1

          receiver = receiver_values.first
          return nil unless receiver.is_a?(Pathname)

          result = receiver.public_send(method_name)
          return nil unless foldable_constant_value?(result)

          Type::Combinator.constant_of(result)
        rescue StandardError
          nil
        end

        def try_fold_pathname_binary(receiver_values, method_name, arg_values)
          return nil unless PATHNAME_PURE_BINARY.include?(method_name)
          return nil unless receiver_values.size == 1 && arg_values.size == 1

          receiver = receiver_values.first
          arg = arg_values.first
          return nil unless receiver.is_a?(Pathname)
          return nil unless arg.is_a?(Pathname) || arg.is_a?(String)

          result = receiver.public_send(method_name, arg)
          return nil unless foldable_constant_value?(result)

          Type::Combinator.constant_of(result)
        rescue StandardError
          nil
        end

        # `Constant<Pathname>#split` — lift the `[dirname, basename]` Pathname pair to a
        # Tuple[Constant[Pathname], Constant[Pathname]]. Pure path-string manipulation (no filesystem
        # read); both elements are Pathname, a foldable Constant class.
        def try_fold_pathname_array_unary(receiver_values, method_name)
          return nil unless PATHNAME_ARRAY_UNARY_METHODS.include?(method_name)
          return nil unless receiver_values.size == 1

          receiver = receiver_values.first
          return nil unless receiver.is_a?(Pathname)

          lift_array_result(receiver.split)
        rescue StandardError
          nil
        end

        def try_fold_string_array_unary(receiver_values, method_name)
          return nil unless STRING_ARRAY_UNARY_METHODS.include?(method_name)
          return nil unless receiver_values.size == 1

          receiver = receiver_values.first
          return nil unless receiver.is_a?(String)

          lift_array_result(receiver.public_send(method_name))
        rescue StandardError
          nil
        end

        # `Constant<Regexp>#names` — lift the Array[String] of named-capture group names to a
        # Tuple[Constant[String]…]. Safe to evaluate at fold time: the C body reads only the regexp's
        # internal names table, writes no global state, and always returns an Array of frozen Strings.
        def try_fold_regexp_array_unary(receiver_values, method_name)
          return nil unless REGEXP_ARRAY_UNARY_METHODS.include?(method_name)
          return nil unless receiver_values.size == 1

          receiver = receiver_values.first
          return nil unless receiver.is_a?(Regexp)

          lift_array_result(receiver.public_send(method_name))
        rescue StandardError
          nil
        end

        # `Constant<Set>#to_a` / `#entries` — lift the Array of set elements to a Tuple[Constant[…]…] when
        # every element is a foldable scalar. Ruby 3.2+ Set is C-implemented; element order is
        # deterministic (insertion order), so the result is stable across invocations.
        def try_fold_set_array_unary(receiver_values, method_name)
          return nil unless SET_ARRAY_UNARY_METHODS.include?(method_name)
          return nil unless receiver_values.size == 1

          receiver = receiver_values.first
          return nil unless receiver.is_a?(::Set)

          lift_array_result(receiver.to_a)
        rescue StandardError
          nil
        end

        # `Constant<Integer>#digits` — lift the Array of base-10 place values to a
        # Tuple[Constant[Integer]…]. Safe to evaluate at fold time: the C body is pure arithmetic. Negative
        # receivers raise `Math::DomainError`; the fold declines so the RBS tier answers with
        # `Array[Integer]`.
        def try_fold_integer_array_unary(receiver_values, method_name)
          return nil unless INTEGER_ARRAY_UNARY_METHODS.include?(method_name)
          return nil unless receiver_values.size == 1

          receiver = receiver_values.first
          return nil unless receiver.is_a?(Integer)
          return nil if receiver.negative?

          lift_array_result(receiver.digits)
        rescue StandardError
          nil
        end

        # `Constant<Integer>#digits(base)` / `#gcdlcm(other)` — the 1-arg Array-returning Integer methods.
        # `digits(base)` declines on a negative receiver (the unary path's guard); other domain errors
        # (base < 2) raise and are rescued. `gcdlcm` is total over Integer args.
        def try_fold_integer_array_binary(receiver_values, method_name, arg_values)
          return nil unless INTEGER_ARRAY_BINARY_METHODS.include?(method_name)
          return nil unless receiver_values.size == 1 && arg_values.size == 1

          receiver = receiver_values.first
          arg = arg_values.first
          return nil unless receiver.is_a?(Integer) && arg.is_a?(Integer)
          return nil if method_name == :digits && receiver.negative?

          lift_array_result(receiver.public_send(method_name, arg))
        rescue StandardError
          nil
        end

        # `Constant<Complex>#rect` / `#rectangular` — lifts `[real, imaginary]` to
        # `Tuple[Constant[re], Constant[im]]`. Both components are always numeric (Integer or Float for
        # literal complexes), so they satisfy `foldable_constant_value?`.
        #
        # `Constant<Complex>#polar` — lifts `[abs, arg]` to `Tuple[Constant[Float], Constant[Float]]`.
        # Evaluated at fold time via `Complex#polar` (which calls `Math.hypot` and `Math.atan2`).
        # Deterministic: reads only the receiver's real and imaginary parts.
        #
        # Rational receivers also support `rect` / `rectangular` / `polar`: `Rational(r,1).rect` →
        # `[r, 0]`, `Rational(r,1).polar` → `[abs, arg]`.
        NUMERIC_ARRAY_UNARY_METHODS = Set[:rect, :rectangular, :polar].freeze
        private_constant :NUMERIC_ARRAY_UNARY_METHODS

        def try_fold_numeric_array_unary(receiver_values, method_name)
          return nil unless NUMERIC_ARRAY_UNARY_METHODS.include?(method_name)
          return nil unless receiver_values.size == 1

          receiver = receiver_values.first
          return nil unless receiver.is_a?(Complex) || receiver.is_a?(Rational)

          lift_array_result(receiver.public_send(method_name))
        rescue StandardError
          nil
        end

        # `Constant<String>#split(arg)` / `#scan(arg)` — lift the Array result to a Tuple when both sides
        # are statically known and the cardinality fits.
        def try_fold_string_array_binary(receiver_values, method_name, arg_values)
          return nil unless STRING_ARRAY_BINARY_METHODS.include?(method_name)
          return nil unless receiver_values.size == 1 && arg_values.size == 1

          receiver = receiver_values.first
          arg = arg_values.first
          return nil unless receiver.is_a?(String)
          return nil unless arg.is_a?(String) || arg.is_a?(Regexp)

          lift_array_result(receiver.public_send(method_name, arg))
        rescue StandardError
          nil
        end

        def lift_array_result(result)
          return nil unless result.is_a?(Array)
          return nil if result.size > STRING_ARRAY_LIFT_LIMIT
          return nil unless result.all? { |v| foldable_constant_value?(v) }

          Type::Combinator.tuple_of(*result.map { |v| Type::Combinator.constant_of(v) })
        end

        # 2-arg fold dispatch. Used by `Comparable#between?(min, max)`, `Comparable#clamp(min, max)`, and
        # `Integer#pow(exp, mod)` — methods the catalog classifies `:leaf` but that the prior 0/1-arg switch
        # could not reach.
        #
        # v0.0.6 — IntegerRange-shaped receivers participate in `Comparable#between?` and
        # `Comparable#clamp` folds. `Integer[a..b].between?(min, max)` decides three-valued via the receiver's
        # bounds against scalar args; `Integer[a..b].clamp` narrows the receiver's bounds against the bracket.
        # Other ternary methods over IntegerRange operands still decline.
        def try_fold_ternary(receiver_set, method_name, arg_sets)
          return try_fold_ternary_range(receiver_set, method_name, arg_sets) if receiver_set.is_a?(Type::IntegerRange)
          if receiver_set.is_a?(Type::FloatRange)
            return try_fold_ternary_float_range(receiver_set, method_name, arg_sets)
          end
          return nil if arg_sets.any? { |s| bounded_range?(s) }

          try_fold_ternary_set(receiver_set, method_name, arg_sets)
        end

        # ADR-109 — receiver `FloatRange` + two scalar numeric args: `between?` decides three-valued
        # over the bracket, `clamp` narrows to the bracket (NaN never inhabits the receiver, so the
        # comparison that would raise on NaN cannot).
        def try_fold_ternary_float_range(range, method_name, arg_sets)
          return nil unless arg_sets.all?(Array)

          min_arg = single_real_arg(arg_sets[0])
          max_arg = single_real_arg(arg_sets[1])
          return nil if min_arg.nil? || max_arg.nil?
          return nil if min_arg > max_arg

          case method_name
          when :between? then float_range_between(range, min_arg, max_arg)
          when :clamp then float_range_clamp(range, min_arg, max_arg)
          end
        end

        def single_real_arg(values)
          return nil unless values.is_a?(Array) && values.size == 1

          v = values.first
          return nil unless v.is_a?(Integer) || (v.is_a?(Float) && !v.nan?)

          v
        end

        def float_range_between(range, min_arg, max_arg)
          return Type::Combinator.constant_of(false) if range.canonical_max < min_arg || range.min > max_arg
          return Type::Combinator.constant_of(true) if range.min >= min_arg && range.canonical_max <= max_arg

          bool_union
        end

        # `Float[a..b].clamp(lo, hi)` (either bound may be `nil` for the one-argument `clamp(lo..)` /
        # `clamp(..hi)` forms). Keeps the receiver's own end, exclusivity included, where it is the
        # tighter one. When the bracket lies wholly outside the receiver every value snaps to one bound
        # and the result is a point Rigor would have to invent, so it declines like the Integer twin.
        def float_range_clamp(range, min_arg, max_arg)
          new_min = min_arg.nil? ? range.min : [range.min, min_arg.to_f].max
          if max_arg.nil? || max_arg.to_f >= range.canonical_max
            new_max = range.max
            exclusive = range.exclude_end?
          else
            new_max = max_arg.to_f
            exclusive = false
          end
          return nil if new_min > (exclusive ? new_max.prev_float : new_max)

          Type::Combinator.float_range(new_min, new_max, exclude_end: exclusive)
        end

        # Receiver IntegerRange + two scalar `Constant<Integer>` args — the only IntegerRange-aware ternary
        # fold today. `between?` returns Trinary truthiness over the bracket; `clamp` returns the
        # intersected IntegerRange (or a collapsed Constant if the result pins a single point).
        def try_fold_ternary_range(range, method_name, arg_sets)
          return nil unless arg_sets.all?(Array)

          min_arg = single_integer_arg(arg_sets[0])
          max_arg = single_integer_arg(arg_sets[1])
          return nil if min_arg.nil? || max_arg.nil?
          return nil if min_arg > max_arg

          case method_name
          when :between? then range_between(range, min_arg, max_arg)
          when :clamp then range_clamp(range, min_arg, max_arg)
          end
        end

        def single_integer_arg(values)
          return nil unless values.is_a?(Array) && values.size == 1

          v = values.first
          v.is_a?(Integer) ? v : nil
        end

        # `Integer[a..b].between?(min, max)`:
        # - Constant[true] when [a,b] ⊆ [min,max] (and finite).
        # - Constant[false] when [a,b] ∩ [min,max] is empty.
        # - bool union otherwise.
        def range_between(range, min_arg, max_arg)
          return Type::Combinator.constant_of(false) if range.upper < min_arg || range.lower > max_arg

          return Type::Combinator.constant_of(true) if range.finite? && range.min >= min_arg && range.max <= max_arg

          bool_union
        end

        # `Integer[a..b].clamp(min, max)`:
        # - new_lower = max(a, min), new_upper = min(b, max).
        # - When new_lower > new_upper the bracket excluded the range entirely; the call still returns one
        #   of the bracket bounds at runtime, but Rigor is strictly less precise here than Ruby — decline
        #   so the RBS tier widens to plain Integer rather than the dispatcher inventing a value.
        def range_clamp(range, min_arg, max_arg)
          new_lower = clamp_lower_bound(range.lower, min_arg)
          new_upper = clamp_upper_bound(range.upper, max_arg)
          return nil if new_lower.is_a?(Integer) && new_upper.is_a?(Integer) && new_lower > new_upper

          build_integer_range(new_lower, new_upper)
        end

        def clamp_lower_bound(range_lower, bracket_min)
          return bracket_min if range_lower == -Float::INFINITY

          [range_lower, bracket_min].max
        end

        def clamp_upper_bound(range_upper, bracket_max)
          return bracket_max if range_upper == Float::INFINITY

          [range_upper, bracket_max].min
        end

        def try_fold_ternary_set(receiver_values, method_name, arg_sets)
          total = receiver_values.size * arg_sets[0].size * arg_sets[1].size
          return nil if total > UNION_FOLD_INPUT_LIMIT
          return nil unless receiver_values.all? { |rv| ternary_method_allowed?(rv, method_name) }

          results = ternary_cartesian(receiver_values, method_name, arg_sets)
          build_constant_type(results, source: receiver_values + arg_sets.flatten)
        end

        def ternary_cartesian(receiver_values, method_name, arg_sets)
          receiver_values.flat_map do |rv|
            arg_sets[0].flat_map do |av0|
              arg_sets[1].flat_map { |av1| invoke_ternary(rv, method_name, av0, av1) || [] }
            end
          end
        end

        def unary_method_allowed?(receiver_value, method_name)
          unary_ops_for(receiver_value).include?(method_name) ||
            catalog_allows?(receiver_value, method_name)
        end

        def binary_method_allowed?(receiver_value, method_name)
          ops_for(receiver_value).include?(method_name) ||
            catalog_allows?(receiver_value, method_name)
        end

        # 2-arg methods have no hand-rolled allow list; the catalog
        # is the sole gate. Adding a per-class arity-2 set is reserved
        # for future cases that need it.
        def ternary_method_allowed?(receiver_value, method_name)
          catalog_allows?(receiver_value, method_name)
        end

        # Builds a Constant or Union[Constant…] from a flat list of Ruby values. When the deduped set
        # exceeds `UNION_FOLD_OUTPUT_LIMIT` and every result is an Integer, widens to the bounding
        # `IntegerRange` instead of returning nil — that is the graceful escape valve for additions over
        # disjoint integer ranges. The `source` array is used only as a hint that the result set's
        # "Integer-ness" was already implied by the inputs (so the widening fallback only fires for
        # arithmetic over integers).
        def build_constant_type(values, source: nil)
          return nil if values.any?(OversizedString)

          widened, values = values.partition { |value| value.is_a?(WidenedResult) }
          return build_scalar_constant_type(values, source) if widened.empty?

          nominals = widened.map(&:class_name).uniq.map { |name| Type::Combinator.nominal_of(name) }
          return Type::Combinator.union(*nominals) if values.empty?

          constants = build_scalar_constant_type(values, source)
          constants && Type::Combinator.union(constants, *nominals)
        end

        def build_scalar_constant_type(values, source)
          return nil if values.empty?

          # #1513 — keyed so the possible results `0.0` and `-0.0` stay two members, as `Constant#==` keeps them.
          unique = values.uniq { |value| Type::Constant.value_key(value) }
          return collapse_constants(unique) if unique.size <= UNION_FOLD_OUTPUT_LIMIT

          widen_to_integer_range(unique, source) ||
            (raise_if_strict || nil)
        end

        def collapse_constants(values)
          constants = values.map { |v| Type::Combinator.constant_of(v) }
          constants.size == 1 ? constants.first : Type::Combinator.union(*constants)
        end

        # Widening fallback: when every successful result is an Integer, return the bounding `IntegerRange`
        # rather than losing the answer entirely. The fallback is also gated on the input set being
        # all-integers, so a fold whose results happen to land on integers but whose receivers were Floats
        # does not silently change shape.
        def widen_to_integer_range(values, source)
          return nil unless values.all?(Integer)
          return nil if source && !source.all? { |v| v.is_a?(Integer) || v.is_a?(Type::IntegerRange) }

          Type::Combinator.integer_range(values.min, values.max)
        end

        # Reserved hook: present so future `:strict` modes can raise rather than silently returning nil.
        # Today it always returns nil so behaviour is unchanged.
        def raise_if_strict
          nil
        end

        # ----------------------------------------------------------------
        # IntegerRange arithmetic and comparison.
        # ----------------------------------------------------------------

        RANGE_ADDITIVE = Set[:+, :-].freeze
        RANGE_COMPARISON = Set[:<, :<=, :>, :>=, :==, :!=].freeze

        # Per-operator dispatch table for binary range ops. Each value is a method symbol on
        # `ConstantFolding` taking `(left, right)` and returning a `Type` or `nil`.
        BINARY_RANGE_HANDLERS = {
          :* => :range_multiply,
          :/ => :range_divide,
          :% => :range_modulo
        }.freeze
        private_constant :BINARY_RANGE_HANDLERS

        def try_fold_binary_range(left, method_name, right)
          l = ensure_integer_range(left)
          r = ensure_integer_range(right)
          return nil unless l && r
          return range_additive(l, method_name, r) if RANGE_ADDITIVE.include?(method_name)
          return range_comparison(l, method_name, r) if RANGE_COMPARISON.include?(method_name)
          return send(BINARY_RANGE_HANDLERS[method_name], l, r) if BINARY_RANGE_HANDLERS.key?(method_name)

          nil
        end

        # Promotes an array-of-values input to an `IntegerRange` when every value is an `Integer`. Used so a
        # mixed `Constant + IntegerRange` call can be reduced to range × range arithmetic. Returns `nil` for
        # non-Integer arrays so a `Constant[Float]` does not silently degrade.
        def ensure_integer_range(operand)
          case operand
          when Type::IntegerRange then operand
          when Array
            return nil unless operand.all?(Integer)

            Type::Combinator.integer_range(operand.min, operand.max)
          end
        end

        def range_additive(left, method_name, right)
          lower, upper =
            case method_name
            when :+ then [left.lower + right.lower, left.upper + right.upper]
            when :- then [left.lower - right.upper, left.upper - right.lower]
            end
          build_integer_range(lower, upper)
        end

        # Range × Range. Computes the four corner products with `safe_mul` so that `0 × ±∞` is treated as 0
        # rather than NaN — that captures the algebraic truth that the actual range elements are integers,
        # never literal infinity.
        def range_multiply(left, right)
          corners = [
            safe_mul(left.lower, right.lower),
            safe_mul(left.lower, right.upper),
            safe_mul(left.upper, right.lower),
            safe_mul(left.upper, right.upper)
          ]
          build_integer_range(corners.min, corners.max)
        end

        # 0 dominates: 0 × anything (including ±∞) is 0. Without this special case Ruby's
        # `0 * Float::INFINITY` is `NaN`, which would corrupt `min`/`max`.
        def safe_mul(left, right)
          return 0 if left.zero? || right.zero?

          left * right
        end

        # Range ÷ Range using Ruby's integer floor division. If the right range covers 0 the operation may
        # raise `ZeroDivisionError`, so the fold bails (caller falls back to RBS-widened `Integer`). When
        # both inputs are finite we compute the four corner quotients; the universal-on-one-side case is
        # handled by treating ±∞ ÷ n as ±∞ and n ÷ ±∞ as 0.
        def range_divide(left, right)
          return nil if right.covers?(0)

          corners = [
            safe_div(left.lower, right.lower),
            safe_div(left.lower, right.upper),
            safe_div(left.upper, right.lower),
            safe_div(left.upper, right.upper)
          ]
          build_integer_range(corners.min, corners.max)
        end

        def safe_div(numer, denom)
          return 0 if numer.zero?
          return numer.positive? ^ denom.negative? ? Float::INFINITY : -Float::INFINITY if denom.zero?
          return 0 if denom.infinite?

          if numer.infinite?
            return numer.positive? ^ denom.negative? ? Float::INFINITY : -Float::INFINITY
          end

          numer.to_i.div(denom.to_i).to_f
        end

        # Range % Range. Only the `(any range) % (positive constant n)` and `(any range) % (negative
        # constant n)` cases are folded precisely — the former narrows to `Integer[0..n-1]`, the latter to
        # `Integer[n+1..0]`. Other shapes fall back to nil.
        def range_modulo(_left, right)
          return nil unless right.finite? && right.min == right.max

          divisor = right.min
          return nil if divisor.zero?

          if divisor.positive?
            build_integer_range(0, divisor - 1)
          else
            build_integer_range(divisor + 1, 0)
          end
        end

        # Builds an `IntegerRange` from numeric `lower`/`upper` endpoints. Collapses single-point finite
        # ranges to a `Constant` so downstream rules (which prefer the more specific carrier) see the most
        # precise result.
        def build_integer_range(lower, upper)
          min = lower == -Float::INFINITY ? Type::IntegerRange::NEG_INFINITY : Integer(lower)
          max = upper == Float::INFINITY ? Type::IntegerRange::POS_INFINITY : Integer(upper)
          if min.is_a?(Integer) && max.is_a?(Integer) && min == max
            Type::Combinator.constant_of(min)
          else
            Type::Combinator.integer_range(min, max)
          end
        end

        def range_comparison(left, method_name, right)
          decision = decide_range_comparison(left, method_name, right)
          case decision
          when :always_true  then Type::Combinator.constant_of(true)
          when :always_false then Type::Combinator.constant_of(false)
          when :both         then bool_union
          end
        end

        def bool_union
          Type::Combinator.union(
            Type::Combinator.constant_of(true),
            Type::Combinator.constant_of(false)
          )
        end

        BOOL_INVERSE = {
          always_true: :always_false,
          always_false: :always_true,
          both: :both
        }.freeze
        private_constant :BOOL_INVERSE

        def decide_range_comparison(left, method_name, right)
          case method_name
          when :<  then decide_lt(left, right)
          when :<= then decide_le(left, right)
          when :>  then decide_lt(right, left)
          when :>= then decide_le(right, left)
          when :== then decide_eq(left, right)
          when :!= then BOOL_INVERSE[decide_eq(left, right)]
          end
        end

        def decide_lt(left, right)
          return :always_true if left.upper < right.lower
          return :always_false if left.lower >= right.upper

          :both
        end

        def decide_le(left, right)
          return :always_true if left.upper <= right.lower
          return :always_false if left.lower > right.upper

          :both
        end

        def decide_eq(left, right)
          return :always_true if left.finite? && right.finite? && left.min == left.max && left == right
          return :always_false if left.upper < right.lower || right.upper < left.lower

          :both
        end

        # ----------------------------------------------------------------
        # IntegerRange unary folds.
        # ----------------------------------------------------------------

        RANGE_UNARY_PREDICATES = Set[:zero?, :positive?, :negative?].freeze
        RANGE_UNARY_SHIFTS = Set[:succ, :next, :pred].freeze
        RANGE_UNARY_PARITY = Set[:even?, :odd?].freeze

        # `(method_name) -> handler symbol` for the unary range surface that does not need extra context.
        # The grouped categories (predicates / shifts / parity) stay separate because they share dispatch
        # logic.
        UNARY_RANGE_DIRECT = {
          abs: :range_unary_abs,
          magnitude: :range_unary_abs,
          "-@": :range_unary_negate,
          "+@": :range_unary_identity,
          # `Integer#to_i` / `Integer#to_int` are identity operations —
          # they return `self` — so the IntegerRange carrier is preserved.
          # `positive-int.to_i → positive-int`, etc.
          to_i: :range_unary_identity,
          to_int: :range_unary_identity,
          bit_length: :range_unary_bit_length
        }.freeze
        private_constant :UNARY_RANGE_DIRECT

        # ADR-109 — unary folds over a bounded Float. No bounded range contains NaN, so the predicates
        # that exist to detect it are decided outright, and the monotone conversions map the two bounds.
        # An exclusive end is dropped where negation would turn it into an exclusive begin, a shape
        # Ruby's literal cannot spell: the result is the closed envelope, a superset.
        FLOAT_RANGE_UNARY = {
          abs: :float_range_abs,
          magnitude: :float_range_abs,
          "-@": :float_range_negate,
          "+@": :float_range_identity,
          to_f: :float_range_identity,
          nan?: :float_range_never_nan,
          finite?: :float_range_finite,
          zero?: :float_range_zero,
          positive?: :float_range_positive,
          negative?: :float_range_negative,
          floor: :float_range_to_integer,
          ceil: :float_range_to_integer,
          round: :float_range_to_integer,
          truncate: :float_range_to_integer,
          to_i: :float_range_to_integer
        }.freeze
        private_constant :FLOAT_RANGE_UNARY

        def try_fold_unary_float_range(range, method_name)
          handler = FLOAT_RANGE_UNARY[method_name]
          return nil if handler.nil?

          send(handler, range, method_name)
        end

        def float_range_abs(range, _method_name)
          lower = range.min
          upper = range.canonical_max
          return range if lower >= 0.0
          return Type::Combinator.float_range(-upper, -lower) if upper <= 0.0

          Type::Combinator.float_range(0.0, [-lower, upper].max)
        end

        def float_range_negate(range, _method_name)
          Type::Combinator.float_range(-range.canonical_max, -range.min)
        end

        def float_range_identity(range, _method_name)
          range
        end

        def float_range_never_nan(_range, _method_name)
          Type::Combinator.constant_of(false)
        end

        def float_range_finite(range, _method_name)
          lower = range.min
          upper = range.canonical_max
          return Type::Combinator.constant_of(true) if lower.finite? && upper.finite?
          return Type::Combinator.constant_of(false) if lower == upper

          bool_union
        end

        def float_range_zero(range, _method_name)
          return Type::Combinator.constant_of(false) unless range.covers?(0.0)
          return Type::Combinator.constant_of(true) if range.min.zero? && range.canonical_max.zero?

          bool_union
        end

        # `Float#positive?` is `self > 0`, `negative?` is `self < 0`.
        def float_range_positive(range, _method_name)
          return Type::Combinator.constant_of(true) if range.min > 0.0
          return Type::Combinator.constant_of(false) if range.canonical_max <= 0.0

          bool_union
        end

        def float_range_negative(range, _method_name)
          return Type::Combinator.constant_of(true) if range.canonical_max < 0.0
          return Type::Combinator.constant_of(false) if range.min >= 0.0

          bool_union
        end

        # `floor` / `ceil` / `round` / `truncate` / `to_i` are monotone, so the image of the range is the
        # integer range between the images of its bounds. An infinite bound raises `FloatDomainError` at
        # run time for the value that reaches it, so the fold declines and the RBS `Integer` stands.
        def float_range_to_integer(range, method_name)
          lower = range.min
          upper = range.canonical_max
          return nil if lower.infinite? || upper.infinite?

          build_integer_range(lower.public_send(method_name), upper.public_send(method_name))
        end

        def try_fold_unary_range(range, method_name)
          return range_unary_predicate(range, method_name) if RANGE_UNARY_PREDICATES.include?(method_name)
          return range_unary_shift(range, method_name) if RANGE_UNARY_SHIFTS.include?(method_name)
          return range_unary_parity(range, method_name) if RANGE_UNARY_PARITY.include?(method_name)
          return send(UNARY_RANGE_DIRECT[method_name], range) if UNARY_RANGE_DIRECT.key?(method_name)

          nil
        end

        def range_unary_negate(range)
          build_integer_range(-range.upper, -range.lower)
        end

        def range_unary_identity(range)
          range
        end

        # `even?`/`odd?` on a single-point range collapses to an exact `Constant[bool]`. Any range spanning
        # ≥ 2 integers contains both an even and an odd value, so the result is `Union[true, false]`.
        def range_unary_parity(range, method_name)
          if range.finite? && range.min == range.max
            value = range.min.public_send(method_name)
            Type::Combinator.constant_of(value)
          else
            bool_union
          end
        end

        # Integer#bit_length is non-negative and bounded by the bit_length of the wider endpoint. For
        # half-open ranges the upper bound is unknown (any large integer is reachable), so we widen to
        # non_negative_int. Negative endpoints map via `~n` semantics; using the magnitude is a safe upper
        # bound.
        def range_unary_bit_length(range)
          return Type::Combinator.non_negative_int unless range.finite?

          width = [range.min.bit_length, range.max.bit_length].max
          build_integer_range(0, width)
        end

        def range_unary_predicate(range, method_name)
          decision =
            case method_name
            when :zero?     then decide_zero(range)
            when :positive? then decide_positive(range)
            when :negative? then decide_negative(range)
            end
          range_comparison_result(decision)
        end

        def range_comparison_result(decision)
          case decision
          when :always_true  then Type::Combinator.constant_of(true)
          when :always_false then Type::Combinator.constant_of(false)
          when :both         then bool_union
          end
        end

        def decide_zero(range)
          return :always_true if range.finite? && range.min.zero? && range.max.zero?
          return :always_false unless range.covers?(0)

          :both
        end

        def decide_positive(range)
          return :always_true if range.lower.positive?
          return :always_false if range.upper <= 0

          :both
        end

        def decide_negative(range)
          return :always_true if range.upper.negative?
          return :always_false if range.lower >= 0

          :both
        end

        def range_unary_shift(range, method_name)
          delta = method_name == :pred ? -1 : 1
          build_integer_range(range.lower + delta, range.upper + delta)
        end

        def range_unary_abs(range)
          if range.lower >= 0
            range
          elsif range.upper <= 0
            build_integer_range(-range.upper, -range.lower)
          else
            magnitude = [range.lower.abs, range.upper.abs].max
            build_integer_range(0, magnitude)
          end
        end

        # ----------------------------------------------------------------

        # Returns `[value]` on success, `nil` to signal "skip this pair". The 1-element-array shape lets
        # callers distinguish a successful `false`/`nil` fold from a skipped pair when chaining via
        # `flat_map`.
        def invoke_binary(receiver_value, method_name, arg_value)
          return nil unless safe?(receiver_value, method_name, arg_value)
          return OVERSIZED_STRING if string_blow_up?(receiver_value, method_name, arg_value)
          return OVERSIZED_STRING if temporal_format_blow_up?(receiver_value, method_name, arg_value)
          return nil if range_enumeration_blow_up?(receiver_value, method_name)

          widened = numeric_blow_up_class(receiver_value, method_name, arg_value)
          return [WidenedResult.new(widened)] if widened

          fold_result(receiver_value.public_send(method_name, arg_value))
        rescue StandardError
          nil
        end

        # Returns `[value]` on success, `nil` to signal "skip this triple". Mirrors `invoke_binary` but for
        # the 2-argument shape; the wrap convention lets callers `flat_map` without losing legitimate
        # `false`/`nil` folds.
        def invoke_ternary(receiver_value, method_name, av0, av1)
          return nil unless ternary_method_allowed?(receiver_value, method_name)
          return OVERSIZED_STRING if string_ternary_blow_up?(receiver_value, method_name, av0, av1)

          fold_result(receiver_value.public_send(method_name, av0, av1))
        rescue StandardError
          nil
        end

        # Returns `[value]` on success, `nil` to signal "skip". See `invoke_binary` for why we wrap.
        def invoke_unary(receiver_value, method_name)
          return nil unless unary_safe?(receiver_value, method_name)
          return OVERSIZED_STRING if string_unary_blow_up?(receiver_value, method_name)
          return nil if range_enumeration_blow_up?(receiver_value, method_name)

          fold_result(receiver_value.public_send(method_name))
        rescue StandardError
          nil
        end

        # `[result]` for a foldable value, `[WidenedResult]` for a number past `INTEGER_FOLD_BIT_LIMIT` or a `Date`
        # no `Constant` can carry,
        # `OVERSIZED_STRING` for a String past `STRING_FOLD_BYTE_LIMIT`, nil for anything else.
        def fold_result(result)
          return [WidenedResult.new(result.class.name)] if oversized_number?(result) || uncarriable_date?(result)
          return OVERSIZED_STRING if oversized_string?(result)

          foldable_constant_value?(result) ? [result] : nil
        end

        def unary_safe?(receiver_value, method_name)
          return true if unary_ops_for(receiver_value).include?(method_name)

          catalog_allows?(receiver_value, method_name)
        end

        # Consults the offline per-class catalogs (`CATALOG_BY_CLASS`, e.g. data/builtins/ruby_core/numeric.yml
        # for Integer / Float) as a superset of the hand-rolled unary/binary allow lists. The catalog's `leaf` /
        # `trivial` / `leaf_when_numeric` entries promise the underlying CRuby implementation does not call back
        # into user-redefinable Ruby methods, so executing them on a literal receiver is safe regardless of
        # monkey-patching.
        #
        # Resolution order:
        #
        # 1. Primary class catalog (e.g. NUMERIC_CATALOG for an Integer receiver). When the catalog has an
        #    entry — even one classified `:dispatch` — that answer wins. The class's direct
        #    `rb_define_method` registration is authoritative; we MUST NOT fall through to a module catalog
        #    and risk over-folding.
        # 2. Module catalogs (Comparable, Enumerable, …) that the receiver's class includes by ancestry.
        #    Reached only when the primary catalog has NO entry for the method — typically because the
        #    method is inherited purely through `include Comparable` / `include Enumerable` (e.g.
        #    `Integer#between?` / `Integer#clamp` are not in numeric.yml because the Init block does not
        #    `rb_define_method` them on Integer).
        def catalog_allows?(receiver_value, method_name)
          catalog, class_name = catalog_for(receiver_value)
          return catalog.safe_for_folding?(class_name, method_name) if catalog&.method_entry(class_name, method_name)

          module_catalogs_for(receiver_value).any? do |mod_catalog, mod_name|
            mod_catalog.method_entry(mod_name, method_name) &&
              mod_catalog.safe_for_folding?(mod_name, method_name)
          end
        end

        # `(Module, catalog, class_name)` triples consulted as a fallthrough when the primary class catalog
        # has no entry. Each triple's Module is matched against the receiver class's ancestor chain at
        # lookup time; the catalog corresponds to the module-mode YAML at
        # `data/builtins/ruby_core/<topic>.yml`.
        MODULE_CATALOGS = Ractor.make_shareable([
                                                  [Comparable, Builtins::COMPARABLE_CATALOG, "Comparable"],
                                                  [Enumerable, Builtins::ENUMERABLE_CATALOG, "Enumerable"]
                                                ])
        private_constant :MODULE_CATALOGS

        # Returns the `(catalog, class_name)` pairs for every registered module that is in the receiver's
        # ancestor chain. The receiver's class's `Module#ancestors` is cached by Ruby; the `Set` membership
        # check is cheap.
        def module_catalogs_for(receiver_value)
          ancestors = Set.new(receiver_value.class.ancestors)
          MODULE_CATALOGS.filter_map do |mod, catalog, class_name|
            [catalog, class_name] if ancestors.include?(mod)
          end
        end

        # `(catalog, class_name)` per receiver class. The class_name is what each catalog's RBS-rooted
        # entries are keyed by. `catalog_for` walks this table in declaration order so subclasses
        # (Symbol < String) hit their dedicated entry before any base-class fallback would, and adding a
        # new class is a one-line addition rather than another `when` arm on a growing case statement.
        # Subclass-before-superclass ordering: `DateTime < Date`, so the `DateTime` row MUST come before the
        # `Date` row. Otherwise a `DateTime` receiver would match the `Date` arm first and the catalog would
        # consult the Date entry in `DATE_CATALOG` for the wrong class.
        CATALOG_BY_CLASS = Ractor.make_shareable([
                                                   [Integer, [Builtins::NUMERIC_CATALOG, "Integer"]],
                                                   [Float,    [Builtins::NUMERIC_CATALOG, "Float"]],
                                                   [String,   [Builtins::STRING_CATALOG, "String"]],
                                                   [Symbol,   [Builtins::STRING_CATALOG, "Symbol"]],
                                                   [Array,    [Builtins::ARRAY_CATALOG,  "Array"]],
                                                   [Hash,     [Builtins::HASH_CATALOG,   "Hash"]],
                                                   [Range,    [Builtins::RANGE_CATALOG,  "Range"]],
                                                   [::Set,    [Builtins::SET_CATALOG,    "Set"]],
                                                   [Time,     [Builtins::TIME_CATALOG,   "Time"]],
                                                   [DateTime, [Builtins::DATE_CATALOG,   "DateTime"]],
                                                   [Date,     [Builtins::DATE_CATALOG,   "Date"]],
                                                   [Rational, [Builtins::RATIONAL_CATALOG, "Rational"]],
                                                   [Complex,  [Builtins::COMPLEX_CATALOG,  "Complex"]],
                                                   [Pathname, [Builtins::PATHNAME_CATALOG, "Pathname"]],
                                                   [Random, [Builtins::RANDOM_CATALOG, "Random"]],
                                                   [Struct, [Builtins::STRUCT_CATALOG, "Struct"]],
                                                   [Encoding, [Builtins::ENCODING_CATALOG, "Encoding"]],
                                                   [Regexp, [Builtins::REGEXP_CATALOG, "Regexp"]],
                                                   [MatchData, [Builtins::REGEXP_CATALOG, "MatchData"]],
                                                   [Proc, [Builtins::PROC_CATALOG, "Proc"]],
                                                   [Method, [Builtins::PROC_CATALOG, "Method"]],
                                                   [UnboundMethod, [Builtins::PROC_CATALOG, "UnboundMethod"]],
                                                   [Exception, [Builtins::EXCEPTION_CATALOG, "Exception"]]
                                                 ])
        private_constant :CATALOG_BY_CLASS

        # Returns `[catalog, class_name]` for receivers we have a catalog for; nil otherwise.
        def catalog_for(receiver_value)
          CATALOG_BY_CLASS.each do |klass, entry|
            return entry if receiver_value.is_a?(klass)
          end
          nil
        end

        def unary_ops_for(receiver_value)
          case receiver_value
          when Integer        then INTEGER_UNARY
          when Float          then FLOAT_UNARY
          when String         then STRING_UNARY
          when Symbol         then SYMBOL_UNARY
          when true, false    then BOOL_UNARY
          when nil            then NIL_UNARY
          when Rational       then RATIONAL_UNARY
          when Complex        then COMPLEX_UNARY
          else                     Set.new
          end
        end

        # `String#reverse` / `#swapcase` / `#succ` etc. produce a string at least as large as the receiver.
        # The binary `:+` / `:*` paths have their own `string_blow_up?` output guard; this is the unary
        # analogue — decline to fold a unary String op whose receiver is already at or beyond
        # `STRING_FOLD_BYTE_LIMIT`, since the folded output would be just as large and constant-materialising
        # it buys no precision worth the bytes. Non-String receivers never blow up through a unary op, so
        # they pass.
        def string_unary_blow_up?(receiver_value, _method_name)
          receiver_value.is_a?(String) && receiver_value.bytesize >= STRING_FOLD_BYTE_LIMIT
        end

        # The listed classes fold (scalars, String, Symbol, Regexp, Pathname, Set, Date, Time); everything else
        # (Array, Hash, Proc, Range, ...) is held back
        # because `Type::Constant` does not model those carriers and surfacing one would mis-type downstream
        # calls. `Range`, `Array`, and friends have their own shape carriers; this method picks the
        # conservative envelope of "values that already round-trip through `Type::Combinator.constant_of`".
        FOLDABLE_CONSTANT_CLASSES = [
          Integer, Float, Rational, Complex, String, Symbol,
          Regexp, Pathname, ::Set, Date, Time,
          TrueClass, FalseClass, NilClass
        ].freeze
        private_constant :FOLDABLE_CONSTANT_CLASSES

        def foldable_constant_value?(value)
          return false unless FOLDABLE_CONSTANT_CLASSES.any? { |klass| value.is_a?(klass) }

          # A NaN result (`0.0 / 0.0`, `Float::NAN`-propagating arithmetic, or a NaN-bearing Complex) is
          # non-reflexive under `==`, so a `Constant[NaN]` would break the `==` / `eql?` / `hash` contract
          # `build_constant_type` relies on for union dedup. Decline the fold and let the RBS tier answer
          # with the widened class.
          return false if value.is_a?(Float) && value.nan?
          return false if value.is_a?(Complex) && complex_nan?(value)
          return false if oversized_number?(value)
          return false if oversized_string?(value)
          return false if uncarriable_date?(value)

          true
        end

        # #4208 — a `Date` `Type::Constant` cannot hold. The constant stores a `dup`, and `date` 3.5.1 raises on the
        # `dup` of a plain `Date` with a fractional day (`Date.new(2004, 9, 19) + 1r / 2`), so the copy itself is the
        # test. A year past `DATE_YEAR_BIT_LIMIT` cannot be rendered.
        def uncarriable_date?(value)
          return false unless value.is_a?(Date)
          return true if value.year.bit_length > DATE_YEAR_BIT_LIMIT

          value.dup
          false
        rescue ArgumentError
          true
        end

        # #2125 — the result gate every String-producing fold passes through, the String twin of
        # `oversized_number?`. The operand prechecks (`string_blow_up?`, `string_ternary_blow_up?`,
        # `format_blow_up?`) keep the costly cases from being built at all; this catches the rest after the
        # fact (`tr` into multibyte characters, `dump`, `Integer#to_s(2)`, whose receiver
        # `INTEGER_FOLD_BIT_LIMIT` already bounds, so its rendering is at most 13 KB).
        def oversized_string?(value)
          value.is_a?(String) && value.bytesize > STRING_FOLD_BYTE_LIMIT
        end

        # True when an Integer, or an Integer part of a Rational / Complex, is past `INTEGER_FOLD_BIT_LIMIT`.
        def oversized_number?(value)
          case value
          when Integer then value.bit_length > INTEGER_FOLD_BIT_LIMIT
          when Rational then oversized_number?(value.numerator) || oversized_number?(value.denominator)
          when Complex then oversized_number?(value.real) || oversized_number?(value.imaginary)
          else false
          end
        end

        # #2115 — true when `receiver_value` is a `Range` the method would walk element by element and the
        # range holds more than `RANGE_ENUMERATION_LIMIT` elements (an endless one never stops).
        def range_enumeration_blow_up?(receiver_value, method_name)
          return false unless receiver_value.is_a?(Range)
          return false if RANGE_ENDPOINT_METHODS.include?(method_name)
          return false if RANGE_COVER_METHODS.include?(method_name) && numeric_range?(receiver_value)

          !range_within_enumeration_budget?(receiver_value)
        end

        def numeric_range?(range)
          range.begin.is_a?(Numeric) || range.end.is_a?(Numeric)
        end

        # Takes at most `RANGE_ENUMERATION_LIMIT + 1` elements (`Range#first(n)` stops there, endless or
        # not). A range that cannot iterate at all (a Float or Time begin) raises, and so does every
        # enumerating method on it before doing any work, so it counts as within budget: the invoke's own
        # rescue declines an enumerating fold, and `(t0..t1).include?(t)`, which CRuby answers by `cover?`,
        # keeps folding. A beginless range raises `RangeError` here, which the invoke's own rescue turns into
        # a declined fold, as the enumerating method itself would raise.
        def range_within_enumeration_budget?(range)
          range.first(RANGE_ENUMERATION_LIMIT + 1).size <= RANGE_ENUMERATION_LIMIT
        rescue TypeError
          true
        end

        # True when either component of a Complex is NaN.
        def complex_nan?(value)
          real = value.real
          imag = value.imaginary
          (real.is_a?(Float) && real.nan?) || (imag.is_a?(Float) && imag.nan?)
        end

        def safe?(receiver_value, method_name, arg_value)
          allowed = ops_for(receiver_value).include?(method_name) ||
                    catalog_allows?(receiver_value, method_name)
          return false unless allowed
          return false if integer_division_by_zero?(receiver_value, method_name, arg_value)

          true
        end

        # #2115 — the result's class name when `**` / `pow` / `<<` / `>>` would produce a number past
        # `INTEGER_FOLD_BIT_LIMIT`, or `floor` / `ceil` / `round` / `truncate` is given a digit count that makes the
        # host compute one (#4212), read from the operands so the huge value is never computed; nil
        # otherwise. `fold_result` applies the same bound to every other result after the fact.
        def numeric_blow_up_class(receiver_value, method_name, arg_value)
          return digit_count_blow_up_class(receiver_value, arg_value) if DIGIT_COUNT_METHODS.include?(method_name)
          return nil unless arg_value.is_a?(Integer)

          case method_name
          when :**, :pow then power_blow_up_class(receiver_value, arg_value)
          when :<<, :>> then "Integer" if shift_blow_up?(receiver_value, method_name, arg_value)
          end
        end

        # A negative count answers an Integer whatever the receiver. A positive one leaves an Integer or a Float as it
        # is, at no cost, and only a Rational (or a Time, by its fractional seconds) scales by the power of ten.
        def digit_count_blow_up_class(receiver_value, arg_value)
          digits = integer_operand(arg_value)
          return nil if digits.nil? || digits.abs <= STRING_FOLD_BYTE_LIMIT

          case receiver_value
          when Integer, Float then "Integer" if digits.negative?
          when Rational then digits.negative? ? "Integer" : "Rational"
          when Time then "Time"
          end
        end

        # An Integer base to a negative power is a Rational (`2 ** -3 == (1/8)`); a Rational or Complex
        # base keeps its class.
        def power_blow_up_class(base, exponent)
          return nil unless power_blow_up?(base, exponent)
          return base.class.name unless base.is_a?(Integer)

          exponent.negative? ? "Rational" : "Integer"
        end

        # A lower bound on the result's bit length is `floor(log2 |base|) * |exponent|`; past the limit the
        # result is declined anyway. A Float base (or Float part) stays in Float arithmetic and never grows.
        def power_blow_up?(base, exponent)
          bits = power_base_bits(base)
          !bits.nil? && bits * exponent.abs > INTEGER_FOLD_BIT_LIMIT
        end

        # `floor(log2 |base|)` for an Integer, the larger of its terms' for a Rational. A Complex part
        # counts one bit more: `(1+1i) ** n` grows although neither part is past 1.
        def power_base_bits(base)
          case base
          when Integer then base.abs.bit_length - 1
          when Rational then [base.numerator.abs.bit_length, base.denominator.bit_length].max - 1
          when Complex then complex_power_base_bits(base)
          end
        end

        def complex_power_base_bits(base)
          parts = [base.real, base.imaginary]
          return nil unless parts.all? { |part| part.is_a?(Integer) || part.is_a?(Rational) }

          parts.map { |part| power_base_bits(part) + 1 }.max
        end

        def shift_blow_up?(receiver_value, method_name, arg_value)
          return false unless receiver_value.is_a?(Integer) && !receiver_value.zero?

          shift = method_name == :<< ? arg_value : -arg_value
          receiver_value.bit_length + shift > INTEGER_FOLD_BIT_LIMIT
        end

        def ops_for(receiver_value)
          case receiver_value
          when Integer, Float then NUMERIC_BINARY
          when String         then STRING_BINARY
          when Symbol         then SYMBOL_BINARY
          when true, false    then BOOL_BINARY
          when nil            then NIL_BINARY
          when Rational       then RATIONAL_BINARY
          when Complex        then COMPLEX_BINARY
          when ::Set          then SET_BINARY
          else                     Set.new
          end
        end

        # Integer / 0 and Integer % 0 raise; Float / 0 and Float / 0.0 return Float::INFINITY or NaN, which
        # are valid `Constant[Float]` values.
        def integer_division_by_zero?(receiver_value, method_name, arg_value)
          return false unless %i[/ %].include?(method_name)
          return false unless receiver_value.is_a?(Integer)

          arg_value.is_a?(Integer) && arg_value.zero?
        end

        def string_blow_up?(receiver_value, method_name, arg_value)
          return false unless receiver_value.is_a?(String)

          case method_name
          when :+ then string_concat_blow_up?(receiver_value, arg_value)
          when :* then string_repeat_blow_up?(receiver_value, arg_value)
          when :% then format_blow_up?(receiver_value, arg_value)
          when :center, :ljust, :rjust then string_pad_blow_up?(arg_value)
          else false
          end
        end

        # #2125 — the two-argument String folds that can grow past the input: the padded `center` / `ljust`
        # / `rjust` (width, pad) and `sub` / `gsub` (pattern, replacement).
        def string_ternary_blow_up?(receiver_value, method_name, av0, av1)
          return false unless receiver_value.is_a?(String)

          case method_name
          when :center, :ljust, :rjust then string_pad_blow_up?(av0)
          when :sub, :gsub then string_substitution_blow_up?(receiver_value, method_name, av1)
          else false
          end
        end

        # An upper bound on a `sub` / `gsub` result with a String replacement: `gsub` matches at most once per
        # position plus once at the end, and each replacement is the replacement's bytes plus, for every
        # backslash in it (`\0`, `\1`, `\k<name>`, `` \` ``, `\'`), at most the receiver's bytes again.
        def string_substitution_blow_up?(receiver_value, method_name, replacement)
          return false unless replacement.is_a?(String)

          size = receiver_value.bytesize
          matches = method_name == :gsub ? size + 1 : 1
          per_match = replacement.bytesize + (replacement.count("\\") * size)
          size + (matches * per_match) > STRING_FOLD_BYTE_LIMIT
        end

        # #2125 — `String#%` / `Kernel#format` pad to a field width and render to a precision the format
        # string spells (`"%02000000000d"`, `"%.100000f"`) or an argument supplies (`"%*d" % [n, 1]`).
        # Formatting builds the whole padded string before any result gate can look at it — two billion
        # bytes took 13 s and 4 GB — so the numbers are read from the directives first. A `*` width counts
        # every Integer argument as a possible width, and a `%%` escape matches as a whole, carrying no digits.
        FORMAT_DIRECTIVE = /%%|%(?:<[^>]*>|\{[^}]*\}|[-+ 0#*$.\d])*/
        private_constant :FORMAT_DIRECTIVE

        def format_blow_up?(format_string, arguments)
          star = false
          format_string.scan(FORMAT_DIRECTIVE) do |directive|
            spec = directive.gsub(/<[^>]*>|\{[^}]*\}|\d+\$/, "")
            return true if spec.scan(/\d+/).any? { |digits| digits.to_i > STRING_FOLD_BYTE_LIMIT }

            star ||= spec.include?("*")
          end
          star && format_argument_values(arguments).any? do |value|
            width = integer_operand(value)
            !width.nil? && width.abs > STRING_FOLD_BYTE_LIMIT
          end
        end

        # #4195 — `Date#strftime` / `Time#strftime` with a field width past the limit (`"%32768Y"`), or a
        # fractional-second digit count past it (`iso8601(100_000)`). `date` can answer an oversized format with an
        # interpreter abort no `rescue` sees, so the call must not be made at all.
        def temporal_format_blow_up?(receiver_value, method_name, arg_value)
          return false unless receiver_value.is_a?(Date) || receiver_value.is_a?(Time)
          return strftime_blow_up?(arg_value) if method_name == :strftime
          return false unless FRACTION_DIGIT_METHODS.include?(method_name)

          digits = integer_operand(arg_value)
          !digits.nil? && digits > STRING_FOLD_BYTE_LIMIT
        end

        # Everything between a `%` and its conversion letter, `E` / `O` modifiers included; `%%` matches as a whole.
        # Read as bytes, so a format invalid in its encoding still reaches Ruby's own answer.
        STRFTIME_DIRECTIVE = /%%|%[^a-zA-Z%]*(?:[EO][^a-zA-Z%]*)?/n
        private_constant :STRFTIME_DIRECTIVE

        def strftime_blow_up?(format)
          return false unless format.is_a?(String)

          format.b.scan(STRFTIME_DIRECTIVE).any? do |directive|
            directive.scan(/\d+/n).any? { |digits| digits.to_i > STRING_FOLD_BYTE_LIMIT }
          end
        end

        def format_argument_values(arguments)
          case arguments
          when Hash then arguments.values
          when Array then arguments
          else [arguments]
          end
        end

        # `"x".center(width)` / `#ljust` / `#rjust` produce a string of `max(width, len)` characters. A
        # literal `width` far larger than the receiver would materialise a huge Constant; cap it at the same
        # byte limit the concat / repeat paths use.
        def string_pad_blow_up?(arg_value)
          width = integer_operand(arg_value)
          !width.nil? && width > STRING_FOLD_BYTE_LIMIT
        end

        # The Integer a width or count operand stands for. Ruby converts a Float or Rational one with `NUM2LONG`
        # (`"x" * 2.9` is `"xx"`, `"x".ljust(2e9)` pads to two billion), and a Complex one whose imaginary part is an
        # exact zero through its real part (`"x" * Complex(3, 0)` is `"xxx"`; `Complex(3, 0.0)` raises), so the
        # prechecks read it the same way. Those are every Numeric class a `Constant` carries. A non-finite Float
        # raises in Ruby, and any other operand is left to the call, so both answer nil.
        def integer_operand(value)
          case value
          when Integer then value
          when Float then value.finite? ? value.to_i : nil
          when Rational then value.to_i
          when Complex then exact_real_operand(value)
          end
        end

        def exact_real_operand(value)
          imaginary = value.imaginary
          imaginary.is_a?(Integer) && imaginary.zero? ? integer_operand(value.real) : nil
        end

        def string_concat_blow_up?(receiver_value, arg_value)
          arg_value.is_a?(String) &&
            receiver_value.bytesize + arg_value.bytesize > STRING_FOLD_BYTE_LIMIT
        end

        def string_repeat_blow_up?(receiver_value, arg_value)
          # A negative count raises (`ArgumentError`), so the call itself skips that member, as any raising one is.
          count = integer_operand(arg_value)
          return false if count.nil? || count.negative?

          receiver_value.bytesize * count > STRING_FOLD_BYTE_LIMIT
        end
      end
    end
  end
end
