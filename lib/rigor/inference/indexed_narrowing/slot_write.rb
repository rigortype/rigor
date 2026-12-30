# frozen_string_literal: true

require "prism"

require_relative "../../type"
require_relative "../../effects/object_effects"
require_relative "../unknown_store_widening"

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
      # **Recorded** by a plain store or an index target into one literal slot ({.stored_slot}, issue #4356) on a
      # `Hash` or `Array` whose declared value type may be `nil`, where the stored value is proven as below, and by an
      # `&&=` of such a value into a slot already remembered.
      #
      # **Recorded** too by a write on the whole receiver that drops a slot narrowing under a literal key, where
      #
      # - the recorded fact cannot be `nil` and is not `Dynamic[top]`, which is what a call that may have written the
      #   slot leaves ({SlotNarrowingEscape.floor}), and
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
      # - a store into the slot, until {.stored_slot} records it again, and an emptying or splicing write on the
      #   receiver;
      # - a rebind of the receiver ({Scope#with_local}, {Scope#with_ivar});
      # - a call that receives the receiver without borrowing it, or may write it unseen, a block or closure that
      #   captures it, and a write through an alias ({SlotNarrowingEscape}, which floors a narrowing there and drops
      #   a filled entry);
      # - the entry of a loop or a block that may run more than once ({.repeated}): every entry on an instance
      #   variable, and each on a local the body names, since an earlier run may have written it;
      # - a raise edge unless every way in holds it ({Scope::RaiseEdge}), and a `retry` edge where a scope on it does
      #   not hold it ({RetrySlotWidening});
      # - a join ({.join}) unless each arm holds it or still narrows the slot to a value that cannot be `nil`.
      #
      # The constants the functions here reach at run time ({SlotNarrowingEscape}, {KeyPresenceGuard},
      # {RetrySlotWidening}, {CapturedLocals}) load this module's namespace or are loaded by the evaluator that calls
      # in, so none is required here.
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
        # The nodes that rebind an instance variable, and the index writes that store into a slot of one.
        IVAR_REBINDS = Set[
          Prism::InstanceVariableWriteNode, Prism::InstanceVariableOrWriteNode, Prism::InstanceVariableAndWriteNode,
          Prism::InstanceVariableOperatorWriteNode, Prism::InstanceVariableTargetNode
        ].freeze
        INDEX_STORES = Set[
          Prism::IndexOrWriteNode, Prism::IndexAndWriteNode, Prism::IndexOperatorWriteNode, Prism::IndexTargetNode
        ].freeze
        private_constant :LITERAL_KEYS, :EMPTYING_WRITES, :IVAR_REBINDS, :INDEX_STORES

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

        # Whether a `pre_eval:` file reopens `[]` or `[]=` on the receiver's class (ADR-17), whose answer is then its
        # own, as {PoppedElement} reads a patched `pop`. A project source that defines `[]` needs no test here: the read
        # is then a call nothing models, which has dropped the entry ({SlotNarrowingEscape}).
        def element_read_patched?(receiver_node, scope)
          registry = scope.environment&.project_patched_methods
          return false if registry.nil? || registry.empty?

          carrier_classes(scope.type_of(receiver_node)).any? do |klass|
            !registry.lookup(class_name: klass, method_name: :[], kind: :instance).nil? ||
              !registry.lookup(class_name: klass, method_name: :[]=, kind: :instance).nil?
          end
        end

        # `scope`, `before` past the store `node` made into the literal slot `address`, with that slot remembered as
        # filled where the stored value's type has no `nil` and the receiver's declared value type would read `nil`
        # back. `stored` is an index target's slot before the binder's softening, or a compound write's result; a
        # plain `[]=` passes none. The `nil` of any other receiver is never read, so it records nothing.
        #
        # Only a store that records no narrowing is remembered here. A filled entry held beside one would be dropped at
        # the next emptying write the narrowing survives, so `||=` and an operator write, which record theirs, do not
        # reach it.
        def stored_slot(scope, before, address, node, stored)
          receiver_type = scope.type_of(node.receiver)
          return scope unless nil_valued?(receiver_type) && IndexedNarrowing.verbatim_slot?(receiver_type, address.last)

          kind, name, key = address
          filled = FILLED.fetch(kind)
          value =
            case node
            when Prism::CallNode
              node.arguments && scope.type_of(node.arguments.arguments.last)
            when Prism::IndexTargetNode
              stored
            when Prism::IndexAndWriteNode
              # `&&=` stores nothing over a `nil`, so it records none of its own: it only keeps an entry already
              # there, which like any entry may be stale after a keyed store (`h.store(:k, nil)`).
              scope.type_of(node.value) if before.indexed_narrowing(filled, name, key)
            end
          value && proof?(value) ? scope.with_indexed_narrowing(filled, name, key, MARK) : scope
        end

        # Whether some member of the receiver's type is a generic whose value type, its last argument, may be `nil`.
        def nil_valued?(type)
          members(type).any? do |member|
            member.is_a?(Type::Nominal) && !member.type_args.empty? &&
              KeyPresenceGuard.value_may_be_nil?(member.type_args.last)
          end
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
            fact && proof?(fact) ? table.merge(slot => mark).freeze : table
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

        # `scope` past the block or lambda `closure`, without the filled entries of each instance variable it rebinds or
        # stores into, which its own scope drops and the enclosing one would keep.
        def after_closure(scope, closure)
          return scope unless any_filled?(scope.indexed_narrowings)

          scope.indexed_narrowings.each_key do |slot|
            next unless slot.receiver_kind == :filled_ivar && writes_ivar?(closure, slot.receiver_name)

            scope = forget(scope, slot)
          end
          scope
        end

        def writes_ivar?(node, name)
          return true if IVAR_REBINDS.include?(node.class) && node.name == name

          if INDEX_STORES.include?(node.class) || (node.instance_of?(Prism::CallNode) && node.name == :[]=)
            on = node.receiver
            return true if on.instance_of?(Prism::InstanceVariableReadNode) && on.name == name
          end
          node.rigor_each_child { |child| return true if writes_ivar?(child, name) }
          false
        end

        # Whether `node` is a mutator on the receiver of the filled entry `slot` that may empty its slot. One the
        # statement runs has dropped the entry in {.mutator} already. One inside a block or lambda runs on the closure's
        # own scope, where a narrowing outside keeps its proof (ADR-138's limit) and a filled entry must not. A rebind
        # of an instance variable there, and a store into its slot, are {.after_closure}'s.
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

        # Whether `key` is a `key?` guard's key read from the variable `kind`/`name`, which a write on it may change
        # ({Scope#without_indexed_narrowings_for}).
        def guard_rooted?(key, kind, name)
          key.is_a?(KeyPresenceGuard::KeyExpr) && key.root[0] == kind && key.root[1] == name
        end

        # Whether the entry of a repeating block over `body` may differ from its plain entry.
        def reentry?(body, scope)
          !body.nil? && (any_filled?(scope.indexed_narrowings) || CapturedLocals.may_touch_capture?(body, scope))
        end

        # `scope`, the entry of a loop or repeating block over `body`, without the filled entries an earlier run of
        # the body may have made false: every one on an instance variable, and every one on a local the body names.
        def repeated(scope, body)
          return scope if body.nil? || !any_filled?(scope.indexed_narrowings)

          scope.indexed_narrowings.each_key do |slot|
            kind = slot.receiver_kind
            next unless filled?(kind)
            next if kind == :filled_local && !RetrySlotWidening.names?(body, slot.receiver_name)

            scope = forget(scope, slot)
          end
          scope
        end

        def slots?(scope, (kind, name))
          table = scope.indexed_narrowings
          return false if table.empty?

          table.each_key do |slot|
            return true if slot.receiver_name == name && receiver_kind(slot.receiver_kind) == kind
            return true if guard_rooted?(slot.key, kind, name)
          end
          false
        end

        def forget(scope, slot)
          scope.without_indexed_narrowing(slot.receiver_kind, slot.receiver_name, slot.key)
        end

        # Each entry of `receiver`, where the block answers whether the write may empty or replace the slot at a key.
        def settle(scope, (kind, name))
          scope.indexed_narrowings.reduce(scope) do |acc, (slot, fact)|
            next forget(acc, slot) if guard_rooted?(slot.key, kind, name)
            next acc unless slot.receiver_name == name && receiver_kind(slot.receiver_kind) == kind

            if filled?(slot.receiver_kind)
              yield(slot.key) ? forget(acc, slot) : acc
            else
              keep = leaves_filled?(slot.key, fact) && !yield(slot.key)
              dropped = acc.without_indexed_narrowing(kind, name, slot.key)
              keep ? dropped.with_indexed_narrowing(FILLED.fetch(kind), name, slot.key, MARK) : dropped
            end
          end
        end

        # Whether the narrowing `fact` under `key` says a literal slot holds a value.
        def leaves_filled?(key, fact) = LITERAL_KEYS.include?(key.class) && proof?(fact)

        # Whether `fact` says its slot holds a value: not one that may be `nil`, and not the floor a call that may
        # have written the slot left ({SlotNarrowingEscape.floor}), which equals any other `Dynamic[top]`.
        def proof?(fact) = !SlotNarrowingEscape.floored?(fact) && !KeyPresenceGuard.value_may_be_nil?(fact)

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
