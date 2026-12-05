# frozen_string_literal: true

require_relative "../type"
require_relative "../effects/object_effects"

module Rigor
  module Inference
    # Issue #3553 — the floors build through {DynamicOrigin}, registered here rather than required: the effects
    # catalogue loads this file as vocabulary on the warm engine-free path (ADR-104), where no floor runs and
    # `dynamic_origin.rb` must stay unloaded. A standalone load that runs a floor loads it on first use; the engine
    # has already required it (`lib/rigor.rb`), so the registration is a no-op there.
    autoload :DynamicOrigin, File.expand_path("dynamic_origin", __dir__)

    # The element / key / value **content join** shared by every path that observes a collection
    # being content-mutated in place.
    #
    # {MutationWidening} forgets what a mutation falsified — a literal's arity, and (for a
    # slot-rewriting mutator) its value pinning. That half only ever subtracts. This module is the
    # other half: it adds back what the mutation is known to have PUT in the collection, so the
    # continuation carrier covers the mutated contents instead of only the seed's.
    #
    # Two callers share it, and they must agree:
    #
    # - the **block-capture** path (ADR-56 slice C) — `out = [0]; xs.each { |x| out << x }` types
    #   `out` as `Array[0 | Integer]`, not `Array[0]`;
    # - the **straight-line** path (issue #560) — `u = [1, 2]; u.push(6)` types `u` as
    #   `Array[1 | 2 | Integer]`, not `Array[1 | 2]`. Before the join, `u.last` read back `1 | 2`,
    #   the constant-comparison fold turned `u.last == 6` into `Constant[false]`, and a correct
    #   program drew a false `flow.always-truthy-condition`. `mail`'s ragel tables are the same root
    #   seen from the precision side: `stack = []; stack[top] = cs` widened to `Array[untyped]`
    #   where the join reads `Array[Integer]` (issue #533 item 8).
    module ContentJoin
      # Issue #3553 — the cause every `Dynamic[top]` this floor builds records: a member withheld by rule
      # ({DynamicOrigin::WITHHELD_MUTATION_FLOOR}), spelled as the literal so loading this file does not load
      # `dynamic_origin.rb`: see the `autoload` above.
      FLOOR = :withheld_mutation_floor

      # Array content-mutators that append/store ELEMENTS. The appended element type is the call's
      # argument type(s); `[]=`'s value is its LAST argument (the keys precede it). Subset of
      # {MutationWidening::ARRAY_MUTATORS}: only the element-INTRODUCING methods (removers /
      # reorderers add no new element evidence and are already covered by the arity-forget).
      ARRAY_CONTENT_ADDERS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:array_content_adders))

      # Hash content-mutators that store a key→value pair. For `[]=` / `store` the key is the first
      # argument and the value the last.
      HASH_CONTENT_ADDERS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:hash_content_adders))

      # Every method name that adds to a collection's CONTENT — the evidence the joins read, and the
      # gate the straight-line path types its arguments behind. A String carries no element
      # parameter, so it has no adders of its own; `StatementEvaluator::CONTENT_MUTATORS` adds the
      # String mutators to what its scans count.
      CONTENT_ADDERS = (ARRAY_CONTENT_ADDERS | HASH_CONTENT_ADDERS).freeze

      # The probes {#could_be_range?} passes to `accepts` — interned because the questions are
      # asked once per `[]=` index member.
      RANGE_INDEX_PROBE = Type::Combinator.nominal_of("Range")
      OBJECT_INDEX_PROBE = Type::Combinator.nominal_of("Object")
      ARRAY_PROBE = Type::Combinator.nominal_of("Array")
      private_constant :RANGE_INDEX_PROBE, :OBJECT_INDEX_PROBE, :ARRAY_PROBE

      module_function

      # The element types a single content-mutator call introduces into an Array, given the
      # per-argument types (already typed by the caller in the scope the arguments are evaluated
      # in). `concat`/`replace` take collection arguments, so their element evidence is the
      # arguments' OWN element types unioned; the `[]=` splice forms (`arr[i, n] = other` /
      # `arr[range] = other`) store their value's elements the same way and read it through the
      # same unwrap (issue #1140). The rest append the argument values directly. Returns `[]` when
      # there is no element evidence (e.g. a `<<` with no resolvable arg).
      def array_added_elements(method_name, arg_types)
        return [] if arg_types.empty?

        case method_name
        when :concat, :replace
          arg_types.flat_map { |t| collection_element_types(t) }
        when :insert
          # `insert(index, *objs)` — first arg is the position.
          arg_types.drop(1)
        when :[]=
          # `arr[i] = v` stores `v` as ONE element — the index arguments precede the value.
          # The splice forms store the value's ELEMENTS instead (issue #1140): `a[0, 2] = [1, 2]`
          # puts `Integer`s in the receiver, not an `Array[Integer]`. An index the engine cannot
          # classify (`a[x] = v` with `x` untyped, a `Range | Integer` union, or a splat that
          # may vanish inside the brackets) may be either form, so both readings join — the
          # union is a superset of the truth either way.
          case index_store_form(arg_types)
          when :splice then splice_stored_elements(arg_types.last)
          when :either then [arg_types.last] + splice_stored_elements(arg_types.last)
          else [arg_types.last]
          end
        when :fill
          # `fill(value)` — only the no-block single-value form adds a concrete element; block /
          # range forms are conservatively ignored (the arity-forget already widened the binding).
          arg_types.size == 1 ? arg_types : []
        when :<<, :push, :append, :prepend, :unshift
          arg_types
        else
          # Not an Array adder — a String mutator a content scan counted (`x.sub!("a", "b")` on an
          # `Array | String` capture): its arguments are not elements.
          []
        end
      end

      # Builds the continuation Array type from the pre-state binding and the appended element
      # types. The floor is `Array[Dynamic[top]]` (the sound empty-seed behaviour) when there is no
      # element evidence at all.
      #
      # **Every arm the seed carries survives, a `Dynamic` arm included.** A gradual seed element is
      # a statement about what the collection ALREADY holds — a parameter declared `Array[untyped]`,
      # a local seeded from a call whose signature returns the same, a literal `[x]` whose slot the
      # engine could not type — and the stores a body adds are evidence about what the body put in,
      # never about what was there first. Dropping the
      # arm once concrete evidence appeared closed a declared `Array[untyped]` parameter to
      # `Array[Integer]` under `[1, 2].each { a.push(rand(9)) }` and drew `undefined method 'upcase'`
      # on `a.first.upcase`, which the declaration licenses (issue #586).
      #
      # What this method therefore never sees is the arity-forget's OWN floor: `widen_tuple` spells
      # an empty `[]` as `Array[untyped]`, and read back through here that `untyped` would be
      # indistinguishable from a declared one. Each caller keeps that floor out at its source by
      # reading the seed from before the widening ran — the block seam from the pre-widen scope, the
      # loop seam from the pre-body scope — so an empty literal contributes no element and `out = [];
      # xs.each { out << x*2 }` still reads `Array[Integer]`. The straight-line seam passes the
      # widened carrier, and adds the same `Dynamic` as its one-store floor anyway.
      #
      # **The rederived carrier replaces only the members it stands for** — see {#array_residue}.
      def join_array_content(pre_state, added_elements)
        elements = collection_element_types(pre_state) + added_elements.compact
        element_t = elements.empty? ? DynamicOrigin.untyped(FLOOR) : Type::Combinator.union(*elements)
        with_residue(Type::Combinator.nominal_of("Array", type_args: [element_t]), array_residue(pre_state))
      end

      # Builds the continuation Hash type from the pre-state binding and a list of `[key_type,
      # value_type]` pairs stored by `[]=` / `store`. The seed's key and value arms survive on the
      # same terms as {#join_array_content}'s elements: a declared `Hash[untyped, untyped]` stays
      # gradual on both sides however many pairs the body stores, and a pre-state member that is not
      # a Hash carrier at all survives whole ({#hash_residue}).
      def join_hash_content(pre_state, added_pairs)
        seed_keys, seed_values = hash_shape_key_values(pre_state)
        keys = seed_keys + added_pairs.map(&:first).compact
        values = seed_values + added_pairs.map(&:last).compact
        key_t = keys.empty? ? DynamicOrigin.untyped(FLOOR) : Type::Combinator.union(*keys)
        value_t = values.empty? ? DynamicOrigin.untyped(FLOOR) : Type::Combinator.union(*values)
        with_residue(Type::Combinator.nominal_of("Hash", type_args: [key_t, value_t]), hash_residue(pre_state))
      end

      # Builds the continuation of a pre-state that carries BOTH an Array and a Hash member, from the
      # pairs and the elements the body stores. Each side is joined with its own class's evidence, and
      # every member neither side absorbs survives beside the Hash carrier ({#hash_residue}).
      #
      # Joined as one carrier, the other class's member was residue and survived exactly as the seed
      # had it: an unwidened literal `Tuple` / `HashShape`, so what the body did to it was gone — `x =
      # gets ? [1] : { a: 1 }; [0].each { x.map!(&:to_s) if x.is_a?(Array); x[:k] = 2 if
      # x.is_a?(Hash) }` read `[1]`, and `x.first.upcase` drew `undefined method` on correct code. The
      # caller routes the evidence: a store may reach either member, and only the caller sees its
      # index (`StatementEvaluator#mixed_content_evidence`).
      def join_mixed_content(pre_state, added_pairs, added_elements)
        members = pre_state.is_a?(Type::Union) ? pre_state.members : [pre_state]
        arrays, rest = members.partition { |member| array_residue(member).empty? }
        array = join_array_content(Type::Combinator.union(*arrays), added_elements)
        Type::Combinator.union(array, join_hash_content(Type::Combinator.union(*rest), added_pairs))
      end

      # ----------------------------------------------------------------
      # Union residue — the members the rederived carrier does NOT stand for (issue #631).
      #
      # A join REPLACES the binding with one freshly built `Nominal`, and that is the right answer
      # only for the pre-state members the mutation actually applied to as a collection of that
      # class. A `Union` seed can carry members that are not collection carriers at all, and those
      # contribute no element / key / value evidence — `collection_element_types` and
      # `hash_shape_key_values` both answer "nothing" for them. Before this rule they were simply
      # gone:
      #
      #     out = flag ? u : [2]     # Dynamic[top] | [2]
      #     [1].each { out << 2 }    # -> Array[2]; the whole-variable Dynamic arm dropped
      #     out.first.upcase         # undefined method `upcase' for 2 -- on correct code
      #
      # This is WD2.9's rule ("a seed's own gradual arm survives the rederivation") one level out:
      # there the surviving `Dynamic` was an ELEMENT of an Array carrier, here it is the whole
      # variable. Both say the same thing — the body's stores are evidence about what the body put
      # in, never about what the variable WAS — and the straight-line seam already reads the union
      # through untouched, so the block and loop seams were the outliers.
      #
      # A member survives whole; it is never re-examined for element evidence, so nothing is
      # double-counted. `Array.new`'s bare `Nominal[Array]` (no type args) IS a carrier and is
      # absorbed, so #615's seed keeps closing rather than growing a second arm.
      #
      # **`nil` is the one member the mutation itself refutes, and it does not survive.** The rule
      # above is a rule about ABSENCE of evidence — the seam cannot say a `Dynamic` or a foreign
      # `Nominal` was mutated as an Array, so it must not rewrite it. `NilClass` defines no content
      # mutator at all, so on every path where the body ran the binding was not nil; only the
      # zero-iteration path keeps the arm, and that path is modelled upstream (the `while` base
      # scope's nil-injection, slice A's `Constant[nil]` fixpoint seed) rather than here. Keeping it
      # measured out as a pure cost: `r = nil; while …; r ||= []; r << x; end; r.each` gained a
      # `call.possible-nil-receiver` on an idiom Rubyists write deliberately, while the genuinely
      # live nil arm is already reported once — at the mutation site, where `r << x` draws the same
      # diagnostic. This is the only member the join can refute without a method lookup it has no
      # environment for; the general "the mutator is undefined on this member" rule would buy
      # rarer shapes for machinery this seam does not have.
      NON_SURVIVING_CLASSES = %w[NilClass].freeze

      # Pre-state members the rederived Array does not stand for: a whole-variable `Dynamic`, a
      # non-nil `Constant`, a foreign `Nominal`, a `Refined`. Mirrors {#collection_element_types}'s
      # recursion so the absorbed set and the residue partition the union exactly. A `Difference` is
      # absorbed with its base (`non-empty-array[T]` is an Array carrier) and otherwise kept whole,
      # refinement and all.
      def array_residue(type)
        case type
        when Type::Union then type.members.flat_map { |m| array_residue(m) }
        when Type::Tuple then []
        when Type::Nominal then type.class_name == "Array" ? [] : keep_member(type)
        when Type::Difference then array_residue(type.base).empty? ? [] : [type]
        else keep_member(type)
        end
      end

      # The Hash-side twin of {#array_residue}, mirroring {#hash_shape_key_values}. A bare
      # `Nominal[Hash]` with no type args is a carrier here even though it yields no key/value
      # evidence — `Hash.new` must close like `Array.new`, not grow an arm.
      def hash_residue(type)
        case type
        when Type::Union then type.members.flat_map { |m| hash_residue(m) }
        when Type::HashShape then []
        when Type::Nominal then type.class_name == "Hash" ? [] : keep_member(type)
        when Type::Difference then hash_residue(type.base).empty? ? [] : [type]
        else keep_member(type)
        end
      end

      # `[type]`, unless the mutation refutes the member outright — see {NON_SURVIVING_CLASSES}.
      def keep_member(type)
        NON_SURVIVING_CLASSES.include?(evidence_class(type)) ? [] : [type]
      end

      def with_residue(carrier, residue)
        residue.empty? ? carrier : Type::Combinator.union(*residue, carrier)
      end

      # ----------------------------------------------------------------
      # Seed-admissibility — the straight-line join's signature gate (issue #560).
      #
      # A join is not free: it grows the carrier's element union, and a carrier that grows a member
      # the enclosing method's HAND-WRITTEN signature does not admit turns a correct program into a
      # `def.return-type-mismatch`. haml's temple builders are the corpus shape —
      #
      #     def compile_html(node)          # sig: (untyped) -> Array[:multi]
      #       temple = [:multi]
      #       temple << [:static, "<style>\n"]
      #       temple
      #     end
      #
      # — where joining the appended tuple precisely reads `Array[:multi | [:static, String]]` and
      # draws a mismatch against `Array[:multi]` on eight sites. (PR #561 hit the same wall from the
      # other direction and had to scope value-pin widening away from adders to avoid it.) A gradual
      # member does NOT rescue that: `Array[:multi | [:static, String] | untyped]` is still rejected,
      # because every non-`Dynamic` member is judged on its own. The gate is what keeps the foreign
      # member out; the caller's gradual floor is a separate concern and neither substitutes for the
      # other.
      #
      # So added evidence is admitted per member, against the class set the SEED already carries:
      #
      # - the seed's class set already admits the added member's class — the collection is
      #   homogeneous in the sense that matters, and the member joins as itself
      #   (`u = [1, 2]; u.push(6)` contributes `Integer`);
      # - it does not — the collection is provably heterogeneous, and between the literal seed and
      #   the author's signature the engine has no ground to adjudicate. It contributes
      #   `Dynamic[top]` instead of a foreign precise member;
      # - the seed carries nothing to contradict — an empty literal, or a slot the engine cannot type
      #   — and every member is admitted as itself.
      #
      # The second case only ever replaces a WRONG precise element type with a gradual one, so it is
      # a soundness improvement paid for in opacity on exactly the sites that were lying.
      #
      # What this module does NOT decide is whether the resulting parameter may be CLOSED. That is
      # the caller's call, and it turns on whether the caller saw every store —
      # {MutationWidening#join_added_elements} carries the rule and the counter-example.

      # `added`, with every member the seed's class set does not admit replaced by `Dynamic[top]`.
      #
      # A seed that carries nothing to contradict admits everything: an empty literal has no class
      # set, and a `Dynamic` member means the engine could not type that slot, so it cannot rule
      # anything out either.
      #
      # Both sides are flattened through their `Union` members before matching. Judging a union
      # wholesale would floor `["a", 1]`-shaped evidence against an `Integer` seed even though its
      # `Integer` half is admissible, and `evidence_class` has no answer for a `Union` at all — so
      # the wholesale reading is strictly worse and no simpler.
      def admissible_evidence(seed_members, added)
        members = seed_members.flat_map { |m| union_members(m) }
        return added if members.empty? || members.any?(Type::Dynamic)

        classes = members.filter_map { |m| evidence_class(m) }.to_set
        added.flat_map { |type| admit_members(union_members(type), classes) }
      end

      # Each member of one added type, kept when its class is admitted and floored when it is not.
      # A type whose members are all admitted returns them unchanged, so the common single-member
      # case is `[type]`.
      def admit_members(members, classes)
        members.map { |m| classes.include?(evidence_class(m)) ? m : DynamicOrigin.untyped(FLOOR) }
      end

      # The class name a type carrier commits its values to, or `nil` when it commits to none. A
      # `nil` answer is never admitted: an unnameable carrier cannot be shown compatible with the
      # seed, so it takes the gradual floor.
      def evidence_class(type)
        case type
        when Type::Nominal then type.class_name
        when Type::Constant then type.value.class.name
        when Type::Tuple then "Array"
        when Type::HashShape then "Hash"
        end
      end

      def union_members(type)
        type.is_a?(Type::Union) ? type.members : [type]
      end

      # How an `arr[...] = v` call's index arguments place the stored value: `:splice` — the
      # value's ELEMENTS land in the receiver (`arr[i, n] = v` takes two index slots,
      # `arr[range] = v` takes a Range); `:element` — the value itself is one stored element
      # (`arr[i] = v`); `:either` — the store may be either form.
      #
      # A splat inside the brackets is marked `nil` by the caller — its expansion can change the
      # store's arity (`a[0, *xs] = v` stores `v` itself when `xs` is empty and `v`'s elements
      # otherwise). An ordinary argument counts as a provable index however untyped it is:
      # `a[i, n] = v` is a splice at every binding of `i` and `n`. Two or more provable indices
      # are therefore always a splice however a splat expands; one provable index beside a splat
      # reduces to the Range question (extra expansion only reaches an arity error, never a
      # scalar store); zero provable indices leaves the form to whatever the splat yields.
      def index_store_form(arg_types)
        leading = arg_types[0...-1]
        definite = leading.compact
        return :splice if definite.size >= 2
        return :either if definite.empty?
        return single_index_form(definite.first) if definite.size == leading.size

        range_index?(definite.first) ? :splice : :either
      end

      # The one-index question: a Range carrier is a splice, a definite scalar an element store,
      # and anything between — a union straddling both, a broad index that may still hold a
      # Range at runtime — may be either.
      def single_index_form(index_type)
        members = union_members(index_type)
        return :splice if members.all? { |m| definite_range?(m) }
        return :element if members.none? { |m| could_be_range?(m) }

        :either
      end

      # True when the index position PROVABLY holds a Range: a Range carrier {#range_index?}
      # recognizes, or a member acceptance proves a subtype of `Range` — a loaded
      # `class MyRange < Range` answers `yes` there where the name check cannot see it. An
      # unresolvable subclass answers `maybe`, which correctly declines here and still reaches
      # {#could_be_range?}'s `either` reading. A gradual member accepts in BOTH directions
      # (`Range` accepts it optimistically), so it must be excluded before asking — an untyped
      # index may hold a scalar just as well and stays `either`. The exclusion reads through a
      # `Difference` / `Refined` to its base: acceptance projects the wrapper onto the base too,
      # so a `non-nil` or refined `Dynamic` answers `yes` there exactly like the bare gradual
      # while still being free to hold a scalar at runtime.
      def definite_range?(member)
        return true if range_index?(member)

        case member
        when Type::Dynamic, Type::Top then false
        when Type::Difference, Type::Refined then definite_range?(member.base)
        else member.respond_to?(:accepts) && RANGE_INDEX_PROBE.accepts(member).yes?
        end
      end

      # True when the index position MAY hold a Range at runtime: a definite Range carrier
      # (`Constant[0..1]` accepts only its own value, so acceptance alone cannot see it),
      # `Dynamic`, a carrier the engine cannot answer for, and every type related to
      # `Nominal[Range]` in EITHER direction — `Object`/`Enumerable`/`top` above it, a
      # project `class MyRange < Range` below it (an unresolvable class name answers `maybe`,
      # never `no`, so subclass-ness cannot be ruled out).
      #
      # `no` in both directions is a real disjointness only when the member's values are
      # provably `Object` instances — a fixed-class value set that single inheritance keeps
      # from ever being a Range (`Integer`, a non-Range `Constant`, a `Tuple`). A MODULE
      # member fails that probe (`Comparable`'s ancestors exclude `Object` — a module has no
      # superclass chain), and rightly so: `class MyRange < Range; include Comparable; end`
      # satisfies the annotation and still splices at runtime.
      def could_be_range?(member)
        return true if range_index?(member)

        case member
        when Type::Intersection
          # An intersected value sits in EVERY member's value set, so it can be a Range only
          # when every member allows one — `String & Comparable` cannot be (a String never
          # is), `Object & Comparable` can (`MyRange < Range; include Comparable` satisfies
          # both). Asked member-wise because the `Object` probe below answers yes when ANY
          # intersected member accepts it.
          member.members.all? { |part| could_be_range?(part) }
        when Type::Maybe then could_be_range?(member.value_type)
        else
          return true unless member.respond_to?(:accepts)
          return true unless member.accepts(RANGE_INDEX_PROBE).no? &&
                             RANGE_INDEX_PROBE.accepts(member).no?

          !OBJECT_INDEX_PROBE.accepts(member).yes?
        end
      end

      # Element types a splice RHS adds to the receiver, read member-wise. Ruby splices an
      # Array RHS (`a[0, 1] = [1, 2]` puts `Integer`s in — a bare `Nominal[Array]` splices
      # elements the signature left untyped, which are unknown rather than none), and stores a
      # NON-Array RHS as one element UNLESS the value coerces through `to_ary`, in which case
      # the returned array's elements splice instead (`a[0, 1] = obj` where `obj.to_ary`
      # returns `["x"]` stores `"x"`). `nil` is no exception — `a[i, n] = nil` stores a single
      # nil.
      #
      # Every member that is not an Array carrier keeps a `Dynamic[top]` arm beside itself:
      # `to_ary` is consulted for a NON-Array value, and nothing here can prove the member's
      # class does not define one — a `Nominal` may be a subclass that declares it, and the
      # project may reopen even a non-subclassable core class (ADR-17's patched-methods tier
      # resolves exactly those). The two exact carriers are the ones `Array#[]=` splices
      # without a coercion: a `Tuple` literal's elements, and a `Nominal[Array]`'s own type
      # arguments — an Array object is spliced directly even when its class overrides
      # `to_ary`.
      def splice_stored_elements(value_type)
        union_members(value_type).flat_map do |member|
          base = member
          base = base.base while base.is_a?(Type::Difference) || base.is_a?(Type::Refined)

          case base
          when Type::Tuple
            base.elements
          when Type::Nominal
            if base.class_name == "Array"
              # `Array#[]=` splices an Array RHS directly — `to_ary` is never consulted
              # for an Array object, even a subclass overriding it — so the elements
              # join exactly (a bare `Array` signature left them unknown, not absent).
              base.type_args.empty? ? [DynamicOrigin.untyped(FLOOR)] : base.type_args
            elsif ARRAY_PROBE.accepts(base).yes?
              # A definite Array subclass is spliced the same way; its elements are
              # unknown to this seam.
              [DynamicOrigin.untyped(FLOOR)]
            else
              [member, DynamicOrigin.untyped(FLOOR)]
            end
          else
            [member, DynamicOrigin.untyped(FLOOR)]
          end
        end
      end

      # True when an index position holds a Range carrier — a static `Constant<Range>` (`0..1`),
      # a `Nominal[Range]` (`(0..n)`), or a refinement / difference over either. `IntegerRange`
      # and `FloatRange` are scalar number refinements rather than Range objects and correctly
      # decline, as does every ordinary scalar index.
      def range_index?(type)
        case type
        when Type::Constant then type.value.is_a?(::Range)
        when Type::Nominal then type.class_name == "Range"
        when Type::Difference, Type::Refined then range_index?(type.base)
        else false
        end
      end

      # Element types carried by a collection binding, regardless of which carrier holds them: a
      # `Tuple` lists them, a `Nominal[Array, [E]]` has one element param, a bare `Array` /
      # anything else yields none.
      #
      # A `Difference` reads through to its base: `non-empty-array[T]` holds `T`s, and the seams
      # that read a seed from BEFORE the arity-forget ran (see {#join_array_content}) meet the
      # refinement carrier itself where they used to meet the base the widening had left.
      # Declining it there would hand the continuation the widened base ALONE, with every appended
      # arm missing — a wrong type, not a wide one.
      def collection_element_types(type)
        case type
        when Type::Tuple
          type.elements
        when Type::Nominal
          type.class_name == "Array" ? type.type_args : []
        when Type::Union
          # A loop's single-pass join can union the widened collection with its un-widened literal
          # seed (`Array[0] | [0]`); pull element evidence from every Array-ish member.
          type.members.flat_map { |m| collection_element_types(m) }
        when Type::Difference
          collection_element_types(type.base)
        else
          []
        end
      end

      # `[keys, values]` evidence from a Hash-ish pre-state binding — a `HashShape` (literal pairs)
      # or a `Nominal[Hash, [K, V]]`. A `Difference` (`non-empty-hash[K, V]`) reads through to its
      # base, as {#collection_element_types} does for the Array side. An open shape adds a
      # `Dynamic[top]` key and value: its unseen keys may hold anything, and the joined carrier's
      # read of one must not answer a known value (`flags = { debug: true }; flags.default = false`
      # then a store in a block read `flags[:verbose]` as `true`).
      def hash_shape_key_values(type)
        case type
        when Type::HashShape
          keys, values = type.pairs.empty? ? [[], []] : [[key_union_for(type.pairs.keys)], type.pairs.values]
          type.open? ? [keys + [DynamicOrigin.untyped(FLOOR)], values + [DynamicOrigin.untyped(FLOOR)]] : [keys, values]
        when Type::Nominal
          type.class_name == "Hash" && type.type_args.size == 2 ? [[type.type_args[0]], [type.type_args[1]]] : [[], []]
        when Type::Union
          type.members.each_with_object([[], []]) do |m, (ks, vs)|
            mk, mv = hash_shape_key_values(m)
            ks.concat(mk)
            vs.concat(mv)
          end
        when Type::Difference
          hash_shape_key_values(type.base)
        else
          [[], []]
        end
      end

      # Maps a literal Ruby key set to a union of the corresponding type carriers. Symbol / String /
      # Integer / Float keys widen to their class nominal; the `true` / `false` / `nil` singleton
      # keys keep their constant carrier (the constant IS the class's whole value set, and `nil`
      # reads better than `NilClass` in a widened `Hash[K, V]`). We deliberately do NOT fold the
      # widenable kinds to a `Constant<:k1> | Constant<:k2>` union — that would be a precision
      # improvement that complicates the widening contract; the goal there is to LOSE precision, not
      # to record a new fact set.
      def key_union_for(keys)
        carriers = keys.map do |key|
          next Type::Combinator.constant_of(key) if [true, false, nil].include?(key)

          Type::Combinator.nominal_of(key.class.name)
        end.uniq
        carriers.size == 1 ? carriers.first : Type::Combinator.union(*carriers)
      end
    end
  end
end
