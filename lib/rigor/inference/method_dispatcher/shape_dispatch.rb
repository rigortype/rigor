# frozen_string_literal: true

require_relative "../../type"
require_relative "argument_nodes"
require_relative "call_context"

module Rigor
  module Inference
    module MethodDispatcher
      # Slice 5 phase 2 shape-aware dispatch tier. Sits between {ConstantFolding} (which folds
      # Constant-on-Constant arithmetic) and {RbsDispatch} (which projects shape carriers to their
      # underlying nominal and resolves return types through RBS).
      #
      # The tier resolves a curated catalogue of element-access methods on `Rigor::Type::Tuple` and
      # `Rigor::Type::HashShape` receivers, returning the *precise* member type rather than the projected
      # `Array#[]` / `Hash#fetch` result. When the dispatch cannot prove which element will be returned
      # (non-static key, out-of-range index, multi-arg `dig`, ...) the tier returns `nil` so the
      # surrounding pipeline falls through to {RbsDispatch} and the projection-based answer.
      #
      # Original catalogue (Slice 5 phase 2); `TUPLE_HANDLERS` and `HASH_SHAPE_HANDLERS` below are the current,
      # much wider tables, and `RECEIVER_HANDLERS` lists the other receiver carriers the tier reads:
      #
      # - Tuple#`first`, Tuple#`last` (no-arg, or a single `Constant[Integer]` count lifting to a
      #   sub-`Tuple`, the `take`/`drop` shape), Tuple#`size`/`length`/`count`: no-block.
      # - Tuple#`[]`, Tuple#`fetch` with a single `Constant[Integer]` argument inside the tuple's bounds
      #   (negative indices are normalised by length). Tuple#`[]` also handles static Range and
      #   start-length slices, returning a sliced Tuple or `Constant[nil]` for statically nil slices.
      # - Tuple#`dig` with a chain of `Constant[Integer]` / `Constant[Symbol|String]` arguments (Slice 5
      #   phase 2 sub-phase 2). Each step recurses through the resolved member; a missing key/index along
      #   the chain collapses to `Constant[nil]` so the carrier surfaces through downstream narrowing. A
      #   non-shape intermediate falls through to the projection answer.
      # - HashShape#`size`/`length`: no-arg.
      # - HashShape#`[]`, HashShape#`fetch`, HashShape#`dig` with a single `Constant` scalar-key
      #   argument (Symbol / String / Integer / Float / true / false / nil) matching one of the declared
      #   keys. `[]` and `dig` resolve missing keys to
      #   `Constant[nil]`; `fetch` (no default, no block) falls through on a miss because Ruby would raise
      #   `KeyError` and the analyzer prefers the conservative projection answer.
      # - HashShape#`dig` with multi-arg chains (Slice 5 phase 2 sub-phase 2). Same chaining semantics as
      #   Tuple#`dig`.
      # - HashShape#`values_at` with a list of `Constant` scalar-key arguments (Slice 5 phase 2
      #   sub-phase 2). The result is a `Tuple` whose elements are the per-key values (`Constant[nil]` for
      #   missing keys, mirroring Ruby's runtime behaviour).
      #
      # Methods that this tier does NOT yet handle (they fall through):
      #
      # - Iteration methods that bind block parameters (`each`, `map`, `select`, ...). Those land alongside
      #   the BlockNode-aware scope builder.
      # - Tuple/HashShape mutation methods. These land with the future effect model so read-only entries
      #   and mutation invalidation have one place to report diagnostics.
      #
      # See docs/internal-spec/inference-engine.md (Slice 5 phase 2) and docs/adr/4-type-inference-engine.md
      # for the slice rationale.
      # rubocop:disable-next Metrics/ClassLength, Metrics/ModuleLength
      module ShapeDispatch
        module_function

        TUPLE_HANDLERS = {
          first: :tuple_first,
          last: :tuple_last,
          size: :tuple_size,
          length: :tuple_size,
          count: :tuple_count,
          empty?: :tuple_empty?,
          any?: :tuple_any?,
          all?: :tuple_all?,
          none?: :tuple_none?,
          include?: :tuple_include?,
          member?: :tuple_include?,
          sum: :tuple_sum,
          min: :tuple_min,
          max: :tuple_max,
          minmax: :tuple_minmax_pair,
          sort: :tuple_sort,
          reverse: :tuple_reverse,
          to_a: :tuple_to_a,
          entries: :tuple_to_a,
          to_ary: :tuple_to_a,
          to_h: :tuple_to_h,
          to_set: :tuple_to_set,
          zip: :tuple_zip,
          :[] => :tuple_index,
          slice: :tuple_index,
          fetch: :tuple_index,
          dig: :tuple_dig,
          values_at: :tuple_values_at,
          fetch_values: :tuple_fetch_values,
          assoc: :tuple_assoc,
          rassoc: :tuple_rassoc,
          tally: :tuple_tally,
          transpose: :tuple_transpose,
          product: :tuple_product,
          pack: :tuple_pack,
          # `concat` / `<<` are deliberately ABSENT from this table: both mutate the receiver in place
          # (`ARRAY_MUTATORS` in `MutationWidening`), and a fold tier has no way to write the folded
          # result back into the caller's binding — it can only return a value for the call expression.
          # `tuple.concat(other)` would fold correctly as a VALUE (same shape as `tuple + other`) but the
          # receiver local/ivar would still carry the pre-concat Tuple afterward, which is unsound (#121).
          # `MutationWidening.widen_after_call` is the actual precision mechanism for a mutator call site:
          # it forgets the literal-arity carrier so a stale `size`/`empty?` fold cannot survive the
          # mutation, rather than trying to fold the mutator itself.
          :+ => :tuple_concat,
          compact: :tuple_compact,
          take: :tuple_take,
          drop: :tuple_drop,
          rotate: :tuple_rotate,
          uniq: :tuple_uniq,
          at: :tuple_at,
          :& => :tuple_intersection,
          intersection: :tuple_intersection,
          :| => :tuple_union,
          union: :tuple_union,
          :- => :tuple_difference,
          difference: :tuple_difference,
          intersect?: :tuple_intersect?,
          one?: :tuple_one?,
          deconstruct: :shape_self,
          index: :tuple_find_index,
          find_index: :tuple_find_index,
          rindex: :tuple_rindex,
          flatten: :tuple_flatten,
          join: :tuple_join,
          # `inspect` / `to_s` (an exact alias for Array — `Array#to_s` IS `Array#inspect`) — see
          # {#tuple_inspect}, below the join helpers it shares a byte cap with.
          inspect: :tuple_inspect,
          to_s: :tuple_inspect,
          :* => :tuple_star,
          freeze: :shape_self,
          dup: :shape_self,
          clone: :shape_self,
          itself: :shape_self
        }.freeze

        # Byte cap on a folded `tuple.join` / `tuple.inspect` / `hash.inspect` result — a huge tuple or
        # shape must not materialise an unbounded `Constant`.
        TUPLE_JOIN_BYTE_LIMIT = 4096
        private_constant :TUPLE_JOIN_BYTE_LIMIT

        HASH_SHAPE_HANDLERS = {
          size: :hash_size,
          length: :hash_size,
          count: :hash_size,
          empty?: :hash_empty?,
          any?: :hash_any?,
          none?: :hash_none?,
          one?: :hash_one?,
          keys: :hash_keys,
          values: :hash_values,
          first: :hash_first,
          flatten: :hash_flatten,
          compact: :hash_compact,
          to_a: :hash_to_a,
          entries: :hash_to_a,
          to_h: :hash_to_h,
          to_hash: :hash_to_h,
          # `inspect` / `to_s` (an exact alias for Hash — `Hash#to_s` IS `Hash#inspect`) — see
          # {#hash_inspect}. Gated CLOSED-no-optional-key, same predicate `URIFolding#hash_form_pairs`
          # uses for `URI.encode_www_form`'s HashShape argument: an open or partially-optional shape
          # describes a hash whose real membership this fold cannot see, so its `inspect` string is not
          # deterministic.
          inspect: :hash_inspect,
          to_s: :hash_inspect,
          deconstruct_keys: :hash_deconstruct_keys,
          invert: :hash_invert,
          merge: :hash_merge,
          slice: :hash_slice,
          except: :hash_except,
          :[] => :hash_lookup,
          fetch: :hash_lookup,
          dig: :hash_dig,
          values_at: :hash_values_at,
          fetch_values: :hash_fetch_values,
          assoc: :hash_assoc,
          rassoc: :hash_rassoc,
          key: :hash_key,
          has_key?: :hash_has_key?,
          key?: :hash_has_key?,
          member?: :hash_has_key?,
          include?: :hash_has_key?,
          has_value?: :hash_has_value?,
          value?: :hash_has_value?,
          default: :hash_default,
          default_proc: :hash_default,
          :< => :hash_compare,
          :<= => :hash_compare,
          :> => :hash_compare,
          :>= => :hash_compare,
          # ADR-76 WD2 / ADR-78 WD3 — pure self-returners preserve the `HashShape` carrier instead of
          # degrading to the nominal `Hash` via the RBS `() -> self` signature, so
          # `MESSAGES = {…}.freeze; MESSAGES[reason]` folds the value union rather than reading `Dynamic`.
          # `dup` / `clone` produce a fresh object, but Rigor's shape carriers are immutable values, so
          # preserving the carrier is sound for reads; a later in-place mutation routes through
          # `MutationWidening`. (The `Tuple` table carries the same four entries; both became safe once the
          # block-form over-fold guard landed in `try_dispatch` — ADR-78 WD1 — so
          # `CONST = [...].freeze; CONST.any? { … }` no longer folds the no-block result and fires a
          # reflexive always-truthy.)
          freeze: :shape_self,
          dup: :shape_self,
          clone: :shape_self,
          itself: :shape_self
        }.freeze

        # Per-carrier dispatch table. Adding a new carrier here is a one-row change; the helper methods
        # stay private. Anonymous Type subclasses are not expected.
        RECEIVER_HANDLERS = {
          Type::Tuple => :dispatch_tuple,
          Type::HashShape => :dispatch_hash_shape,
          Type::Nominal => :dispatch_nominal_size,
          Type::Constant => :dispatch_constant_set,
          Type::Difference => :dispatch_difference,
          Type::Refined => :dispatch_refined,
          Type::Intersection => :dispatch_intersection,
          Type::IntegerRange => :dispatch_integer_range,
          Type::FloatRange => :dispatch_float_range
        }.freeze
        private_constant :RECEIVER_HANDLERS

        # @return the precise element/value type, or `nil` to defer to the next
        #   dispatcher tier.
        def try_dispatch(context)
          receiver = context.receiver
          method_name = context.method_name
          args = context.args
          args ||= []
          # ADR-78 WD1 — every shape handler folds *no-block* semantics; none evaluates a passed block. So
          # a block-form call (`tuple.any? { … }`, `tuple.sum { … }`, `tuple.count { … }`) must NOT fold
          # the no-block result — doing so ignores the block (an over-fold: `any? { false }` would still
          # fold `Constant[true]`). Declining defers to BlockFolding / RBS. This is the over-fold class the
          # Tuple shape-carrier preservation (ADR-76 WD2) surfaced as reflexive `always-truthy` on
          # `CONST = [...].freeze; CONST.any? { … }`; fixing it at the fold (not the rule) unblocks that
          # preservation.
          return nil unless context.block_type.nil?
          return constant_set_first(context) if method_name == :first && receiver.is_a?(Type::Constant)
          return nil if receiver.is_a?(Type::Tuple) && ArgumentNodes.keyword_hash_last?(context.call_node, args) &&
                        %i[tuple_find_index tuple_rindex].include?(TUPLE_HANDLERS[method_name])

          handler = RECEIVER_HANDLERS[receiver.class]
          return nil unless handler

          send(handler, receiver, method_name, args)
        end

        # Tightens `Array#size` / `Array#length` / `String#length` / `String#bytesize` / `Hash#size` etc.
        # on a `Nominal` receiver from the RBS-declared `Integer` to `non_negative_int`. The tier ahead of
        # RBS sees the more precise carrier so downstream narrowing (`if size > 0; …`) actually has a
        # range to intersect with.
        SIZE_RETURNING_NOMINALS = Ractor.make_shareable({
                                                          "Array" => %i[size length count],
                                                          "String" => %i[length size bytesize],
                                                          "Hash" => %i[size length count],
                                                          "Set" => %i[size length count],
                                                          "Range" => %i[size count]
                                                        })
        private_constant :SIZE_RETURNING_NOMINALS

        # When the difference removes the empty value of the base type (`Constant[""]`, `Constant[0]`, an
        # empty Tuple, an empty HashShape), `size` / `length` / `count` MUST be `positive-int` (the base's
        # non-negative range minus the removed point's `0`), and `empty?` / `zero?` MUST be
        # `Constant[false]`.
        EMPTY_REMOVAL_BASES = %w[String Array Hash Set].freeze
        private_constant :EMPTY_REMOVAL_BASES

        class << self
          private

          def dispatch_tuple(tuple, method_name, args)
            handler = TUPLE_HANDLERS[method_name]
            return nil unless handler

            send(handler, tuple, method_name, args)
          end

          def dispatch_hash_shape(shape, method_name, args)
            handler = HASH_SHAPE_HANDLERS[method_name]
            return nil unless handler

            send(handler, shape, method_name, args)
          end

          # ADR-76 WD2 / ADR-78 WD3 — a pure self-returner (`freeze` / `dup` / `clone` / `itself`) returns
          # the receiver carrier unchanged, preserving the shape that the nominal `() -> self` RBS
          # signature would otherwise drop.
          def shape_self(carrier, _method_name, _args)
            carrier
          end

          # True when `key` is a value the `HashShape` carrier can hold as a key (the value-pinned scalar
          # set — Symbol, String, Integer, Float, true, false, nil). Key identity in every handler below
          # is Ruby's own `eql?` via the shape's native `pairs` Hash, so `1` and `1.0` are distinct keys
          # while `1.0` and `1.00` collide — exactly the runtime's `Hash` semantics.
          def static_shape_key?(key)
            Type::HashShape::ALLOWED_KEY_CLASSES.any? { |klass| key.is_a?(klass) }
          end

          def dispatch_nominal_size(nominal, method_name, args)
            projection = nominal_projection(nominal, method_name, args)
            return projection if projection

            return nil unless args.empty?

            return nil unless size_selector?(nominal, method_name)

            Type::Combinator.non_negative_int
          end

          # Whether `method_name` on this nominal answers an Integer. `Range#size` answers one only for a range
          # whose element type is known to be Integer (#4315); for any other range the RBS tier answers
          # `Integer | Float | nil`. The element type does not say whether a range is endless, so a
          # `Range[Integer]` that is endless, whose size is `Float::INFINITY`, still reads an Integer here.
          def size_selector?(nominal, method_name)
            return false unless SIZE_RETURNING_NOMINALS[nominal.class_name]&.include?(method_name)
            return true unless nominal.class_name == "Range" && method_name == :size

            nominal.type_args.size == 1 && integer_element?(nominal.type_args.first)
          end

          def integer_element?(element)
            case element
            when Type::Constant then element.value.is_a?(Integer)
            when Type::Nominal then element.class_name == "Integer"
            when Type::IntegerRange then true
            when Type::Union then element.members.all? { |member| integer_element?(member) }
            when Type::Difference then integer_element?(element.base)
            else false
            end
          end

          # Arg-/method-driven precision projections for a `Nominal` receiver, consulted ahead of the
          # no-arg size tier. Each branch gates on the class name first so unrelated nominals skip the
          # work. Returns nil when no projection applies.
          def nominal_projection(nominal, method_name, args)
            case nominal.class_name
            when "String"
              dispatch_string_binary_from_arg(method_name, args.first) if args.size == 1
            when "Integer"
              integer_nominal_projection(method_name, args)
            when "Float"
              float_to_s_projection(method_name, args)
            when "Array"
              case method_name
              when :flatten then array_nominal_flatten(nominal, args)
              when :compact then array_nominal_compact(nominal, args)
              end
            when "Set"
              set_nominal_algebra(nominal, method_name, args)
            end
          end

          # The Set algebra that returns a new Set holding both operands' elements (issue #2294). RBS declares each
          # as `(_Each[A]) -> Set[A]`, the receiver's element alone, so `ARGV.to_set | [1]` read `Set[String]` and a
          # read of its `1` reported on correct code. The result is `Set[E | F]`, `F` the argument's elements with
          # their value pins dropped ({SetMutation.element_types}).
          SET_UNION_ALGEBRA = %i[| union + ^].to_set.freeze
          private_constant :SET_UNION_ALGEBRA

          def set_nominal_algebra(nominal, method_name, args)
            return nil unless SET_UNION_ALGEBRA.include?(method_name) && args.size == 1

            receiver = nominal.type_args.size == 1 ? nominal.type_args.first : Type::Combinator.untyped
            added = Inference::SetMutation.element_types(args.first).map { |t| MetaIntrospection.array_new_element(t) }
            Type::Combinator.nominal_of("Set", type_args: [Type::Combinator.union(receiver, *added)])
          end

          # The same algebra on a constant-folded Set whose argument is not constant (two constants fold upstream in
          # {ConstantFolding}): the receiver's members and the argument's elements, typed as #2290 types a
          # `Set[...]` literal over non-constant members ({SetFolding.typed_set}).
          def dispatch_constant_set(constant, method_name, args)
            return nil unless SET_UNION_ALGEBRA.include?(method_name) && args.size == 1
            return nil unless Inference::SetMutation.constant?(constant)

            members = constant.value.map { |v| Type::Combinator.constant_of(v) }
            SetFolding.typed_set(members + Inference::SetMutation.element_types(args.first)) ||
              Type::Combinator.nominal_of("Set", type_args: [Type::Combinator.untyped])
          end

          # Issue #2657 — `Set#first` (no argument) on a constant-folded Set held in a LOCAL that provably nobody else
          # can reach. RBS alone answers `E?` over a constant receiver whose `E` is unbound, so `Set["r"].first` read
          # `Dynamic[top]?`. The answer is the literal's first member (insertion order), `nil` for the empty set.
          #
          # What is proved: the receiver is a bare local read whose binding carries the `:synthesised` construction
          # fact, which {Inference::ConstructionEscape} withholds from a local that is referenced inside any block or
          # lambda, passed as an argument, held in a container or an alias, receives a call outside its reader /
          # iterator / modelled-mutator lists (`method`, `instance_eval`, `send`, a project-defined name), or lives in a
          # body that calls `binding` / `eval`; and the modelled mutators (`clear`, `delete`, `<<`, ...) widen the
          # carrier off `Constant[Set]` at the call itself.
          # What is NOT covered, and keeps the RBS answer: a receiver that is not a local (an ivar, a global, a
          # constant, a call result, a literal), and whatever the escape scan itself does not see.
          def constant_set_first(context)
            constant = context.receiver
            return nil unless context.args.nil? || context.args.empty?
            return nil unless Inference::SetMutation.constant?(constant)

            node = context.call_node&.receiver
            return nil unless node.is_a?(Prism::LocalVariableReadNode)
            return nil unless context.scope&.construction_fact?(node.name)

            Type::Combinator.constant_of(constant.value.first)
          end

          # `Integer#to_s` / `Integer#inspect` (#993) on a bare `Nominal[Integer]` receiver, ahead of the
          # existing `:*` binary fold. `#inspect` takes no argument and matches `#to_s()` byte for byte, so
          # it routes through the same no-arg branch.
          def integer_nominal_projection(method_name, args)
            case method_name
            when :to_s then integer_to_s_projection(args)
            when :inspect then args.empty? ? Type::Combinator.decimal_int_string : nil
            else dispatch_integer_binary_from_arg(method_name, args.first) if args.size == 1
            end
          end

          # `decimal-int-string`'s predicate (`/\A-?\d+\z/`) admits the optional sign, so — unlike the
          # `IntegerRange#to_s` tier below, which declines a signed range because it cannot yet prove the
          # sign is absent — a bare `Integer` (sign completely unknown) still reaches it for the base-10
          # case: base 10 is Ruby's default sign-and-digits grammar for every Integer. Any other base,
          # known or not statically known, drops to `non-empty-string`: `to_s(base)` never returns `""`,
          # but a non-decimal base's digits (`255.to_s(16)` is `"ff"`, not the `0xff` literal) match no
          # registered refinement.
          def integer_to_s_projection(args)
            return Type::Combinator.decimal_int_string if args.empty?
            return nil unless args.size == 1

            decimal_base?(args.first) ? Type::Combinator.decimal_int_string : Type::Combinator.non_empty_string
          end

          def decimal_base?(arg)
            arg.is_a?(Type::Constant) && arg.value == 10
          end

          # `Float#to_s` / `Float#inspect` (#993) on a bare `Nominal[Float]` receiver. No finiteness proof
          # is available here — a bare `Float` admits `Infinity` / `-Infinity` / `NaN`, none of which are
          # Ruby numeric literals — so the floor is `non-empty-string` (Ruby's conversion is total and
          # never returns `""`). A `FloatRange` receiver with proven-finite bounds reaches `numeric-string`
          # instead; see {#dispatch_float_range}.
          def float_to_s_projection(method_name, args)
            return nil unless %i[to_s inspect].include?(method_name)
            return nil unless args.empty?

            Type::Combinator.non_empty_string
          end

          # `Float#to_s` / `Float#inspect` (#993) on a `FloatRange` receiver. `min` / `canonical_max` both
          # finite (Ruby's own `Float#finite?`, the same check {MethodDispatcher::ConstantFolding}'s
          # `float_range_finite` fold uses) is exactly a finiteness proof: no bounded range contains `NaN`,
          # and finite bounds rule out both infinities too. `finite-float` satisfies it, as does any
          # narrower bounded sub-range and the `f.finite?` truthy-edge narrowing (ADR-109 WD5) that
          # produces `finite-float` — but `Float[0.0..]` does NOT, because its endless upper bound is
          # `Float::INFINITY`.
          def dispatch_float_range(range, method_name, args)
            return nil unless args.empty?
            return nil unless %i[to_s inspect].include?(method_name)

            if range.min.finite? && range.canonical_max.finite?
              Type::Combinator.numeric_string
            else
              Type::Combinator.non_empty_string
            end
          end

          # `Array[T]#compact` — `compact` removes every `nil` element, so the result element type is `T`
          # with its `nil` constituent stripped (`Array[Node?]#compact` → `Array[Node]`). Mirrors the
          # `Tuple#compact` constant fold for the generic element case. Declines when the receiver carries
          # no type argument (the RBS `Array[untyped]` answer is already maximal) or when `T` has no `nil`
          # constituent to remove (the result equals the receiver, so the RBS tier's answer is already
          # precise).
          def array_nominal_compact(nominal, args)
            return nil unless args.empty?

            element = nominal.type_args&.first
            return nil if element.nil?

            stripped = strip_nil_constituent(element)
            return nil if stripped.equal?(element)

            Type::Combinator.nominal_of("Array", type_args: [stripped])
          end

          # Removes the `nil` constituent from a (possibly union) type, returning the same object when
          # there is nothing to remove so callers can detect the no-op cheaply. Kept local to the dispatch
          # tier to avoid a dependency on the narrowing module.
          def strip_nil_constituent(type)
            case type
            when Type::Constant
              type.value.nil? ? Type::Combinator.bot : type
            when Type::Nominal
              type.class_name == "NilClass" ? Type::Combinator.bot : type
            when Type::Union
              kept = type.members.map { |m| strip_nil_constituent(m) }
              return type if kept.zip(type.members).all? { |k, m| k.equal?(m) }

              Type::Combinator.union(*kept)
            else
              type
            end
          end

          # `Array[T]#flatten` (and `flatten(depth)`). When `T` is a nested `Array[U]` nominal, one flatten
          # level yields the joined inner element type — `Array[Array[U]]#flatten` → `Array[U]`. When `T`
          # is non-nested the result is `Array[T]` unchanged (Ruby returns a copy with the same element
          # type). Multi-level nesting is handled conservatively: each level joins its element types, and a
          # `depth` argument that does not fully resolve the nesting still produces a sound superset.
          # Declines on an `Array` with no type argument (the RBS `Array[untyped]` answer is already as
          # precise as we can be) and on a non-static depth argument.
          def array_nominal_flatten(nominal, args)
            element = nominal.type_args&.first
            return nil if element.nil?

            depth = tuple_flatten_depth(args)
            return nil if depth == :decline

            flattened = flatten_nominal_element(element, depth)
            Type::Combinator.nominal_of("Array", type_args: [flattened])
          end

          # Resolves the element type of a flattened `Array[element]`. Each `Array[U]` nesting level
          # contributes `U`; the per-level element types are unioned. `depth < 0` recurses without bound;
          # `depth == 0` stops (Ruby's `flatten(0)` is a no-op copy and returns the element unchanged).
          #
          # Issue #2427 — a `Tuple` element is an Array too and contributes the union of its own elements, each
          # flattened one level deeper, and so does a `Tuple` member of a `Union` element. `ARGV.map { |x| [x] }`
          # is `Array[[String]]`, and returning its `[String]` element unchanged made `.flatten.first.upcase`
          # report `undefined method 'upcase' for [String]` on code Ruby runs.
          #
          # A nominal `Array[U]` member of a `Union` element is kept. RBS's `String#scan(Regexp)` answers
          # `Array[String | Array[String?]]`, the `?` standing for an optional group, and flattening that member
          # turned the idiomatic `str.scan(/k = (.+)/).flatten.map(&:strip)` into a `possible-nil-receiver` for a
          # group that always matches.
          def flatten_nominal_element(element, depth)
            return element if depth.zero?

            case element
            when Type::Tuple
              Type::Combinator.union(*element.elements.map { |inner| flatten_nominal_element(inner, depth - 1) })
            when Type::Union
              Type::Combinator.union(*element.members.map do |member|
                member.is_a?(Type::Tuple) ? flatten_nominal_element(member, depth) : member
              end)
            else
              array_nominal?(element) ? flatten_nominal_element(element.type_args.first, depth - 1) : element
            end
          end

          def array_nominal?(type)
            type.is_a?(Type::Nominal) && type.class_name == "Array" && !type.type_args.nil? &&
              !type.type_args.empty?
          end

          # Arg-type-driven String binary projections for any String-typed receiver (including Nominal,
          # Refined, and Difference fallbacks). Called before the no-arg size guard so binary operators are
          # seen.
          #
          # - `String + non-empty-string` → `non-empty-string` (arg guarantees the concatenation is
          #   non-empty)
          # - `String * Constant[0]` → `Constant[""]` (every string repeated 0 times is the empty string)
          def dispatch_string_binary_from_arg(method_name, arg)
            case method_name
            when :+
              return Type::Combinator.non_empty_string if Type::Combinator.non_empty_string_compatible?(arg)
            when :*
              if arg.is_a?(Type::Constant) && arg.value.is_a?(Integer) && arg.value.zero?
                return Type::Combinator.constant_of("")
              end
            end
            nil
          end

          # Arg-type-driven Integer binary projections for any Integer-typed receiver (including Nominal,
          # Refined, and Difference fallbacks).
          #
          # - `Integer * Constant[0]` → `Constant[0]` (any integer multiplied by 0 is 0)
          def dispatch_integer_binary_from_arg(method_name, arg)
            return nil unless method_name == :*
            return nil unless arg.is_a?(Type::Constant) && arg.value.is_a?(Integer) && arg.value.zero?

            Type::Combinator.constant_of(0)
          end

          # `IntegerRange#to_s` precision (v0.1.1 Track 1 slice 5b). When the range's lower bound is
          # `>= 0`, every member is a non-negative integer and `to_s(base)` returns a digit-string with no
          # leading sign. Base 10 is Ruby's decimal-literal grammar, so the result lifts to
          # `decimal-int-string`. Signed ranges fall through entirely (the result could carry a `-` sign
          # that `decimal-int-string` alone would need a sign proof for, matching the
          # `Nominal[Integer]` tier's own signed-base-10 carve-out above).
          #
          # #1004 — every other base (a different literal, such as 8 or 16, or a value that is not
          # statically known) does NOT lift to `octal-int-string` / `hex-int-string`: those refinements'
          # predicates REQUIRE the `0o` / `0x` prefix Ruby's own `to_s(base)` never emits
          # (`64.to_s(8)` is `"100"`, `255.to_s(16)` is `"ff"` — neither has a prefix), so a producer
          # that claimed them was unsound. The floor is `non-empty-string`, same as the bare
          # `Nominal[Integer]` path (#993 / #1001) reaches for the identical reason: `to_s(base)` is
          # total and never returns `""`.
          def dispatch_integer_range(range, method_name, args)
            return nil unless method_name == :to_s
            return nil unless range.lower >= 0

            base = base_argument(args)
            return nil if base.nil?

            base == 10 ? Type::Combinator.decimal_int_string : Type::Combinator.non_empty_string
          end

          # `to_s` with no argument defaults to base 10. With one argument, the value MUST be a
          # `Constant<Integer>` to be statically known. Anything else (Nominal[Integer] arg, multi-arg,
          # etc.) declines.
          def base_argument(args)
            return 10 if args.empty?
            return nil unless args.size == 1

            arg = args.first
            return nil unless arg.is_a?(Type::Constant) && arg.value.is_a?(Integer)

            arg.value
          end

          # Refinement-aware projections over a `Difference[base, removed]` receiver. When the removed
          # value is the empty witness of the base (`Constant[""]` for String, `Tuple[]` for Array,
          # `HashShape{}` for Hash, `Constant[0]` for Integer), the catalog tier knows:
          #
          #   ns.size                      # positive-int
          #   ns.size == 0                 # Constant[false]   (via narrowing tier)
          #   ns.empty?                    # Constant[false]
          #   nzi.zero?                    # Constant[false]
          #
          # For any other base method, the difference is opaque to ShapeDispatch — we delegate to the base
          # nominal so the size/length tier still answers the broader `non_negative_int` envelope where
          # applicable.
          def dispatch_difference(difference, method_name, args)
            base = difference.base
            return nil unless base.is_a?(Type::Nominal)

            if difference.removes_empty_witness?
              precise = empty_removal_projection(difference, method_name, args)
              return precise if precise
            end

            dispatch_nominal_size(base, method_name, args)
          end

          # Methods on a non-empty String that preserve non-emptiness (they transform characters but never
          # reduce the string to "").
          NON_EMPTY_STRING_PRESERVING_UNARY = Set[:upcase, :downcase, :capitalize, :swapcase, :reverse].freeze
          # Methods on non-zero-int that return a non-zero-int (identity ops). Negation of a non-zero
          # integer is non-zero; `to_i`/`to_int` are identity operations on Integer.
          NON_ZERO_INT_PRESERVING_UNARY = Set[:-@, :+@, :to_i, :to_int].freeze
          private_constant :NON_EMPTY_STRING_PRESERVING_UNARY, :NON_ZERO_INT_PRESERVING_UNARY

          def empty_removal_projection(difference, method_name, args)
            base = difference.base
            return empty_removal_unary(difference, base, method_name) if args.empty?

            empty_removal_binary(difference, base, method_name, args)
          end

          def empty_removal_unary(difference, base, method_name)
            return size_returning_for_empty_removal(base, method_name) if
              %i[size length count bytesize].include?(method_name)

            predicate_result = empty_predicate_projection(base, method_name)
            return predicate_result if predicate_result

            return difference if base.class_name == "String" &&
                                 NON_EMPTY_STRING_PRESERVING_UNARY.include?(method_name)
            return non_empty_array_pop(base) if method_name == :pop

            non_zero_int_unary_projection(difference, base, method_name)
          end

          # Issue #3338 — a `pop` with no argument on `non-empty-array[T]` removes an element that is there, so it
          # answers `T` where core RBS spells `() -> E?`. `shift` / `first` / `last` / `sample` already read `E`
          # through their `%a{implicitly-returns-nil}`; `pop` carries no such annotation. The refinement itself is
          # dropped by `MutationWidening` after the call, so a second `pop` reads `T?` again. A stale fact (#3351)
          # makes this answer `T` on an array that may be empty.
          def non_empty_array_pop(base)
            return nil unless base.class_name == "Array"

            base.type_args.first
          end

          def non_zero_int_unary_projection(difference, base, method_name)
            return nil unless base.class_name == "Integer"
            return Type::Combinator.positive_int if %i[abs magnitude].include?(method_name)
            return difference if NON_ZERO_INT_PRESERVING_UNARY.include?(method_name)

            nil
          end

          def empty_removal_binary(difference, base, method_name, args)
            return empty_string_binary(difference, method_name, args) if base.class_name == "String"
            return empty_integer_binary(difference, method_name, args) if base.class_name == "Integer"

            nil
          end

          def empty_string_binary(difference, method_name, args)
            return difference if method_name == :+ && args.size == 1
            return non_empty_string_repeat(difference, args.first) if method_name == :* && args.size == 1

            nil
          end

          def empty_integer_binary(difference, method_name, args)
            return nil unless method_name == :* && args.size == 1
            return nil unless Type::Combinator.non_zero_int_compatible?(args.first)

            difference
          end

          def empty_predicate_projection(base, method_name)
            case method_name
            when :empty?
              base.class_name == "Integer" ? nil : Type::Combinator.constant_of(false)
            when :zero?
              base.class_name == "Integer" ? Type::Combinator.constant_of(false) : nil
            end
          end

          # `non-empty-string * n` result:
          # - `n == 0`  → `Constant[""]` (any string repeated 0 times is empty)
          # - `n >= 1`  → `difference` (non-empty-string stays non-empty)
          # - otherwise → nil (fall through, e.g. unknown n or non-negative-int)
          def non_empty_string_repeat(difference, arg)
            case arg
            when Type::Constant
              return nil unless arg.value.is_a?(Integer)

              return Type::Combinator.constant_of("") if arg.value.zero?
              return difference if arg.value.positive?
            when Type::IntegerRange
              return Type::Combinator.constant_of("") if arg.lower.zero? && arg.upper.zero?
              return difference if arg.lower >= 1
            end
            nil
          end

          def size_returning_for_empty_removal(base, method_name)
            return nil if base.class_name == "Integer" # Integer has no size method on Difference

            return nil unless size_selector?(base, method_name)

            Type::Combinator.positive_int
          end

          # Predicate-subset projections over a `Refined[base, predicate]` receiver. The catalogue is
          # `REFINED_STRING_PROJECTIONS`, led by the String case-normalisation pair: `s.downcase` over a
          # `lowercase-string` receiver folds to the same carrier (already lowercase), and `s.upcase` lifts a
          # `lowercase-string` to `uppercase-string`. Symmetric rules apply with the predicates swapped. Numeric-string
          # idempotence over `#downcase` / `#upcase` is also recognised because a numeric string equals its
          # own case-normalisation.
          #
          # For methods this tier does not have a refinement-specific rule for, projection delegates to
          # `dispatch_nominal_size` so size-returning calls on a `Refined[String, *]` still tighten to
          # `non_negative_int`.
          # ADR-15 Phase 4b.x — `Ractor.make_shareable` (not `.freeze`) because the keys are two-element
          # Symbol arrays whose inner arrays are unfrozen under shallow `.freeze`. Surfaced on Discourse via
          # `Ractor::IsolationError` when the dispatch loop's `REFINED_STRING_PROJECTIONS[[id, sym]]` lookup
          # ran from a worker Ractor.
          REFINED_STRING_PROJECTIONS = Ractor.make_shareable({
                                                               %i[lowercase downcase] => :refined_self,
                                                               %i[lowercase upcase] => :uppercase_string,
                                                               %i[uppercase upcase] => :refined_self,
                                                               %i[uppercase downcase] => :lowercase_string,
                                                               # `numeric-string` is the full Ruby
                                                               # numeric-literal grammar (since the predicate
                                                               # delegates to the parser). `#downcase`
                                                               # preserves it — lowercasing a literal (hex
                                                               # digits, `0X` / `E` prefixes) yields a valid
                                                               # lowercase literal — but `#upcase` does NOT:
                                                               # the rational / imaginary suffixes are
                                                               # lowercase-only (`"1r".upcase == "1R"` is not
                                                               # a literal), so `upcase` drops to the plain
                                                               # base `String` — still sound (the result is a
                                                               # String), just no longer numeric.
                                                               %i[numeric downcase] => :refined_self,
                                                               %i[numeric upcase] => :base_string,
                                                               # Digit-only strings are case-invariant; the
                                                               # prefix letters in `0o…` / `0x…` are accepted
                                                               # by the predicate in either case so the
                                                               # predicate-subset is preserved across
                                                               # `#downcase` / `#upcase` even though the
                                                               # value-set element changes.
                                                               %i[decimal_int downcase] => :refined_self,
                                                               %i[decimal_int upcase] => :refined_self,
                                                               %i[octal_int downcase] => :refined_self,
                                                               %i[octal_int upcase] => :refined_self,
                                                               %i[hex_int downcase] => :refined_self,
                                                               %i[hex_int upcase] => :refined_self,
                                                               # v0.1.1 Track 1 slice 2 — `to_i` / `to_int` on
                                                               # a `decimal-int-string` parses to an
                                                               # `Integer`. The carrier is `universal_int`,
                                                               # NOT `non-negative-int`: the predicate
                                                               # `/\A-?\d+\z/` admits a leading sign, so
                                                               # `"-7"` is a valid decimal-int-string and
                                                               # `"-7".to_i == -7 < 0`. `String#to_i` is
                                                               # total (never raises), so the projection is
                                                               # sound — just signed. `numeric-string` is
                                                               # deliberately NOT projected to `to_i` at all:
                                                               # it now spans the full numeric-literal
                                                               # grammar, so a `"1.5"` / `"2i"` inhabitant
                                                               # has a fractional or non-Integer parse — it
                                                               # falls through to the RBS `Integer`.
                                                               %i[decimal_int to_i] => :universal_int,
                                                               %i[decimal_int to_int] => :universal_int
                                                             })
          private_constant :REFINED_STRING_PROJECTIONS

          def dispatch_refined(refined, method_name, args)
            base = refined.base
            return nil unless base.is_a?(Type::Nominal)

            if base.class_name == "String" && args.empty?
              precise = refined_string_projection(refined, method_name)
              return precise if precise
            end

            dispatch_nominal_size(base, method_name, args)
          end

          def refined_string_projection(refined, method_name)
            handler = REFINED_STRING_PROJECTIONS[[refined.predicate_id, method_name]]
            return nil unless handler

            case handler
            when :refined_self then refined
            when :uppercase_string then Type::Combinator.uppercase_string
            when :lowercase_string then Type::Combinator.lowercase_string
            when :non_negative_int then Type::Combinator.non_negative_int
            when :universal_int then Type::Combinator.universal_int
            when :base_string then refined.base
            end
          end

          # Projects a method call over an `Intersection[M1, …]` receiver by collecting each member's
          # projection and combining the results. The set-theoretic identity is
          # `M(A ∩ B) ⊆ M(A) ∩ M(B)`, so the meet of the per-member projections is sound. Combining is
          # best-effort:
          #
          # - If every result is a `Type::IntegerRange`, return their bounded-integer meet (max of lower
          #   bounds, min of upper bounds). This catches the common
          #   `(non_empty_string ∩ lowercase_string).size` pattern where one member projects to
          #   `positive-int` and the other to `non-negative-int`; the meet is `positive-int`.
          # - Otherwise return the first non-nil result. A richer meet (e.g. of Difference + Refined
          #   results when both project) is left for a future slice; the carrier stays sound because every
          #   member's projection is already a superset of the true intersection.
          #
          # Returns nil when no member projects, so the caller falls through to the next dispatcher tier.
          def dispatch_intersection(intersection, method_name, args)
            results = intersection.members.filter_map do |member|
              ShapeDispatch.try_dispatch(
                CallContext.build(receiver: member, method_name: method_name, args: args)
              )
            end

            case results.size
            when 0 then nil
            when 1 then results.first
            else combine_intersection_results(results)
            end
          end

          def combine_intersection_results(results)
            return narrow_integer_ranges(results) if results.all?(Type::IntegerRange)

            results.first
          end

          # Compute the bounded-integer meet of two or more `IntegerRange` carriers. We compare via the
          # numeric `lower` / `upper` accessors (`-Float::INFINITY` / `Float::INFINITY` for the symbolic
          # ends), then map back to the symbolic-bound representation `IntegerRange.new` expects. The
          # disjoint-meet case cannot arise from sound member-wise projections but is guarded
          # defensively to keep the carrier total.
          def narrow_integer_ranges(ranges)
            numeric_low = ranges.map(&:lower).max
            numeric_high = ranges.map(&:upper).min
            return Type::Combinator.bot if numeric_low > numeric_high

            min = numeric_low == -Float::INFINITY ? Type::IntegerRange::NEG_INFINITY : numeric_low.to_i
            max = numeric_high == Float::INFINITY ? Type::IntegerRange::POS_INFINITY : numeric_high.to_i
            Type::Combinator.integer_range(min, max)
          end

          # `first` (no arg) → the first element (or `Constant[nil]` when empty). `first(n)` → a `Tuple` of
          # the leading `n` elements, the same `take`/`drop` shape via `non_negative_count_arg` (`n >= size`
          # returns the full receiver, a non-static or negative count declines to RBS).
          def tuple_first(tuple, _method_name, args)
            return tuple_first_n(tuple, args) unless args.empty?
            return Type::Combinator.constant_of(nil) if tuple.elements.empty?

            tuple.elements.first
          end

          def tuple_first_n(tuple, args)
            n = non_negative_count_arg(args)
            return nil if n.nil?

            Type::Combinator.tuple_of(*tuple.elements.first(n))
          end

          # `last` (no arg) → the last element (or `Constant[nil]` when empty). `last(n)` → a `Tuple` of the
          # trailing `n` elements, mirroring `tuple_first_n`.
          def tuple_last(tuple, _method_name, args)
            return tuple_last_n(tuple, args) unless args.empty?
            return Type::Combinator.constant_of(nil) if tuple.elements.empty?

            tuple.elements.last
          end

          def tuple_last_n(tuple, args)
            n = non_negative_count_arg(args)
            return nil if n.nil?

            Type::Combinator.tuple_of(*tuple.elements.last(n))
          end

          def tuple_size(tuple, _method_name, args)
            return nil unless args.empty?

            Type::Combinator.constant_of(tuple.elements.size)
          end

          # `tuple.count` / `tuple.count(needle)` — 0-arg mirrors `#size`; 1-arg counts elements equal to
          # `needle` (`==`) when the needle and every element are constant values or shapes (or folds to `0`
          # on `[]`).
          def tuple_count(tuple, _method_name, args)
            return Type::Combinator.constant_of(tuple.elements.size) if args.empty?
            return nil unless args.size == 1

            needle = unwrap_constant_type(args.first)
            return nil if needle.equal?(NOT_CONSTANT)
            return Type::Combinator.constant_of(0) if tuple.elements.empty?

            values = unwrap_constant_elements(tuple.elements)
            return nil if values.nil?

            Type::Combinator.constant_of(values.count { |v| v == needle })
          rescue StandardError
            nil
          end

          # `tuple.empty?` — folds to a precise bool from the tuple's known arity.
          # rubocop:disable Style/ReturnNilInPredicateMethodDefinition
          def tuple_empty?(tuple, _method_name, args)
            return nil unless args.empty?

            Type::Combinator.constant_of(tuple.elements.empty?)
          end

          # `tuple.any?` (no-arg, no-block) — empty tuple → false, non-empty → true. The block / arg forms
          # flow through `BlockFolding` and the RBS tier.
          def tuple_any?(tuple, _method_name, args)
            return nil unless args.empty?

            Type::Combinator.constant_of(!tuple.elements.empty?)
          end

          # `tuple.all?` (no-arg, no-block) — true for empty tuple (vacuous truth) AND for non-empty tuples
          # whose every element is provably truthy. Mixed / unknown element truthiness declines so the RBS
          # / BlockFolding tiers can still answer.
          def tuple_all?(tuple, _method_name, args)
            return nil unless args.empty?
            return Type::Combinator.constant_of(true) if tuple.elements.empty?

            decision = tuple_predicate_truthiness(tuple, all: true)
            return nil if decision.nil?

            Type::Combinator.constant_of(decision)
          end

          # `tuple.none?` (no-arg, no-block) — true when every element is provably falsey, false when any
          # element is provably truthy. Empty tuple folds to true (vacuous).
          def tuple_none?(tuple, _method_name, args)
            return nil unless args.empty?
            return Type::Combinator.constant_of(true) if tuple.elements.empty?

            decision = tuple_predicate_truthiness(tuple, all: false)
            return nil if decision.nil?

            Type::Combinator.constant_of(decision)
          end

          # `tuple.include?(needle)` — folds to a precise bool when the needle and elements are constant
          # scalars or constant nested Tuple / HashShape values. If any element matches the needle's value
          # the answer is `Constant[true]`; if every element is constant and structurally distinct from the
          # needle the answer is `Constant[false]`.
          def tuple_include?(tuple, _method_name, args)
            return nil unless args.size == 1

            needle = unwrap_constant_type(args.first)
            return nil if needle.equal?(NOT_CONSTANT)
            return Type::Combinator.constant_of(false) if tuple.elements.empty?

            return Type::Combinator.constant_of(true) if any_element_matches?(tuple.elements, needle)
            return Type::Combinator.constant_of(false) unless unwrap_constant_elements(tuple.elements).nil?

            nil
          end
          # rubocop:enable Style/ReturnNilInPredicateMethodDefinition

          # `tuple.sum` / `tuple.sum(init)` — when every element is a numeric Constant (and optional `init`
          # is a numeric Constant), fold to `Constant[sum]`; when every element and `init` are String
          # Constants, fold to `Constant[sum]` within `TUPLE_JOIN_BYTE_LIMIT`.
          def tuple_sum(tuple, _method_name, args)
            return tuple_sum_with_init(tuple, args.first) if args.size == 1
            return nil unless args.empty?
            return Type::Combinator.constant_of(0) if tuple.elements.empty?

            values = constant_numeric_values(tuple.elements)
            return nil if values.nil?

            Type::Combinator.constant_of(values.sum)
          rescue StandardError
            nil
          end

          def tuple_sum_with_init(tuple, init)
            return nil unless init.is_a?(Type::Constant)
            return tuple_sum_with_string_init(tuple, init.value) if init.value.is_a?(String)
            return nil unless init.value.is_a?(Numeric)
            return init if tuple.elements.empty?

            values = constant_numeric_values(tuple.elements)
            return nil if values.nil?

            Type::Combinator.constant_of(values.sum(init.value))
          rescue StandardError
            nil
          end

          def tuple_sum_with_string_init(tuple, init_str)
            values = constant_values(tuple.elements)
            return nil if values.nil? || !values.all?(String)
            return nil if values.sum(&:bytesize) + init_str.bytesize > TUPLE_JOIN_BYTE_LIMIT

            result = values.sum(init_str)
            return nil if result.bytesize > TUPLE_JOIN_BYTE_LIMIT

            Type::Combinator.constant_of(result)
          rescue StandardError
            nil
          end

          # `tuple.join(sep = "")` — fold to the joined `Constant[String]` when every element is a
          # constant scalar or nested constant Tuple and the separator is absent or a `Constant[String]`.
          # Capped at `TUPLE_JOIN_BYTE_LIMIT`.
          def tuple_join(tuple, _method_name, args)
            sep = tuple_join_separator(args)
            return nil if sep.nil?

            values = unwrap_constant_elements(tuple.elements)
            return nil if values.nil?

            result = values.join(sep)
            return nil if result.bytesize > TUPLE_JOIN_BYTE_LIMIT

            Type::Combinator.constant_of(result)
          rescue StandardError
            nil
          end

          # The join separator: `""` for the no-arg form, the value of a single `Constant[String]` arg, or
          # `nil` to decline.
          def tuple_join_separator(args)
            return "" if args.empty?
            return nil unless args.size == 1

            arg = args.first
            return nil unless arg.is_a?(Type::Constant) && arg.value.is_a?(String)

            arg.value
          end

          # `tuple.inspect` / `tuple.to_s` (`Array#to_s` is an exact alias of `Array#inspect`) — folds when
          # every element is a constant scalar or nested constant Tuple / HashShape, by reconstructing the
          # Ruby Array and calling the REAL `inspect` so the analyzer's Ruby (4.0.x's `Array#inspect` format)
          # is matched rather than re-derived. Capped at `TUPLE_JOIN_BYTE_LIMIT` like `#join`.
          def tuple_inspect(tuple, _method_name, args)
            return nil unless args.empty?

            values = unwrap_constant_elements(tuple.elements)
            return nil if values.nil?

            result = values.inspect
            return nil if result.bytesize > TUPLE_JOIN_BYTE_LIMIT

            Type::Combinator.constant_of(result)
          rescue StandardError
            nil
          end

          # `tuple * n` — a `Constant[String]` argument is `Array#*`'s join-alias form (identical semantics
          # to `#join`); a `Constant[Integer]` argument is repetition. Any other argument shape (2+ args,
          # `Dynamic`, `Float`, no args) declines so the RBS / alias-pass tier answers — for the Integer
          # case that tier already gives a decent union-of-elements `Array[...]` answer, so a decline here
          # is not a regression.
          def tuple_star(tuple, _method_name, args)
            return nil unless args.size == 1

            arg = args.first
            return nil unless arg.is_a?(Type::Constant)

            case arg.value
            when String then tuple_join(tuple, :join, args)
            when Integer then tuple_repeat(tuple, arg.value)
            end
          end

          # `tuple * n` repetition. `n == 0` folds to the empty Tuple (any array repeated 0 times is `[]`,
          # even for an unbounded/empty receiver). A negative `n` declines — `Array#*` raises
          # `ArgumentError` at runtime, so no fold should invent a value for it (same fail-soft discipline
          # every other handler in this catalogue follows). The result element count is capped at
          # `MAX_SET_OPERATION_SIZE` (64) — the same element-count-cap convention as
          # `ShellwordsFolding::SHELLWORDS_SPLIT_LIMIT` / `RegexpFolding`'s `Regexp.union` cap / the Tuple
          # set operations above, reused rather than minting a second constant with the same value.
          def tuple_repeat(tuple, count)
            return nil if count.negative?
            return Type::Combinator.tuple_of if count.zero?

            total = tuple.elements.size * count
            return nil if total > MAX_SET_OPERATION_SIZE

            Type::Combinator.tuple_of(*(tuple.elements * count))
          end

          # `tuple.min` / `tuple.max` — fold when every element is a constant whose values share a
          # Ruby-comparable domain. Empty tuples fold to `Constant[nil]`. The 1-arg `min(n)` / `max(n)`
          # form folds to a `Tuple` of the n edge-most values in Ruby's order (`min(n)` ascending, `max(n)`
          # descending) — the n-arg sibling of `first(n)`.
          def tuple_min(tuple, _method_name, args)
            tuple_minmax(tuple, args, :min)
          end

          def tuple_max(tuple, _method_name, args)
            tuple_minmax(tuple, args, :max)
          end

          def tuple_minmax(tuple, args, edge)
            return tuple_minmax_n(tuple, args.first, edge) unless args.empty?
            return Type::Combinator.constant_of(nil) if tuple.elements.empty?

            values = unwrap_constant_elements(tuple.elements)
            return nil if values.nil?

            result = values.public_send(edge)
            lift_constant_value(result)
          rescue StandardError
            nil
          end

          # `tuple.min(n)` / `tuple.max(n)` — a `Tuple` of the n edge-most element values, delegating to
          # Ruby's `Array#min` / `#max` for the ordering. Declines on a non-static / negative count or
          # non-Constant elements. The result is bounded by the tuple's known arity, so no extra size cap
          # is needed.
          def tuple_minmax_n(tuple, arg, edge)
            return nil unless arg.is_a?(Type::Constant) && arg.value.is_a?(Integer)
            return nil if arg.value.negative?

            values = unwrap_constant_elements(tuple.elements)
            return nil if values.nil?

            picked = values.public_send(edge, arg.value)
            Type::Combinator.tuple_of(*picked.map { |v| lift_constant_value(v) })
          rescue StandardError
            nil
          end

          # `tuple.minmax` — the `[min, max]` pair as a 2-slot `Tuple`, mirroring the `Range#minmax` fold.
          # Every element must be constant and the values must Ruby-compare; an empty tuple folds to
          # `Tuple[nil, nil]` (Ruby's `[].minmax`), incomparable mixed-class values decline.
          def tuple_minmax_pair(tuple, _method_name, args)
            return nil unless args.empty?

            if tuple.elements.empty?
              nil_const = Type::Combinator.constant_of(nil)
              return Type::Combinator.tuple_of(nil_const, nil_const)
            end

            values = unwrap_constant_elements(tuple.elements)
            return nil if values.nil?

            low, high = values.minmax
            Type::Combinator.tuple_of(
              lift_constant_value(low),
              lift_constant_value(high)
            )
          rescue StandardError
            nil
          end

          # `tuple.sort` — every element must be constant and the values must Ruby-compare. The result
          # is a Tuple with the same elements in sorted order. Comparison failures (mixed-class
          # incomparable values) decline.
          def tuple_sort(tuple, _method_name, args)
            return nil unless args.empty?
            return tuple if tuple.elements.size <= 1

            values = unwrap_constant_elements(tuple.elements)
            return nil if values.nil?

            sorted = values.sort
            Type::Combinator.tuple_of(*sorted.map { |v| lift_constant_value(v) })
          rescue StandardError
            nil
          end

          # `tuple.reverse` — independent of element shape; a tuple-precise reversed Tuple.
          def tuple_reverse(tuple, _method_name, args)
            return nil unless args.empty?

            Type::Combinator.tuple_of(*tuple.elements.reverse)
          end

          # `tuple.to_a` — Tuple is structurally identical to its to_a (Ruby returns the receiver itself
          # for an Array).
          def tuple_to_a(tuple, _method_name, args)
            return nil unless args.empty?

            tuple
          end

          # `tuple.zip(other_1, other_2, …)` — pairs the receiver's per-position elements with the
          # per-position elements of each other Tuple-shaped argument. The result is a Tuple of Tuples
          # whose arity matches the receiver: position `i` is `Tuple[receiver[i], other_1[i], other_2[i],
          # …]`. Out-of-range positions in any `other_k` contribute `Constant[nil]` (matching Ruby's
          # runtime semantics). Declines when any `other_k` is not a Tuple, since the arity is then unknown
          # and the result would be `Array[Array[…]]` — RBS already gives that answer.
          def tuple_zip(tuple, _method_name, args)
            return nil if args.size > MAX_ZIP_ARITY
            return nil unless args.all?(Type::Tuple)

            zipped = tuple.elements.each_with_index.map do |elem, i|
              positions = [elem] + args.map { |other| other.elements[i] || Type::Combinator.constant_of(nil) }
              Type::Combinator.tuple_of(*positions)
            end
            Type::Combinator.tuple_of(*zipped)
          end

          MAX_ZIP_ARITY = 8
          private_constant :MAX_ZIP_ARITY

          # `tuple.to_h` — folds when every Tuple element is itself a 2-element Tuple whose first element
          # is a `Constant` (so it can serve as a Hash key). Produces a closed `HashShape` whose entries
          # mirror the per-position pairs. Empty Tuples fold to the empty HashShape.
          def tuple_to_h(tuple, _method_name, args)
            return nil unless args.empty?
            return Type::Combinator.hash_shape_of({}) if tuple.elements.empty?

            pairs = tuple.elements.map { |e| tuple_to_h_pair(e) }
            return nil if pairs.any?(&:nil?)
            return nil unless pairs.map(&:first).uniq.size == pairs.size

            Type::Combinator.hash_shape_of(pairs.to_h)
          end

          def tuple_to_h_pair(element)
            return nil unless element.is_a?(Type::Tuple)
            return nil unless element.elements.size == 2

            key = element.elements[0]
            value = element.elements[1]
            return nil unless key.is_a?(Type::Constant)

            [key.value, value]
          end

          # `tuple.to_set` — folds to `Constant[Set]` when every element is a `Constant`, matching
          # `Set[...]` / `Set.new([...])`. Non-constant elements decline so RBS keeps `Set[Elem]`.
          def tuple_to_set(tuple, _method_name, args)
            return nil unless args.empty?

            values = constant_values(tuple.elements)
            return nil if values.nil?

            Type::Combinator.constant_of(::Set.new(values))
          rescue StandardError
            nil
          end

          # `tuple.values_at(i1, i2, ...)` — returns a Tuple of per-index / per-range elements. Each
          # argument must be a `Constant[Integer]` or a `Constant[Range]` with integer/endless/beginless
          # endpoints. Out-of-range positive indices fill with `Constant[nil]`, mirroring Ruby's runtime
          # behaviour. Declines when any argument is non-static, raises `RangeError`, or exceeds
          # `MAX_SET_OPERATION_SIZE`.
          def tuple_values_at(tuple, _method_name, args)
            return nil if args.empty? || args.size > MAX_SET_OPERATION_SIZE

            raw_args = args.map do |arg|
              return nil unless arg.is_a?(Type::Constant) && values_at_selector?(arg.value)

              arg.value
            end
            picked = tuple.elements.values_at(*raw_args)
            return nil if picked.size > MAX_SET_OPERATION_SIZE

            Type::Combinator.tuple_of(*picked.map { |elem| elem || Type::Combinator.constant_of(nil) })
          rescue StandardError
            nil
          end

          def values_at_selector?(value)
            return true if value.is_a?(Integer)
            return false unless value.is_a?(Range) && integer_range?(value)

            !(value.end.is_a?(Integer) && value.end > MAX_SET_OPERATION_SIZE)
          end

          # `tuple.fetch_values(i1, i2, ...)` — returns a Tuple of per-index elements when every argument
          # is an in-bounds `Constant[Integer]`; an out-of-range or non-static index declines so RBS handles
          # the possible `IndexError`.
          def tuple_fetch_values(tuple, _method_name, args)
            values = args.map do |arg|
              return nil unless arg.is_a?(Type::Constant) && arg.value.is_a?(Integer)

              idx = normalise_index(arg.value, tuple.elements.size)
              return nil unless idx

              tuple.elements[idx]
            end

            Type::Combinator.tuple_of(*values)
          end

          # `tuple.assoc(needle)` / `tuple.rassoc(needle)` — scans inner Tuples in declaration order for a
          # constant match at slot 0 (`assoc`) or slot 1 (`rassoc`). Known non-array scalars/hashes/ranges
          # are skipped, while an earlier non-constant slot or opaque element declines.
          def tuple_assoc(tuple, _method_name, args)
            tuple_slot_lookup(tuple, args, slot_index: 0)
          end

          def tuple_rassoc(tuple, _method_name, args)
            tuple_slot_lookup(tuple, args, slot_index: 1)
          end

          def tuple_slot_lookup(tuple, args, slot_index:)
            return nil unless args.size == 1

            needle = unwrap_constant_type(args.first)
            return nil if needle.equal?(NOT_CONSTANT)

            tuple.elements.each do |elem|
              next if non_array_shape?(elem)
              return nil unless elem.is_a?(Type::Tuple)

              match = tuple_slot_match(elem, needle, slot_index)
              return nil if match == :decline
              return elem if match
            end

            Type::Combinator.constant_of(nil)
          rescue StandardError
            nil
          end

          def non_array_shape?(elem)
            elem.is_a?(Type::Constant) || elem.is_a?(Type::HashShape) ||
              elem.is_a?(Type::IntegerRange) || elem.is_a?(Type::FloatRange)
          end

          def tuple_slot_match(elem, needle, slot_index)
            return false if elem.elements.size <= slot_index

            slot = unwrap_constant_type(elem.elements[slot_index])
            return :decline if slot.equal?(NOT_CONSTANT)

            slot == needle
          end

          # `tuple.tally` — returns a closed `HashShape` of `value => Constant[count]` when every element
          # is a `Constant` whose value is a valid static HashShape key.
          def tuple_tally(tuple, _method_name, args)
            return nil unless args.empty?

            values = constant_values(tuple.elements)
            return nil if values.nil?
            return nil unless values.all? { |v| static_shape_key?(v) }

            counts = values.tally.transform_values { |n| Type::Combinator.constant_of(n) }
            Type::Combinator.hash_shape_of(counts)
          end

          # `tuple.transpose` — transposes a Tuple of equal-length Tuples into a Tuple of Tuples.
          def tuple_transpose(tuple, _method_name, args)
            return nil unless args.empty?
            return tuple if tuple.elements.empty?
            return nil unless tuple.elements.all?(Type::Tuple)

            width = tuple.elements.first.elements.size
            return nil unless tuple.elements.all? { |row| row.elements.size == width }

            transposed = tuple.elements.map(&:elements).transpose
            Type::Combinator.tuple_of(*transposed.map { |col| Type::Combinator.tuple_of(*col) })
          end

          # `tuple.product(other_1, ...)` — Cartesian product of Tuples, bounded by
          # `MAX_SET_OPERATION_ARITY` and `MAX_SET_OPERATION_SIZE`.
          def tuple_product(tuple, _method_name, args)
            return nil if args.size > MAX_SET_OPERATION_ARITY
            return nil unless args.all?(Type::Tuple)

            total = args.reduce(tuple.elements.size) { |acc, other| acc * other.elements.size }
            return nil if total > MAX_SET_OPERATION_SIZE
            return Type::Combinator.tuple_of if total.zero?

            pairs = tuple.elements.product(*args.map(&:elements))
            Type::Combinator.tuple_of(*pairs.map { |row| Type::Combinator.tuple_of(*row) })
          end

          # `tuple.pack(template)` — folds to `Constant[String]` when all elements and template are
          # `Constant` (excluding non-deterministic pointer directives `p`/`P` and numeric counts or offsets
          # whose sum exceeds `TUPLE_JOIN_BYTE_LIMIT`), capped at `TUPLE_JOIN_BYTE_LIMIT`.
          def tuple_pack(tuple, _method_name, args)
            return nil unless args.size == 1

            template = args.first
            return nil unless template.is_a?(Type::Constant) && template.value.is_a?(String)
            return nil if template.value.bytesize > TUPLE_JOIN_BYTE_LIMIT
            return nil if template.value.match?(/[pP]/)
            return nil if pack_count_exceeds_limit?(template.value)

            values = constant_values(tuple.elements)
            return nil if values.nil?

            result = values.pack(template.value)
            return nil if result.bytesize > TUPLE_JOIN_BYTE_LIMIT

            Type::Combinator.constant_of(result)
          rescue StandardError
            nil
          end

          def pack_count_exceeds_limit?(template)
            total = 0
            template.scan(/\d+/) do |digits|
              total += digits.to_i
              return true if total > TUPLE_JOIN_BYTE_LIMIT
            end
            false
          end

          # `at(n)` — the strict single-Integer accessor. Deliberately NOT an alias of {#tuple_index}: `[]`
          # and `slice` accept a Range or a `(start, length)` pair, while `Array#at` raises `ArgumentError`
          # on anything but one Integer, and a fold must never invent a value for a call that raises.
          #
          # An out-of-range index declines rather than folding to `Constant[nil]`, matching {#tuple_index}.
          # Ruby really does return nil there, so the fold would be correct — but it would also turn a
          # receiver the RBS tier types as `Elem?` into a proven nil, newly surfacing diagnostics on code
          # that may be guarded in ways a shape cannot see. Precision that fires a new diagnostic is a
          # separate decision from precision that removes a `Dynamic` (#121).
          def tuple_at(tuple, _method_name, args)
            return nil unless args.size == 1
            return nil unless args.first.is_a?(Type::Constant) && args.first.value.is_a?(Integer)

            tuple.elements[args.first.value]
          end

          # `a & b` / `a.intersection(b, ...)`, `a | b` / `a.union(...)`, `a - b` / `a.difference(...)`.
          # Every set operation is evaluated by running Ruby's own operator over the unwrapped values, which
          # is the only way to reproduce its `eql?` / `hash` semantics exactly — `[1] & [1.0]` is empty even
          # though `1 == 1.0`, so an equality-based reimplementation would fold the wrong answer.
          def tuple_intersection(tuple, method_name, args)
            return tuple if method_name == :intersection && args.empty?

            set_operation(tuple, args) { |values, others| others.reduce(values, :&) }
          end

          def tuple_union(tuple, method_name, args)
            return tuple_zero_arg_union(tuple) if method_name == :union && args.empty?

            set_operation(tuple, args) { |values, others| others.reduce(values, :|) }
          end

          def tuple_zero_arg_union(tuple)
            return tuple if tuple.elements.size <= 1

            values = unwrap_constant_elements(tuple.elements)
            return nil if values.nil?

            result = values.union
            return nil if result.size > MAX_SET_OPERATION_SIZE

            Type::Combinator.tuple_of(*result.map { |value| lift_constant_value(value) })
          end

          def tuple_difference(tuple, method_name, args)
            return tuple if method_name == :difference && args.empty?

            set_operation(tuple, args) { |values, others| others.reduce(values, :-) }
          end

          # `a.intersect?(b)` — the predicate form, `Constant[bool]`. `nil` is the decline signal every
          # handler shares, not a boolean answer, so the predicate-return cop is disabled as it is for the
          # other `?`-named handlers above.
          # rubocop:disable Style/ReturnNilInPredicateMethodDefinition
          def tuple_intersect?(tuple, _method_name, args)
            result = set_operation(tuple, args) { |values, others| others.reduce(values, :&) }
            return nil if result.nil?

            Type::Combinator.constant_of(!result.elements.empty?)
          end

          # Shared body for the set operations: unwrap the receiver and every Tuple argument, hand the raw
          # values to `block`, and lift the result back. Declines unless every element on both sides is a
          # constant scalar or constant nested Tuple / HashShape (an unknown element makes membership
          # undecidable) and every argument is a `Tuple`.
          def set_operation(tuple, args)
            return nil if args.empty? || args.size > MAX_SET_OPERATION_ARITY

            values = unwrap_constant_elements(tuple.elements)
            return nil if values.nil?

            others = args.map do |arg|
              return nil unless arg.is_a?(Type::Tuple)

              unwrap_constant_elements(arg.elements) || (return nil)
            end
            result = yield(values, others)
            return nil if result.size > MAX_SET_OPERATION_SIZE

            Type::Combinator.tuple_of(*result.map { |value| lift_constant_value(value) })
          end

          # An argument list longer than this, or a result wider than this, declines to the RBS tier rather
          # than materialising an unbounded Tuple — the same discipline as {MAX_ZIP_ARITY} / the join cap.
          MAX_SET_OPERATION_ARITY = 8
          MAX_SET_OPERATION_SIZE = 64
          private_constant :MAX_SET_OPERATION_ARITY, :MAX_SET_OPERATION_SIZE

          # `one?` with no block and no pattern — `Constant[bool]` of "exactly one truthy element". Only
          # `Constant` elements have decidable truthiness, and the block / pattern forms defer.
          def tuple_one?(tuple, _method_name, args)
            return nil unless args.empty?

            values = constant_values(tuple.elements)
            return nil if values.nil?

            Type::Combinator.constant_of(values.one? { |value| value })
          end
          # rubocop:enable Style/ReturnNilInPredicateMethodDefinition

          # `tuple + other` — concatenates two Tuples. Both sides must be `Type::Tuple`. Returns a new
          # Tuple whose elements are those of the receiver followed by those of the argument.
          def tuple_concat(tuple, _method_name, args)
            return nil unless args.size == 1

            other = args.first
            return nil unless other.is_a?(Type::Tuple)

            Type::Combinator.tuple_of(*tuple.elements, *other.elements)
          end

          # `tuple.compact` — removes every element that is `Constant[nil]`. When every element is a
          # `Constant` the nil set is decidable and the result is the exact Tuple of the kept elements.
          # Otherwise an element that may be nil leaves the arity unknown, so the result is `Array[E]` with
          # `E` the elements' union minus its `nil` constituent (#2519) — never a fixed-arity Tuple. When
          # no element carries a `nil` constituent there is nothing to strip and the method declines so
          # the RBS tier answers (an element such as `Dynamic[top]` may still be nil at runtime, so the
          # Tuple is not kept either).
          def tuple_compact(tuple, _method_name, args)
            return nil unless args.empty?

            if tuple.elements.all?(Type::Constant)
              kept = tuple.elements.reject { |e| e.value.nil? }
              return Type::Combinator.tuple_of(*kept)
            end

            tuple_compact_widened(tuple.elements)
          end

          def tuple_compact_widened(elements)
            stripped = elements.map { |e| strip_nil_constituent(e) }
            return nil if stripped.zip(elements).all? { |s, e| s.equal?(e) }

            element = Type::Combinator.union(*stripped)
            return Type::Combinator.tuple_of if element.is_a?(Type::Bot)

            Type::Combinator.nominal_of("Array", type_args: [element])
          end

          # `uniq` (no block) → `Tuple` of the first occurrence of each distinct value. Folds only when
          # every element is a constant scalar or constant nested Tuple / HashShape so `eql?` identity is
          # decidable; the block form defers.
          def tuple_uniq(tuple, _method_name, args)
            return nil unless args.empty?

            values = unwrap_constant_elements(tuple.elements)
            return nil if values.nil?

            seen = {}
            kept = tuple.elements.zip(values).each_with_object([]) do |(element, value), acc|
              next if seen.key?(value)

              seen[value] = true
              acc << element
            end
            Type::Combinator.tuple_of(*kept)
          end

          # `index(obj)` / `find_index(obj)` → `Constant[Integer]` of the first element equal to `obj`,
          # `Constant[nil]` when none match. Folds only for the argument form (the block form defers) when
          # every element AND the argument are constant (decidable equality).
          def tuple_find_index(tuple, _method_name, args)
            constant_index(tuple, args) { |values, needle| values.index { |v| v == needle } }
          end

          # `tuple.flatten` / `tuple.flatten(depth)` — recursively flattens nested Tuple elements into a
          # single Tuple. With no argument the flatten is unbounded (matching Ruby's `Array#flatten`); a
          # `Constant[Integer]` depth bounds it. Non-Tuple elements (scalars, `Array[T]` nominals, …) pass
          # through unchanged at their level. A non-static depth argument (or a non-Integer one) declines
          # so RBS answers.
          def tuple_flatten(tuple, _method_name, args)
            depth = tuple_flatten_depth(args)
            return nil if depth == :decline

            Type::Combinator.tuple_of(*flatten_elements(tuple.elements, depth))
          end

          # Returns the requested flatten depth: `-1` for the no-arg (unbounded) form, the Integer for a
          # `Constant[Integer]` argument, or `:decline` for any non-static / wrong-arity argument shape.
          def tuple_flatten_depth(args)
            return -1 if args.empty?
            return :decline unless args.size == 1

            arg = args.first
            return arg.value if arg.is_a?(Type::Constant) && arg.value.is_a?(Integer)

            :decline
          end

          # Flattens a list of element types to `depth` levels. `depth < 0` means unbounded. A Tuple
          # element is spliced in (recursing with `depth - 1`); everything else passes through at this
          # level.
          def flatten_elements(elements, depth)
            return elements if depth.zero?

            elements.flat_map do |element|
              if element.is_a?(Type::Tuple)
                flatten_elements(element.elements, depth - 1)
              else
                [element]
              end
            end
          end

          # `rindex(obj)` → the LAST matching index, same decidability gate.
          def tuple_rindex(tuple, _method_name, args)
            constant_index(tuple, args) { |values, needle| values.rindex { |v| v == needle } }
          end

          def constant_index(tuple, args)
            return nil unless args.size == 1

            needle = unwrap_constant_type(args.first)
            values = unwrap_constant_elements(tuple.elements)
            return nil if needle.equal?(NOT_CONSTANT) || values.nil?

            Type::Combinator.constant_of(yield(values, needle))
          rescue StandardError
            nil
          end

          # `tuple.take(n)` — returns the first n elements as a new Tuple. The argument must be a
          # `Constant[Integer]`. `n == 0` returns the empty Tuple, a negative `n` declines, and `n >= size`
          # returns the full receiver.
          def tuple_take(tuple, _method_name, args)
            n = non_negative_count_arg(args)
            return nil if n.nil?

            Type::Combinator.tuple_of(*tuple.elements.take(n))
          end

          # `drop(n)` → `Tuple` of every element after the first `n` (mirror of `take`; `n >= size` → empty
          # Tuple).
          def tuple_drop(tuple, _method_name, args)
            n = non_negative_count_arg(args)
            return nil if n.nil?

            Type::Combinator.tuple_of(*tuple.elements.drop(n))
          end

          # `rotate` (no arg → 1) / `rotate(n)` → `Tuple` of the elements cyclically shifted left by `n`
          # (`Array#rotate` handles negative and out-of-range `n` by modulo, so any Integer arg folds).
          def tuple_rotate(tuple, _method_name, args)
            count =
              if args.empty?
                1
              else
                arg = args.size == 1 ? args.first : nil
                return nil unless arg.is_a?(Type::Constant) && arg.value.is_a?(Integer)

                arg.value
              end
            Type::Combinator.tuple_of(*tuple.elements.rotate(count))
          end

          # Unwraps a single non-negative `Constant[Integer]` count argument (the `take` / `drop` /
          # `first(n)` / `last(n)` shape). Returns the Integer, or nil to defer (wrong arity, non-constant,
          # non-Integer, or negative — `Array#take`/`#drop` raise on negative counts).
          def non_negative_count_arg(args)
            return nil unless args.size == 1

            arg = args.first
            return nil unless arg.is_a?(Type::Constant) && arg.value.is_a?(Integer)
            return nil if arg.value.negative?

            arg.value
          end

          # Returns `true` / `false` if every element's truthiness agrees, nil for mixed-or-unknown shapes.
          # `all: true` checks every element is truthy; `all: false` checks every element is falsey.
          def tuple_predicate_truthiness(tuple, all:)
            samples = tuple.elements.map { |e| element_truthiness(e) }
            return nil if samples.any?(:unknown)

            if all
              samples.all?(:truthy)
            else
              samples.all?(:falsey)
            end
          end

          def element_truthiness(type)
            return :unknown unless type.is_a?(Type::Constant)

            falsey = type.value.nil? || type.value == false
            falsey ? :falsey : :truthy
          end

          def any_element_matches?(elements, value)
            elements.any? do |e|
              unwrapped = unwrap_constant_type(e)
              !unwrapped.equal?(NOT_CONSTANT) && unwrapped == value
            end
          end

          NOT_CONSTANT = Object.new.freeze
          private_constant :NOT_CONSTANT

          # Unwraps a `Type::Constant`, a `Type::Tuple` of recursively constant elements, or a closed
          # required-only `Type::HashShape` of recursively constant values into its plain Ruby value, or
          # `NOT_CONSTANT` when any part is non-constant.
          def unwrap_constant_type(type)
            case type
            when Type::Constant
              type.value
            when Type::Tuple
              values = unwrap_constant_elements(type.elements)
              values.nil? ? NOT_CONSTANT : values
            when Type::HashShape
              unwrap_constant_hash_shape(type)
            else
              NOT_CONSTANT
            end
          end

          def unwrap_constant_hash_shape(shape)
            return NOT_CONSTANT unless shape.closed? && shape.optional_keys.empty?

            pairs = {}
            shape.pairs.each do |k, v|
              unwrapped = unwrap_constant_type(v)
              return NOT_CONSTANT if unwrapped.equal?(NOT_CONSTANT)

              pairs[k] = unwrapped
            end
            pairs
          end

          def unwrap_constant_elements(elements)
            elements.map do |elem|
              val = unwrap_constant_type(elem)
              return nil if val.equal?(NOT_CONSTANT)

              val
            end
          end

          def lift_constant_value(value)
            case value
            when Array
              Type::Combinator.tuple_of(*value.map { |v| lift_constant_value(v) })
            when Hash
              Type::Combinator.hash_shape_of(value.transform_values { |v| lift_constant_value(v) })
            else
              Type::Combinator.constant_of(value)
            end
          end

          # Per-element Constant value extraction. Returns nil when any element is non-Constant, so the
          # caller can decline.
          def constant_values(elements)
            return nil unless elements.all?(Type::Constant)

            elements.map(&:value)
          end

          def constant_numeric_values(elements)
            values = constant_values(elements)
            return nil if values.nil?
            return nil unless values.all?(Numeric)

            values
          end

          # `tuple[i]`, `tuple[range]`, `tuple[start, length]`, and `tuple.fetch(i)` for static arguments.
          # Out-of-range single indices still fall through because the same handler serves `fetch`, while
          # statically nil slices can be represented precisely for `[]`.
          # `[]` and its exact alias `slice` share the index / Range / start-length folding. `fetch` routes
          # here too but stays integer-index-only: the Range and start-length branches gate on this
          # selector set, which `fetch` is deliberately not in.
          SLICE_SELECTORS = Set[:[], :slice].freeze
          private_constant :SLICE_SELECTORS

          def tuple_index(tuple, method_name, args)
            case args.size
            when 1 then tuple_single_index(tuple, method_name, args.first)
            when 2 then tuple_start_length_slice(tuple, method_name, args)
            end
          end

          def tuple_single_index(tuple, method_name, arg)
            return nil unless arg.is_a?(Type::Constant)

            value = arg.value
            return tuple_range_slice(tuple, value) if SLICE_SELECTORS.include?(method_name) && value.is_a?(Range)
            return nil unless value.is_a?(Integer)

            idx = normalise_index(value, tuple.elements.size)
            return nil unless idx

            tuple.elements[idx]
          end

          def tuple_start_length_slice(tuple, method_name, args)
            return nil unless SLICE_SELECTORS.include?(method_name)

            start, length = args
            return nil unless start.is_a?(Type::Constant) && length.is_a?(Type::Constant)
            return nil unless start.value.is_a?(Integer) && length.value.is_a?(Integer)

            tuple_slice(tuple.elements[start.value, length.value])
          end

          def tuple_range_slice(tuple, range)
            return nil unless integer_range?(range)

            tuple_slice(tuple.elements[range])
          end

          def tuple_slice(elements)
            return Type::Combinator.constant_of(nil) if elements.nil?

            Type::Combinator.tuple_of(*elements)
          end

          def integer_range?(range)
            [range.begin, range.end].all? { |endpoint| endpoint.nil? || endpoint.is_a?(Integer) }
          end

          # `tuple.dig(i, ...)` with a chain of static keys/indices. Each step recurses through the
          # resolved member: a Tuple member dispatches `dig` on the remaining args, a HashShape member
          # does the same, and a `Constant[nil]` member ends the chain at `Constant[nil]` (matching Ruby's
          # `Array#dig` short-circuit on nil). Anything else along the chain falls through to the
          # projection answer so the analyzer never invents a value it cannot prove.
          def tuple_dig(tuple, _method_name, args)
            return nil if args.empty?

            step = tuple_dig_step(tuple, args.first)
            return nil if step.nil?

            chain_dig(step, args.drop(1))
          end

          def tuple_dig_step(tuple, arg)
            return nil unless arg.is_a?(Type::Constant)
            return nil unless arg.value.is_a?(Integer)

            idx = normalise_index(arg.value, tuple.elements.size)
            return Type::Combinator.constant_of(nil) if idx.nil?

            tuple.elements[idx]
          end

          # Returns the in-bounds non-negative index, or nil when the raw index falls outside
          # `[-size, size)`.
          def normalise_index(raw, size)
            adjusted = raw.negative? ? raw + size : raw
            return nil if adjusted.negative? || adjusted >= size

            adjusted
          end

          def hash_size(shape, _method_name, args)
            return nil unless args.empty?
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?

            Type::Combinator.constant_of(shape.pairs.size)
          end

          # `shape.empty?` — folds to a precise bool when the shape's emptiness is statically known. Closed
          # shapes with no optional keys have a fixed size, so empty? is `Constant[shape.pairs.empty?]`.
          # The handler returns `Type::t | nil` (nil signals "no rule, defer to next tier") so the standard
          # predicate-return rubocop rule does not apply.
          # rubocop:disable Style/ReturnNilInPredicateMethodDefinition
          def hash_empty?(shape, _method_name, args)
            return nil unless args.empty?
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?

            Type::Combinator.constant_of(shape.pairs.empty?)
          end

          # `shape.any?` (no block, no arg) — opposite of `empty?`. The block / arg forms are answered by
          # the RBS / BlockFolding tier.
          def hash_any?(shape, _method_name, args)
            return nil unless args.empty?
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?

            Type::Combinator.constant_of(!shape.pairs.empty?)
          end

          # `shape.none?` (no block, no arg) — mirror of `any?`. Folds to `Constant[shape.pairs.empty?]`
          # for closed shapes with no optional keys.
          def hash_none?(shape, _method_name, args)
            return nil unless args.empty?
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?

            Type::Combinator.constant_of(shape.pairs.empty?)
          end

          # `shape.one?` (no block, no arg) — folds to `Constant[shape.pairs.size == 1]` for a closed shape
          # with no optional keys.
          def hash_one?(shape, _method_name, args)
            return nil unless args.empty?
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?

            Type::Combinator.constant_of(shape.pairs.size == 1)
          end

          # `shape.deconstruct_keys(keys)` — Ruby's `Hash#deconstruct_keys` returns the receiver itself
          # regardless of the `keys` argument, so the precise answer is the shape unchanged.
          def hash_deconstruct_keys(shape, _method_name, args)
            return nil unless args.size == 1

            shape
          end

          # `shape.fetch_values(:a, :b, ...)` — like `values_at` but raises `KeyError` on a missing key.
          # Folds to `Tuple[V…]` only when every requested key is present; a missing key declines so the
          # RBS tier reflects the raise.
          def hash_fetch_values(shape, _method_name, args)
            return nil if args.empty?
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?

            values = []
            args.each do |arg|
              return nil unless arg.is_a?(Type::Constant)

              key = arg.value
              return nil unless static_shape_key?(key)
              return nil unless shape.pairs.key?(key)

              values << shape.pairs[key]
            end
            Type::Combinator.tuple_of(*values)
          end

          # `shape.assoc(key)` — returns `Tuple[Constant[k], V]` for a known key, `Constant[nil]` for a
          # missing key.
          def hash_assoc(shape, _method_name, args)
            return nil unless args.size == 1
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?

            arg = args.first
            return nil unless arg.is_a?(Type::Constant)

            key = arg.value
            return nil unless static_shape_key?(key)
            return Type::Combinator.constant_of(nil) unless shape.pairs.key?(key)

            Type::Combinator.tuple_of(Type::Combinator.constant_of(key), shape.pairs[key])
          end

          # `shape.rassoc(value)` — reverse of `assoc`: returns `Tuple[Constant[k], V]` for the first key
          # whose VALUE equals the argument, `Constant[nil]` when none match. Folds when every value is a
          # `Constant` so equality is decidable (mirrors `hash_key`, which returns only the key).
          def hash_rassoc(shape, _method_name, args)
            return nil unless args.size == 1
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?
            return nil unless shape.pairs.values.all?(Type::Constant)

            arg = args.first
            return nil unless arg.is_a?(Type::Constant)

            pair = shape.pairs.find { |_k, v| v.value == arg.value }
            return Type::Combinator.constant_of(nil) if pair.nil?

            Type::Combinator.tuple_of(Type::Combinator.constant_of(pair.first), pair.last)
          end

          # `shape.key(value)` — reverse lookup. Folds when every value is a `Constant` so equality is
          # decidable: returns `Constant[k]` for the first matching key, `Constant[nil]` when no value
          # matches.
          def hash_key(shape, _method_name, args)
            return nil unless args.size == 1
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?
            return nil unless shape.pairs.values.all?(Type::Constant)

            arg = args.first
            return nil unless arg.is_a?(Type::Constant)

            pair = shape.pairs.find { |_k, v| v.value == arg.value }
            Type::Combinator.constant_of(pair&.first)
          end

          # `shape.has_value?(v)` / `value?(v)` — folds to `Constant[true/false]` when every value is a
          # `Constant` (so equality is decidable) and the argument is a `Constant`.
          def hash_has_value?(shape, _method_name, args)
            return nil unless args.size == 1
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?
            return nil unless shape.pairs.values.all?(Type::Constant)

            arg = args.first
            return nil unless arg.is_a?(Type::Constant)

            found = shape.pairs.values.any? { |v| v.value == arg.value }
            Type::Combinator.constant_of(found)
          end

          # `shape.default` / `default_proc` — a closed literal `HashShape` carries no default value or proc,
          # so both fold to `Constant[nil]`. `default` accepts an optional key argument (still returns the
          # default), `default_proc` takes none — the `args.size <= 1` guard covers both.
          #
          # An open shape's `default` is `untyped`. The default is what an unseen key reads, which the known
          # values do not bound — the RBS answer `V?` would bound it by them, so `h = { a: 1 }; h.default = 0`
          # (which opens the shape, see `HashLookupMutation`) read `h.default` as `1?`. `default_proc` defers.
          def hash_default(shape, method_name, args)
            return nil unless args.size <= 1
            return Type::Combinator.constant_of(nil) if shape.closed?

            Type::Combinator.untyped if method_name == :default
          end

          # `shape < other` / `<=` / `>` / `>=` — Hash containment comparison. Both sides must be closed
          # `HashShape`s whose values are all `Constant` (so pair equality is decidable). `<` / `>` are
          # proper-subset / -superset.
          def hash_compare(shape, method_name, args)
            return nil unless args.size == 1
            return nil unless shape.closed? && shape.optional_keys.empty?

            other = args.first
            return nil unless other.is_a?(Type::HashShape)
            return nil unless other.closed? && other.optional_keys.empty?

            left = constant_pairs(shape)
            right = constant_pairs(other)
            return nil if left.nil? || right.nil?

            Type::Combinator.constant_of(hash_containment(method_name, left, right))
          end

          # Unwraps a closed shape's pairs to a plain Ruby Hash of `key => value` for value-equality
          # comparison. Returns nil when any value is not a `Constant`.
          def constant_pairs(shape)
            return nil unless shape.pairs.values.all?(Type::Constant)

            shape.pairs.transform_values(&:value)
          end

          def hash_containment(method_name, left, right)
            case method_name
            when :<  then hash_proper_subset?(left, right)
            when :<= then hash_subset?(left, right)
            when :>  then hash_proper_subset?(right, left)
            when :>= then hash_subset?(right, left)
            end
          end

          def hash_subset?(left, right)
            left.all? { |k, v| right.key?(k) && right[k] == v }
          end

          def hash_proper_subset?(left, right)
            left.size < right.size && hash_subset?(left, right)
          end

          # `shape.has_key?(k)` / `key?(k)` / `member?(k)` / `include?(k)` — folds to `Constant[true/false]`
          # when the argument is a `Constant` scalar key and the shape is closed with no optional
          # keys.
          def hash_has_key?(shape, _method_name, args)
            return nil unless args.size == 1
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?

            arg = args.first
            return nil unless arg.is_a?(Type::Constant)

            key = arg.value
            return nil unless static_shape_key?(key)

            Type::Combinator.constant_of(shape.pairs.key?(key))
          end
          # rubocop:enable Style/ReturnNilInPredicateMethodDefinition

          # `shape.keys` — returns a `Tuple[Constant<k>…]` for a closed shape with no optional keys; the
          # Tuple's arity matches the shape's per-key declaration order so downstream `tuple[i]`
          # projections stay precise.
          def hash_keys(shape, _method_name, args)
            return nil unless args.empty?
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?

            Type::Combinator.tuple_of(*shape.pairs.keys.map { |k| Type::Combinator.constant_of(k) })
          end

          # `shape.values` — returns a `Tuple[V_1, …, V_n]` for a closed shape with no optional keys, the
          # Tuple's arity matching the shape's per-key value order.
          def hash_values(shape, _method_name, args)
            return nil unless args.empty?
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?

            Type::Combinator.tuple_of(*shape.pairs.values)
          end

          # `shape.to_a` — returns a per-entry `Tuple[Tuple[K, V], …]` for a closed shape with no optional
          # keys.
          def hash_to_a(shape, _method_name, args)
            return nil unless args.empty?
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?

            entries = shape.pairs.map do |k, v|
              Type::Combinator.tuple_of(Type::Combinator.constant_of(k), v)
            end
            Type::Combinator.tuple_of(*entries)
          end

          # `shape.to_h` — Hash is structurally identical to its to_h (Ruby returns the receiver itself for
          # a Hash).
          def hash_to_h(shape, _method_name, args)
            return nil unless args.empty?

            shape
          end

          # `shape.inspect` / `shape.to_s` (`Hash#to_s` is an exact alias of `Hash#inspect`) — folds only
          # on a CLOSED shape with no optional keys (an open or partially-optional shape's real membership
          # is not fully known, so its `inspect` string is not deterministic — the same gate
          # `URIFolding#hash_form_pairs` uses for `URI.encode_www_form`'s HashShape argument) and only when
          # every value is a `Constant` ({#constant_pairs}). Reconstructs the Ruby Hash and calls the REAL
          # `inspect` so the analyzer matches Ruby 4.0.x's `{a: 1}` hash-inspect format rather than
          # re-deriving it. Capped at `TUPLE_JOIN_BYTE_LIMIT` like the Tuple sibling.
          def hash_inspect(shape, _method_name, args)
            return nil unless args.empty?
            return nil unless shape.closed? && shape.optional_keys.empty?

            pairs = constant_pairs(shape)
            return nil if pairs.nil?

            result = pairs.inspect
            return nil if result.bytesize > TUPLE_JOIN_BYTE_LIMIT

            Type::Combinator.constant_of(result)
          rescue StandardError
            nil
          end

          # `shape.invert` — swaps keys and values. Folds when every value is a `Constant` whose value is a
          # scalar the carrier accepts as a key (Symbol / String / Integer / Float / true / false / nil;
          # see {#static_shape_key?}). Duplicate values
          # would alias under inversion, so Rigor declines on collisions rather than silently dropping
          # entries.
          def hash_invert(shape, _method_name, args)
            return nil unless args.empty?
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?
            return nil unless shape.pairs.values.all?(Type::Constant)
            return nil unless shape.pairs.values.all? { |v| static_shape_key?(v.value) }

            inverted = shape.pairs.each_with_object({}) do |(k, v), acc|
              return nil if acc.key?(v.value)

              acc[v.value] = Type::Combinator.constant_of(k)
            end
            Type::Combinator.hash_shape_of(inverted)
          end

          # `shape.first` — returns the first `[k, v]` pair as a 2-Tuple, or `Constant[nil]` when the
          # shape is empty. Folds only on closed shapes with no optional keys (open shapes might
          # contribute extra keys at runtime).
          def hash_first(shape, _method_name, args)
            return nil unless args.empty?
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?
            return Type::Combinator.constant_of(nil) if shape.pairs.empty?

            key, value = shape.pairs.first
            Type::Combinator.tuple_of(Type::Combinator.constant_of(key), value)
          end

          # `shape.flatten` — flattens to `[k_1, v_1, k_2, v_2, …]` at depth 1. Closed shapes only; element
          # order matches the per-key declaration order.
          def hash_flatten(shape, _method_name, args)
            return nil unless args.empty?
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?

            elements = shape.pairs.flat_map { |k, v| [Type::Combinator.constant_of(k), v] }
            Type::Combinator.tuple_of(*elements)
          end

          # `shape.compact` — drops every entry whose value is `Constant[nil]`. Folds only when every
          # value is a `Constant` (so the drop set is decidable). Mixed-shape values decline so the RBS
          # tier widens.
          def hash_compact(shape, _method_name, args)
            return nil unless args.empty?
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?
            return nil unless shape.pairs.values.all?(Type::Constant)

            kept = shape.pairs.reject { |_k, v| v.value.nil? }
            Type::Combinator.hash_shape_of(kept)
          end

          # `shape.merge(other)` — when both sides are closed HashShape with no optional keys, fold to the
          # merged HashShape. Right-hand entries override left-hand entries on key collision (matching
          # Ruby's runtime `Hash#merge`).
          def hash_merge(shape, _method_name, args)
            return nil unless args.size == 1
            return nil unless shape.closed? && shape.optional_keys.empty?

            other = args.first
            return nil unless other.is_a?(Type::HashShape)
            return nil unless other.closed? && other.optional_keys.empty?

            Type::Combinator.hash_shape_of(shape.pairs.merge(other.pairs))
          end

          # `shape[k]` and `shape.fetch(k)` for a value-pinned scalar key. On a CLOSED shape a key outside
          # `pairs` is provably missing, and the resolution depends on the method:
          #
          # - `[]` returns `nil` at runtime; we surface `Constant[nil]` so the carrier is visible to
          #   downstream narrowing.
          # - `fetch` (no default, no block) raises `KeyError`; we let the projection answer apply because
          #   the runtime would not produce a value.
          #
          # On an `:open` shape neither applies — the key is unknown rather than missing, so both methods
          # answer the `untyped` step from {#hash_dig_step}.
          #
          # `[]` takes whatever step {#hash_dig_step} gives a computed key. `fetch` answers only literal keys
          # none of which can miss — a required declared key, or an undeclared one on an open shape — and
          # defers otherwise: a miss raises instead of reading nil, so the projection's nil-free value union
          # is already the sound answer.
          def hash_lookup(shape, method_name, args)
            return nil unless args.size == 1

            step = hash_dig_step(shape, args.first)
            return nil if step.nil?
            return step if method_name == :[]

            keys = literal_keys(args.first)
            return nil if keys.nil?
            return nil if keys.any? { |key| shape.optional_key?(key) || (shape.closed? && !shape.pairs.key?(key)) }

            step
          end

          # `shape.dig(:a, :b, ...)` with a chain of static keys. Same recursion semantics as Tuple#`dig`:
          # each step looks up the key, then `chain_dig` continues with the resolved value as the new
          # receiver. Missing keys collapse to `Constant[nil]` (Ruby's `Hash#dig` short-circuits on nil
          # too).
          def hash_dig(shape, _method_name, args)
            return nil if args.empty?

            step = hash_dig_step(shape, args.first)
            return nil if step.nil?

            chain_dig(step, args.drop(1))
          end

          # Returns the per-step value type for a HashShape lookup (or `Constant[nil]` for a known-missing
          # key), or `nil` so the caller falls through to the projection answer.
          #
          # A key outside `pairs` only resolves to `Constant[nil]` on a CLOSED shape, where `pairs` is the
          # whole key set and the runtime read provably returns nil. On an `:open` shape the key set is by
          # definition not exhausted, so an undeclared key is *unknown*, not absent — it may hold a value
          # of any type. Typing it `Constant[nil]` there would put `call.undefined-method` on the next line
          # of correct code (`payload[:undeclared].upcase`), so the open case answers `untyped`.
          #
          # A union of value-pinned keys that the shape all declares answers the union of their steps, which
          # is exact. Any other key is computed — including a union with an undeclared member, whose per-member
          # answer on a stale shape is the same lone `Constant[nil]` the empty-shape rule below refuses. On a
          # closed shape a computed key may match any declared key or none, so the step is every value plus
          # `Constant[nil]`. Deferring it instead let the projection answer the value union alone — nil-free,
          # since `RbsDispatch` reads past `Hash#[]`'s `%a{implicitly-returns-nil}` — and
          # `o = { a: 1 }; o[name] == 1` folded always-truthy. An open shape still defers: its undeclared keys
          # may hold any value. So does the empty shape: a hash read by a computed key while it looks empty is
          # one filled where the analysis did not see — a loop body's earlier iteration
          # (`h = {}; xs.each { |x| h[x] = h[x] ? h[x] + 1 : 1 }`), a cache (`(@cache ||= {})[key]`), an
          # `instance_eval`ed file — and answering `Constant[nil]` there folds its own guard always-falsey.
          def hash_dig_step(shape, arg)
            keys = literal_keys(arg)
            if keys && (keys.size == 1 || keys.all? { |key| shape.pairs.key?(key) })
              return Type::Combinator.union(*keys.map { |key| static_key_step(shape, key) })
            end
            return nil if shape.open? || shape.pairs.empty?

            Type::Combinator.union(*shape.pairs.values, Type::Combinator.constant_of(nil))
          end

          # The value-pinned keys `arg` can take — one for a scalar `Constant`, one per member for a union of
          # them — or `nil` when it can take any other value.
          def literal_keys(arg)
            members = arg.is_a?(Type::Union) ? arg.members : [arg]
            return nil unless members.all? { |member| member.is_a?(Type::Constant) && static_shape_key?(member.value) }

            members.map(&:value)
          end

          def static_key_step(shape, key)
            if shape.pairs.key?(key)
              value = shape.pairs[key]
              return value unless shape.optional_key?(key)

              return Type::Combinator.union(value, Type::Combinator.constant_of(nil))
            end

            return Type::Combinator.untyped if shape.open?

            Type::Combinator.constant_of(nil)
          end

          # `shape.values_at(:a, :b, ...)` with a list of static keys. Returns a `Tuple` whose per-position
          # values are the per-key value types (`Constant[nil]` for missing keys, mirroring Ruby's runtime
          # behaviour). A computed key takes the nil-bearing step {#hash_dig_step} gives it; the call falls
          # through when any step does (a computed key on an open or empty shape).
          def hash_values_at(shape, _method_name, args)
            return nil if args.empty?

            values = []
            args.each do |arg|
              step = hash_dig_step(shape, arg)
              return nil if step.nil?

              values << step
            end

            Type::Combinator.tuple_of(*values)
          end

          # `shape.slice(:a, :b, ...)` — returns a sub-HashShape containing only the specified keys. All
          # arguments must be `Constant` scalar keys. Keys not present in the shape are silently
          # omitted (matching Ruby's runtime semantics — no nil padding). Declines on open shapes or when
          # any argument is not a static key.
          def hash_slice(shape, _method_name, args)
            return nil if args.empty?
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?

            requested = []
            args.each do |arg|
              return nil unless arg.is_a?(Type::Constant)

              key = arg.value
              return nil unless static_shape_key?(key)

              requested << key
            end

            Type::Combinator.hash_shape_of(shape.pairs.slice(*requested))
          end

          # `shape.except(:a, :b, ...)` — returns a sub-HashShape with the specified keys removed. All
          # arguments must be `Constant` scalar keys. Keys not present in the shape are silently
          # ignored. Declines on open shapes or when any argument is not a static key.
          def hash_except(shape, _method_name, args)
            return nil if args.empty?
            return nil unless shape.closed?
            return nil unless shape.optional_keys.empty?

            excluded = {}
            args.each do |arg|
              return nil unless arg.is_a?(Type::Constant)

              key = arg.value
              return nil unless static_shape_key?(key)

              excluded[key] = true
            end

            kept = shape.pairs.reject { |k, _v| excluded.key?(k) }
            Type::Combinator.hash_shape_of(kept)
          end

          # Continues a `dig` chain after the first step. Tuple and HashShape members re-dispatch into the
          # catalogue; `Constant[nil]` short-circuits the chain (Hash#dig and Array#dig do the same at
          # runtime); an `untyped` step (an undeclared key on an open shape) keeps the whole chain
          # `untyped`, since digging further into an unknown value cannot recover a bound; anything else
          # falls through so the projection answer applies.
          def chain_dig(receiver, args)
            return receiver if args.empty?

            case receiver
            when Type::Tuple then tuple_dig(receiver, :dig, args)
            when Type::HashShape then hash_dig(receiver, :dig, args)
            when Type::Constant then receiver.value.nil? ? Type::Combinator.constant_of(nil) : nil
            when Type::Dynamic then Type::Combinator.untyped
            end
          end
        end
      end
    end
  end
end
