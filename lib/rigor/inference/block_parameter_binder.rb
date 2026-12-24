# frozen_string_literal: true

require "prism"

require_relative "../source/block_parameter"
require_relative "../type"
require_relative "block_auto_splat"
require_relative "block_signature"
require_relative "multi_target_binder"
require_relative "slot_demand"
require_relative "slot_landing"
require_relative "untyped_arm"

module Rigor
  module Inference
    # Builds the entry scope of a block body by translating the block's parameter list into a `name ->
    # Rigor::Type` map.
    #
    # The binder is the symmetric counterpart of {MethodParameterBinder} for `Prism::BlockNode`. The
    # expected parameter types come from the receiving method's RBS signature
    # ({Rigor::Inference::MethodDispatcher.expected_block_param_types}); parameters that the signature does
    # not cover (or that the binder cannot match by position) default to `Dynamic[Top]`. The default is the
    # Slice 1 fail-soft answer for unknown values, so a block whose receiving method has no signature still
    # binds every name into the scope (a block body whose `Local x` reads return `Dynamic[Top]` instead of
    # falling through to the unbound-local `Dynamic[Top]` event is the same observable type, but the binding
    # presence is what later slices need to attach narrowing facts to).
    #
    # MultiTargetNode parameters (`|(a, b), c|`) are bound by delegating each destructuring slot to
    # {Rigor::Inference::MultiTargetBinder}, so a Tuple-shaped expected element type projects element-wise
    # into the inner locals (Slice 6 phase C sub-phase 2). Numbered parameters (`_1`, `_2`, ...) are bound
    # from `Prism::NumberedParametersNode` as the explicit list of that many required positionals, the
    # highest `_N` the body references being the arity (CRuby's own reading: `proc { _2 }.parameters` is
    # `[[:opt, :_1], [:opt, :_2]]`, and `lambda { _2 }.arity` is 2). So `h.each { _1; _2 }` auto-splats like
    # `|k, v|`, while a body that uses only `_1` reads as `|a|` and does not (issue #1108).
    #
    # The `it` implicit parameter (Ruby 3.4+) is bound from `Prism::ItParametersNode`. It is the
    # single-argument cousin of `_1`: the binder produces `{ it: expected_param_types[0] }` so the body's
    # `Prism::ItLocalVariableReadNode` lookup sees the same type as the explicit `|x|` form would, and it
    # never auto-splats.
    #
    # A block whose parameter list CRuby splats spreads the one yielded value across its positionals;
    # {BlockAutoSplat} owns that rule and its carrier arms, and this binder only applies the table it
    # answers. Every name the spread binds from an `Array[T]` slot — and every name a nested `|(g, h)|`
    # destructure binds from one — is reported as optimistic, and {#bind_onto} records those through
    # `Scope#with_optimistic_local` exactly as the statement-level `a, b = ints` does (issue #1093; the
    # shared rule lives in {MultiTargetBinder}). A nested `|(g, h)|` destructures the one value the
    # signature already placed, so it wraps like the statement form.
    #
    # Block-local declarations after `;` (e.g., `|x; y, z|`) are still skipped — they are explicitly
    # block-local, so the outer scope MUST NOT observe them and the binder leaves them unbound.
    #
    # Where a supplied value lands is not this class's rule: ADR-116 WD15 (#3533, slice K1). The parameter list
    # is read through {SlotDemand} and the values are placed by {SlotLanding.fixed}, leniently, as CRuby places
    # the values a block is yielded: `|a, *r, z|` over three values binds `z` from the third, and `|a, b = 9, c|`
    # over two binds `c` from the second and leaves `b` to its default. The binder keeps the policy: a slot no
    # value lands in binds `Dynamic[Top]`, whether Ruby reads it as `nil` or as an optional's default.
    #
    # See docs/internal-spec/inference-engine.md for the binding contract.
    class BlockParameterBinder
      # @param expected_param_types — the types of the values the block is yielded, in order. A positional slot
      #   no value lands in (the list is shorter than the parameter list, or the slot is an optional the values
      #   do not reach) defaults to `Dynamic[Top]`.
      def initialize(expected_param_types: [])
        @declared_param_types = expected_param_types
        reset_per_bind_state
      end

      # The names the last {#bind} bound optimistically nil-free (see the class comment). Read-only: it is a
      # shared frozen empty when the bind marked nothing.
      attr_reader :optimistic

      # Binds the block's parameters into `scope`: {#bind}'s types through `Scope#with_local`, then the
      # optimistic mark for every name in {#optimistic}. It applies them through
      # {MultiTargetBinder.apply_bindings} directly rather than through a `Result`, which every block entry
      # built only to apply at once ([#1504](https://github.com/rigortype/rigor/issues/1504)). Every block entry
      # ends here, so the path mark of {UntypedArm} (issue #4218) is made the block's here too.
      def bind_onto(block_node, scope)
        scope = UntypedArm.enter_block(scope)
        MultiTargetBinder.apply_bindings(scope, bind(block_node, scope: scope), @optimistic)
      end

      # @return ordered map from parameter name to bound type. Anonymous
      #   parameters are skipped; MultiTargetNode destructuring slots delegate to {MultiTargetBinder} and
      #   contribute every named local in declaration order. Numbered-parameter forms (`_1`, `_2`, ...) bind
      #   `:_1`, `:_2`, ... up to the maximum the block body refers to.
      # @param scope — the scope the block is entered from, which answers a nested destructure's `to_ary`
      #   question ({MultiTargetBinder.bind_marked}).
      def bind(block_node, scope: nil)
        reset_per_bind_state
        @scope = scope
        params_root = block_node.parameters
        return {} if params_root.nil?

        case params_root
        when Prism::NumberedParametersNode
          bind_numbered_parameters(params_root)
        when Prism::ItParametersNode
          bind_it_parameter
        when Prism::BlockParametersNode
          bind_block_parameters(params_root)
        else
          {}
        end
      end

      private

      NO_POSITIONS = [].freeze
      NO_NAMES = [].freeze
      private_constant :NO_POSITIONS, :NO_NAMES

      # {#land} rewrites the positional table for the block it is binding, so every {#bind} starts
      # from the declared types again; a binder reused across blocks must not see the previous block's splat.
      # The two lists start as shared frozen empties, since most blocks mark nothing ({#mark_optimistic}).
      def reset_per_bind_state
        @expected_param_types = @declared_param_types
        @landing = nil
        @splat_rest_type = nil
        @optimistic_positions = NO_POSITIONS
        @optimistic = NO_NAMES
        @scope = nil
      end

      # Records `name` as bound optimistically, allocating {#optimistic} on the first mark of a {#bind}.
      def mark_optimistic(name)
        @optimistic = [] if @optimistic.equal?(NO_NAMES)
        @optimistic << name
      end

      # `|_1, _2|` numbered-parameter form. Prism exposes the implicit count through
      # `NumberedParametersNode#maximum` (the highest `_N` referenced in the body); we materialise bindings
      # for `:_1` through `:_maximum`, auto-splatting exactly as the explicit list of that many required
      # positionals would, so the body's `LocalVariableReadNode` lookups see the same types and marks.
      def bind_numbered_parameters(numbered_node)
        arity = numbered_node.maximum
        land { SlotDemand.of_numbered(arity) }

        bindings = {}
        arity.times do |i|
          name = :"_#{i + 1}"
          bindings[name] = positional_type_at(i)
          mark_optimistic(name) if @optimistic_positions.include?(i)
        end
        bindings
      end

      # `{ it.foo }` — Ruby 3.4 `it` is a single-argument implicit parameter. Always binds the symbol `:it`;
      # `ItLocalVariableReadNode` in the body looks the binding up by name.
      def bind_it_parameter
        land { SlotDemand.of_it }
        { it: positional_type_at(0) }
      end

      def bind_block_parameters(params_root)
        params_node = params_root.parameters
        return {} if params_node.nil?

        @takes_keywords = takes_keywords?(params_node)
        land { SlotDemand.of_block(params_root, strict: false) }

        bindings = {}
        bind_positionals(params_node, bindings, 0)
        bind_rest(params_node, bindings)
        bind_keywords(params_node, bindings)
        bind_keyword_rest(params_node, bindings)
        bind_block_param(params_node, bindings)
        bindings
      end

      # Places the supplied values in the block's positional slots. The block answers the parameter list's
      # demand ({SlotDemand}), built only when a value is supplied: with none, every slot is unfilled
      # ([#1504](https://github.com/rigortype/rigor/issues/1504)).
      #
      # The block is read leniently, as one that is yielded to: a missing value leaves its slot unfilled and an
      # extra one is dropped. Exactly one supplied value is first offered to {#auto_splat_table}, whose table
      # holds one type per slot, already landed, so {#positional_type_at} reads it by slot; otherwise
      # {SlotLanding.fixed} answers, per slot, the index of the value that lands there. A
      # {VaryingBlockSupply} is not a count of values, and {#varying_landing} answers for it.
      def land
        count = @expected_param_types.size
        return if count.zero?

        demand = yield
        table = auto_splat_table(demand) if count == 1 && !keyword_supply?
        if table
          @expected_param_types = table.types
          @optimistic_positions = table.optimistic_positions
          @splat_rest_type = table.rest_type
        elsif @expected_param_types.is_a?(VaryingBlockSupply)
          @landing = varying_landing(@expected_param_types, demand)
        else
          required, optional, rest, post = demand
          @landing = SlotLanding.fixed(count, required, optional, rest, post, strict: false).first
        end
      end

      # The landing of a supply that is yielded between `fewest` and `most` values ({SlotLanding.range}): a slot
      # reads an index only where every count in the interval that fills it lands that same value there, and is
      # unfilled otherwise, so it binds `Dynamic[Top]`. A trailing slot reads an index that moves with the
      # count: `|a = 0, z|` over a block type `(Integer, *String)` has `z` the `Integer` when one value is
      # yielded and a `String` when more are. An optional or trailing slot some count leaves empty is unfilled
      # too, since Ruby then reads the default or `nil` there: in the same block `a` is `0` at one value and
      # the `Integer` at more. A required leading slot keeps the type at its own index, short yield or not,
      # as it does over a fixed list, unless the block type declares a keyword, the block takes none, and that
      # index may hold its Hash instead (issue #3485, {#keyword_hash_may_land?}).
      def varying_landing(supply, demand)
        required, optional, rest, post = demand
        slots = SlotLanding.range(supply.fewest, supply.most, required, optional, rest, post, strict: false).first
        slots.each_with_index.map do |(indices, absent), slot|
          firm = indices && indices.begin == indices.end && !(absent && slot >= required) &&
                 !keyword_hash_may_land?(indices.begin)
          firm ? indices.begin : SlotLanding::ABSENT
        end
      end

      # Issue #3485 — a supply whose one value may be the keyword Hash, which Ruby does not spread.
      def keyword_supply? = keyword_hash_may_land?(0)

      # Whether the keyword Hash of a {VaryingBlockSupply} may be the positional value at `index`. A block that takes
      # a keyword or a `**` parameter (`|a, k:|`, `|a, **|`) receives the Hash there instead; `**nil` does not.
      def keyword_hash_may_land?(index)
        !@takes_keywords && @expected_param_types.is_a?(VaryingBlockSupply) &&
          @expected_param_types.keyword_may_land?(index)
      end

      def takes_keywords?(params_node)
        !params_node.keywords.empty? || params_node.keyword_rest.is_a?(Prism::KeywordRestParameterNode)
      end

      # Ruby blocks (NOT lambdas) auto-splat a single yielded array-ish value when the parameter list is
      # one CRuby splats:
      #
      #   { a: 1 }.each { |k, v| ... }
      #
      # yields `[key, value]` as a single arg, but the two-param block sees `k = key, v = value`. RBS /
      # IteratorDispatch encode this as the block taking ONE `[K, V]` Tuple parameter; without this fix-up
      # the binder would assign `k = Tuple[K, V]` and `v = Dynamic[Top]`, and any call on
      # `k.<method-not-on-Tuple>` would false-fire.
      #
      # The rule fires only when the receiver yields exactly one value ({#land} asks for no other count),
      # {SlotLanding.auto_splat?} says the demand spreads, and {BlockAutoSplat} answers a table for that
      # value. A multi-arg yield (e.g. `each_with_index`'s `(element, index)` pair) is NOT auto-splatted —
      # matching Ruby semantics where a multi-arg yield to a `|a, b, c|` block fills the extra slot with nil
      # rather than splatting any element.
      #
      # @return the spread's table, or nil when the one value is not spread.
      def auto_splat_table(demand)
        required, optional, rest, post = demand
        return nil unless SlotLanding.auto_splat?(required, optional, rest, post)

        BlockAutoSplat.for(demand, @expected_param_types[0])
      end

      # `cursor` counts the positional slots in declaration order (required, optional, trailing), the order
      # {SlotLanding.fixed} answers in.
      def bind_positionals(params_node, bindings, cursor)
        cursor = bind_required_positionals(params_node, bindings, cursor)
        cursor = bind_optional_positionals(params_node, bindings, cursor)
        bind_trailing_positionals(params_node, bindings, cursor)
      end

      def bind_required_positionals(params_node, bindings, cursor)
        params_node.requireds.each do |param|
          bind_required_param(param, cursor, bindings)
          cursor += 1
        end
        cursor
      end

      def bind_optional_positionals(params_node, bindings, cursor)
        params_node.optionals.each do |param|
          bindings[param.name] = positional_type_at(cursor) if param.respond_to?(:name) && param.name
          cursor += 1
        end
        cursor
      end

      def bind_trailing_positionals(params_node, bindings, cursor)
        params_node.posts.each do |param|
          bind_required_param(param, cursor, bindings)
          cursor += 1
        end
        cursor
      end

      # `|*rest|` binds an Array of the leftover positional arguments: `Array[Dynamic[Top]]`, unless an
      # auto-splat answered a rest type ({BlockAutoSplat}). The expected types are per-position, not per-rest.
      def bind_rest(params_node, bindings)
        rest = params_node.rest
        return unless rest.respond_to?(:name) && rest&.name

        bindings[rest.name] =
          @splat_rest_type || Type::Combinator.nominal_of("Array", type_args: [Type::Combinator.untyped])
      end

      def bind_keywords(params_node, bindings)
        params_node.keywords.each do |kw|
          case kw
          when Prism::RequiredKeywordParameterNode, Prism::OptionalKeywordParameterNode
            bindings[kw.name] = Type::Combinator.untyped
          end
        end
      end

      def bind_keyword_rest(params_node, bindings)
        kw_rest = params_node.keyword_rest
        return unless kw_rest.respond_to?(:name) && kw_rest&.name

        symbol_nominal = Type::Combinator.nominal_of("Symbol")
        bindings[kw_rest.name] = Type::Combinator.nominal_of(
          "Hash",
          type_args: [symbol_nominal, Type::Combinator.untyped]
        )
      end

      def bind_block_param(params_node, bindings)
        name = Source::BlockParameter.name_of(params_node)
        return unless name

        bindings[name] = Type::Combinator.nominal_of(Proc)
      end

      # Required parameters in a block list can be either a plain `RequiredParameterNode` (named) or a
      # `MultiTargetNode` (the `|(a, b), c|` destructuring form). Slice 6 phase C sub-phase 2 delegates the
      # latter to {MultiTargetBinder}, which decomposes the slot's expected Tuple element-wise and binds
      # every named inner local. Other shapes (anonymous required parameters, forward arguments) are
      # silently skipped.
      def bind_required_param(param, cursor, bindings)
        case param
        when Prism::RequiredParameterNode
          bindings[param.name] = positional_type_at(cursor)
          mark_optimistic(param.name) if @optimistic_positions.include?(cursor)
        when Prism::MultiTargetNode
          nested = MultiTargetBinder.bind_marked(param, positional_type_at(cursor),
                                                 optimistic: @optimistic_positions.include?(cursor), scope: @scope)
          bindings.merge!(nested.types)
          nested.optimistic.each { |name| mark_optimistic(name) }
        end
      end

      # The type bound to positional slot `slot`: the value {#land} placed there, or `Dynamic[Top]` for a slot
      # nothing lands in. Without a landing (no value supplied, or an auto-splat's table) the slot is its own
      # index.
      def positional_type_at(slot)
        index = @landing ? @landing[slot] : slot
        type = @expected_param_types[index] unless index.equal?(SlotLanding::ABSENT)
        type || Type::Combinator.untyped
      end
    end
  end
end
