# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "../type"
require_relative "captured_locals"
require_relative "narrowing"

module Rigor
  module Inference
    # Issues #1458 and #4090 — the continuation of a loop whose predicate cannot be falsey
    # ({StatementEvaluator#never_falsey_predicate?}). It leaves only through a `break` (or an exception), so what its
    # `break` scopes hold decides what reads after it.
    module EndlessLoopExit
      module_function

      # `continuation` past a loop that leaves through `breaks`, the `break` scopes of the pass from the converged
      # bindings. With none reached it stands as it is.
      #
      # A name of `rebound`, bound before the loop, is the union of what the arms leave it: `x = nil; while true;
      # x = "s"; break; end` leaves `x` as `"s"`, not `"s"?`. A name an arm leaves unbound contributes its
      # continuation binding.
      #
      # A name of `body_first`, a local the body binds first, keeps the values the continuation holds and loses only
      # its `nil`, when every `break` of the loop left a scope (`broke` holds it) and every arm binds the name to a
      # value that cannot be `nil`. The arms' values are not enough: a pass's
      # entry does not carry such a local, so an arm misses what an earlier iteration stored (`y = 1 unless c; break if
      # d; y = 2` reaches the `break` with `2` on a later pass). Such a later `nil` reaches a `break` only through a
      # path on which the pass itself leaves the name unbound or `nil`.
      #
      # A name the continuation holds as `Dynamic[top]` (a capped fixpoint's floor) keeps it.
      #
      # Issue #4158 — a `break` of this loop in an `ensure` also leaves on an exception raised anywhere in the
      # protected body, so its arm, the clause's entry scope, does not hold every value the name can have there, and
      # no arm replaces a rebound name: it keeps the continuation's join ({#keep_join}).
      def apply(statements, continuation, breaks, broke, rebound, body_first)
        return continuation if breaks.empty?

        in_ensure = break_in_ensure?(statements)
        continuation = rebound.reduce(continuation) do |acc, name|
          current = CapturedLocals.bound_type(acc, name)
          next acc if current.nil? || Type::Combinator.untyped?(current)

          arms = breaks.map { |scope| CapturedLocals.bound_type(scope, name) || current }
          next keep_join(acc, name, current, arms) if in_ensure

          rebind(acc, name, Type::Combinator.union(*arms))
        end
        return continuation if body_first.empty? || silent_break?(statements, broke) || in_ensure

        body_first.reduce(continuation) { |acc, name| drop_nil(acc, breaks, name) }
      end

      # The join stands, except that a `nil` only the join holds floors the name to `Dynamic[top]`: the join keeps the
      # pre-loop `nil` even when the write before every `break` cannot raise (`x = nil; …; x = "s"; ensure; break`), and
      # no diagnostic may rest on it.
      def keep_join(continuation, name, current, arms)
        return continuation if never_nil?(current) || !arms.all? { |arm| never_nil?(arm) }

        rebind(continuation, name, Type::Combinator.untyped)
      end

      # A `break` of this loop in an `ensure` clause also leaves on an exception raised anywhere in the protected body,
      # before the writes the clause's entry scope assumes. A `break` under a nested loop's body, a block or a lambda
      # targets that construct instead.
      def break_in_ensure?(node, in_ensure: false)
        return false if node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode)
        return true if in_ensure && node.is_a?(Prism::BreakNode)

        inner = nested_loop_body(node)
        in_ensure ||= node.is_a?(Prism::EnsureNode)
        node.rigor_each_child do |child|
          return true if !child.equal?(inner) && break_in_ensure?(child, in_ensure: in_ensure)
        end
        false
      end

      def nested_loop_body(node)
        case node
        when Prism::WhileNode, Prism::UntilNode, Prism::ForNode then node.statements
        end
      end

      # A `break` with no scope in `broke` leaves the loop with bindings no arm shows: one folded dead or typed without
      # being evaluated, and one in a `for` collection or a `class <<` operand, which the loop does not list as its own.
      # Only a `break` under a nested loop's body, a block or a lambda certainly targets something else (Ruby rejects
      # one directly in a `def` or class body), so every other one must have a scope.
      def silent_break?(node, broke)
        return false if node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode)
        return true if node.is_a?(Prism::BreakNode) && !broke.key?(node)

        inner = nested_loop_body(node)
        node.rigor_each_child { |child| return true if !child.equal?(inner) && silent_break?(child, broke) }
        false
      end

      def drop_nil(continuation, breaks, name)
        current = continuation.local(name)
        return continuation unless current && breaks.all? { |scope| never_nil?(scope.local(name)) }

        continuation.with_local(name, Narrowing.narrow_non_nil(current))
      end

      def never_nil?(type)
        !type.nil? && Narrowing.narrow_non_nil(type) == type
      end

      def rebind(scope, name, type)
        CapturedLocals.local_name?(name) ? scope.with_local(name, type) : CapturedLocals.bind(scope, name, type)
      end
      private_class_method :keep_join, :break_in_ensure?, :nested_loop_body, :silent_break?, :drop_nil, :never_nil?,
                           :rebind
    end
  end
end
