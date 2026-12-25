# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "../source/node_walker"
require_relative "../type"
require_relative "captured_locals"
require_relative "dynamic_origin"
require_relative "narrowing"
require_relative "reflective_ivar_write"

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
      # A loop with a `break` in an `ensure` reads none of this ({#floor_ensure_rebinds}).
      def apply(statements, continuation, breaks, broke, rebound, body_first)
        return floor_ensure_rebinds(statements, continuation) if break_in_ensure?(statements)
        return continuation if breaks.empty?

        continuation = rebound.reduce(continuation) do |acc, name|
          current = CapturedLocals.bound_type(acc, name)
          next acc if current.nil? || Type::Combinator.untyped?(current)

          arms = breaks.map { |scope| CapturedLocals.bound_type(scope, name) || current }
          rebind(acc, name, Type::Combinator.union(*arms))
        end
        return continuation if body_first.empty? || silent_break?(statements, broke)

        body_first.reduce(continuation) { |acc, name| drop_nil(acc, breaks, name) }
      end

      # Issue #4158 — a `break` of this loop in an `ensure` also leaves on an exception raised anywhere in the
      # protected body, so the scope it carries does not say which of the body's states a name is in: the arms miss
      # states, and the continuation's join adds the pre-loop value where Ruby cannot reach it. Every name the loop
      # writes (local, instance, class or global variable) reads `Dynamic[top]` past it. Any other loop is returned as
      # it came.
      def floor_ensure_rebinds(statements, continuation)
        return continuation unless break_in_ensure?(statements)

        written_names(statements, continuation).reduce(continuation) do |acc, name|
          next acc if CapturedLocals.bound_type(acc, name).nil?

          rebind(acc, name, DynamicOrigin.untyped(DynamicOrigin::UNTRACKED_LOOP_EXIT))
        end
      end

      # The names a write under `statements` can rebind, at any depth: locals, the non-local write nodes, a
      # literal-name `instance_variable_set` or attribute setter on `self`, and every ivar for a reflective write no
      # literal names.
      def written_names(statements, scope)
        names = []
        Source::NodeWalker.each(statements) do |node|
          if CapturedLocals::LOCAL_WRITE_NODES.include?(node.class)
            names << node.name
          elsif (name = CapturedLocals.outliving_write_name(node, true))
            names << name
          end
          names.concat(CapturedLocals.reflective_unknown_ivars(scope)) if ReflectiveIvarWrite.unknown_target?(node)
        end
        names.uniq
      end

      # A `break` of this loop in an `ensure` clause. One under a nested loop's body, a block or a lambda targets that
      # construct instead; one in a nested loop's predicate or a `for` collection is counted.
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
      private_class_method :written_names, :break_in_ensure?, :nested_loop_body, :silent_break?, :drop_nil, :never_nil?,
                           :rebind
    end
  end
end
