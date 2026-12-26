# frozen_string_literal: true

require "prism"

require_relative "../../type"
require_relative "../../effects/object_effects"
require_relative "../unknown_store_widening"
require_relative "../unmodelled_use"

module Rigor
  module Inference
    module IndexedNarrowing
      # Issue #4151 — what a store or mutator the evaluator ran on a receiver leaves of its slot entries, and the entry
      # that remembers a slot left filled. No type changes: the write drops the slot narrowing, so the slot reads the
      # receiver's element type, and a local written from a remembered slot (`x = h[:k]`, {.filled_read?}) takes the
      # popped-element mark, which only withholds the `nil` as diagnostic fuel.
      #
      # **Entry kinds.** {Scope}'s slot table holds, beside the narrowings under `:local` and `:ivar` (and the `key?`
      # guards' presence facts), a **filled entry** under `:filled_local` or `:filled_ivar` ({FILLED}). Its value is
      # {MARK}: it says nothing about the slot's type.
      #
      # **Recorded** by a write on the whole receiver that drops a slot narrowing under a literal key, where
      #
      # - the recorded fact cannot be `nil`, and
      # - the write is not proven able to leave the slot empty or holding another element:
      #   - **a mutator** ({.mutator}) is so proven where the {Effects::ObjectEffects} row of a carrier class and
      #     selector lists `removes`, `reorders` or `replaces` under `receiver`, or `rewrites` without `adds` (a `Hash`
      #     removal of `nil` values, or of literal keys other than the slot's, excepted), or where the table projects
      #     the selector as moving later indexes ({POSITION_SHIFTING_ADDERS});
      #   - **an index store** ({.store}) where the stored value may be `nil` or is absent, or the store splices.
      #
      # **Kept** across a later write on the receiver that records it again by the same test, and across a store under
      # another literal key.
      #
      # **Dropped**, wherever a slot narrowing is dropped or floored:
      #
      # - a store into the slot (`h[:k] = v`, a compound write there) and an emptying or splicing write on the receiver;
      # - a rebind of the receiver ({Scope#with_local}, {Scope#with_ivar});
      # - a call that receives the receiver without borrowing it, or may write it unseen, a block or closure that
      #   captures it, and a write through an alias ({SlotNarrowingEscape}, which floors a narrowing there and drops
      #   a filled entry);
      # - a loop back edge, a raise edge and a `retry` edge unless every way in holds it
      #   ({Scope::RaiseEdge}, {RetrySlotWidening});
      # - a join ({.join}) unless each arm holds it or still narrows the slot to a value that cannot be `nil`.
      #
      # The constants {.mutator} and {.store} reach at run time, {SlotNarrowingEscape} and {KeyPresenceGuard}, load
      # this module's namespace, so none is required here.
      module SlotWrite
        # The kind of a filled entry, by the kind of the receiver.
        FILLED = { local: :filled_local, ivar: :filled_ivar }.freeze
        # The value every filled entry holds.
        MARK = Type::Combinator.constant_of(true)
        # By carrier class, the adders that move every later index.
        POSITION_SHIFTING_ADDERS = Ractor.make_shareable(
          Effects::ObjectEffects.sets_by_class(:position_shifting_adders)
        )
        LITERAL_KEYS = [Symbol, String, Integer].freeze
        EMPTYING_WRITES = %w[removes reorders replaces].freeze
        private_constant :LITERAL_KEYS, :EMPTYING_WRITES

        module_function

        def filled?(kind) = FILLED.value?(kind)

        # The receiver's kind for an entry of `kind`, filled or not.
        def receiver_kind(kind) = FILLED.key(kind) || kind

        # Whether `value` is a read of a literal slot remembered as filled.
        def filled_read?(value, scope)
          return false if scope.indexed_narrowings.empty?
          return false unless value.is_a?(Prism::CallNode) && value.name == :[] && value.block.nil?

          arguments = value.arguments&.arguments
          return false unless arguments&.size == 1

          kind, name, key = IndexedNarrowing.stable_address(value.receiver, arguments.first)
          return false if kind.nil? || scope.indexed_narrowing(FILLED.fetch(kind), name, key).nil?

          !element_read_patched?(value.receiver, scope)
        end

        # A project source that defines `[]` on the receiver's class, or a `pre_eval:` reopen of it (ADR-17), may answer
        # `nil` for its own reasons, as {PoppedElement} reads a patched `pop`.
        def element_read_patched?(receiver_node, scope)
          registry = scope.environment&.project_patched_methods
          carrier_classes(scope.type_of(receiver_node)).any? do |klass|
            UnmodelledUse.project_definer?(scope, klass, :[]) || pre_eval_patch?(registry, klass)
          end
        end

        def pre_eval_patch?(registry, class_name)
          return false if registry.nil? || registry.empty?

          !registry.lookup(class_name: class_name, method_name: :[], kind: :instance).nil?
        end

        # `joined`, the entries both arms hold, with each filled entry one arm holds where the other still narrows the
        # slot to a value that cannot be `nil`. Every join of two scopes asks, so a table with no filled entry costs
        # no allocation.
        def join(joined, mine, theirs)
          joined = join_one_side(joined, mine, theirs) if any_filled?(mine)
          any_filled?(theirs) ? join_one_side(joined, theirs, mine) : joined
        end

        def any_filled?(table)
          return false if table.empty?

          table.each_key { |slot| return true if filled?(slot.receiver_kind) }
          false
        end

        def join_one_side(joined, filled, narrowed)
          filled.reduce(joined) do |table, (slot, mark)|
            next table unless filled?(slot.receiver_kind)

            fact = narrowed[slot.with(receiver_kind: receiver_kind(slot.receiver_kind))]
            fact && !KeyPresenceGuard.value_may_be_nil?(fact) ? table.merge(slot => mark).freeze : table
          end
        end

        # `scope` after {SlotNarrowingEscape} visited `node` for the entry `slot`, `stale` where `node` may write the
        # receiver unseen: a narrowing floors there, and a filled entry, which says only that no write may have emptied
        # the slot, goes.
        def after_visit(scope, slot, node, nesting, stale)
          kind = slot.receiver_kind
          return scope unless stale || emptying_call?(scope, slot, node, nesting)
          return scope.without_indexed_narrowing(kind, slot.receiver_name, slot.key) if filled?(kind)

          scope.with_indexed_narrowing(kind, slot.receiver_name, slot.key, SlotNarrowingEscape.floor)
        end

        # Whether `node` is a mutator on the receiver of the filled entry `slot` that may empty its slot. One the
        # statement runs has dropped the entry in {.mutator} already. One inside a block or lambda runs on the closure's
        # own scope, where a narrowing outside keeps its proof (ADR-138's limit) and a filled entry must not. A store
        # there already drops both.
        def emptying_call?(scope, slot, node, nesting)
          return false unless filled?(slot.receiver_kind) && node.instance_of?(Prism::CallNode)

          kind = receiver_kind(slot.receiver_kind)
          name = slot.receiver_name
          return false unless SlotNarrowingEscape.reads?(node.receiver, kind, name, nesting)

          type = kind == :local ? scope.local(name) : scope.ivar(name)
          arguments = node.arguments&.arguments || []
          !type.nil? && carrier_classes(type).any? { |klass| drops?(klass, node.name, arguments, slot.key) }
        end

        def mutator(scope, receiver, receiver_node, selector, arguments)
          return scope unless slots?(scope, receiver)

          classes = carrier_classes(scope.type_of(receiver_node))
          settle(scope, receiver) do |key|
            classes.any? { |klass| drops?(klass, selector, arguments, key) }
          end
        end

        # `stored` is the type the store writes; nil reads it from the last argument of a `[]=` call, which
        # `h.[]=()` does not have.
        def store(scope, receiver, node, indexes, stored)
          return scope unless slots?(scope, receiver)

          classes = carrier_classes(scope.type_of(node.receiver))
          stored ||= node.arguments && scope.type_of(node.arguments.arguments.last)
          dropped = stored.nil? || KeyPresenceGuard.value_may_be_nil?(stored) ||
                    classes.any? { |klass| splices?(klass, indexes, scope) }
          settle(scope, receiver) { dropped }
        end

        def slots?(scope, (kind, name))
          table = scope.indexed_narrowings
          return false if table.empty?

          table.each_key do |slot|
            return true if slot.receiver_name == name && receiver_kind(slot.receiver_kind) == kind
          end
          false
        end

        # Each entry of `receiver`, where the block answers whether the write may empty or replace the slot at a key.
        def settle(scope, (kind, name))
          scope.indexed_narrowings.reduce(scope) do |acc, (slot, fact)|
            next acc unless slot.receiver_name == name && receiver_kind(slot.receiver_kind) == kind

            if filled?(slot.receiver_kind)
              yield(slot.key) ? acc.without_indexed_narrowing(slot.receiver_kind, name, slot.key) : acc
            else
              keep = leaves_filled?(slot.key, fact) && !yield(slot.key)
              dropped = acc.without_indexed_narrowing(kind, name, slot.key)
              keep ? dropped.with_indexed_narrowing(FILLED.fetch(kind), name, slot.key, MARK) : dropped
            end
          end
        end

        # Whether the narrowing `fact` under `key` says a literal slot holds a value.
        def leaves_filled?(key, fact) = LITERAL_KEYS.include?(key.class) && !KeyPresenceGuard.value_may_be_nil?(fact)

        def members(type) = type.is_a?(Type::Union) ? type.members : [type]

        def carrier_classes(type)
          members(type).filter_map { |member| UnknownStoreWidening.carrier_class(member) }
        end

        def drops?(klass, selector, arguments, key)
          row = Effects::ObjectEffects.row(klass, selector)
          return false if row.nil?
          return true if POSITION_SHIFTING_ADDERS[klass]&.include?(selector)

          writes = row.values("receiver")
          return false unless writes.intersect?(EMPTYING_WRITES) ||
                              (writes.include?("rewrites") && !writes.include?("adds"))

          !(klass == "Hash" && leaves_filled_slot?(row, arguments, key))
        end

        # Whether a `Hash` removal cannot take out the slot at `key`, which holds no `nil`: the row removes `nil` values
        # only, or only what equals an argument and every argument is a literal key other than `key`.
        def leaves_filled_slot?(row, arguments, key)
          return true if row.values("removes") == ["nil"]
          return false unless row.values("removes") == ["argument"]

          arguments.all? do |argument|
            other = IndexedNarrowing.stable_key(argument)
            !other.nil? && other != key
          end
        end

        # Whether a store may move the elements around the one it writes: on an `Array`, one given a start and a length,
        # a splat or a `Range`. No slot is recorded on any carrier but `Hash` and `Array`
        # ({IndexedNarrowing.verbatim_slot?}).
        def splices?(klass, indexes, scope)
          klass == "Array" && (indexes.size != 1 || range_index?(indexes.first, scope))
        end

        def range_index?(node, scope)
          return true if node.is_a?(Prism::SplatNode)

          members(scope.type_of(node)).any? do |member|
            (member.is_a?(Type::Constant) && member.value.is_a?(::Range)) ||
              (member.is_a?(Type::Nominal) && member.class_name == "Range")
          end
        end
      end
    end
  end
end
