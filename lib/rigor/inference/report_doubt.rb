# frozen_string_literal: true

require "prism"

require_relative "captured_locals"
require_relative "indexed_narrowing"
require_relative "sequence_doubt"
require_relative "slot_contents_doubt"
require_relative "value_capture_doubt"
require_relative "../source/node_children"

module Rigor
  module Inference
    # Marks a binding whose type may be stale: code the analyzer does not follow may have changed the value since. The
    # type stays, and every reader that types the program keeps reading it; only a reader that reports asks for the mark
    # (`CertaintyGate.doubtful?` with `declines_on: :report`) and says nothing over a value computed from one. So a mark
    # can withhold a report and can never add one, and whoever sets marks may over-approximate at the cost of true
    # reports alone (docs/internal-spec/inference-engine.md § "Optimistic Nil-Free Lookup & `OptimisticOrigin`").
    #
    # A mark carries the set of its reasons. Every mark stops a `:report` reader, whatever the set holds, so a mark that
    # needs no more than that has none. A reason in {DECLINING_RULES} also stops the rules its row lists, each of which
    # asks {.declines?}. Where two marks meet (a join, a write of a value computed from both) the reasons are united, so
    # no order among them decides what a rule says. A write that replaces the value replaces the reasons too.
    #
    # `Scope#report_doubts` holds the marks, each under a ref: `[kind, name]` for a variable, `[kind, name, key]` for
    # the slot `name[key]` of one, `[:chain, kind, name, reader]` for `name.reader`, and `[:constant, name]`. What
    # {LoopHeadDoubt} says of a global or class variable stands apart, under `[:reentered, name]`, and is read with the
    # variable's own mark while it is bound: a match past the loop ends the one and must leave the other. All but a
    # variable's speak of a narrowing, and a match global's (`$~`, `$1`, `$&`) of its binding: each is read only while
    # there is one, except a `[:forgotten_match, name]` one, which stands for a match global that is not bound.
    #
    # This module owns the read side and what a write does to a mark; what sets one is the caller's rule:
    # {SlotNarrowingEscape::DoubtTrigger} for slots, {BlockRedoDoubt} for a write no pass follows, {EnsureEntryDoubt}
    # for what an `ensure` clause reads, {LoopReportDoubt} for a variable whose optimistic-read mark a loop drops,
    # {StatementEvaluator::GuardDoubt} for what a guarded `in` clause may rebind or change, {ValueCaptureDoubt} for a
    # capture over a value pattern, the retry edge of a `begin` (`StatementEvaluator`) for class variables and globals,
    # `Scope#doubt_match_globals` for a match that is not followed, {LoopHeadDoubt} for the globals and class variables
    # a loop rebinds, and {TypedOperandDoubt} for a variable or slot written in an operand no pass evaluates. {.bind}
    # carries the marks to the variables bound from them, and {SlotContentsDoubt} says which of those hold something
    # read out of a marked slot's value.
    #
    # One doubt is a node's and needs no mark in the scope: the value of a statement list ({SequenceDoubt}). Every
    # question here answers for it with the reason `:sequence`, and {.bind} marks the variables written from it.
    module ReportDoubt # rubocop:disable Metrics/ModuleLength
      # The rules that report on a call for what one name holds.
      CALL_RULES = Set["call.undefined-method", "call.possible-nil-receiver", "call.argument-type-mismatch"].freeze
      # Those, and the rules that report on what a value is.
      VALUE_RULES = (CALL_RULES | ["def.return-type-mismatch", "flow.always-raises", "call.wrong-arity",
                                   "call.raise-non-exception"]).freeze
      private_constant :CALL_RULES, :VALUE_RULES

      # By reason, the rules that decline on it besides the `:report` readers. A rule a row leaves out still reports
      # over a mark that carries only that reason.
      DECLINING_RULES = {
        # A `redo` pass may have rewritten the variable (#4139).
        redo: CALL_RULES,
        # A `super` block or a lambda parameter default writes it, and no pass follows either (#4362).
        unfollowed: CALL_RULES,
        # The type is that of a statement list that may have written what it reads (#4145).
        sequence: CALL_RULES,
        # A `retry` may have left a class variable or global holding what the type does not describe (#1283). The `nil`
        # `call.possible-nil-receiver` reports is one the type already holds, so that rule still reports.
        retry: Set["call.undefined-method", "call.argument-type-mismatch"].freeze,
        # A match the analyzer does not follow may have rebound the match global (`Scope#doubt_match_globals`).
        match: (CALL_RULES | ["def.return-type-mismatch"]).freeze,
        # A guarded `in` clause may have rebound or changed the variable (#4291).
        guard: CALL_RULES,
        # A capture whose pattern does not give the captured value's type (#4344).
        pattern_value: CALL_RULES,
        # An earlier run of a loop or block body may have left `$?` nil ({LastStatus.doubt_reentered}).
        status: CALL_RULES,
        # A later pass of a loop, or a `break`, may have left the class variable or global another value
        # ({LoopHeadDoubt}).
        loop: VALUE_RULES,
        # The value holds an object that may have changed since its slot was narrowed, or something read out of one
        # ({SlotContentsDoubt}).
        contents: Set[].freeze,
        element: VALUE_RULES,
        # A write in an operand no pass evaluates stored into the slot (#4097) or rebound the variable (#4303).
        typed: VALUE_RULES,
        # A global a class body entered with, which code outside the body may have written since ({ClassBodyGlobals}).
        class_entry: VALUE_RULES,
        # A mark set without a reason, where `:typed` stands beside it.
        plain: Set[].freeze
      }.freeze

      # The ref a call that reads the match data itself answers from.
      MATCH_DATA_REF = %i[global $~].freeze
      REENTERED_MATCH_DATA_REF = %i[reentered $~].freeze
      READS = {
        Prism::LocalVariableReadNode => :local, Prism::InstanceVariableReadNode => :ivar,
        Prism::ClassVariableReadNode => :cvar, Prism::GlobalVariableReadNode => :global,
        # `Scope#globals` binds `$1` and the back references by their names.
        Prism::NumberedReferenceReadNode => :global, Prism::BackReferenceReadNode => :global
      }.freeze
      TARGETS = {
        Prism::LocalVariableTargetNode => :local, Prism::InstanceVariableTargetNode => :ivar,
        Prism::ClassVariableTargetNode => :cvar, Prism::GlobalVariableTargetNode => :global
      }.freeze
      PLAIN_WRITES = {
        Prism::LocalVariableWriteNode => :local, Prism::InstanceVariableWriteNode => :ivar,
        Prism::ClassVariableWriteNode => :cvar, Prism::GlobalVariableWriteNode => :global
      }.freeze
      # The writes that compute from the old value, or may keep it.
      COMPOUND_WRITES = {
        Prism::LocalVariableOrWriteNode => :local, Prism::LocalVariableAndWriteNode => :local,
        Prism::LocalVariableOperatorWriteNode => :local, Prism::InstanceVariableOrWriteNode => :ivar,
        Prism::InstanceVariableAndWriteNode => :ivar, Prism::InstanceVariableOperatorWriteNode => :ivar,
        Prism::ClassVariableOrWriteNode => :cvar, Prism::ClassVariableAndWriteNode => :cvar,
        Prism::ClassVariableOperatorWriteNode => :cvar, Prism::GlobalVariableOrWriteNode => :global,
        Prism::GlobalVariableAndWriteNode => :global, Prism::GlobalVariableOperatorWriteNode => :global
      }.freeze
      SLOT_WRITES = Set[
        Prism::IndexOrWriteNode, Prism::IndexAndWriteNode, Prism::IndexOperatorWriteNode
      ].freeze
      # The nodes that bind the targets in one part to the value of another.
      DESTRUCTURING = Set[Prism::MultiWriteNode, Prism::MatchRequiredNode, Prism::MatchPredicateNode].freeze
      BINDERS = Set[*PLAIN_WRITES.keys, *COMPOUND_WRITES.keys, *SLOT_WRITES, *DESTRUCTURING].freeze
      SEQUENCE = Set[:sequence].freeze
      NONE = [].freeze
      private_constant :SEQUENCE, :NONE, :MATCH_DATA_REF, :READS, :TARGETS, :PLAIN_WRITES, :COMPOUND_WRITES,
                       :SLOT_WRITES,
                       :DESTRUCTURING, :BINDERS

      module_function

      # Whether the value of `node` is computed from a marked variable or slot, or from a doubtful list.
      def doubtful?(node, scope) = !reasons_of(node, scope).nil?

      # {.doubtful?} with each read under `node` asked in the scope `scopes` (a scope index) holds for it, so a mark an
      # earlier operand of the same condition set counts (`wr((h)) && h[:k] == 1`). For a reader that only reports, as
      # the mark itself is; `node` is typed in the scope it is entered with whatever this answers.
      def doubtful_within?(node, scopes)
        return false if node.instance_of?(Prism::DefNode)

        scope = scopes[node]
        return true if scope && !scope.report_doubts.empty? && marked?(node, scope)

        found = false
        node.rigor_each_child { |child| found ||= doubtful_within?(child, scopes) }
        found
      end

      # Whether `node` itself reads a marked variable or slot.
      def marked?(node, scope) = !mark_of(node, scope).nil?

      # Whether `rule` says nothing over `node`: `node` itself reads a variable or slot whose mark has a reason that
      # rule declines on. A value computed from a marked one is not asked, except for the reason `:sequence`: a list is
      # an expression, so the report is as often on what is built from it (`[(c = 5; c)].last + 1`).
      def declines?(node, scope, rule)
        return false if node.nil? || !any?(scope)

        mark_declines?(node, scope, rule) || SlotContentsDoubt.declines?(node, scope, rule) ||
          (DECLINING_RULES.fetch(:sequence).include?(rule) && reasons_of(node, scope)&.include?(:sequence) == true)
      end

      # {.declines?} for the mark `node` itself reads alone, not for what it is computed from.
      def mark_declines?(node, scope, rule)
        mark_of(node, scope)&.any? { |reason| DECLINING_RULES.fetch(reason).include?(rule) } == true
      end

      # The reasons of the mark `node` itself reads, or nil where it reads none. Parentheses around one expression are
      # that expression.
      def mark_of(node, scope)
        node = unwrapped(node)
        kind = READS[node.class]
        return variable_mark(kind, node, scope) if kind

        match = match_data_mark(node, scope)
        return match if match

        slot = slot_ref(node)
        return (scope.report_doubts[slot] unless scope.indexed_narrowing(*slot).nil?) if slot

        fact = fact_ref(node, scope)
        scope.report_doubts[fact] if fact
      end

      # The mark of the variable `node` reads. A match global's goes with its binding, so past a join with an arm that
      # forgot it the mark the other arm held is no longer read.
      def variable_mark(kind, node, scope)
        name = node.instance_of?(Prism::NumberedReferenceReadNode) ? :"$#{node.number}" : node.name
        mark = scope.report_doubts[[kind, name]]
        return unite(mark, (scope.report_doubts[[:reentered, name]] if scope.cvar(name))) if kind == :cvar
        return mark unless kind == :global

        if scope.global(name).nil?
          # One put on a match global already forgotten (`Scope#doubt_forgotten_match_globals`) speaks of no binding.
          return scope.match_data_global?(name) ? scope.report_doubts[[:forgotten_match, name]] : mark
        end

        unite(mark, scope.report_doubts[[:reentered, name]])
      end

      # The ref of the narrowing `scope` holds for `node`, a constant or a reader called on a variable (`o.r`), or nil.
      def fact_ref(node, scope)
        case node
        when Prism::ConstantReadNode, Prism::ConstantPathNode
          key = Narrowing.constant_key(node)
          [:constant, key] unless scope.constant_narrowing(key).nil?
        when Prism::CallNode
          root = IndexedNarrowing.stable_receiver(node.receiver) unless node.arguments || node.block
          [:chain, *root, node.name] if root && scope.method_chain_narrowing(*root, node.name)
        end
      end

      # The mark of `$~`, where `node` is a call that answers from it and it is bound.
      def match_data_mark(node, scope)
        return nil unless node.instance_of?(Prism::CallNode) && match_data_read?(node) && !scope.global(:$~).nil?

        unite(scope.report_doubts[MATCH_DATA_REF], scope.report_doubts[REENTERED_MATCH_DATA_REF])
      end

      # Whether `node` is `$~[...]`, `Regexp.last_match` or `Regexp.last_match(n)`, each of which answers from `$~`.
      def match_data_read?(node)
        receiver = node.receiver
        case node.name
        when :[] then receiver.is_a?(Prism::GlobalVariableReadNode) && receiver.name == :$~
        when :last_match
          (receiver.is_a?(Prism::ConstantReadNode) || (receiver.is_a?(Prism::ConstantPathNode) && !receiver.parent)) &&
            receiver.name == :Regexp
        else false
        end
      end

      def unwrapped(node)
        node = node.body.body.first while wrapper?(node)
        node
      end

      def wrapper?(node)
        node.instance_of?(Prism::ParenthesesNode) && node.body.instance_of?(Prism::StatementsNode) &&
          node.body.body.size == 1
      end

      # The reasons of every mark the value of `node` is computed from, and of every doubtful list in it, united, or nil
      # where it rests on none. `lists` is false in a part no list decides the value from.
      def reasons_of(node, scope, lists: true)
        return nil if node.nil? || node.instance_of?(Prism::DefNode) || !any?(scope)

        lists &&= !SequenceDoubt::UNREAD.include?(node.class)
        found = mark_of(node, scope)
        found = unite(found, SEQUENCE) if lists && scope.sequence_doubt?(node)
        node.rigor_each_child { |child| found = unite(found, reasons_of(child, scope, lists: lists)) }
        found
      end

      # Whether `scope` holds a mark, or its file a doubtful list.
      def any?(scope) = !scope.report_doubts.empty? || scope.sequence_doubts?

      # `scope` with the mark `entry` holds under `ref`, or with none where `entry` holds none.
      def restore(ref, scope, entry)
        reasons = entry.report_doubts[ref]
        plain = scope.without_report_doubt(ref)
        reasons ? plain.with_report_doubt(ref, *reasons) : plain
      end

      # The names of the variables of `kind` whose mark in `scope` has `reason`.
      def names_with(reason, kind, scope)
        return NONE if scope.report_doubts.empty?

        scope.report_doubts.filter_map { |ref, reasons| ref.last if ref.first == kind && reasons.include?(reason) }
      end

      # `scope` with `reason` taken off the mark under `ref`, and the mark with it where that is all it had.
      def without_reason(ref, reason, scope)
        reasons = scope.report_doubts[ref]
        return scope unless reasons&.include?(reason)

        plain = scope.without_report_doubt(ref)
        reasons.size == 1 ? plain : plain.with_report_doubt(ref, *(reasons.to_a - [reason]))
      end

      def unite(mine, theirs)
        return mine || theirs if mine.nil? || theirs.nil?

        TypedOperandDoubt.unite(mine, theirs)
      end

      # The ref of the slot `node` reads (`h[:k]`, `h[:k] ||= v`), or nil.
      def slot_ref(node)
        return nil unless SLOT_WRITES.include?(node.class) || (node.instance_of?(Prism::CallNode) && node.name == :[])

        arguments = node.arguments&.arguments
        IndexedNarrowing.stable_address(node.receiver, arguments.first) if arguments&.size == 1
      end

      # The evaluator's `[type, scope]` for the write `node`, run from `entry`, with the marks of what it wrote.
      def past(node, entry, result)
        type, post = result
        # A pattern may set a mark of its own, so it is bound where the scope holds none yet.
        return result unless BINDERS.include?(node.class) && (any?(post) || DESTRUCTURING.include?(node.class))

        bound = bind(node, entry, post)
        bound.equal?(post) ? result : [type, bound]
      end

      # `post`, the scope the write `node` left, with a mark on each variable or slot it wrote a doubtful value to, and
      # none on one it wrote a plain value to. `y += 1` and `y ||= 1` compute from the old value, so they keep its mark.
      # `replace: false` is a write that may not have run, which only adds.
      def bind(node, entry, post, replace: true)
        return rebind(node, node.value, post, replace: replace) if node.instance_of?(Prism::MultiWriteNode)
        return rebind(node.pattern, node.value, post, replace: replace) if DESTRUCTURING.include?(node.class)

        slot = slot_ref(node) if SLOT_WRITES.include?(node.class)
        ref = slot || written_ref(node)
        return post if ref.nil?

        # A slot no narrowing described before the write is stored fresh, so a mark an earlier one left is not its own.
        fresh = replace && (slot ? entry.indexed_narrowing(*slot).nil? : PLAIN_WRITES.key?(node.class))
        reasons = reasons_past_write(node.value, post, replace: replace)
        post = unmark(ref, post) if fresh
        reasons ? with_reasons(ref, reasons, post, moved: !post.equal?(entry)) : post
      end

      # `scope` with `reasons` under `ref`. `Scope#with_report_doubt` adds none of {SlotContentsDoubt}'s to a mark that
      # is there, since that alone must not make another scope (`StatementEvaluator#thread_operand`); where the write
      # `moved` the scope, it is another one already.
      def with_reasons(ref, reasons, scope, moved:)
        held = scope.report_doubts[ref] if moved
        # Where the mark has them all, {TypedOperandDoubt.added} says whether there is anything to add.
        return scope.with_report_doubt(ref, *reasons) if held.nil? || reasons.subset?(held)

        scope.without_report_doubt(ref).with_report_doubt(ref, *unite(held, reasons))
      end

      # The reasons a write of `value` leaves on what it wrote, or nil. `part` is {SlotContentsDoubt.with}'s.
      def reasons_past_write(value, scope, replace:, part: false)
        reasons = TypedOperandDoubt.passed_on(reasons_of(value, scope), replace)
        reasons && SlotContentsDoubt.with(reasons, value, scope, part: part)
      end

      # `scope` past a write of `ref`, which ends what a loop's head says of a global too (`$~ = nil`).
      def unmark(ref, scope)
        scope = scope.without_report_doubt([:reentered, ref.last]) if %i[global cvar].include?(ref.first)
        scope.without_report_doubt(ref)
      end

      def written_ref(node)
        kind = PLAIN_WRITES[node.class] || COMPOUND_WRITES[node.class]
        [kind, node.name] if kind
      end

      # `scope` with each variable target in `targets` (a pattern, a `for` index, a `rescue` reference) bound to parts
      # of `value`, or to a value nothing in the program spells where that is nil. A pattern's value captures take
      # their own mark besides ({ValueCaptureDoubt}).
      def rebind(targets, value, scope, replace: true)
        return scope if targets.nil?

        if any?(scope)
          reasons = reasons_past_write(value, scope, replace: replace, part: true)
          scope = target_refs(targets).reduce(scope) do |acc, ref|
            acc = unmark(ref, acc) if replace
            reasons ? acc.with_report_doubt(ref, *reasons) : acc
          end
        end
        ValueCaptureDoubt.mark(targets, scope)
      end

      # `scope` with each mark one of `sources` has, where control may come from any of them.
      def carried(sources, scope)
        sources.reduce(scope) do |acc, source|
          source.report_doubts.reduce(acc) { |inner, (ref, reasons)| inner.with_report_doubt(ref, *reasons) }
        end
      end

      # `scope`, in which `name` may hold what `arm`, a `break` of a loop, left it, with the mark `arm` has on it.
      def joined(arm, name, scope)
        return scope if arm.report_doubts.empty?

        ref = [CapturedLocals.variable_kind(name), name]
        reasons = arm.report_doubts[ref]
        reasons ? scope.with_report_doubt(ref, *reasons) : scope
      end

      # `scope`, in which `name` holds what `arms` leave it and nothing else: past `while true`, its `break`s. An arm
      # that leaves the name unbound says nothing, so the mark stands. An arm's reasons hold there too.
      def left_by(arms, name, scope)
        ref = [CapturedLocals.variable_kind(name), name]
        marks = arms.filter_map { |arm| arm.report_doubts[ref] }
        scope = scope.without_report_doubt(ref) if arms.none? { |arm| CapturedLocals.bound_type(arm, name).nil? }
        marks.empty? ? scope : scope.with_report_doubt(ref, *marks.flat_map(&:to_a))
      end

      # Adds the mark a block's write-back pass left on `name` in `exit_scope` to those `marks` collects, under
      # `[:doubt, name]`: the block rebinds the name outside from the exit's type, so the mark goes with it.
      def collect_exit(marks, exit_scope, name)
        return if exit_scope.report_doubts.empty?

        reasons = exit_scope.report_doubts[[CapturedLocals.variable_kind(name), name]]
        # What a loop in the block left of a class variable goes with it too.
        looped = exit_scope.report_doubts[[:reentered, name]]
        reasons = unite(reasons, looped) if looped&.include?(:loop)
        marks[[:doubt, name]] = marks[[:doubt, name]].to_a | reasons.to_a if reasons
      end

      # `scope`, the one past a block's write-back, with the marks {.collect_exit} collected for `names`.
      def carry_exits(marks, names, scope)
        return scope if marks.empty?

        names.reduce(scope) do |acc, name|
          reasons = marks[[:doubt, name]]
          reasons ? acc.with_report_doubt([CapturedLocals.variable_kind(name), name], *reasons) : acc
        end
      end

      # `scope` where the parameters `bindings` names and the `;` locals of `block_node` shadow the variables of those
      # names. Every block entry comes here, so the mark table is asked before any name is listed.
      def shadow(block_node, bindings, scope)
        return scope if scope.report_doubts.empty?

        params = block_node.parameters
        names = bindings.keys
        names += params.locals.map(&:name) if params.instance_of?(Prism::BlockParametersNode)
        names.reduce(scope) { |acc, name| acc.without_report_doubt([:local, name]) }
      end

      # `scope` with the marks a write the evaluator did not run in place may leave: one in a closure, or in an operand
      # it typed as a value. Such a write may not run, so it takes no mark away.
      def spread(node, scope)
        return scope unless BINDERS.include?(node.class) &&
                            TypedOperandDoubt.passed_on(reasons_of(node.value, scope), false)

        bind(node, scope, scope, replace: false)
      end

      def target_refs(node)
        kind = TARGETS[node.class]
        return [[kind, node.name]] if kind

        refs = []
        node.rigor_each_child { |child| refs.concat(target_refs(child)) }
        refs
      end
    end
  end
end
