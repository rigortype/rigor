# frozen_string_literal: true

require "prism"

require_relative "../memo_audit"
require_relative "../source/node_children"
require_relative "../source/project_parse"
require_relative "../type"
require_relative "../typing_state"
require_relative "captured_locals"
require_relative "indexed_narrowing"
require_relative "jump_targets"
require_relative "mutation_widening"

module Rigor
  module Inference
    # Issue #3106 — an `ensure` clause also runs after its `begin` raised or jumped, from any prefix of the body, a
    # rescue clause or the `else`, while the scope it is checked under is the one the `begin` leaves when it finishes.
    # What those parts may have moved keeps the type it has there and takes a {ReportDoubt} mark, so no condition on it
    # is reported as constant. `h[:k] ||= 0; begin; may; h[:k] += 1; ensure; puts "zero" if h[:k] == 0; end` takes the
    # branch whenever `may` raises.
    #
    # A binding is marked where one of three holds, each an over-approximation whose needless mark costs a true report:
    # the parts write it, or into the object it holds, by syntax ({.written}); the exit scope holds another object
    # for it than the scope the `begin` was entered with (a guard's narrowing, a call's reset); or the parts call
    # anything and the program also gives the name a value the exit type is not ({.written_elsewhere?}).
    module EnsureEntryDoubt
      TABLES = { local: :locals, ivar: :ivars, cvar: :cvars, global: :globals }.freeze
      WRITES = (CapturedLocals::LOCAL_WRITE_NODES | CapturedLocals::NON_LOCAL_WRITE_NODES).freeze
      CONTENT_WRITES = Set[
        Prism::IndexOrWriteNode, Prism::IndexAndWriteNode, Prism::IndexOperatorWriteNode, Prism::IndexTargetNode,
        Prism::CallOrWriteNode, Prism::CallAndWriteNode, Prism::CallOperatorWriteNode, Prism::CallTargetNode
      ].freeze
      CALLS = Set[Prism::CallNode, Prism::YieldNode, Prism::SuperNode, Prism::ForwardingSuperNode].freeze
      # A `->` body is left out: a variable it writes floors.
      LOOPS = Set[Prism::WhileNode, Prism::UntilNode, Prism::ForNode, Prism::BlockNode].freeze
      JUMPS = [Prism::BreakNode, Prism::NextNode, Prism::RedoNode].freeze
      JUMP_WORDS = /\b(?:break|next|redo)\b/
      NO_EXPORTS = {}.freeze
      # ADR-129 WD1 — a run-scoped Memo keyed on the `Prism::Source` every node of a file shares.
      EXPORTS = TypingState.memo(
        :ensure_exports,
        run_scoped: true, audit: "ensure exports",
        reason: "a WeakKeyMap keyed on the Prism::Source; the table is a pure function of the source's text"
      )
      private_constant :TABLES, :WRITES, :CONTENT_WRITES, :CALLS, :LOOPS, :JUMPS, :JUMP_WORDS, :NO_EXPORTS, :EXPORTS

      module_function

      # `clause_entry`, the scope the `ensure` clause of `node` is checked under, with the marks. `entry` is the scope
      # the `begin` was entered with and `exit_scope` the one it finishes with.
      def mark(node, clause_entry, entry, exit_scope)
        mark_moved(clause_entry, entry, exit_scope, written_by(node))
      end

      # What the jumps in `ensure` clauses carry out of the statements of `statements`' file, for {.carry}. A jump
      # leaves with what the body held where it raised, for the code past the loop or block it is in and for a later
      # iteration, and those read a binding from the types a loop or block hands back name by name, which carry no
      # mark. Empty for a file {.prime} never saw: a body typed from another file is not reported on.
      def exports(statements)
        source = statements.send(:source)
        stored = TypingState.current.weak_key_map(EXPORTS)[source] || (return NO_EXPORTS)
        # An audit recomputation reads no stored entry: it rescans the primed text.
        return scan(source.source) if MemoAudit.enabled? && MemoAudit.suspended?

        MemoAudit.check("ensure exports", stored, source.source.bytesize) { scan(source.source) }
      end

      # Fills the memo {.exports} reads from `root`, the tree {ScopeIndexer.index} already holds. Only a whole file's
      # tree qualifies: a loop around a sub-tree is not in it.
      def prime(root)
        return unless root.is_a?(Prism::ProgramNode)

        source = root.send(:source)
        table = TypingState.current.weak_key_map(EXPORTS)
        return unless table[source].nil?

        table[source] = MemoAudit.key_audit("ensure exports") { scan_root(root, source.source) }
      end

      # `scope`, before or after `statement`, with the marks `exports` holds for it.
      def carry(exports, statement, scope)
        return scope if exports.empty?

        written = exports[offset_key(statement)]
        written ? mark_moved(scope, scope, scope, written) : scope
      end

      def scan(text) = scan_root(Source::ProjectParse.parse(text).value, text)

      # `{ statement's offsets => what is written }` for each statement of `root` holding a loop or block in which a
      # `begin` has a jump out of its `ensure` clause. The words are looked for in the bytes, which may be invalid.
      def scan_root(root, text)
        return NO_EXPORTS unless text.include?("ensure") && text.b.match?(JUMP_WORDS)

        found = {}
        visit(root, [], 0, found)
        found.empty? ? NO_EXPORTS : found.freeze
      end

      # `enclosing` holds the statements around `node`, and the first `crossed` of them have a loop or block between
      # them and `node`. A `def` starts afresh: a jump in it needs a loop or block of its own.
      def visit(node, enclosing, crossed, found)
        case node
        when Prism::StatementsNode
          node.body.each do |statement|
            enclosing.push(statement)
            visit(statement, enclosing, crossed, found)
            enclosing.pop
          end
          return
        when Prism::DefNode
          enclosing = []
        when *LOOPS
          crossed = enclosing.size
        when Prism::BeginNode
          export(node, enclosing.first(crossed), found) if JumpTargets.kinds(node.ensure_clause, JUMPS).positive?
        end
        node.rigor_each_child { |child| visit(child, enclosing, crossed, found) }
      end

      def export(node, statements, found)
        written = written_by(node)
        statements.each { |statement| (found[offset_key(statement)] ||= Set[]).merge(written) }
      end

      def offset_key(node) = (node.start_offset << 32) | node.end_offset

      def mark_moved(scope, entry, exit_scope, written)
        refs = moved_variables(entry, exit_scope, written) + moved_facts(entry, exit_scope)
        refs.reduce(scope) { |acc, ref| acc.with_report_doubt(ref) }
      end

      def moved_variables(entry, exit_scope, written)
        TABLES.flat_map do |kind, table|
          before = entry.public_send(table)
          exit_scope.public_send(table).filter_map do |name, type|
            next if Type::Combinator.untyped?(type) # no condition on it is constant

            ref = [kind, name]
            ref if !before[name].equal?(type) || written.include?(ref) || written.include?([:content, *ref]) ||
                   (written.include?(:call) && written_elsewhere?(kind, name, type, exit_scope))
          end
        end
      end

      # Whether the program's writes of `name`, all of them together, give it another type than `type`, so that a call
      # may leave another value in it.
      def written_elsewhere?(kind, name, type, scope)
        seed = seed_of(kind, name, scope)
        !seed.nil? && seed != type
      end

      # The type all the writes of `name` the program holds give it, or nil.
      def seed_of(kind, name, scope)
        owner = scope.self_type.class_name if scope.self_type.respond_to?(:class_name)
        case kind
        when :ivar then scope.class_ivars_for(owner)[name]
        when :cvar then scope.class_cvars_for(owner)[name]
        when :global then scope.program_globals[name]
        end
      end

      # The refs of the reader and constant narrowings `exit_scope` holds as another object than `entry`. A slot has
      # none of its own: only a write into its receiver changes one, and the receiver's mark covers it.
      def moved_facts(entry, exit_scope)
        chains = moved(entry.method_chain_narrowings, exit_scope.method_chain_narrowings)
                 .map { |key| [:chain, key.receiver_kind, key.receiver_name, key.method_name] }
        chains + moved(entry.constant_narrowings, exit_scope.constant_narrowings).map { |key| [:constant, key] }
      end

      def moved(before, after) = after.filter_map { |key, type| key unless before[key].equal?(type) }

      # What the body, the rescue clauses and the `else` of `node`, a `begin`, write.
      def written_by(node)
        [node.statements, node.rescue_clause, node.else_clause].compact.reduce(Set[]) do |found, part|
          written(part, found)
        end
      end

      # `found` with each variable `node` writes (`[kind, name]`), each it writes into (`[:content, kind, name]`), and
      # `:call` where it calls anything. A class body is read too: its header runs in the method's frame, and its class
      # variables and globals are the method's.
      def written(node, found)
        return found if node.instance_of?(Prism::DefNode)

        found << :call if CALLS.include?(node.class)
        found << [CapturedLocals.variable_kind(node.name), node.name] if WRITES.include?(node.class)
        root = content_root(node)
        found << [:content, *root] if root
        node.rigor_each_child { |child| written(child, found) }
        found
      end

      # The local or instance variable `node` writes into, or nil.
      def content_root(node)
        return unless CONTENT_WRITES.include?(node.class) ||
                      (node.instance_of?(Prism::CallNode) &&
                       (node.attribute_write? || MutationWidening::SHAPE_MUTATORS.include?(node.name)))

        IndexedNarrowing.stable_receiver(node.receiver)
      end
    end
  end
end
