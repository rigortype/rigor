# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "../typing_state"
require_relative "../memo_audit"

module Rigor
  module Inference
    # Issue #3118 — whether a branch merge's continuation can run again after one of its arms has exited. A local the
    # exiting arm alone binds reads `nil` on the surviving path only when that path cannot be re-entered with the
    # local still holding the exited arm's value. Ruby's locals persist across a `while` / `until` / `for` pass and
    # across a `begin` that `retry`s, so `while (l = ls.shift); if l.start_with?("#"); h = l; next; end; h.upcase; end`
    # reads the earlier pass's `h`. {.straight?} answers true only for a branch lexically outside every such region
    # within its frame. A `def`, `class`, `module` or `class << self` body is a fresh frame and resets the answer; a
    # block or lambda body does not, since it captures the enclosing frame's locals, and one holding a `redo` re-runs
    # with its own locals kept, so it counts as a region.
    #
    # The answer is lexical, read from a re-parse of the node's source keyed by offsets. A node the re-parse does not
    # place answers false, which keeps the caller from binding `nil`.
    module ReentrantBranches
      BRANCH_NODES = Set[Prism::IfNode, Prism::UnlessNode, Prism::CaseNode, Prism::CaseMatchNode].freeze
      FRAME_NODES = Set[Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode].freeze
      LOOP_NODES = Set[Prism::WhileNode, Prism::UntilNode, Prism::ForNode].freeze
      # ADR-129 WD1 — a run-scoped Memo keyed on the `Prism::Source` every node's location shares; the set is a pure
      # function of the source's text.
      STRAIGHT = TypingState.memo(
        :reentrant_branches_straight,
        run_scoped: true, audit: "reentrant branches straight",
        reason: "a WeakKeyMap keyed on the Prism::Source; the offset set is a pure function of the source's text"
      )
      private_constant :BRANCH_NODES, :FRAME_NODES, :LOOP_NODES, :STRAIGHT

      module_function

      # Whether `node`, an if / unless / case, sits outside every loop, retrying `begin` and `redo` block of its frame.
      def straight?(node)
        location = node.location
        straight_offsets(location.send(:source)).include?(offset_key(location.start_offset, location.end_offset))
      end

      def straight_offsets(source)
        return scan(source) if MemoAudit.enabled? && MemoAudit.suspended?

        table = TypingState.current.weak_key_map(STRAIGHT)
        stored = table[source]
        return table[source] = MemoAudit.key_audit("reentrant branches straight") { scan(source) } if stored.nil?

        MemoAudit.check("reentrant branches straight", stored, source.source.bytesize) { scan(source) }
      end

      def scan(source)
        found = Set.new
        stack = [[Prism.parse(source.source).value, false]]
        until stack.empty?
          node, looping = stack.pop
          looping = region_state(node, looping)
          if !looping && BRANCH_NODES.include?(node.class)
            found << offset_key(node.location.start_offset, node.location.end_offset)
          end
          node.rigor_each_child { |child| stack << [child, looping] }
        end
        found.freeze
      end

      def region_state(node, looping)
        return false if FRAME_NODES.include?(node.class)
        return true if LOOP_NODES.include?(node.class)
        return true if node.is_a?(Prism::BeginNode) && contains?(node.rescue_clause, Prism::RetryNode)
        if (node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode)) && contains?(node.body, Prism::RedoNode)
          return true
        end

        looping
      end

      # Whether `node`'s subtree holds a `klass` node outside a nested frame.
      def contains?(node, klass)
        return false if node.nil?

        stack = [node]
        until stack.empty?
          current = stack.pop
          return true if current.is_a?(klass)
          next if FRAME_NODES.include?(current.class)

          current.rigor_each_child { |child| stack << child }
        end
        false
      end

      def offset_key(start_offset, end_offset) = (start_offset << 32) | end_offset
    end
  end
end
