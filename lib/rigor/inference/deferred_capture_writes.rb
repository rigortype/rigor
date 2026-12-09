# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "../type"
require_relative "../typing_state"
require_relative "../memo_audit"
require_relative "closure_escape_analyzer"
require_relative "dynamic_origin"
require_relative "remover_holder_scan"

module Rigor
  module Inference
    # Issue #3759, ADR-138 WD3 item 2 — a closure that may run later reads a captured local as it stands when the
    # closure runs, not when it is made. `cb = nil; run = proc { cb.call }; cb = -> { :ok }; run.call` runs cleanly,
    # yet the body entered with the creation-time `nil` and reported `call` on it. So a deferred body ({.deferred?})
    # enters with `Dynamic[top]` for each captured local it reads that the enclosing frame body writes after the
    # closure: in a write node that ends at or after the closure ends, outside it (`cb = proc { cb.call }` included,
    # whose write lands once the proc exists). A write in a nested `def`, class or module body is another frame's.
    # A local with no such write keeps its creation-time binding, so `cb = nil; proc { cb.call }.call` still reads
    # `nil`, and so does the block of an iterator that runs it at once, before the later write.
    #
    # Not read: a write that precedes the closure textually but runs after it on a loop's next pass, and a rebind
    # through another closure's call or `binding` (#1282). A closure called before the later write loses a true
    # report (ADR-138 § Limits).
    module DeferredCaptureWrites
      WRITE_NODES = Set[
        Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
        Prism::LocalVariableAndWriteNode, Prism::LocalVariableTargetNode
      ].freeze
      # A body that runs in a frame of its own: its locals are not the frame's.
      FRAME_NODES = Set[
        Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode
      ].freeze
      NO_WRITES = {}.freeze
      NO_NAMES = [].freeze
      # ADR-129 WD1 — a run-scoped Memo keyed by the frame body node; the last write end per local is a pure function
      # of the body.
      LAST_WRITES = TypingState.memo(
        :deferred_capture_last_writes,
        run_scoped: true, audit: "deferred capture last writes",
        reason: "keyed by the frame body node; each local's last write end offset is a pure function of the body"
      )
      private_constant :WRITE_NODES, :FRAME_NODES, :NO_WRITES, :NO_NAMES, :LAST_WRITES

      module_function

      # `scope` with each captured local `closure` reads, and its frame writes after it, widened to `Dynamic[top]`
      # when `closure` is deferred; `scope` itself otherwise.
      def entry(scope, closure, call_node)
        return scope unless closure.is_a?(Prism::LambdaNode) ||
                            (closure.is_a?(Prism::BlockNode) && call_node.is_a?(Prism::CallNode))

        later = later_read_names(scope, closure)
        return scope if later.empty? || !deferred?(closure, call_node, scope)

        # Withheld by rule (#3553): the creation-time binding is precise, but a later rebind may replace it.
        widened = DynamicOrigin.untyped(DynamicOrigin::WITHHELD_MUTATION_FLOOR)
        later.reduce(scope) { |acc, name| acc.with_local(name, widened) }
      end

      # The locals `scope` binds that `closure` reads and its frame body writes in a write ending at or after it.
      def later_read_names(scope, closure)
        body = scope.match_frame&.body
        return NO_NAMES if body.nil?

        last_writes = memoised_last_writes(body)
        return NO_NAMES if last_writes.empty?

        closure_end = closure.location.end_offset
        later = last_writes.filter_map { |name, offset| name if offset >= closure_end && !scope.local(name).nil? }
        return NO_NAMES if later.empty?

        read = read_names(closure, Set.new)
        later.select { |name| read.include?(name) }
      end

      # True for a lambda literal and for the block of a call that may keep it to run later: one
      # {RemoverHolderScan.deferred_block?} counts as deferred by its name, or a catalogued iterator name the call's
      # receiver does not prove runs its block before it returns ({ClosureEscapeAnalyzer.classify}: `lazy.map`, a
      # receiver Rigor cannot see).
      def deferred?(closure, call_node, scope)
        return true if closure.is_a?(Prism::LambdaNode)
        return true if RemoverHolderScan.deferred_block?(call_node)
        return false unless ClosureEscapeAnalyzer.iterator_name?(call_node.name)

        receiver = call_node.receiver
        receiver_type = receiver.nil? ? nil : scope.type_of(receiver)
        ClosureEscapeAnalyzer.classify(receiver_type: receiver_type, method_name: call_node.name,
                                       scope: scope) != :non_escaping
      end

      def memoised_last_writes(body)
        return frame_writes(body) if MemoAudit.enabled? && MemoAudit.suspended?

        table = TypingState.current.weak_key_map(LAST_WRITES)
        stored = table[body]
        return table[body] = MemoAudit.key_audit("deferred capture last writes") { frame_writes(body) } if stored.nil?

        MemoAudit.check("deferred capture last writes", stored, body) { frame_writes(body) }
      end

      def frame_writes(body)
        found = last_writes(body, {})
        found.empty? ? NO_WRITES : found.freeze
      end

      # Each local `node` writes outside a nested frame, mapped to the latest end offset of its writes.
      def last_writes(node, found)
        return found if FRAME_NODES.include?(node.class)

        if WRITE_NODES.include?(node.class)
          offset = node.location.end_offset
          previous = found[node.name]
          found[node.name] = offset if previous.nil? || offset > previous
        end
        node.rigor_each_child { |child| last_writes(child, found) }
        found
      end

      def read_names(node, names)
        return names if FRAME_NODES.include?(node.class)

        names << node.name if node.is_a?(Prism::LocalVariableReadNode)
        node.rigor_each_child { |child| read_names(child, names) }
        names
      end
    end
  end
end
