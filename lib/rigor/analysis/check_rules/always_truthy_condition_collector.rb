# frozen_string_literal: true

require "prism"

require_relative "../../source/node_children"
require_relative "../../inference/certainty_gate"
require_relative "inferred_param_guard"
require_relative "published_constant_guard"
require_relative "../diagnostic"
require_relative "rule_ids"

module Rigor
  module Analysis
    module CheckRules
      # Walks a parse tree and collects every `IfNode` / `UnlessNode` whose predicate folds to a
      # `Type::Constant` AND is NOT disqualified by the rule's conservative envelope.
      #
      # The companion rule (`flow.always-truthy-condition`) is the inferred-constant counterpart to
      # `flow.unreachable-branch` (which only fires on syntactic literals). The literal-only rule was the
      # v0.1.2 first-cut because Rigor's incomplete loop / mutation / RBS-strictness modelling produces
      # inferred constants that look real but are pragmatically false-positives. This collector adds two
      # surgical skips to bring the inferred-constant case in without resurfacing those false positives:
      #
      # - **Inside a loop / block**: predicates nested inside `WhileNode` / `UntilNode` / `ForNode` /
      #   `BlockNode` ancestors. Mutation tracking through loop bodies is incomplete (`shift = 0; loop {
      #   shift += 7 }` keeps `shift` at `Constant<7>` per the analyzer), so a `Constant<bool>` predicate
      #   inside the loop body is suspect.
      # - **Defensive predicate calls**: `.nil?` / `.empty?` / `.zero?` / `.any?` / `.none?` / `.all?` /
      #   `.respond_to?`. These read like the user explicitly checking for a runtime condition that the type
      #   system already proves can't happen — Rigor's strict-on-returns RBS often disagrees with the user's
      #   defensive check (e.g. `Module#name` returns `String` per RBS but anonymous classes really do return
      #   `nil`). Skipping these forms keeps the rule useful for genuine logic errors without faulting defensive
      #   code. The skip also holds when the condition's value is that of such a call seen through parentheses
      #   (their last statement) or through `!` / `not`, in any nesting. Nothing else is peeled (`&&`, `||`, a
      #   ternary, `begin`, a local that holds the result).
      #
      # Also skipped (so the literal-only `unreachable-branch` rule doesn't double-fire alongside this one):
      #
      # - Predicates whose direct AST shape is a literal (`TrueNode` / `FalseNode` / `NilNode` / numeric /
      #   string / symbol / regexp).
      class AlwaysTruthyConditionCollector
        DEFENSIVE_PREDICATES = %i[nil? empty? zero? any? none? all? respond_to?].freeze
        LOOP_OR_BLOCK_NODE_CLASSES = RuleWalk::LOOP_OR_BLOCK_NODE_CLASSES
        LITERAL_PREDICATE_NODE_CLASSES = [
          Prism::TrueNode, Prism::FalseNode, Prism::NilNode,
          Prism::IntegerNode, Prism::FloatNode,
          Prism::StringNode, Prism::SymbolNode, Prism::RegularExpressionNode
        ].freeze

        Result = Data.define(:node, :polarity)

        # ADR-53 Track B — the node classes the shared {RuleWalk} dispatches to this collector, and the
        # context gate under which the walk suppresses it (loop / block bodies — see the envelope above). The
        # legacy walk's `!in_loop_or_block` guard is now the walk's `:loop_or_block` gate, applied before
        # `#visit`.
        # An `InNode` is read only to know which `if` / `unless` is the wrapper of its guarded pattern.
        NODE_CLASSES = [Prism::IfNode, Prism::UnlessNode, Prism::InNode].freeze
        RULE_WALK_GATES = [:loop_or_block].freeze

        def initialize(scope_index)
          @scope_index = scope_index
          @results = []
          @guard_wrappers = Set.new.compare_by_identity
        end

        # Legacy single-collector walk — kept as the oracle the ADR-53 Track B equivalence harness compares
        # {RuleWalk} against; deleted when Track B completes.
        def collect(root)
          walk(root, in_loop_or_block: false)
          @results.freeze
        end

        # {RuleWalk} entry point: the per-node logic of the legacy walk, invoked under the same traversal
        # contract. The `context` is unused — the loop / block suppression this collector relied on is the
        # walk's `:loop_or_block` gate now.
        def visit(node, _context = nil)
          node.is_a?(Prism::InNode) ? @guard_wrappers.add(node.pattern) : collect_predicate(node)
        end

        def results
          @results.freeze
        end

        # ADR-116 WD1 — the message builder for this collector's results, moved here from `CheckRules`.
        # {.diagnostics} is called by `CheckRules.diagnose` through its collector table; the rest is private to it.

        # v0.1.2 — `flow.always-truthy-condition`. Fires on
        # `if` / `unless` / ternary predicates whose inferred
        # type is a `Type::Constant` AND that don't fall in
        # the literal-only / inside-loop-or-block / defensive-
        # predicate skip envelope (see
        # `Analysis::CheckRules::AlwaysTruthyConditionCollector`
        # for the full triage rationale).
        def self.diagnostics(path, results)
          results.map do |result|
            build_always_truthy_condition_diagnostic(path, result.node, result.polarity)
          end
        end

        def self.build_always_truthy_condition_diagnostic(path, predicate_node, polarity)
          Diagnostic.from_node(
            predicate_node,
            rule: RULE_ALWAYS_TRUTHY_CONDITION,
            path: path,
            message: "condition is always #{polarity} (the surrounding flow proves it folds to a constant)",
            severity: :warning
          )
        end

        private_class_method :build_always_truthy_condition_diagnostic

        private

        def walk(node, in_loop_or_block:)
          return unless node.is_a?(Prism::Node)

          visit(node) if conditional_node?(node) && !in_loop_or_block

          child_in_loop_or_block = in_loop_or_block || enters_loop_or_block?(node)
          node.rigor_each_child { |child| walk(child, in_loop_or_block: child_in_loop_or_block) }
        end

        def conditional_node?(node)
          node.is_a?(Prism::IfNode) || node.is_a?(Prism::UnlessNode) || node.is_a?(Prism::InNode)
        end

        def enters_loop_or_block?(node)
          LOOP_OR_BLOCK_NODE_CLASSES.any? { |klass| node.is_a?(klass) }
        end

        def collect_predicate(node)
          predicate = node.predicate
          return if literal_predicate?(predicate)
          return if defensive_predicate?(predicate)

          # Issue #1501 — a guard is read in its own scope, past the pattern's bindings; the wrapper's is the scope
          # entering the clause.
          scope = @scope_index[@guard_wrappers.include?(node) ? predicate : node]
          return if scope.nil?

          # ADR-67 WD6b — a predicate rooted at an inferred parameter (`opts.key?(:x)`) folds to a constant only
          # because the seed's lower-bound type pinned it; a wider real caller would not. Declining preserves
          # the precision-additive contract.
          return if InferredParamGuard.rooted?(predicate, scope)

          # Issue #313 — a predicate whose constancy rests on an optimistically nil-free carrier is a bet, not
          # proof: `MAP[key]` omits `nil` because pessimising the defaulted-Hash idiom costs more false
          # positives than the miss it would model, so `MAP[key].nil?` folding to `false` says nothing about
          # whether the key was there. The spec forbids this rule concluding from such a value; the derivation
          # is what carries the mark across `.nil?`, `!` and `&&` / `||` to the predicate the rule reads.
          return if Inference::CertaintyGate.doubtful?(predicate, scope, declines_on: :any_doubt)

          predicate_type = scope.type_of(predicate)
          return unless predicate_type.is_a?(Type::Constant)

          # Issue #644 — a predicate whose constancy rests on a value constant declared in ANOTHER file is
          # not a logic error the reader's author can see: `if MODE == :production` folds only because the
          # project-wide table published `MODE`, and a configuration constant read in ten files would put
          # this warning in all ten. The value stays published (dispatch and argument typing keep it); only
          # the firing is withheld, which is the direction the carrier discipline allows.
          #
          # LAST of the gates on purpose. It is the only one that can resolve a def and walk its body, and a
          # predicate that does not fold to a `Type::Constant` was never going to fire — so the fold check
          # above is what keeps the hop off every ordinary `if` in a project that publishes anything at all.
          return if PublishedConstantGuard.rooted?(predicate, scope)

          polarity = predicate_type.value.nil? || predicate_type.value == false ? :falsey : :truthy
          @results << Result.new(node: predicate, polarity: polarity)
        end

        def literal_predicate?(predicate)
          LITERAL_PREDICATE_NODE_CLASSES.any? { |klass| predicate.is_a?(klass) }
        end

        # True when the condition's value is that of a defensive call, possibly negated or parenthesised.
        def defensive_predicate?(node)
          case node
          when Prism::ParenthesesNode
            node.body.is_a?(Prism::StatementsNode) && defensive_predicate?(node.body.body.last)
          when Prism::CallNode
            DEFENSIVE_PREDICATES.include?(node.name) || (negation?(node) && defensive_predicate?(node.receiver))
          else
            false
          end
        end

        # `!x` and `not x` parse as a call named `!` on the operand, with no arguments.
        def negation?(node)
          node.name == :! && node.arguments.nil?
        end
      end
    end
  end
end
