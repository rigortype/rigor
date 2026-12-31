# frozen_string_literal: true

require "prism"

require_relative "../../type"
require_relative "../alias_mutation_floor"
require_relative "../frozen_local"
require_relative "../handed_locals"
require_relative "../unknown_store_widening"
require_relative "../../effects/object_effects"

module Rigor
  module Inference
    # ADR-135 S3 (issue #3558) — the argument hand-off of {UnmodelledUse}: which locals a call, a `super` or a
    # `yield` is handed ({HandedLocals}), whether the hand-off is a proven borrow, and the floor each takes.
    module UnmodelledUse
      # The engine's own probes, which read the type of their argument and are no use of it.
      PROBES = %i[dump_type assert_type].to_set.freeze
      # The classes whose core methods are read as borrowing an argument: the four containers and the immutable
      # scalars. A method of any other class, core or not, is known by its signature alone.
      VALUE_CLASSES = %w[
        Array Hash String Set Symbol Integer Float Rational Complex Range NilClass TrueClass FalseClass Regexp
      ].to_set.freeze
      # The core methods that keep an argument in the receiver, so the receiver is a second holder of the object.
      # A hand list until ADR-135 S1's object-effects table (#3559) holds the argument rows.
      KEEPERS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.sets_by_class(:keepers))
      # The same on any receiver: the object keeps the argument in an instance variable or in an Enumerator.
      OBJECT_KEEPERS = Ractor.make_shareable(Rigor::Effects::ObjectEffects.selector_set(:object_keepers))
      LOCAL_READS = Set[Prism::LocalVariableReadNode, Prism::ItLocalVariableReadNode].freeze
      # The writes of a local, which rebind it (`CapturedLocals::LOCAL_WRITE_NODES`, not loaded here).
      LOCAL_WRITES = Set[
        Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
        Prism::LocalVariableAndWriteNode, Prism::LocalVariableTargetNode
      ].freeze
      private_constant :PROBES, :VALUE_CLASSES, :KEEPERS, :OBJECT_KEEPERS, :LOCAL_READS, :LOCAL_WRITES

      module_function

      # `scope` with each local floored that `node` (a call, a `super` or a `yield`) is handed bare and does not
      # borrow. `before` is the scope the call, or the statement that holds it, was entered with, and `statement` that
      # call or statement.
      #
      # The call is judged once, and only when an argument is a local the floor could change: nearly every call
      # passes none, and a shape already at its floor asks nothing. The floored types are built after the verdict,
      # since most hand-offs of a literal are borrows and building them allocates.
      def argument_floor(node, scope, nesting, evaluator, before, statement)
        arguments = node.arguments&.arguments
        block = node.block if node.instance_of?(Prism::CallNode) || node.instance_of?(Prism::SuperNode)
        block = nil unless block.instance_of?(Prism::BlockArgumentNode)
        return scope unless hands_content_local?(arguments, block, scope, nesting)

        escaping = escaping_arguments(node, arguments, block, evaluator, scope, nesting)
        return scope if escaping.nil?

        each_handed_local(escaping, block, nesting) do |name, copied|
          type = scope.local(name)
          floored = hand_off_floor(type, before.local(name), copied) do
            nesting.positive? || writes_local?(statement, name) || read_ahead?(statement, name, node, arguments, block)
          end
          scope = floor_handed_local(scope, name, type, floored) unless floored.nil?
        end
        scope
      end

      # The arguments of `node` that floor here, or nil where they and the block-pass are borrowed or left to the
      # callee census. The census follows neither `**h` nor `&h`, so those floor here even where it owns the call
      # (#4477).
      def escaping_arguments(node, arguments, block, evaluator, scope, nesting)
        return arguments || NO_ARGUMENTS if escaping_hand_off?(node, evaluator, scope, nesting)

        splats = double_splats(arguments)
        return nil if splats.empty? && block.nil?

        splats if !probe?(node) && evaluator.hand_off_census_owned?(node, scope)
      end

      def double_splats(arguments)
        last = arguments&.last
        last.instance_of?(Prism::KeywordHashNode) ? last.elements.grep(Prism::AssocSplatNode) : []
      end

      # Whether an argument or the block-pass is a local of this frame that holds a content fact. It runs for every
      # call of a statement in a frame that holds one, so it reads the argument list with index loops, and a
      # bare local with no block: the yielding walk below allocates, and runs only for a call this admits.
      def hands_content_local?(arguments, block, scope, nesting)
        return true if block && content_read?(block.expression, scope, nesting)
        return false if arguments.nil?

        index = 0
        size = arguments.size
        while index < size
          argument = arguments[index]
          index += 1
          klass = argument.class
          if klass == Prism::KeywordHashNode
            return true if keyword_content_local?(argument.elements, scope, nesting)
          elsif content_read?(klass == Prism::SplatNode ? argument.expression : argument, scope, nesting)
            return true
          end
        end
        false
      end

      def keyword_content_local?(elements, scope, nesting)
        index = 0
        size = elements.size
        while index < size
          value = elements[index].value
          index += 1
          return true if content_read?(value, scope, nesting)
        end
        false
      end

      # Whether `node` hands on a local of this frame that holds a content fact ({HandedLocals}).
      def content_read?(node, scope, nesting)
        return content_local_node?(node, scope, nesting) if node.instance_of?(Prism::LocalVariableReadNode)

        HandedLocals.any?(node) { |handed| content_local_node?(handed, scope, nesting) }
      end

      def content_local_node?(node, scope, nesting)
        return false if node.depth < nesting

        type = scope.local(node.name)
        !type.nil? && AliasMutationFloor.literal_shape?(type) && !floored_shape?(type)
      end

      # A closed hash shape whose values are all gradual: what the floor leaves of a shape, and what it would
      # leave again. Read with an index loop, since it is asked of every hand-off of a floored shape.
      def floored_shape?(type)
        return false unless type.instance_of?(Type::HashShape) && type.closed? && !type.pairs.empty?

        gradual = true
        type.pairs.each_value { |value| gradual &&= UnknownStoreWidening.gradual_top?(value) }
        gradual
      end

      # The floor a hand-off would give a local of `type`, or nil when it would change nothing: the local holds no
      # content fact, is already at its floor, or holds a refinement the statement itself put there. `held` is what
      # the local held when the statement was entered; the block answers whether a literal there must floor.
      #
      # A refinement that was not there before the statement is what a call of the statement established on return:
      # an assertion signature's `value is non-empty-string`, or the literal `expect(x).to eq("a")` narrows `x` to, a
      # contract checked after the hand-off and not a fact the callee can have made stale. A literal is kept only
      # where it can have been narrowed after the hand-off returned: not where the statement writes the local
      # (`a = [o.keep(a).size, 2]`), not where the hand-off is in a block, which may run again, and not where the
      # statement reads the local before the hand-off returns other than as the hand-off's own argument
      # (`x == "a" && [o.keep(x)]`, whose `"a"` the callee can have made stale).
      def hand_off_floor(type, held, copied)
        return nil if type.nil? || !AliasMutationFloor.literal_shape?(type)
        return nil if !type.equal?(held) && type != held && (!literal_member?(type) || !yield)

        floored = copied ? UnknownStoreWidening.splat_floor(type) : UnknownStoreWidening.mutable_value_floor(type)
        floored == type ? nil : floored
      end

      # Whether `type` is, or as a union holds, a literal: a tuple, a hash shape, or a String or Set constant.
      def literal_member?(type)
        case type
        when Type::Tuple, Type::HashShape then true
        when Type::Constant then AliasMutationFloor.literal_shape?(type)
        when Type::Union then type.members.any? { |member| literal_member?(member) }
        else false
        end
      end

      # Yields each local of this frame `arguments` and `block` hand on bare, by name, with whether the call copies
      # what it holds: `*a` and `**h` build a new Array or Hash of the local's elements, so the callee can reach
      # those and not the container.
      def each_handed_local(arguments, block, nesting, &)
        arguments&.each do |argument|
          case argument
          when Prism::SplatNode then yield_frame_local(argument.expression, nesting, true, &)
          when Prism::KeywordHashNode then each_keyword_local(argument, nesting, &)
          when Prism::AssocSplatNode then yield_frame_local(argument.value, nesting, true, &)
          else yield_frame_local(argument, nesting, false, &)
          end
        end
        yield_frame_local(block.expression, nesting, false, &) if block
      end

      def each_keyword_local(keyword_hash, nesting, &)
        keyword_hash.elements.each do |element|
          yield_frame_local(element.value, nesting, element.instance_of?(Prism::AssocSplatNode), &)
        end
      end

      def yield_frame_local(node, nesting, copied)
        HandedLocals.each(node) { |handed| yield handed.name, copied if handed.depth >= nesting }
      end

      # Whether `node` hands its arguments to code nothing models: true for a `super` or a `yield`, and for a call
      # that is no probe, that the callee census does not own, and that is no core reader of a value class.
      #
      # A call in a block or lambda body (`nesting` above zero) is judged from the scope the statement that holds
      # the closure left, which is not the scope the call runs in: a block or lambda parameter may shadow the local
      # the receiver names, and a captured local may be rebound before the closure runs. So a receiver that reads a
      # local proves no borrow there, by the census or by its class.
      def escaping_hand_off?(node, evaluator, scope, nesting)
        return true unless node.instance_of?(Prism::CallNode)
        return false if probe?(node)

        receiver = node.receiver
        return true if nesting.positive? && !receiver.nil? && reads_local?(receiver)
        return false if evaluator.hand_off_census_owned?(node, scope)
        return true if receiver.nil? || receiver.instance_of?(Prism::SelfNode)

        loader = scope.environment.rbs_loader
        loader.nil? || !core_reader?(scope.type_of(receiver), sent_selector(node), scope, loader)
      end

      # Whether `statement` reads the local `name` before `hand_off` returns, other than as an argument `hand_off`
      # itself is handed ({.argument_floor}'s `arguments` and `block`).
      def read_ahead?(statement, name, hand_off, arguments, block)
        own = []
        each_handed_local_node(arguments, block) { |node| own << node if node.name == name }
        read_before?(statement, name, hand_off.location.end_offset, own)
      end

      def read_before?(node, name, limit, own)
        return false if node.location.start_offset >= limit
        if node.instance_of?(Prism::LocalVariableReadNode) && node.name == name
          return own.none? { |read| read.equal?(node) }
        end

        found = false
        node.rigor_each_child { |child| found ||= read_before?(child, name, limit, own) }
        found
      end

      # Yields the node of each local `arguments` and `block` hand on, as {.each_handed_local} reads them.
      def each_handed_local_node(arguments, block, &)
        nodes = []
        arguments&.each do |argument|
          case argument
          when Prism::SplatNode then nodes << argument.expression
          when Prism::KeywordHashNode then argument.elements.each { |element| nodes << element.value }
          else nodes << argument
          end
        end
        nodes << block.expression if block
        nodes.each { |node| HandedLocals.each(node, &) }
      end

      # Whether `statement` writes the local `name` anywhere in it, a closure's body included.
      def writes_local?(statement, name)
        return true if LOCAL_WRITES.include?(statement.class) && statement.name == name

        found = false
        statement.rigor_each_child { |child| found ||= writes_local?(child, name) }
        found
      end

      # `it` is a local of the block that binds it, as `_1` is (which the parser reads as a local variable).
      def reads_local?(node)
        return true if LOCAL_READS.include?(node.class)

        found = false
        node.rigor_each_child { |child| found ||= reads_local?(child) }
        found
      end

      def probe?(call_node)
        return false unless PROBES.include?(call_node.name)

        receiver = call_node.receiver
        receiver.nil? || receiver.instance_of?(Prism::ConstantReadNode) || receiver.instance_of?(Prism::ConstantPathNode)
      end

      # Whether `selector` on a receiver of `type` is a method of a value class that Ruby's own signatures declare,
      # that the project does not redefine and that does not keep its argument. Every member of a union must be.
      def core_reader?(type, selector, scope, loader)
        return type.members.all? { |member| core_reader?(member, selector, scope, loader) } if type.is_a?(Type::Union)

        class_name = value_class(type)
        return false if class_name.nil? || OBJECT_KEEPERS.include?(selector)
        return false if KEEPERS[class_name]&.include?(selector)
        return false if loader.instance_method(class_name: class_name, method_name: selector).nil?
        return false if loader.instance_method_declared_outside_core?(class_name, selector)

        !project_definer?(scope, class_name, selector)
      end

      # The value class ({VALUE_CLASSES}) `type` is an instance of, or nil.
      def value_class(type)
        name =
          case type
          when Type::Tuple then "Array"
          when Type::HashShape then "Hash"
          when Type::Constant then type.value.class.name
          when Type::Nominal then type.class_name
          when Type::IntegerRange then "Integer"
          when Type::Difference, Type::Refined then return value_class(type.base)
          end
        name if VALUE_CLASSES.include?(name)
      end

      # `scope` with the handed-on local `name` at its floor: nothing for a local proven deeply frozen, the slot
      # floor for a frozen container, else `floored`, its mutable-value floor.
      def floor_handed_local(scope, name, type, floored)
        proof = FrozenLocal.proof(scope, name)
        return scope if proof == FrozenLocal::DEEP

        floored = UnknownStoreWidening.frozen_container_floor(type) unless proof.nil?
        rebind_floored(scope, name, type, floored)
      end
    end
  end
end
