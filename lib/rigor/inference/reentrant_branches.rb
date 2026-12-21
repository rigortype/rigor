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
      BLOCK_NODES = Set[Prism::BlockNode, Prism::LambdaNode].freeze
      NONE = Set[].freeze
      # ADR-129 WD1 — a run-scoped Memo keyed on the `Prism::Source` every node's location shares; the set is a pure
      # function of the source's text.
      STRAIGHT = TypingState.memo(
        :reentrant_branches_straight,
        run_scoped: true, audit: "reentrant branches straight",
        reason: "a WeakKeyMap keyed on the Prism::Source; the offset set is a pure function of the source's text"
      )
      private_constant :BRANCH_NODES, :FRAME_NODES, :LOOP_NODES, :BLOCK_NODES, :NONE, :STRAIGHT

      module_function

      # Whether `node`, an if / unless / case, sits outside every loop, retrying `begin` and `redo` block of its frame.
      def straight?(node)
        location = node.location
        straight_offsets(location.send(:source)).include?(offset_key(location.start_offset, location.end_offset))
      end

      # Fills the memo from `root`, the tree {ScopeIndexer.index} already holds, so {.straight?} never re-parses a
      # file the indexer walked. The set is the one {.scan} computes from the same text.
      def prime(root)
        return if MemoAudit.enabled? && MemoAudit.suspended?

        source = root.location.send(:source)
        table = TypingState.current.weak_key_map(STRAIGHT)
        return unless table[source].nil?

        table[source] = MemoAudit.key_audit("reentrant branches straight") { scan_root(root, source.source) }
      end

      def straight_offsets(source)
        return scan(source) if MemoAudit.enabled? && MemoAudit.suspended?

        table = TypingState.current.weak_key_map(STRAIGHT)
        stored = table[source]
        return table[source] = MemoAudit.key_audit("reentrant branches straight") { scan(source) } if stored.nil?

        MemoAudit.check("reentrant branches straight", stored, source.source.bytesize) { scan(source) }
      end

      def scan(source) = scan_root(Prism.parse(source.source).value, source.source)

      # The offsets of every branch node outside a region. A text with no `retry` (or no `redo`) skips the subtree
      # search for one.
      def scan_root(root, text)
        retries = text.include?("retry")
        redoes = text.include?("redo")
        found = nil
        nodes = [root]
        flags = [false]
        until nodes.empty?
          node = nodes.pop
          looping = region_state(node, flags.pop, retries, redoes)
          if !looping && BRANCH_NODES.include?(node.class)
            (found ||= Set.new) << offset_key(node.location.start_offset, node.location.end_offset)
          end
          node.rigor_each_child do |child|
            nodes << child
            flags << looping
          end
        end
        found ? found.freeze : NONE
      end

      def region_state(node, looping, retries, redoes)
        return false if FRAME_NODES.include?(node.class)
        return true if LOOP_NODES.include?(node.class)
        return true if retries && node.is_a?(Prism::BeginNode) && contains?(node.rescue_clause, Prism::RetryNode)
        return true if redoes && BLOCK_NODES.include?(node.class) && contains?(node.body, Prism::RedoNode)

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
