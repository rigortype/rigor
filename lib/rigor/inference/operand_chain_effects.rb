# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "../type"
require_relative "indexed_narrowing"
require_relative "operand_effects"
require_relative "operand_chain_effects/written_value"

module Rigor
  module Inference
    # Issue #3799 — the method-chain facts an attribute write ends where `StatementEvaluator` types the expression
    # that holds it as a pure value.
    #
    # A statement-position call on a stable root drops every `(root, *)` chain fact
    # ({IndexedNarrowing.invalidate_chain_after_call}), and so does a compound attribute write or an attribute target
    # (`StatementEvaluator#widen_attribute_write`). A write that is another expression's operand is typed through
    # `ExpressionTyper` and reaches neither, unless the operand holds a write {OperandEffects} counts: after
    # `return unless o.r.is_a?(String)`, `puts(o.r = 4)` left `o.r` read as `String`.
    #
    # {.after} is the scope past such an expression: the entry scope without the fact of each attribute the
    # expression writes. The expression is still not threaded, so nothing else a statement-position call does to the
    # scope happens here, and only the written attribute's fact goes: after `return unless o.key.is_a?(Integer)`,
    # `f(o.seen = true)` leaves `o.key` an `Integer`, where the statement form drops it with every other fact of
    # `o`. Dropping a sibling's fact reported `o.key.bit_length` on code that is correct and that reported nothing
    # before, and a false positive outranks agreeing with the statement form (ADR-5).
    #
    # A write is a call written as one ({.written}): an attribute write (`o.r = v`, `o&.r = v`), a compound
    # attribute write (`o.r += 1`, `o.r ||= v`, `o.r &&= v`), an attribute target of a multiple assignment, and a
    # `send` / `public_send` / `__send__` whose first argument is a literal Symbol or String naming a writer
    # (`o.send(:r=, v)`). The fact goes wherever the write sits in the expression, a branch that may not run
    # included: the join of the path that ran it with the one that did not holds no fact either. Any other call on
    # the root leaves the scope as it was, and so does an index write (`o[k] = v`), which {OperandEffects} counts
    # and the evaluator threads.
    #
    # A fact that admits the value written stays ({.admits?}): after `return unless o.key.is_a?(Integer)`,
    # `f(o.key = 7)` leaves `o.key` an `Integer`. Nothing proves the reader answers what the writer was given, so
    # the fact is not narrowed to `7`; keeping it is the answer the engine gave before, and dropping it reported
    # `o.key.bit_length` on the declared `Numeric`. An untyped value is admitted as it is at any other boundary
    # (`f(o.key = params[:k])`), which again is the answer before. A value the fact does not admit and a target's
    # value drop it. An `||=` writes nothing on a fact that is never falsey, nor an `&&=` on one that is never truthy,
    # so each keeps the fact there; elsewhere the value it leaves is the part of the fact it keeps or the value
    # written. Two writes of one attribute are weighed in the order Ruby runs them, so the last one decides
    # (`f(o.key = 1.5, o.key = 7)` keeps the `Integer` fact), unless it may not run.
    #
    # {.edges} does the same for the two edges of a condition. `Narrowing.predicate_scopes` narrows them afresh from
    # the whole condition, which put the fact a left operand narrows back past a write in the right one:
    # `if o.r.is_a?(String) && (o.r = 2)` read `o.r` as `String` in its body. Only a write in the last operand of the
    # `&&` / `||` chain counts, since a guard may follow a write in an earlier one (`(o.r = v) && o.r.is_a?(String)`).
    #
    # Both cost a walk only where the scope holds a chain fact. A block or lambda body is not looked into: the
    # evaluator runs it as statements of its own. A `def`, class or module body is a scope of its own, and
    # `defined?` evaluates nothing.
    module OperandChainEffects
      # The writer calls that are not a `CallNode`: `o.r += 1`, `o.r ||= v`, `o.r &&= v`, and the target `o.r` of a
      # multiple assignment.
      WRITER_NODES = Set[
        Prism::CallOperatorWriteNode, Prism::CallOrWriteNode, Prism::CallAndWriteNode, Prism::CallTargetNode
      ].freeze
      SEND_NAMES = Set[:send, :public_send, :__send__].freeze
      SKIPPED_NODES = Set[
        Prism::BlockNode, Prism::LambdaNode, Prism::DefNode, Prism::ClassNode, Prism::ModuleNode,
        Prism::SingletonClassNode, Prism::DefinedNode
      ].freeze
      # The writes whose value runs only when the target is falsey (`||=`) or truthy (`&&=`).
      CONDITIONAL_VALUE_NODES = Set[
        Prism::CallOrWriteNode, Prism::CallAndWriteNode, Prism::IndexOrWriteNode, Prism::IndexAndWriteNode,
        Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode, Prism::InstanceVariableOrWriteNode,
        Prism::InstanceVariableAndWriteNode, Prism::ClassVariableOrWriteNode, Prism::ClassVariableAndWriteNode,
        Prism::GlobalVariableOrWriteNode, Prism::GlobalVariableAndWriteNode, Prism::ConstantOrWriteNode,
        Prism::ConstantAndWriteNode, Prism::ConstantPathOrWriteNode, Prism::ConstantPathAndWriteNode
      ].freeze
      private_constant :WRITER_NODES, :SEND_NAMES, :SKIPPED_NODES, :CONDITIONAL_VALUE_NODES

      module_function

      # `scope` without the chain fact of each attribute `node` writes through a stable root.
      def after(node, scope)
        return scope if scope.method_chain_narrowings.empty? || !node.is_a?(Prism::Node)

        drop(node, scope)
      end

      # The truthy and falsey edges `scopes` of the condition `node`, each without the chain fact of an attribute
      # the last operand of an `&&` / `||` chain writes.
      def edges(node, scopes)
        return scopes unless node.is_a?(Prism::AndNode) || node.is_a?(Prism::OrNode)

        last = last_operand(node.right)
        truthy, falsey = scopes
        after_truthy = after(last, truthy)
        after_falsey = after(last, falsey)
        after_truthy.equal?(truthy) && after_falsey.equal?(falsey) ? scopes : [after_truthy, after_falsey]
      end

      # The operand of the `&&` / `||` chain `node` that runs last, through a `(…)` that holds one expression.
      def last_operand(node)
        loop do
          case node
          when Prism::AndNode, Prism::OrNode then node = node.right
          when Prism::ParenthesesNode
            body = node.body
            return node unless body.is_a?(Prism::StatementsNode) && body.body.size == 1

            node = body.body.first
          else return node
          end
        end
      end
      private_class_method :last_operand

      # The scope a threaded call or container leaves (`after`, from `entry`), with the fact of each attribute its
      # operands write more than once, or also write in a block, put back where the writes weighed together keep it.
      # The evaluator applies {.after} one operand at a time there, so a later write that restores the value an
      # earlier one ended was weighed against no fact: `f(o.key = 1.5, y = 2, o.key = 7)`.
      def rewritten(node, entry, after)
        facts = entry.method_chain_narrowings
        return after if facts.empty? || after.equal?(entry)

        left = after.method_chain_narrowings
        return after if facts.each_key.all? { |key| left.key?(key) }

        walk = nil
        each_operand(node) { |operand| walk = collect(operand, entry, false, walk) }
        return after unless walk

        restore(walk, weigh(walk, entry), after)
      end

      # `after` with each fact `walk`'s writes leave and that is missing there put back, where the attribute is
      # written more than once or also in a block.
      def restore(walk, ended, after)
        left = after.method_chain_narrowings
        walk.writes.group_by { |write| write[1] }.each do |key, writes|
          next if ended.include?(key) || left.key?(chain_key(key))

          after = after.with_method_chain_narrowing(*key, writes.first[2]) if writes.size > 1 || walk.blocked?(key.last)
        end
        after
      end
      private_class_method :restore

      # The operands a threaded `node` runs in order: a call's receiver, arguments and block-pass argument, any other
      # node's children.
      def each_operand(node, &)
        return node.rigor_each_child(&) unless node.is_a?(Prism::CallNode)

        yield node.receiver if node.receiver
        yield node.arguments if node.arguments
        yield node.block if node.block.is_a?(Prism::BlockArgumentNode)
      end
      private_class_method :each_operand

      def chain_key((kind, name, attribute)) = Scope::ChainKey.new(kind, name, attribute)
      private_class_method :chain_key

      # The writes under one expression, in the order Ruby runs them (`writes`: `[write node, [root kind, root name,
      # attribute], fact, conditional]`), the attribute names a block, lambda, `def` or class body under it writes
      # (`blocked`), and the value each attribute target of a multiple assignment stores (`slots`).
      Walk = Struct.new(:writes, :blocked, :slots) do
        def blocked?(name) = blocked&.include?(name)
      end
      private_constant :Walk

      # The writes are weighed per attribute in the order Ruby runs them, from the fact the scope held before the
      # expression, so the last write decides: `f(o.key = 1.5, o.key = 7)` leaves the value `7`, which an `Integer`
      # fact admits. Each write moves the type the attribute holds; one that may not run ({.collect}'s
      # `conditional`) joins it with the type before. A fact is dropped only where the weighing is exact and the
      # fact does not admit the type the last write leaves; a write whose value is not known, or a write of the same
      # attribute name in a block, keeps it, as the engine did before.
      def drop(node, scope)
        walk = collect(node, scope, false, nil)
        return scope unless walk

        weigh(walk, scope).each { |key| scope = scope.without_method_chain_narrowing(*key) }
        scope
      end
      private_class_method :drop

      # The keys of the facts `walk`'s writes end.
      def weigh(walk, scope)
        held = {}
        walk.writes.each do |write, key, fact, conditional|
          before = held.fetch(key, [fact, fact]).last
          after = WrittenValue.type(write, key, before, scope, walk.slots)
          held[key] = [fact, conditional ? join(before, after) : after]
        end
        held.filter_map do |key, (fact, type)|
          key unless type.nil? || walk.blocked?(key.last) || admits?(fact, type)
        end
      end
      private_class_method :weigh

      # `walk` (a new one when nil and something is found), with each write under `node` of an attribute that holds a
      # fact appended in the order Ruby runs it. `conditional` says the write may not run when the expression
      # completes: it sits in a branch, the right operand of `&&` / `||`, the value of an `||=` / `&&=`, a loop body,
      # an argument of a safe-navigation call, or under a `rescue`.
      def collect(node, scope, conditional, walk)
        klass = node.class
        return blocked(node, walk) if SKIPPED_NODES.include?(klass)

        if klass == Prism::MultiWriteNode
          # The value runs before the targets are written.
          walk = collect(node.value, scope, conditional, walk)
          node.rigor_each_child do |child|
            walk = collect(child, scope, conditional, walk) unless child.equal?(node.value)
          end
          walk = target_slots(node, walk)
        else
          node.rigor_each_child do |child|
            walk = collect(child, scope, conditional || conditional_child?(node, klass, child), walk)
          end
        end
        attribute = written(node, klass)
        return walk unless attribute

        root = IndexedNarrowing.stable_receiver(node.receiver)
        fact = root && scope.method_chain_narrowing(*root, attribute)
        return walk unless fact

        walk ||= Walk.new([], nil, nil)
        walk.writes << [node, [*root, attribute], fact, conditional]
        walk
      end
      private_class_method :collect

      # `walk` with the attribute names written anywhere under `node`, a body the evaluator runs on its own, recorded
      # as blocked: Ruby may run it before the expression completes, and its writes are not weighed here. `defined?`
      # evaluates nothing.
      def blocked(node, walk)
        return walk if node.is_a?(Prism::DefinedNode)

        each_written_name(node) do |name|
          walk ||= Walk.new([], nil, nil)
          (walk.blocked ||= Set.new) << name
        end
        walk
      end
      private_class_method :blocked

      def each_written_name(node, &)
        name = written(node)
        yield name if name
        node.rigor_each_child { |child| each_written_name(child, &) }
      end
      private_class_method :each_written_name

      # `walk` with the value node each flat attribute target of the multiple assignment `node` stores
      # ({WrittenValue.target_slots}), where a write it holds is one.
      def target_slots(node, walk)
        return walk unless walk&.writes&.any? { |write, *| write.is_a?(Prism::CallTargetNode) }

        slots = WrittenValue.target_slots(node)
        (walk.slots ||= {}).merge!(slots) if slots
        walk
      end
      private_class_method :target_slots

      # Whether `child` of `node` may not run when `node` completes. A write's own `&.` is not a condition here: it
      # skips the write only where the root is nil, and then every write through the root is skipped alike.
      def conditional_child?(node, klass, child)
        case node
        when Prism::AndNode, Prism::OrNode then child.equal?(node.right)
        when Prism::IfNode, Prism::UnlessNode, Prism::CaseNode, Prism::CaseMatchNode, Prism::WhileNode,
             Prism::UntilNode
          !child.equal?(node.predicate)
        when Prism::ForNode then !child.equal?(node.collection)
        when Prism::RescueModifierNode then true
        when Prism::BeginNode then !node.rescue_clause.nil?
        else
          (CONDITIONAL_VALUE_NODES.include?(klass) && child.equal?(node.value)) ||
            (node.respond_to?(:safe_navigation?) && node.safe_navigation? && !child.equal?(node.receiver))
        end
      end
      private_class_method :conditional_child?

      # The join of the types an attribute may hold, or nil when either is not known.
      def join(before, after)
        before && after && Type::Combinator.union(before, after)
      end
      private_class_method :join

      # Whether `fact` admits `type`, the type the attribute holds after the writes, by the gradual rule: an untyped
      # value passes, as it passes any other boundary, and so does a union with an untyped member, so the fact stays
      # as it did before this module.
      def admits?(fact, type)
        return true if type.is_a?(Type::Union) && type.members.any?(Type::Dynamic)

        fact.accepts(type).yes?
      end
      private_class_method :admits?

      # The attribute `node` writes through its receiver, when it is written as a write; nil otherwise.
      def written(node, klass = node.class)
        if klass == Prism::CallNode
          return reader_name(node.name) if node.attribute_write?

          SEND_NAMES.include?(node.name) ? sent_writer(node.arguments) : nil
        elsif WRITER_NODES.include?(klass)
          klass == Prism::CallTargetNode ? reader_name(node.name) : node.read_name
        end
      end

      def sent_writer(arguments)
        selector = arguments&.arguments&.first
        return nil unless selector.is_a?(Prism::SymbolNode) || selector.is_a?(Prism::StringNode)

        reader_name(selector.unescaped)
      end
      private_class_method :sent_writer

      # `:r` for the writer name `r=`; nil for a name with no `=` at its end. An operator that ends in one (`==`,
      # `[]=`) answers a name no chain fact is recorded under.
      def reader_name(name)
        text = name.to_s
        text.end_with?("=") ? text.delete_suffix("=").to_sym : nil
      end
      private_class_method :reader_name
    end
  end
end
