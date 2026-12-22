# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "../typing_state"
require_relative "../memo_audit"
require_relative "../source/project_parse"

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
    # The answer is lexical: {.prime} records, per source the scope indexer walks, the offsets of every branch outside
    # such a region. A node it did not record, or one from a source it never saw, answers false, which keeps the caller
    # from binding `nil`.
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
        straight_offsets(node.location.send(:source)).include?(offset_key(node.start_offset, node.end_offset))
      end

      # Fills the memo from `root`, the tree {ScopeIndexer.index} already holds, so {.straight?} never re-parses a
      # file the indexer walked. The set is the one {.scan} computes from the same text. Only a whole file's tree
      # qualifies: a sub-tree may sit inside a loop its walk cannot see.
      def prime(root)
        return unless root.is_a?(Prism::ProgramNode)

        source = root.location.send(:source)
        table = TypingState.current.weak_key_map(STRAIGHT)
        return unless table[source].nil?

        table[source] = MemoAudit.key_audit("reentrant branches straight") { scan_root(root, source.source) }
      end

      # The memo's set for `source`, or {NONE} for a source {.prime} never saw (a parse no indexer walked, such as a
      # callee body read from another file), which then binds nothing rather than re-parsing the file.
      def straight_offsets(source)
        table = TypingState.current.weak_key_map(STRAIGHT)
        stored = table[source]
        return NONE if stored.nil?
        # An audit recomputation reads no stored entry: it rescans the primed text.
        return scan(source) if MemoAudit.enabled? && MemoAudit.suspended?

        MemoAudit.check("reentrant branches straight", stored, source.source.bytesize) { scan(source) }
      end

      def scan(source) = scan_root(Source::ProjectParse.parse(source.source).value, source.source)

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
            (found ||= Set.new) << offset_key(node.start_offset, node.end_offset)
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
