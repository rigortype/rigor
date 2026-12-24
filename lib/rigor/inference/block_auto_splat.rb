# frozen_string_literal: true

require_relative "../type"
require_relative "multi_target_binder"
require_relative "slot_landing"
require_relative "untyped_arm"

module Rigor
  module Inference
    # The auto-splat half of {BlockParameterBinder}: given a block's positional demand ({SlotDemand}) and the
    # one value the receiver yields, it answers the positional table the block's names are bound from, one
    # entry per slot in declaration order (required, optional, trailing).
    #
    # Ruby blocks (NOT lambdas) spread a single yielded array-ish value across their positionals, and CRuby
    # decides that on the PARAMETER LIST alone ({SlotLanding.auto_splat?}) — never on the value. So the
    # carrier only decides how precisely each position can be filled, and a carrier this module cannot
    # decompose lowers the positions to `Dynamic[Top]` rather than cancelling the spread (issue #1116).
    #
    # Each member of the carrier (a union distributes; anything else is its own single member) contributes
    # one {Table}, and {join} folds them into the answer:
    #
    # - a `Type::Tuple` spreads element-wise, each element in the slot {SlotLanding.fixed} lands it in
    #   (ADR-116 WD15, #3533): required and trailing positionals first, then the optionals from the left,
    #   then the rest. So `|*r, v|` over `[K, V]` binds `v` to `V`, and `|a, b = 9, c|` over `[K, V]` binds
    #   `c` to `V` and leaves `b` to its default. A slot no element lands in is left unfilled and binds
    #   `Dynamic[Top]`;
    # - an `Array[T]` ({MultiTargetBinder.array_element_type}) binds `T` to every required and trailing
    #   positional, `Dynamic[Top]` to every optional one (a short array hands it its default, not `nil`),
    #   and `Array[T]` to a named rest. A short array pads the fixed positions with `nil` at runtime, so
    #   those positions are reported optimistic (issue #1093);
    # - an opaque array carrier — a raw `Array`, an `Array[untyped]` / `Array[top]`, a `Refined` /
    #   `Difference` over either, or a `Dynamic` over any `Array` however precise — binds `Dynamic[Top]` to
    #   every position: the floor `MultiTargetBinder` binds for the same undecomposable right-hand side, and
    #   the reason `[1, 2].tap { |a, b| a.succ }` no longer reads `a` as the whole `Array` (issue #1116);
    # - a bare `nil` binds `nil` to every position. `nil` has no `to_ary`, so CRuby passes it as the one
    #   argument and `|a, b|` sees `nil, nil` — which is also what the wrap `[nil]` pads to, so the two
    #   readings agree here, and {join} takes that `nil` back out of any position another member fills;
    # - every other member takes the same `Dynamic[Top]` floor as the opaque one, and does NOT license the
    #   spread on its own. It is the member the union knows least about, and joining it as a value would put
    #   a nil-bearing element beside a nil-free one: `String#scan`'s `String | Array[String?]` yield joins a
    #   capture's `String?` against the whole match's `String` and fires `call.possible-nil-receiver` on the
    #   correlated-invariant `refinements[name.to_sym]`, which ADR-5 ranks above the precision.
    #
    # A union with an untyped arm beside listed values ({UntypedArm}, issue #4218) spreads its typed part, and each
    # position is untyped beside the values it lists there.
    #
    # The spread needs at least one Tuple, `Array[T]` or opaque array member; a carrier with none of them
    # ({#for} answers nil) leaves the binder's declared types alone, which binds the value to the first
    # parameter and `Dynamic[Top]` after. So a lone value with no `to_ary` is NOT wrapped as `[value]` the
    # way `a, b = value` wraps it: the one-value premise of auto-splat is the RBS block signature's arity,
    # which nothing here can check against the actual yield, and a wrong wrap binds `nil` to a parameter the
    # block receives a value in.
    #
    # See docs/internal-spec/inference-engine.md for the binding contract.
    module BlockAutoSplat
      # A positional table: the type per position, the positions bound optimistically, and the named rest's
      # type (nil for the `Array[Dynamic[Top]]` default). One arm produces one; {join} folds them into one.
      # Private as a name — {#for} hands the folded value out, and nothing outside constructs one.
      Table = Data.define(:types, :optimistic_positions, :rest_type)
      private_constant :Table

      # The arm kinds that make a member an array as far as the spread is concerned, so that a union
      # carrying one of them spreads even where its other members do not decompose.
      ARRAY_CARRIER_ARMS = %i[tuple array opaque].freeze
      private_constant :ARRAY_CARRIER_ARMS

      module_function

      # @param demand — the block's {SlotDemand}: `[required, optional, rest, post, ...]`.
      # @param carrier — the one value the receiver yields.
      # @return the folded {Table}, or nil when no member is an array carrier and the
      #   spread must leave the declared types alone.
      def for(demand, carrier)
        typed = UntypedArm.typed_part(carrier)
        table = typed && self.for(demand, typed)
        return table.with(types: table.types.map { |type| UntypedArm.join([type]) }, rest_type: nil) if table

        arms = arms_of(carrier)
        return nil if arms.nil?

        join(arms.map { |member, kind| table_for(demand, member, kind) })
      end

      def arms_of(carrier)
        members = carrier.is_a?(Type::Union) ? carrier.members : [carrier]
        arms = members.map { |member| [member, arm_of(member)] }
        arms.any? { |_, kind| ARRAY_CARRIER_ARMS.include?(kind) } ? arms : nil
      end

      def arm_of(member)
        return :tuple if member.is_a?(Type::Tuple)
        return :array if MultiTargetBinder.array_element_type(member)
        return :opaque if opaque_array_carrier?(member)
        return :nil_value if nil_literal?(member)

        :unknown
      end

      # A carrier that is an array the module may not decompose into per-position types: the raw `Array`, an
      # `Array[untyped]` / `Array[top]`, a `Refined` / `Difference` over either, and a `Dynamic` over ANY
      # carrier that would license the spread — `Dynamic[Array[Integer]]`, `Dynamic[[Integer, String]]`,
      # `Dynamic[Array[Integer] | nil]` alike. {MultiTargetBinder.array_element_type} declines every
      # `Dynamic` wrapper on purpose: the value is gradual, and projecting its static facet would hand each
      # position a bare `T` that licenses the negative rules (issue #1093, ADR-5). That is a reason to floor
      # the positions, not a reason to leave the whole value on the first parameter, so the facet decides
      # only whether CRuby would splat.
      def opaque_array_carrier?(type)
        case type
        when Type::Nominal then type.class_name == "Array"
        when Type::Refined, Type::Difference then opaque_array_carrier?(type.base)
        when Type::Dynamic then !arms_of(type.static_facet).nil?
        else false
        end
      end

      def table_for(demand, member, kind)
        case kind
        when :tuple then tuple_table(demand, member.elements)
        when :array then array_table(demand, MultiTargetBinder.array_element_type(member))
        when :nil_value then uniform_table(demand, member)
        else uniform_table(demand, Type::Combinator.untyped)
        end
      end

      # Each element in the slot {SlotLanding.fixed} lands it in, read leniently as a spread block is. A slot
      # no element lands in stays nil, which the binder and {join} read as `Dynamic[Top]`: Ruby hands a
      # required or trailing slot `nil` there and an optional one its default, and a block slot past the tuple
      # has always bound the floor (`MultiTargetBinder.decompose_tuple` pads with `Constant[nil]` and softens
      # `X | nil` instead, which is why the tuple is not delegated to it).
      def tuple_table(demand, elements)
        required, optional, rest, post = demand
        slots = SlotLanding.fixed(elements.size, required, optional, rest, post, strict: false).first
        types = slots.map { |index| index.equal?(SlotLanding::ABSENT) ? nil : elements[index] }
        Table.new(types: types, optimistic_positions: [], rest_type: nil)
      end

      def array_table(demand, element)
        required, optional, _rest, posts = demand
        Table.new(
          types: Array.new(required) { element } + Array.new(optional) { Type::Combinator.untyped } +
                 Array.new(posts) { element },
          optimistic_positions: (0...required).to_a + ((required + optional)...(required + optional + posts)).to_a,
          rest_type: Type::Combinator.nominal_of("Array", type_args: [element])
        )
      end

      # One type for every position: the `Dynamic[Top]` floor of a member the module cannot decompose, or
      # the `nil` a `nil` member hands each of them. The `nil` rest_type leaves a named rest on the binder's
      # `Array[Dynamic[Top]]` default, which is right for both — CRuby gives `nil.tap { |a, *r| }` an empty
      # `r`, and an opaque carrier says nothing about the leftovers.
      def uniform_table(demand, type)
        required, optional, _rest, post = demand
        Table.new(types: Array.new(required + optional + post) { type }, optimistic_positions: [], rest_type: nil)
      end

      # A single member's table is used as is. Across members, a position any member leaves unfilled (a slot
      # past a short Tuple) or fills with `Dynamic[Top]` stays `Dynamic[Top]`, and a member's bare `nil`
      # drops out of a position another member fills with a value, that position then being optimistic —
      # `MultiTargetBinder`'s cross-member softening. A named rest joins only when every member supplies
      # one; otherwise the binder's `Array[Dynamic[Top]]` default stands.
      def join(tables)
        types, softened = join_types(tables.map(&:types))
        rests = tables.map(&:rest_type)
        Table.new(
          types: types,
          optimistic_positions: (tables.flat_map(&:optimistic_positions) + softened).uniq,
          rest_type: rests.include?(nil) ? nil : Type::Combinator.union(*rests)
        )
      end

      # @return the joined table and the positions it softened.
      def join_types(tables)
        return [tables.first, []] if tables.size == 1

        softened = []
        joined = Array.new(tables.map(&:size).max) do |i|
          column = tables.map { |table| table[i] }
          next Type::Combinator.untyped if column.any? { |t| t.nil? || Type::Combinator.untyped?(t) }

          firm = column.reject { |t| nil_literal?(t) }
          next Type::Combinator.union(*column) if firm.empty? || firm.size == column.size

          softened << i
          Type::Combinator.union(*firm)
        end
        [joined, softened]
      end

      def nil_literal?(type) = type.is_a?(Type::Constant) && type.value.nil?

      # {#for} is the whole surface; the arms and the fold are this module's own business, and keeping them
      # off the singleton stops a caller reaching past the fold for one member's table.
      private_class_method :arms_of, :arm_of, :opaque_array_carrier?, :table_for, :tuple_table, :array_table,
                           :uniform_table, :join, :join_types, :nil_literal?
    end
  end
end
