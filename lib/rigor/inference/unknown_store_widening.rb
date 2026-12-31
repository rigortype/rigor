# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "element_read_widening"
require_relative "mutation_widening"
require_relative "../effects/object_effects"

module Rigor
  module Inference
    # Issue #3553 — the floors build through {DynamicOrigin}, registered here rather than required: the effects
    # catalogue loads this file as vocabulary on the warm engine-free path (ADR-104), where no floor runs and
    # `dynamic_origin.rb` must stay unloaded. A standalone load that runs a floor loads it on first use; the engine
    # has already required it (`lib/rigor.rb`), so the registration is a no-op there.
    autoload :DynamicOrigin, File.expand_path("dynamic_origin", __dir__)

    # What a binding can hold after each of a set of in-place mutation sites — the nodes
    # {CapturedLocals.content_mutations} collects — has run any number of times, storing values nothing typed.
    #
    # Each site takes its own straight-line widening ({MutationWidening.widen_for_mutator}), fed one
    # `Dynamic[top]` per argument, and every site that can STORE a value then gives each type argument of the
    # widened `Array` / `Hash` a `Dynamic[top]` arm: `{ a: 0 }` under `h[k] += 1` reads
    # `Hash[Dynamic[top] | Symbol, Dynamic[top] | Integer]`. The second step is not redundant. The widening
    # joins argument evidence only for the plain adders (`<<`, `push`, `[]=`, `store`, …); a site whose stored
    # values its arguments do not describe — `map!`, a block-form `fill`, `transform_values!`, `merge!`,
    # `flatten!` — comes back with the seed's element types alone, which is a wrong precise answer once the
    # block has run: `a = [1]` under `a.map!(&:to_s)` would read `Array[Integer]`. Only a site that removes or
    # reorders ({VALUE_PRESERVING}) keeps its content as the widening left it, since it cannot put a value
    # there that was not there before — unless it is the site that CLOSES a literal carrier. A `Tuple` or
    # `HashShape` knows which slots and keys exist, and the nominal it widens to cannot say that any may be
    # missing, so it takes the gradual arm too: `{ a: 0 }` under a lone `h.delete(:a)` read `Hash[Symbol, 0]`,
    # whose `h[:b]` answered `0` where Ruby answers `nil`, and `s = [0]` under `p = s.pop; s.push(x)` closed to
    # `Array[0]`, a precise nominal the `push` after it then declined, so `p` stayed `0?`. With the arm the
    # answer for a `Tuple` / `HashShape` seed (alone or in a `Union`) no longer depends on the order the sites are
    # written in; a refinement seed (`non-empty-array[0]`) still can, since its remover does not close a literal.
    #
    # A site whose widening declines leaves the binding as it is, exactly as the straight-line seam does: a
    # precise nominal under a site that stores nothing it can see (a declared or inferred `Array[String]` is a claim
    # this seam may not grow; an element rewriter such as `map!` replaces it with the gradual arm, issue #2427), a
    # receiver that is no carrier, or a name the mutator tables do not list for that carrier (`store` on a `Tuple`, a
    # method its class does not define). The caller MUST therefore not read an unchanged binding as describing later
    # iterations. An empty-witness refinement under a storing mutator that keeps the witness is not such a decline:
    # the straight-line widening grows it (issue #936), and gives a site whose arguments describe nothing it stores
    # (`non-empty-array[String]` under `map!`) the gradual arm itself ({RewriteMutation}),
    # so the site widens like any other storing site.
    #
    # The per-element block fold is the consumer: it types every position from one entry scope, so the binding
    # it lays under each position has to hold whatever earlier iterations stored. Unknown evidence is the point,
    # not a shortcut — a stored value typed in that same entry scope (`h[k] = h[k] + 1`) is itself a
    # first-iteration answer.
    #
    # Two more kinds of site change a binding's contents without naming it as the receiver, and each is widened
    # the way straight-line code widens it:
    #
    # - A mutator on an ELEMENT of the binding (`a[0] << e`, `a.first.push(e)`): the site's receiver is an element
    #   read rooted at the variable ({ElementReadWidening.element_read_path}), and the same widening runs on the
    #   element the path selects, rebuilding the carrier around it. The other slots keep their types, and a path
    #   {ElementReadWidening} cannot follow (a `HashShape` slot) declines, as it does on straight-line code.
    # - A self-call whose callee content-mutates the parameter the binding is passed to (`add_to(a, e)`, a
    #   {CalleeStore}): nothing at the call says what the callee stores or removes, so each collection the binding
    #   can hold is floored to its bare carrier ({.content_floor}), as ADR-57's callee floor does after the call.
    module UnknownStoreWidening
      # Issue #3553 — the cause every `Dynamic[top]` this floor builds records: a member withheld by rule
      # ({DynamicOrigin::WITHHELD_MUTATION_FLOOR}), spelled as the literal so loading this file does not load
      # `dynamic_origin.rb`: see the `autoload` above.
      FLOOR = :withheld_mutation_floor

      # Mutators that only remove or reorder what the receiver already holds.
      VALUE_PRESERVING = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:value_preserving))

      # A site that mutates a binding through a callee: `call` passes the variable, read by one of `arguments`, to
      # a parameter the callee content-mutates. Issue #4492 — `parts` is true when the callee reaches what the binding
      # holds and not the binding (`*a`, `**h`), or is handed it as a block (`&h`): each part then goes gradual
      # ({.splat_floor}).
      CalleeStore = Data.define(:call, :arguments, :parts)

      COLLECTION_CLASSES = %w[Array Hash].freeze
      CONTAINER_CLASSES = %w[Array Hash Set].freeze
      FLOORED_CLASSES = %w[Array Hash String].freeze

      NO_ARG_NODES = [].freeze
      private_constant :COLLECTION_CLASSES, :CONTAINER_CLASSES, :FLOORED_CLASSES, :NO_ARG_NODES

      module_function

      # @param sites — in-place mutation nodes whose receiver, or an element read their receiver starts from, can
      #   evaluate to the binding `type` describes, and {CalleeStore}s whose call passes that binding.
      # @return `type` widened through every site; `type` itself when no site's widening applies.
      def widen(type, sites)
        sites.reduce(type) { |acc, site| widen_site(acc, site) || acc }
      end

      # `type` widened through one site, or `nil` when its widening declines.
      def widen_site(type, site)
        return site.parts ? splat_floor(type) : content_floor(type) if site.is_a?(CalleeStore)

        method_name, arg_types = unknown_store(site)
        path = ElementReadWidening.element_read_path(site.receiver)
        return widen_store(type, method_name, arg_types) if path.nil?

        ElementReadWidening.widen_through_path(type, path.last, method_name, arg_types) do |element|
          widen_store(element, method_name, arg_types)
        end
      end

      # The straight-line widening of `type` under `method_name`, with the gradual arm on every site that can store.
      def widen_store(type, method_name, arg_types)
        widened = MutationWidening.widen_for_mutator(type, method_name, arg_types: arg_types)
        return nil if widened.nil?

        VALUE_PRESERVING.include?(method_name) && !literal_carrier?(type) ? widened : gradual_content(widened)
      end

      # Issue #2296 — what the caller's argument `type` can hold after a callee that mutates the parameter inside a
      # block (`def poke(acc) = 2.times { |i| acc[i] = "x" }`). Nothing at the call says what the block stores, so
      # each carrier takes one unknown store and keeps its class with the element gradual: `[7, 9]` reads
      # `Array[Dynamic[top]]`, `{ a: 1 }` `Hash[Dynamic[top], Dynamic[top]]`, `Set[1]` `Set[Dynamic[top]]`, a literal
      # String `String`. The element class is not kept beside the gradual arm (#4016: dispatch read it as proven);
      # a literal member of a value-pinned union is ({.dynamic_element}). Not {.content_floor}'s bare carrier:
      # dropping the element type there widened `ScopeIndexer.finalize_constant_writes` to `Hash[untyped, untyped]`
      # under sig-gen (#2295), and the class-level guard below still keeps that. A class-level
      # nominal (`Hash[String, Set[String]]`) is a claim this seam may not grow, and is left alone; a value-pinned one
      # (`Hash["a" | "b", 1]`) holds a first-store answer the unknown store falsifies, and takes the gradual arm, as a
      # block's unknown-store binding does.
      #
      # `keep_literals:` is false only from {.gradual_floor}, the mutable-value floor (#4016): there the unread code
      # may also have removed an element, so a literal member (`nil` in `[nil, 2]`) is no more a fact than the class.
      # This channel keeps the literals it kept before #4016. That is not a proof: the census also counts
      # overwriting mutators (`replace`, `fill`, `[]=` over every index), which can remove a literal too, a gap that
      # predates the floor (#4035).
      def callee_block_floor(type, keep_literals: true)
        widened = widen_store(type, :[]=, unknown_arguments(2)) || type
        widened = callee_set_floor(widened, keep_literals: keep_literals) || widened
        dynamic_elements(value_pinned_collection?(widened) ? gradual_content(widened) : widened,
                         keep_literals: keep_literals)
      end

      # ADR-135 WD6 and WD13 — the mutable-value floor: what `type` can still say once code the engine did not model
      # has used the object. Member-wise on a `Union`, the identity on a type that carries no content fact,
      # idempotent, and wider than its input.
      #
      # A closed hash shape with at least one key keeps its keys, stays closed, and keeps each key's presence (a
      # required key stays required, an optional one optional) while every value goes gradual:
      # `{ name: "x", age: 3 }` reads `{ name: Dynamic[top], age: Dynamic[top] }`. The key set is kept on
      # measurement, not on proof (ADR-135 WD6, "What the kept key set contradicts", #3646): a callee that adds or
      # removes a key leaves it stale.
      #
      # Every other carrier floors to what {.callee_block_floor} leaves of it, **gradual at the top**, every element
      # with it and no literal kept (#4016): a tuple reads `Dynamic[Array[Dynamic[top]]]`, a literal String
      # `Dynamic[String]`, a `non-empty-array[Integer]` `Dynamic[Array[Dynamic[top]]]`. What the floor withdraws there
      # is a value, a size or an emptiness witness, and a nominal in its place is a claim the declared side can
      # refute on correct code: `d = "asc"; puts d; d`
      # against a return declared `"asc" | "desc"` is a `String` that fits no member, and `xs = [1, 2]; log(xs); xs`
      # against `non-empty-array[Integer]` an `Array` that may be empty (WD13: a nominal floor can put a finding on
      # correct code against a literal-typed declaration; a gradual one can only lose one). An empty closed shape
      # is an emptiness witness and an open shape already says keys may be missing, so both floor this way too.
      def mutable_value_floor(type)
        case type
        when Type::Union then union_floor(type)
        when Type::HashShape
          type.closed? && !type.pairs.empty? ? gradual_values(type) : gradual_floor(type)
        else gradual_floor(type)
        end
      end

      # The floor of each member of `union`, joined. A member whose floor is the gradual form of a nominal the
      # union already holds is absorbed by it: `String | "a"` reads `String`, since the union already said the
      # value may be any String, and the floor adds no claim by leaving that member to say it.
      def union_floor(union)
        members = union.members
        floored = members.map { |member| mutable_value_floor(member) }
        floored.reject! do |floor|
          floor.is_a?(Type::Dynamic) && !members.include?(floor) && members.include?(floor.static_facet)
        end
        Type::Combinator.union(*floored)
      end

      # {.callee_block_floor} of `type`, gradual at the top where it changed anything.
      def gradual_floor(type)
        floored = callee_block_floor(type, keep_literals: false)
        return type if floored == type
        return floored if floored.is_a?(Type::Dynamic)

        DynamicOrigin.dynamic(floored, FLOOR)
      end

      # The closed shape `shape` with every value gradual and each key's presence, and read-only mark, as it was.
      def gradual_values(shape)
        return shape if shape.pairs.each_value.all? { |value| gradual_top?(value) }

        same_keys(shape, shape.pairs.transform_values { DynamicOrigin.untyped(FLOOR) })
      end

      # ADR-135 WD6 and WD11 — the floor of a container proven frozen ({FrozenLocal}): its own shape cannot change, so
      # a `Tuple` keeps its arity and a `HashShape` its keys and their presence, and each slot takes
      # {.mutable_value_floor}, since frozen proves nothing below the container (`[[1], "a"].freeze` reads
      # `[Dynamic[Array[Dynamic[top]]], Dynamic[String]]` once unread code has held it). Member-wise on a `Union`;
      # any other type, a frozen String included, has no slot and is returned as it is.
      def frozen_container_floor(type)
        case type
        when Type::Union then Type::Combinator.union(*type.members.map { |member| frozen_container_floor(member) })
        when Type::Tuple
          floored = type.elements.map { |element| mutable_value_floor(element) }
          floored == type.elements ? type : Type::Tuple.new(floored)
        when Type::HashShape
          floored = type.pairs.transform_values { |value| mutable_value_floor(value) }
          floored == type.pairs ? type : same_keys(type, floored)
        else type
        end
      end

      # ADR-135 S3 (#3558) — the floor of a local handed on as a splat (`*a`, `**h`). The call builds a new Array or
      # Hash of what a tuple or a hash shape holds, so the callee reaches the elements and not the container: the
      # tuple keeps its arity and the shape its keys, as a frozen container does ({.frozen_container_floor}). Any
      # other carrier is handed on itself (`*s` of a String is `s`) and takes {.mutable_value_floor}. Member-wise on
      # a `Union`.
      def splat_floor(type)
        case type
        when Type::Union then Type::Combinator.union(*type.members.map { |member| splat_floor(member) })
        when Type::Tuple, Type::HashShape then frozen_container_floor(type)
        else mutable_value_floor(type)
        end
      end

      # `shape` with `pairs` for its values and everything else as it was.
      def same_keys(shape, pairs)
        Type::HashShape.new(
          pairs, required_keys: shape.required_keys, optional_keys: shape.optional_keys,
                 read_only_keys: shape.read_only_keys, extra_keys: shape.extra_keys
        )
      end

      # Issue #2296 — `type` after a callee that grows the parameter through a Set-only adder (`s.add(x)`,
      # `s.merge(xs)`): a Set carrier takes one unknown store, and anything else, a Hash under `merge` included, is
      # returned as nil (unchanged).
      def callee_set_floor(type, keep_literals: true)
        widened = widen_store(type, :add, unknown_arguments(1))
        widened && dynamic_elements(widened, keep_literals: keep_literals)
      end

      # Issues #2647 and #4016 — `type` with each container element the unknown store widened (`Dynamic[top] | String`,
      # which an element read back out fails a literal-typed parameter with, although the callee stored a value the
      # call never shows) made gradual: the floor may forget a fact, never claim one. The class members go with the
      # gradual arm, not into a `Dynamic[String]`: a facet is a class the analysis can still prove
      # (special-types.md), and dispatch and overload selection read it, so `a.first.succ.upcase` or `1 + a.first`
      # certified the class again after the floor (#4016). A nested carrier (`[[1, 2]]`'s element) is such a member.
      # A literal member stays beside the gradual arm only under `keep_literals:` ({.callee_block_floor}). An element
      # that carries no `Dynamic[top]` arm (a class-level `Array[Integer]`, which the floor leaves alone) is returned
      # as it is. Scoped to the callee floor's two entry points, so a local mutation's unknown-store widening keeps its
      # answer.
      def dynamic_elements(type, keep_literals: true)
        return type unless needs_dynamic?(type, keep_literals)

        case type
        when Type::Union
          Type::Combinator.union(*type.members.map { |member| dynamic_elements(member, keep_literals: keep_literals) })
        when Type::Difference
          Type::Combinator.difference(dynamic_elements(type.base, keep_literals: keep_literals), type.removed)
        when Type::Nominal
          return type unless CONTAINER_CLASSES.include?(type.class_name) && !type.type_args.empty?

          args = type.type_args.map { |arg| dynamic_element(arg, keep_literals) }
          Type::Combinator.nominal_of(type.class_name, type_args: args)
        else type
        end
      end

      # True when {.dynamic_elements} would change `type`: a container element with a `Dynamic[top]` member and a
      # member it would drop (a class member, or under `keep_literals` false any member). Reads with `any?` only, so
      # the common unchanged type is not rebuilt.
      def needs_dynamic?(type, keep_literals)
        case type
        when Type::Union then type.members.any? { |member| needs_dynamic?(member, keep_literals) }
        when Type::Difference then needs_dynamic?(type.base, keep_literals)
        when Type::Nominal
          CONTAINER_CLASSES.include?(type.class_name) &&
            type.type_args.any? { |arg| needs_dynamic_element?(arg, keep_literals) }
        else false
        end
      end

      def needs_dynamic_element?(arg, keep_literals)
        return false unless arg.is_a?(Type::Union)

        arg.members.any? { |member| gradual_top?(member) } &&
          arg.members.any? { |member| !gradual_top?(member) && !(keep_literals && member.is_a?(Type::Constant)) }
      end

      def gradual_top?(member) = Type::Combinator.untyped?(member)

      # `Dynamic[top] | A | B` as the gradual member alone, a literal member (a value-pinned key) kept beside it under
      # `keep_literals`.
      def dynamic_element(arg, keep_literals)
        members = arg.is_a?(Type::Union) ? arg.members : [arg]
        return arg unless members.any? { |member| gradual_top?(member) }

        literals = keep_literals ? members.grep(Type::Constant) : []
        Type::Combinator.union(*literals, DynamicOrigin.untyped(FLOOR))
      end

      def unknown_arguments(count) = Array.new(count) { DynamicOrigin.untyped(FLOOR) }

      # False only when {.callee_block_floor} and {.callee_set_floor} are sure to leave `type` as it is: a type that is
      # no String, Array, Hash or Set carrier in any form. A cheap gate, so a call passing only such locals skips the
      # census closures those floors read.
      def callee_floorable?(type)
        case type
        when Type::Union then type.members.any? { |member| callee_floorable?(member) }
        when Type::Tuple, Type::HashShape, Type::Difference, Type::Refined, Type::Intersection then true
        when Type::Constant then type.value.is_a?(String) || type.value.is_a?(::Set)
        when Type::Nominal then FLOORABLE_NOMINALS.include?(type.class_name)
        else false
        end
      end

      FLOORABLE_NOMINALS = %w[Array Hash Set String].freeze
      private_constant :FLOORABLE_NOMINALS

      # Every `Array` / `Hash` / `String` carrier `type` can be as its bare carrier: `Array[Dynamic[top]]`,
      # `Hash[Dynamic[top], Dynamic[top]]`, `String`. A literal, a nominal (a precise one included) and a refinement
      # over one ({.carrier_class}) all floor; so `non-empty-string`, which a callee can empty, reads `String`.
      # Unlike the escaping floor (`StatementEvaluator#content_floor_for`), which answers one carrier for a whole
      # `Union`, this floors a `Union` member by member, so a member no callee can fill (`nil`) stays: the binding
      # stands where the entry binding stood, and dropping a member would narrow it. Anything else is returned
      # untouched.
      def content_floor(type)
        return Type::Combinator.union(*type.members.map { |member| content_floor(member) }) if type.is_a?(Type::Union)

        carrier = carrier_class(type)
        carrier ? carrier_floor(carrier) : type
      end

      # `"Array"`, `"Hash"` or `"String"` when `type` is a form of that carrier — a literal, a nominal, or a
      # difference, refinement or intersection over one (`non-empty-array[Integer]`, `decimal-int-string`,
      # `non-empty-uppercase-string`) — else nil.
      def carrier_class(type)
        case type
        when Type::Tuple then "Array"
        when Type::HashShape then "Hash"
        when Type::Constant then "String" if type.value.is_a?(String)
        when Type::Nominal then type.class_name if FLOORED_CLASSES.include?(type.class_name)
        when Type::Difference, Type::Refined then carrier_class(type.base)
        when Type::Intersection then intersection_carrier_class(type)
        end
      end

      def intersection_carrier_class(type)
        type.members.each do |member|
          carrier = carrier_class(member)
          return carrier if carrier
        end
        nil
      end

      def carrier_floor(class_name)
        return Type::Combinator.nominal_of("String") if class_name == "String"

        arity = class_name == "Hash" ? 2 : 1
        Type::Combinator.nominal_of(class_name, type_args: Array.new(arity) { DynamicOrigin.untyped(FLOOR) })
      end

      # A carrier that still records its slots or keys: a `Tuple` / `HashShape`, alone or as a `Union` member.
      def literal_carrier?(type)
        case type
        when Type::Tuple, Type::HashShape then true
        when Type::Union then type.members.any? { |member| literal_carrier?(member) }
        else false
        end
      end

      # `[mutator, arg_types]` for one site: a call stores through its own name and arguments, an index write
      # through `[]=` with its index arguments ahead of the value. A splat stays the `nil` arity marker the
      # `[]=` splice classifier reads.
      def unknown_store(site)
        arguments = site.arguments&.arguments || NO_ARG_NODES
        unknown = arguments.map { |arg| arg.is_a?(Prism::SplatNode) ? nil : DynamicOrigin.untyped(FLOOR) }
        return [site.name, unknown] if site.is_a?(Prism::CallNode)

        [:[]=, unknown + [DynamicOrigin.untyped(FLOOR)]]
      end

      # An `Array` / `Hash` nominal (alone, as a `Union` member, or as a refinement's base) with a value-pinned type
      # argument. `Type::Combinator.widen_value_pinned` does not look inside type arguments, so each one is asked on
      # its own. A `bool` or a literal union a signature declared (`Array[:a | :b]`) counts as pinned too; the arm it
      # takes can only quiet a report, which is the accepted cost of reading every such binding past one iteration.
      # A class-level argument (`Array[Integer]`) is not pinned: a store of the same class leaves it true, which is
      # the claim this seam may not grow.
      def value_pinned_collection?(type)
        case type
        when Type::Union then type.members.any? { |member| value_pinned_collection?(member) }
        when Type::Difference then value_pinned_collection?(type.base)
        when Type::Nominal
          COLLECTION_CLASSES.include?(type.class_name) &&
            type.type_args.any? { |arg| Type::Combinator.widen_value_pinned(arg) != arg }
        else false
        end
      end

      # Every type argument of an `Array` / `Hash` carrier joined with `Dynamic[top]`, member-wise through a
      # `Union` and through a `Difference`'s base. Anything else is returned untouched.
      def gradual_content(type)
        case type
        when Type::Union then Type::Combinator.union(*type.members.map { |member| gradual_content(member) })
        when Type::Difference then Type::Combinator.difference(gradual_content(type.base), type.removed)
        when Type::Nominal
          return type unless COLLECTION_CLASSES.include?(type.class_name) && !type.type_args.empty?

          Type::Combinator.nominal_of(
            type.class_name,
            type_args: type.type_args.map { |arg| Type::Combinator.union(arg, DynamicOrigin.untyped(FLOOR)) }
          )
        else type
        end
      end
    end
  end
end
