# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "../effects/catalog"
require_relative "../effects/object_effects"
require_relative "../source/reflective_call"
require_relative "alias_mutation_floor"
require_relative "dynamic_origin"
require_relative "indexed_narrowing"
require_relative "intervening_ivar_reset"
require_relative "mutation_widening"
require_relative "receiver_alias"
require_relative "unmodelled_use"

module Rigor
  module Inference
    # Issue #4094 — a `receiver[key]` slot narrowing is a claim about an object's content, so it must end when code
    # the call site does not spell may write that object. {IndexedNarrowing} ends it on a write or mutator spelled on
    # the receiver; this module ends it for the other paths, and asks the decisions the mutable-value floors already
    # make rather than a second one:
    #
    # - **a hand-off** ({UnmodelledUse.escaping_hand_off?}, ADR-135 S3): the receiver passed bare to a call, `super`
    #   or `yield` that does not borrow it, to a callee the census reads as writing it, or with a literal block. A
    #   splat (`*a`, `**h`) copies the container, so the callee cannot reach a slot of it;
    # - **an unmodelled call on the receiver** ({UnmodelledUse.unmodelled_receiver_call?}), and a call that yields
    #   the receiver to its block (`h.tap { |x| x[:k] += 1 }`);
    # - **another holder** ({AliasMutationFloor}'s frame facts): a write through a local linked to the receiver
    #   (`g = h; g[:k] += 1`), and, once the receiver is held by a non-local (`@x = h`, `[h]`, a closure that may run
    #   later), any call or write not proven to leave it alone;
    # - **an instance-variable receiver**: a call that may run code of `self` ({InterveningIvarReset.candidate?});
    # - **a write the call does not spell on the variable**: a mutator sent by name, a write through an expression
    #   that may evaluate to it (`(h || {})[:k] = 1`), or a core iterator given a writer (`[h].each(&:clear)`).
    #
    # A call proven pure ({.pure?}) keeps the narrowing: an engine probe, a `Kernel` call the effect catalogue says
    # touches only output (`puts h`), and a core reader of a value class (`h.size`, `h.key?(:k)`).
    #
    # Only narrowings under a literal key are read. A `key?` guard's presence fact has its own rules
    # ({KeyPresenceGuard}). Not covered: a write through the container the receiver came out of (#4144), an object a
    # callee kept at an earlier hand-off and writes later, a parameter or other object the caller still holds, a write
    # through a second instance variable bound to the same object, and a mutator named by a variable (`&op`).
    module SlotNarrowingEscape
      WRITE_NODES = Set[
        Prism::IndexOrWriteNode, Prism::IndexAndWriteNode, Prism::IndexOperatorWriteNode, Prism::IndexTargetNode,
        Prism::CallOrWriteNode, Prism::CallAndWriteNode, Prism::CallOperatorWriteNode, Prism::CallTargetNode
      ].freeze
      # The index writes whose rvalue runs before the slot is stored.
      STORE_NODES = Set[Prism::IndexOrWriteNode, Prism::IndexAndWriteNode, Prism::IndexOperatorWriteNode].freeze
      LITERAL_KEYS = [Symbol, String, Integer].freeze
      NO_SUBJECTS = [].freeze
      NO_EXEMPT = [].freeze
      # The iterators that take the method to run as a Symbol argument (`inject(:merge!)`): the object-effects
      # table's memo-first block takers.
      OPERATOR_TAKERS = Effects::ObjectEffects.selector_set(:memo_first)
      # The calls whose result may be their receiver (`h.to_h`, `s.to_s`), from the same table. Asked of a call with no
      # argument and no block.
      SELF_ANSWERING = Effects::ObjectEffects.projection(:receiver_results).fetch(:always)
      private_constant :WRITE_NODES, :STORE_NODES, :LITERAL_KEYS, :NO_SUBJECTS, :NO_EXEMPT,
                       :OPERATOR_TAKERS, :SELF_ANSWERING

      module_function

      # `scope` after `node`, a call the evaluator ran, with the narrowings it may have made stale floored ({.floor}).
      # `before` is the scope the call was entered with. A store or mutator the call spells on the receiver is
      # {IndexedNarrowing.invalidate_after_call}'s.
      def after_call(node, scope, evaluator, before)
        return scope if scope.indexed_narrowings.empty?

        # The operands too: a condition's `a < write(h)` floors before the branches read the slot.
        sweep(node, scope, Walk.new(evaluator, before, 0), false, NO_EXEMPT)
      end

      # `scope` after the statement `node`, with each narrowing floored that a call or write anywhere in it may have
      # made stale. Only a narrowing the statement was entered with is asked: one the statement records itself is
      # recorded after its operands ran. The walk is {UnmodelledUse.sweep}'s: a statement list the evaluator runs
      # statement by statement is left to that run.
      def after_statement(node, scope, evaluator, before)
        return scope if scope.indexed_narrowings.empty? || before.indexed_narrowings.empty?

        entered = before.indexed_narrowings
        sweep(node, scope, Walk.new(evaluator, before, 0), true, NO_EXEMPT) { |key| entered.key?(key) }
      end

      # The evaluator and entry scope of one walk, and the closures between the statement and the node.
      Walk = Data.define(:evaluator, :before, :nesting) do
        def deeper = with(nesting: nesting + 1)
      end
      private_constant :Walk

      def sweep(node, scope, walk, flowing, exempt, &)
        return scope if scope.indexed_narrowings.empty? || node.instance_of?(Prism::DefNode)

        scope = visit(node, scope, walk, exempt, &)
        exempt = exempting(node, exempt)
        walk = walk.deeper if node.instance_of?(Prism::BlockNode) || node.instance_of?(Prism::LambdaNode)
        flowing &&= UnmodelledUse.flow_node?(node)
        node.rigor_each_child do |child|
          next if flowing && child.instance_of?(Prism::StatementsNode)

          scope = sweep(child, scope, walk, flowing, exempt, &)
        end
        scope
      end

      # The slot `node` stores into after its operands run, added to `exempt`.
      def exempting(node, exempt)
        return exempt unless STORE_NODES.include?(node.class)

        receiver = IndexedNarrowing.stable_receiver(node.receiver)
        first = node.arguments&.arguments&.first
        key = first && IndexedNarrowing.stable_key(first)
        receiver && !key.nil? ? exempt + [[receiver.first, receiver.last, key]] : exempt
      end

      def visit(node, scope, walk, exempt)
        hand_off = UnmodelledUse.hand_off_node?(node)
        return scope unless hand_off || WRITE_NODES.include?(node.class)

        # One answer a receiver: a local's name and an instance variable's never collide.
        verdicts = {}
        scope.indexed_narrowings.each do |key, type|
          next unless LITERAL_KEYS.include?(key.key.class) && !floored?(type)
          next if block_given? && !yield(key)
          next if exempt.include?([key.receiver_kind, key.receiver_name, key.key])

          kind = key.receiver_kind
          name = key.receiver_name
          stale = verdicts.fetch(name) do
            verdicts[name] =
              hand_off ? call_stales?(node, kind, name, scope, walk) : write_stales?(node, kind, name, walk)
          end
          scope = scope.with_indexed_narrowing(kind, name, key.key, floor) if stale
        end
        scope
      end

      # ADR-135 WD6: a value fact floors to the gradual member alone. Forgetting the narrowing instead would read the
      # slot back as the receiver's declared value type and report a nil receiver on a slot no one cleared.
      def floor = DynamicOrigin.untyped(DynamicOrigin::WITHHELD_MUTATION_FLOOR)

      def floored?(type) = type == floor

      # Whether the call, `super` or `yield` `node` may write a slot of the variable's object.
      def call_stales?(node, kind, name, scope, walk)
        return true if handed?(node, kind, name, walk) && !borrowed?(node, scope, walk)

        on = node.instance_of?(Prism::CallNode) ? node.receiver : nil
        return receiver_call_stales?(node, kind, name, scope) if reads?(on, kind, name, walk.nesting)
        return true if on && written_through?(node, kind, name, scope, walk)

        return false if pure?(node, scope, walk)

        (kind == :ivar && InterveningIvarReset.candidate?(node)) || held?(node, name, walk) ||
          through_alias?(node, on, kind, name, walk)
      end

      # A compound write or target on another receiver (`g[:k] += 1`, `@x[:k] ||= 1`, `arr[0][:k], x = v`).
      def write_stales?(node, kind, name, walk)
        on = node.receiver
        return false if reads?(on, kind, name, walk.nesting)
        return true if evaluates_to?(on, kind, name, walk.nesting)

        (kind == :ivar && InterveningIvarReset.self_call?(node)) || held?(node, name, walk) ||
          through_alias?(node, on, kind, name, walk)
      end

      # A call on the receiver itself. The spelled writers are {IndexedNarrowing}'s, which keeps the other slots of a
      # literal-key store.
      def receiver_call_stales?(node, kind, name, scope)
        type = kind == :local ? scope.local(name) : scope.ivar(name)
        return false if untracked_slot_read?(node, type)
        return true if node.block.instance_of?(Prism::BlockNode) && hands_self_to_block?(type, node)
        return true if writes_by_name?(node)

        UnmodelledUse.unmodelled_receiver_call?(type, UnmodelledUse.sent_selector(node), scope)
      end

      # `h[key]` on a receiver nothing is known of. Reading the slot is what the narrowing is about, so the read
      # does not end it, as it would for any other call on an object of unknown class.
      def untracked_slot_read?(node, type)
        node.name == :[] && node.block.nil? && !type.nil? && !IndexedNarrowing.fully_tracked_receiver_type?(type)
      end

      # A call on the receiver that may run a mutator it does not spell: `h.send(:store, …)`, a `send` of a name that
      # is not a literal, or a method object of a mutator (`h.method(:store)`).
      def writes_by_name?(node)
        sent = Source::ReflectiveCall.invocation(node)
        return sent.method_name.nil? || mutator_name?(sent.method_name) if sent
        return false unless Source::ReflectiveCall.method_handle?(node)

        name = Source::ReflectiveCall.handle_name(node)
        !name.nil? && mutator_name?(name)
      end

      def mutator_name?(selector) = MutationWidening::SHAPE_MUTATORS.include?(selector)

      # Whether `node` writes through a receiver expression that may evaluate to the variable's object:
      # `(c ? h : {})[:k] = 1`, `(h || {}).store(:k, 2)`, `h.to_h[:k] = 1`.
      def written_through?(node, kind, name, scope, walk)
        return false unless node.instance_of?(Prism::CallNode) && evaluates_to?(node.receiver, kind, name, walk.nesting)

        mutator_name?(UnmodelledUse.sent_selector(node)) || receiver_call_stales?(node, kind, name, scope)
      end

      def evaluates_to?(node, kind, name, nesting)
        while node.instance_of?(Prism::CallNode) && SELF_ANSWERING.include?(node.name) && node.arguments.nil? &&
              node.block.nil? && node.receiver
          node = node.receiver
        end
        ReceiverAlias.mutated_reads(node).any? { |read| reads?(read, kind, name, nesting) }
      end

      # Whether a core iterator is told what to run on the objects it yields, and that may write one: `&:clear`,
      # `&method(:poke)`, `inject(:merge!)`.
      def writer_given?(node)
        block = node.block
        return writer_reference?(block.expression) if block.instance_of?(Prism::BlockArgumentNode)

        OPERATOR_TAKERS.include?(node.name) && writer_reference?(node.arguments&.arguments&.last)
      end

      # A Symbol naming a mutator, or a method object, whose method nothing here reads.
      def writer_reference?(node)
        case node
        when Prism::SymbolNode then mutator_name?(node.unescaped.to_sym)
        when Prism::CallNode then Source::ReflectiveCall.method_handle?(node)
        else false
        end
      end

      # Whether the object-effects table says the block of `node`, a call on the receiver, is given the receiver itself
      # (`h.tap { |x| x[:k] += 1 }`, `h.instance_exec { self[:k] = 1 }`): a row that yields `self` or rebinds it.
      def hands_self_to_block?(type, node)
        class_name = UnmodelledUse.carrier_class(type)
        row = class_name && Effects::ObjectEffects::TABLE.row(class_name, node.name)
        !row.nil? && (row.values("yields").include?("self") || row.values("rebinds_self").include?(true))
      end

      # Whether `node` hands the variable's object itself to code that may keep or write it.
      def handed?(node, kind, name, walk)
        !!node.arguments&.arguments&.any? { |argument| hands?(argument, kind, name, walk.nesting) }
      end

      def hands?(argument, kind, name, nesting)
        case argument
        when Prism::SplatNode then false
        when Prism::KeywordHashNode
          argument.elements.any? do |pair|
            next false unless pair.instance_of?(Prism::AssocNode)

            value = pair.value
            value = value.value if value.instance_of?(Prism::ImplicitNode)
            reads?(value, kind, name, nesting)
          end
        else reads?(argument, kind, name, nesting)
        end
      end

      def reads?(node, kind, name, nesting)
        case node
        when Prism::LocalVariableReadNode then kind == :local && node.name == name && node.depth >= nesting
        when Prism::InstanceVariableReadNode then kind == :ivar && node.name == name
        else false
        end
      end

      # Whether an argument hand-off to `node` is a borrow. A literal block may write what it is passed
      # (`each_with_object(h) { |_, acc| acc[:k] = 1 }`), and a callee the census floors writes it.
      def borrowed?(node, scope, walk)
        return false if node.instance_of?(Prism::CallNode) && node.block.instance_of?(Prism::BlockNode)
        return true if borrowing_kernel_call?(node, scope)
        return false unless node.instance_of?(Prism::CallNode)
        return false if writer_given?(node) || walk.evaluator.hand_off_census_owned?(node, walk.before)

        !UnmodelledUse.escaping_hand_off?(node, walk.evaluator, walk.before, walk.nesting)
      end

      # Whether `node` is proven to write no object it was not handed.
      def pure?(node, scope, walk)
        return false unless node.instance_of?(Prism::CallNode)
        return true if UnmodelledUse.probe?(node) || borrowing_kernel_call?(node, scope)
        return true if conversion_call?(node, scope)
        return false if writer_given?(node)

        receiver = node.receiver
        return false if receiver.nil?

        selector = UnmodelledUse.sent_selector(node)
        return false if MutationWidening::SHAPE_MUTATORS.include?(selector)

        loader = walk.before.environment.rbs_loader
        !loader.nil? && UnmodelledUse.core_reader?(walk.before.type_of(receiver), selector, scope, loader)
      end

      # A `Kernel` call the effect catalogue (ADR-103) says touches nothing but the output streams, which the project
      # does not redefine: `puts`, `p`, `warn`, `format`. It reads what it is handed and keeps none of it.
      def borrowing_kernel_call?(node, scope)
        return false unless node.instance_of?(Prism::CallNode)

        receiver = node.receiver
        return false unless receiver.nil? || receiver.instance_of?(Prism::SelfNode)

        entry = Effects::Catalog.default.lookup("Kernel", node.name.to_s, posture: false)
        return false if entry.nil? || entry.labels.top?
        return false unless entry.labels.to_a.all? { |label| label.start_with?("io.output") }

        own = scope.self_type
        class_name = own.respond_to?(:class_name) ? own.class_name : "Object"
        !UnmodelledUse.project_definer?(scope, class_name, node.name)
      end

      # A call of one of `Kernel`'s conversion functions (`Integer(y)`, `Array(y)`, `URI(y)`), the methods it names
      # like a class, which the project does not redefine. It converts its argument and runs no method of `self`, so
      # it writes nothing it was not handed. Not a borrow: `Hash(h)` answers `h` itself.
      def conversion_call?(node, scope)
        return false unless node.block.nil? && (node.receiver.nil? || node.receiver.instance_of?(Prism::SelfNode))
        return false unless /\A[A-Z]/.match?(node.name)

        loader = scope.environment.rbs_loader
        return false if loader.nil? || loader.instance_method(class_name: "Kernel", method_name: node.name).nil?

        own = scope.self_type
        class_name = own.respond_to?(:class_name) ? own.class_name : "Object"
        !UnmodelledUse.project_definer?(scope, class_name, node.name)
      end

      # Whether something other than a local of the frame holds the receiver's object by the time `node` runs.
      def held?(node, name, walk)
        facts = AliasMutationFloor.facts_for(walk.before)
        !facts.nil? && AliasMutationFloor.held_by?(facts, name, offset(facts, node))
      end

      # Whether `node` writes (on `receiver`, or an argument of it) through a local that holds the same object.
      def through_alias?(node, receiver, kind, name, walk)
        facts = AliasMutationFloor.facts_for(walk.before)
        return false if facts.nil?

        others = other_holders(node, facts, kind, name)
        return false if others.empty?

        ReceiverAlias.mutated_reads(receiver).any? { |read| others.include?(ReceiverAlias.read_name(read)) } ||
          (UnmodelledUse.hand_off_node?(node) && others.any? { |other| handed?(node, :local, other, walk) })
      end

      # The locals that may hold the receiver's object itself. An instance variable is linked by no local write the
      # facts read, so for one they are the locals bound from a non-local holder (`g = @h`).
      def other_holders(node, facts, kind, name)
        return AliasMutationFloor.held_names(facts) || NO_SUBJECTS if kind == :ivar

        group = AliasMutationFloor.reach({ name => 0 }, facts.links, offset(facts, node))
        group.keys - [name]
      end

      def offset(facts, node)
        location = (node.respond_to?(:message_loc) && node.message_loc) || node.location
        start = location.start_offset
        facts.deferred.any? { |from, to| start >= from && start < to } ? Float::INFINITY : start
      end
    end
  end
end
