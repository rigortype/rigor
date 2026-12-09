# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "../type"
require_relative "indexed_narrowing"
require_relative "method_dispatcher"
require_relative "narrowing"
require_relative "operand_effects"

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

      # The writes are weighed per attribute in the order Ruby runs them, from the fact the scope held before the
      # expression, so the last write decides: `f(o.key = 1.5, o.key = 7)` leaves the value `7`, which an `Integer`
      # fact admits. Each write moves the type the attribute holds; one that may not run ({.collect}'s
      # `conditional`) joins it with the type before. The fact stays where it admits the type the last write leaves.
      def drop(node, scope)
        writes = collect(node, scope, false, nil)
        return scope unless writes

        held = {}
        writes.each do |write, key, fact, conditional|
          before = held.fetch(key, [fact, fact]).last
          after = written_type(write, before, scope)
          held[key] = [fact, conditional ? join(before, after) : after]
        end
        held.each { |key, (fact, type)| scope = scope.without_method_chain_narrowing(*key) unless admits?(fact, type) }
        scope
      end
      private_class_method :drop

      # `writes`, with each write under `node` of an attribute that holds a fact appended in the order Ruby runs
      # it: `[write node, [root kind, root name, attribute], fact, conditional]`. `conditional` says the write may
      # not run when the expression completes: it sits in a branch, the right operand of `&&` / `||`, the value of
      # an `||=` / `&&=`, a loop body, an argument of a safe-navigation call, or under a `rescue`.
      def collect(node, scope, conditional, writes)
        klass = node.class
        return writes if SKIPPED_NODES.include?(klass)

        if klass == Prism::MultiWriteNode
          # The value runs before the targets are written.
          writes = collect(node.value, scope, conditional, writes)
          node.rigor_each_child do |child|
            writes = collect(child, scope, conditional, writes) unless child.equal?(node.value)
          end
        else
          node.rigor_each_child do |child|
            writes = collect(child, scope, conditional || conditional_child?(node, klass, child), writes)
          end
        end
        attribute = written(node, klass)
        return writes unless attribute

        root = IndexedNarrowing.stable_receiver(node.receiver)
        fact = root && scope.method_chain_narrowing(*root, attribute)
        fact ? (writes || []) << [node, [*root, attribute], fact, conditional] : writes
      end
      private_class_method :collect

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
      # as it did before this module. A type that is not known (nil) proves nothing.
      def admits?(fact, type)
        return false if type.nil?
        return true if type.is_a?(Type::Union) && type.members.any?(Type::Dynamic)

        fact.accepts(type).yes?
      end
      private_class_method :admits?

      # The type the attribute holds after `node`, which writes it when it held `before` (nil when not known): the
      # right-hand side of a plain write and a sent writer's one argument; for `||=` `before` itself where it is
      # never falsey (nothing is written), else its truthy part or the value; for `&&=` `before` itself where it is
      # never truthy, else its falsey part or the value; for an operator write what the operator answers on
      # `before`. A target's value is not read: nil.
      def written_type(node, before, scope)
        case node
        when Prism::CallOrWriteNode
          before && kept_part(before, Narrowing.narrow_truthy(before), Narrowing.narrow_falsey(before), node, scope)
        when Prism::CallAndWriteNode
          before && kept_part(before, Narrowing.narrow_falsey(before), Narrowing.narrow_truthy(before), node, scope)
        when Prism::CallOperatorWriteNode
          before && MethodDispatcher.dispatch(
            receiver_type: before, method_name: node.binary_operator, arg_types: [scope.type_of(node.value)],
            environment: scope.environment, call_node: node, scope: scope
          )
        when Prism::CallNode
          arguments = node.arguments&.arguments || []
          scope.type_of(arguments.last) if node.attribute_write? || arguments.size == 2
        end
      end
      private_class_method :written_type

      # `before` where the part of it that makes the conditional write run (`replaced`) is empty, else the union of
      # the part that stays (`stays`) and the value written.
      def kept_part(before, stays, replaced, node, scope)
        return before if replaced.is_a?(Type::Bot)

        Type::Combinator.union(stays, scope.type_of(node.value))
      end
      private_class_method :kept_part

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
