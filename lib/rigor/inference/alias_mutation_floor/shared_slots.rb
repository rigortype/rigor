# frozen_string_literal: true

require "prism"

require_relative "../receiver_alias"
require_relative "../remover_holder_scan"

module Rigor
  module Inference
    # Issue #3534 — which arguments of one call another slot of the same call may reach.
    #
    # A callee's body is typed with each parameter at its argument's precise type, which is right only while the
    # parameter is the callee's one route to the object. `twice(a, a)` hands it a second route, and
    # `with_block(a) { a << "s" }` a block that holds one, so a mutation through that route leaves the parameter's
    # precise type stale inside the body. {.shared_slots} names the argument values that are not the one route, and
    # the typer binds those at {.borrow_floor} of their type, the floor a may-alias takes
    # ({.gradual_callee_floor}).
    #
    # A *slot* is a route the call hands the callee: the explicit receiver, a positional argument, each element of a
    # literal splat (`*[a, b]`), the operand of any other splat, each value of the keywords (those of a literal
    # `**{ k: a }` included), the operand of any other double splat, a block-pass (`&blk`), and a literal block. A
    # slot *names* the bindings its value may be ({.each_may_be}: the local, a selection of it, a call that answers
    # its receiver; the elements of a container literal; the outer locals a literal block's body reads). A slot whose
    # value is none of those and is no scalar literal is *opaque*: a call result, an index read, a lambda, a
    # block-pass, an instance variable. It may hold any object the frame has handed on.
    #
    # Two slots share an object when one names a binding that the other names, that is linked to one the other names
    # ({.targets}: a copy `b = a`, a container holding it `rest = [a]`, a foreign local once it is handed on), or,
    # for an opaque slot, that the frame has handed on by the call ({.aliased_at}: `@q = a`, `blk = proc { a }`). The
    # identity is the binding's, at the depth the alias floor already reads: an element two containers share is not
    # followed.
    #
    # Not slots: implicit or explicit `self` and a constant receiver (what they hold is a holder read, not a slot of
    # the call), and a call result's arguments (`twice(a, wrap(a))` reads `wrap(a)` as opaque, so it shares `a` only
    # once `a` is handed on).
    module AliasMutationFloor
      # An argument value the typer may floor (`floorable`), or any other route of the call. `names` are the bindings
      # the value may be, and `opaque` says it may hold any handed-on object.
      Slot = Data.define(:node, :floorable, :names, :opaque)

      SCALAR_LITERALS = [
        Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode, Prism::ImaginaryNode, Prism::SymbolNode,
        Prism::StringNode, Prism::InterpolatedStringNode, Prism::InterpolatedSymbolNode, Prism::XStringNode,
        Prism::RegularExpressionNode, Prism::InterpolatedRegularExpressionNode, Prism::NilNode, Prism::TrueNode,
        Prism::FalseNode, Prism::SelfNode, Prism::ConstantReadNode, Prism::ConstantPathNode, Prism::SourceFileNode,
        Prism::SourceLineNode, Prism::SourceEncodingNode
      ].to_set.freeze
      NO_SLOTS = [].freeze
      private_constant :Slot, :SCALAR_LITERALS, :NO_SLOTS

      module_function

      # The argument value nodes of `call_node` another slot of the call may reach, as an identity set, or nil when
      # there is none: the common call. The nodes are positional arguments, elements of a literal splat, keyword
      # values and the operand of a `**h`.
      def shared_slots(call_node, scope)
        slots = call_slots(call_node)
        return nil if slots.size < 2 || slots.none? { |slot| slot.floorable && !slot.names.empty? }

        facts = facts_for(scope)
        offset = facts && callee_entry_offset(facts, call_node)
        reaches = slots.map { |slot| slot_reach(slot, facts, offset) }
        shared = nil
        slots.each_with_index do |slot, index|
          next unless slot.floorable && !slot.names.empty?
          next unless shares?(slots, reaches, index)

          (shared ||= Set.new.compare_by_identity) << slot.node
        end
        shared
      end

      # Whether `node` writes a new object no binding holds: a scalar literal or a container literal. The typer's
      # gate asks it before {.shared_slots}, so a call passing only literals costs one class test per argument.
      def new_object_literal?(node)
        klass = node.class
        SCALAR_LITERALS.include?(klass) || klass == Prism::ArrayNode || klass == Prism::HashNode
      end

      # The floor of a shared argument's type: the callee floor of a literal shape with its gradual arm
      # ({.gradual_callee_floor}), so the body reads what the argument held or anything; any other type as it is.
      def borrow_floor(type) = gradual_callee_floor(type, true) || type

      # Whether slot `index` and another slot share an object: either names a binding the other reaches.
      def shares?(slots, reaches, index)
        slot = slots[index]
        reach = reaches[index]
        slots.each_with_index.any? do |other, at|
          at != index && (reaches_any?(reaches[at], slot.names) || reaches_any?(reach, other.names))
        end
      end

      def reaches_any?(reach, names)
        return !names.empty? if reach.equal?(ALL)

        names.any? { |name| reach.key?(name) }
      end

      # The bindings a write through `slot` may reach, as `{ name => depth }` or {ALL}: the bindings it names, the
      # locals linked to them, and for an opaque slot every local handed on by `offset`.
      def slot_reach(slot, facts, offset)
        reach = slot.names.to_h { |name| [name, FULL] }
        return reach if facts.nil?

        aliased = aliased_by(facts, offset)
        reach = union(reach, aliased) if slot.opaque
        slot.names.each do |name|
          reach = union(reach, targets_by(name, facts, aliased, offset)) unless non_local_name?(name)
        end
        reach
      end

      # Where the callee starts: after the call's arguments are evaluated, so a site inside one (`twice(a, b = a)`,
      # `twice(a, a.method(:<<))`) has run. The call's own hand-off of its arguments is keyed at its end
      # ({.handed_by}), which only a call written without parentheses shares. The scan reads the call's keywords as
      # a container literal, keyed at the keyword hash's end: that is no holder the callee is not already given as
      # slots, so the entry stops short of it, and with it of a site that ends the last keyword's value.
      def callee_entry_offset(facts, call_node)
        offset = offset_of(facts, call_node)
        last = call_node.arguments&.arguments&.last
        return offset unless last && offset.finite?

        entry = last.location.end_offset
        entry -= 1 if last.is_a?(Prism::KeywordHashNode)
        [offset, entry].max
      end

      def non_local_name?(name) = name.start_with?("@", "$")

      def call_slots(call_node)
        slots = []
        receiver = call_node.receiver
        slots << route(receiver) unless receiver.nil?
        call_node.arguments&.arguments&.each { |argument| argument_slots(argument, slots) }
        block = call_node.block
        slots << (block.is_a?(Prism::BlockNode) ? block_slot(block) : route(block)) unless block.nil?
        slots
      end

      def argument_slots(argument, slots)
        case argument
        when Prism::SplatNode then splat_slots(argument, slots)
        when Prism::KeywordHashNode then argument.elements.each { |element| keyword_slots(element, slots) }
        when Prism::ForwardingArgumentsNode then slots << Slot.new(node: argument, floorable: false, names: NO_SLOTS,
                                                                   opaque: true)
        else slots << value_slot(argument)
        end
      end

      # A literal splat's elements are arguments of their own (`*[a, a]`); any other splat is one route.
      def splat_slots(splat, slots)
        literal = RemoverHolderScan.unparenthesised(splat.expression)
        return slots << route(splat) unless literal.is_a?(Prism::ArrayNode)

        literal.elements.each { |element| argument_slots(element, slots) }
      end

      def keyword_slots(element, slots)
        return slots << value_slot(element.value) if element.is_a?(Prism::AssocNode)

        value = RemoverHolderScan.unparenthesised(element.value)
        return value.elements.each { |inner| keyword_slots(inner, slots) } if value.is_a?(Prism::HashNode)

        slots << value_slot(element.value)
      end

      def value_slot(node)
        names = []
        Slot.new(node:, floorable: true, names:, opaque: collect_names(node, names))
      end

      def route(node)
        names = []
        Slot.new(node:, floorable: false, names:, opaque: collect_names(node, names))
      end

      # A literal block reaches every outer local its body reads, at any depth below it.
      def block_slot(block)
        names = []
        captured_reads(block.body, 0, names)
        Slot.new(node: block, floorable: false, names: names.uniq, opaque: false)
      end

      # The outer locals read under `node`, `level` blocks or lambdas below the call's own block. A read inside a `def`
      # or class body there is never deeper than the blocks entered since, so it names no outer local.
      def captured_reads(node, level, names)
        return if node.nil?

        names << node.name if node.is_a?(Prism::LocalVariableReadNode) && node.depth > level
        level += 1 if node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode)
        node.rigor_each_child { |child| captured_reads(child, level, names) }
      end

      # Appends the bindings `node`'s value may be to `names`, and answers whether the value is opaque.
      def collect_names(node, names)
        node = RemoverHolderScan.unparenthesised(node)
        case node
        when nil then false
        when Prism::ArrayNode then node.elements.map { |element| collect_names(element, names) }.any?
        when Prism::HashNode, Prism::KeywordHashNode
          node.elements.map { |element| collect_pair_names(element, names) }.any?
        when Prism::SplatNode then collect_names(node.expression, names)
        when Prism::BlockArgumentNode then block_pass_names(node, names)
        else
          return false if SCALAR_LITERALS.include?(node.class)

          collect_read_names(node, names)
        end
      end

      def collect_pair_names(element, names)
        return collect_names(element.value, names) unless element.is_a?(Prism::AssocNode)

        collect_names(element.key, names) | collect_names(element.value, names)
      end

      # `&:name` holds nothing. Any other block-pass is a proc that may have captured any local handed on, and one
      # built in place (`&a.method(:<<)`) may hold every local its expression reads.
      def block_pass_names(node, names) # rubocop:disable Naming/PredicateMethod
        expression = node.expression
        return false if expression.is_a?(Prism::SymbolNode)

        every_local_read(expression, names) unless expression.nil?
        true
      end

      def every_local_read(node, names)
        names << node.name if node.is_a?(Prism::LocalVariableReadNode)
        node.rigor_each_child { |child| every_local_read(child, names) }
      end

      # A read of a local names it; a read of an instance variable names it and is opaque; a value that reads no
      # binding (a call result, an index read, a lambda) is opaque.
      def collect_read_names(node, names)
        opaque = false
        found = false
        each_may_be(node) do |read, _may|
          found = true
          names << local_name(read)
          opaque = true if read.is_a?(Prism::InstanceVariableReadNode)
        end
        opaque || !found
      end
    end
  end
end
