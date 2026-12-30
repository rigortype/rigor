# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "../source/node_children"

module Rigor
  module Inference
    # Marks a value whose *nil-freeness* rests on a deliberate choice rather than on the value's class: Rigor's
    # choice to ignore core RBS's `%a{implicitly-returns-nil}` annotation ({IMPLICITLY_RETURNS_NIL}), or a plugin's
    # to omit a `nil` its answer can hold ({PLUGIN_NIL_FREE}, #3322). See
    # docs/internal-spec/inference-engine.md § "That deferred-to answer is nil-free for a lookup that can
    # miss": `Hash#[]` reads as `V` and `Array#first` as `E` because pessimising them to `V?` costs 25
    # measured false positives on Rigor's own `lib`. The consequence the spec draws is that such a value is
    # **optimistic, not proof** — `MAP[key]` reading as `"x" | "y"` asserts nothing about whether the key was
    # present.
    #
    # A side channel in the ADR-75 / ADR-82 sense: it never participates in subtyping, consistency,
    # normalization or erasure, and no diagnostic fires from it. It differs from {DynamicOrigin} in what it
    # attaches to — the value here is *not* `Dynamic`; it is an ordinary `Union` / `Constant` / `Nominal`
    # that happens to have been produced optimistically.
    #
    # Issue #286: a reader that concludes something from a value's truthiness (the `if` / `unless` branch elision,
    # `flow.always-truthy-condition`, `StatementEvaluator#dead_operand_side`, …) is bound by the spec passage above,
    # and this channel is what lets its judgment tell proof from optimism. Each reads it through {CertaintyGate}.
    #
    # Issue #313: the mark is attached to a *value* — the call node that produced it, or the local / ivar it
    # was bound to — but every one of those consumers reads a *predicate expression*, and a predicate is
    # rarely the bare carrier. `x.nil?` collapses the carrier's nil-freeness into a `Constant[false]` of its
    # own, `!x.nil?` inverts it, and `x.nil? || y.nil?` composes two of them; each step produced an unmarked
    # `Constant` that the gates then read as proof. {.resolve} therefore derives the mark through exactly
    # those shapes, so the exclusion survives composition instead of stopping at the read.
    module OptimisticOrigin # rubocop:disable Metrics/ModuleLength
      # The core-RBS annotation `RbsDispatch` reads the return type past.
      ANNOTATION = "implicitly-returns-nil"

      # The cause an `%a{implicitly-returns-nil}` read carries. Kept as a symbol (rather than a bare `true`) so the
      # optimistic families stay distinguishable without changing the table's shape ({PLUGIN_NIL_FREE} is the
      # second).
      IMPLICITLY_RETURNS_NIL = :implicitly_returns_nil

      # Issue #3322 — a plugin's `dynamic_return` answered through `Plugin::Base#optimistic_nil_free`: the type
      # omits a `nil` the value can hold, on the plugin's judgment that contributing it costs more false
      # positives than it finds (rigor-activerecord's nullable column readers).
      PLUGIN_NIL_FREE = :plugin_nil_free

      # Issue #3773 S2 — a value computed from a marked one by a form no precise rule restates (a conditional's arm,
      # a container slot, a call's argument). It stops the certainty consumers as the other two do, but it is not a
      # lookup's own answer, so `rigor sig-gen` adds no `nil` for it (`DefReturnTyper#lookup_mark?`).
      DERIVED = :derived

      # A copy through control flow: an `if` / `unless` / ternary arm, an `else`, a sequence's last statement, a
      # `begin` body. The value may be the carrier itself, so a typing reader declines on it as on the carrier
      # ({.typing_cause}), but `rigor sig-gen` adds no `nil` for it, as for {DERIVED}.
      COPIED = :copied

      # Issue #4315 — a doubt only a reader that reports may see, as that `Range#size` may be `nil`. A mark read
      # ({.read}) answers nothing for it unless the reader reports, so nothing that types the program sees it: every
      # other rule in this file, and every typing reader, computes what it would without the mark.
      REPORT_ONLY = :report_only

      # The order {.stronger_cause} keeps a cause in: a lookup's over a plugin's over a derived one.
      CAUSE_RANK = { IMPLICITLY_RETURNS_NIL => 3, PLUGIN_NIL_FREE => 2, COPIED => 1, DERIVED => 0 }.freeze

      # The argument-free unary predicates whose folded result is a statement about the receiver's
      # *nil-freeness* and nothing else, which is what makes the derivation sound rather than a general taint:
      # `nil?` answers the exact question the optimism is a bet on, and `!` (which Prism spells as a `CallNode`
      # named `:!`, covering both `!x` and `not x`) inverts whatever it is applied to. Value predicates —
      # `empty?`, `zero?`, `any?` — are deliberately absent: they fold from the carrier's *value*, and marking
      # them would widen this channel into a taint that silences genuine diagnostics.
      NIL_COLLAPSING_PREDICATES = %i[nil? !].freeze

      # Issue #1094 — the binary comparisons that are the same statement as `nil?` when one operand is the `nil`
      # literal: `x == nil`, `nil != x`, `x.equal?(nil)`, `nil === x`. Every one folds from the other operand's
      # nil-freeness alone, so the derivation is exactly as sound as the unary one. A comparison against any
      # other value folds from the carrier's value and stays out, for the reason the value predicates do.
      NIL_COMPARISONS = %i[== != eql? equal? ===].freeze

      # Issue #3322 — ActiveSupport's presence predicates. Both are value predicates on a hit (`"".present?` is
      # false), but where `NilClass` declares them ({.nil_class_declares?}) a miss answers a fixed boolean —
      # `nil.present?` is false and `nil.blank?` true, as for `false` — so a fold over an optimistic carrier is a
      # bet exactly as `nil?`'s is: `record.completed_at.present?` folds to `true` only because the reader omitted
      # the `nil` the column can hold. The value is the predicate's answer for a falsey carrier
      # ({.miss_answer_of_call}).
      PRESENCE_PREDICATES = { present?: false, blank?: true }.freeze

      # {.miss_answer}'s answer for an expression whose value on a miss cannot be told.
      UNKNOWN_MISS = Object.new.freeze

      # Issue #1302 — a local / ivar mark that also records what the bound value answers on a miss, so
      # {.miss_answer} reads a predicate through the binding as it reads the inline form. `Scope` stores it in
      # the mark table in place of the bare cause, so the answer is kept and dropped with the mark itself; a
      # binding whose miss answer cannot be told stores the bare cause, as before.
      BoundMark = Data.define(:cause, :miss)

      # The marks a binding of today's single cause records, interned so that marking `v = h[k]` allocates
      # nothing beyond the table it always rebuilt.
      INTERNED_BOUND_MARKS = [nil, true, false].to_h do |miss|
        [miss, BoundMark.new(cause: IMPLICITLY_RETURNS_NIL, miss: miss)]
      end.freeze
      private_constant :INTERNED_BOUND_MARKS

      module_function

      # What `Scope` stores for a binding marked with `cause` whose value answers `miss` on a miss.
      def bound_mark(cause, miss)
        return cause if miss.equal?(UNKNOWN_MISS) || cause == REPORT_ONLY

        (cause == IMPLICITLY_RETURNS_NIL && INTERNED_BOUND_MARKS[miss]) || BoundMark.new(cause: cause, miss: miss)
      end

      # The cause and the recorded miss answer of an entry {.bound_mark} made (or nil for no entry).
      def bound_cause(mark) = mark.is_a?(BoundMark) ? mark.cause : mark
      def bound_miss(mark) = mark.is_a?(BoundMark) ? mark.miss : UNKNOWN_MISS

      # The entry a control-flow join keeps for a name both arms mark: the answer survives only when the arms
      # agree on it, since otherwise a miss can take either arm's.
      # A report-only mark leaves the other arm's entry as it was, recorded answer and all.
      def join_bound_marks(mine, other)
        return mine if mine == other || other == REPORT_ONLY
        return other if mine == REPORT_ONLY

        stronger_cause(bound_cause(mine), bound_cause(other))
      end

      # The one reading of a recorded mark, a node's or a binding's. A reader that reports passes `report: true` and
      # sees a report-only mark as {DERIVED}; for every other reader, which the default makes anyone who does not
      # ask, it is not there.
      def read(cause, report)
        return cause unless cause == REPORT_ONLY

        report ? DERIVED : nil
      end

      # Whether a report-only mark reaches `node`: the marked call, a local or instance variable that holds it, a
      # plain write or parentheses around one, a nil question about one (`n.nil?`, `!n`, `n == nil`), and either
      # operand of an `&&` / `||`.
      def report_doubt?(node, scope)
        return false if node.nil?
        return true if scope.optimistic_origin(node, report: true)

        case node
        when Prism::LocalVariableReadNode then !scope.optimistic_local(node.name, report: true).nil?
        when Prism::InstanceVariableReadNode then !scope.optimistic_ivar(node.name, report: true).nil?
        when Prism::LocalVariableWriteNode, Prism::InstanceVariableWriteNode then report_doubt?(node.value, scope)
        when Prism::ParenthesesNode then report_doubt?(single_statement(node.body), scope)
        when Prism::AndNode, Prism::OrNode then report_doubt?(node.left, scope) || report_doubt?(node.right, scope)
        when Prism::CallNode then report_doubt?(nil_question_operand(node, scope), scope)
        else false
        end
      end

      # The cause a write stores for its right-hand side when typing finds none: {REPORT_ONLY} or nil.
      def report_mark(node, scope) = report_doubt?(node, scope) ? REPORT_ONLY : nil

      # #3322 — the cause kept where two marks combine (a join, either operand of `&&` / `||`, a write's right-hand
      # side and old binding). A lookup's cause outranks a plugin's: both stop the certainty consumers, but only the
      # lookup's makes `rigor sig-gen` keep the `nil` a miss returns (`DefReturnTyper#lookup_mark?`), so letting the
      # plugin's shadow it would drop that `nil` by arm order alone. A derived cause ranks below both ({CAUSE_RANK}).
      def stronger_cause(left, right)
        return left || right unless left && right

        CAUSE_RANK.fetch(right) > CAUSE_RANK.fetch(left) ? right : left
      end

      # What a form that computes its value from parts answers when a part carries `cause`.
      def derived(cause) = cause && DERIVED

      # What a copy through control flow answers when its part carries `cause`: {COPIED}, unless the part's value
      # was itself computed ({DERIVED}).
      def copied(cause) = cause && (cause == DERIVED ? DERIVED : COPIED)

      # The doubt a reader that types the program declines on: a precise cause or a copied one. On a value computed
      # from a carrier ({DERIVED}) the miss answer is unknown, so declining would itself be a verdict (the other arm
      # typed into the program); such a reader keeps the type's verdict there until miss agreement (#3773 S8). A
      # reader that reports ({.resolve}) declines on every doubt (docs/internal-spec/inference-engine.md § "Typing
      # readers and reporting readers").
      def typing_cause(node, scope)
        cause = resolve(node, scope)
        cause == DERIVED ? nil : cause
      end

      # `rebound` — `scope` with the local `name` rebound to its type across a loop's iterations
      # (`CapturedLocals.bind`) — re-marked with the mark `scope` holds for `name` or `optimistic`, the one an
      # iteration's own rebind made. `scope`'s recorded miss answer is kept unless an iteration's mark joins it:
      # that one comes without its answer, so the pair's cannot be told.
      def carry_local_mark(scope, rebound, name, optimistic)
        miss = optimistic ? UNKNOWN_MISS : scope.optimistic_local_miss(name)
        rebound.with_optimistic_local(name, stronger_cause(scope.optimistic_local(name), optimistic), miss: miss)
      end

      # {.carry_local_mark} for an instance variable.
      def carry_ivar_mark(scope, rebound, name, optimistic)
        miss = optimistic ? UNKNOWN_MISS : scope.optimistic_ivar_miss(name)
        rebound.with_optimistic_ivar(name, stronger_cause(scope.optimistic_ivar(name), optimistic), miss: miss)
      end

      # Issue #3773 S5 — `edges`, the `[truthy, falsey]` scopes a narrowing of `scope` answered, with each mark
      # `scope` holds put back on the edge that lost it. A narrowing is not a write: it rebinds the local or instance
      # variable to the fragment of its type the edge admits, and the value on that edge is the one the binding held,
      # so its doubt stands. The mark stays dropped only where the binding's recorded miss answer fails the same
      # narrowing, which is the proof that a miss does not reach the edge (`return unless v`, `if v.is_a?(String)`).
      #
      # The block answers the edges of the same narrowing over a probe scope, one that binds a name the narrowing took
      # the mark of to its miss answer: the miss fails an edge exactly where the probe reads the name as `bot` there,
      # and a narrowing that says nothing about the probe keeps the mark. Each name is probed alone, the others as
      # the program binds them: one narrowing can read another name's value (`a.is_a?(String) ? b.nil? : !b.nil?`),
      # and a probe that bound every name to its miss at once read `a` as proven where only `a` misses. A predicate
      # that takes the mark of k names so costs k more narrowings of itself. The block MUST NOT come back here: a
      # probe still holds the other names' marks, so a pass run inside it would probe each of them again, and the
      # cost would be factorial in k.
      #
      # A binding that recorded no answer ({UNKNOWN_MISS}) cannot be probed, and its mark is left as the narrowing
      # left it: dropped, as before this rule. Keeping it instead made every guard stop proving such a binding
      # (`v = a[k] || b[k]; return unless v`), which reported on correct programs; it waits for miss agreement
      # (#3773 S8).
      #
      # The probe is a second typing of the predicate over a value the program may never hold, so it runs on private
      # side tables and with `rigor trace` and the effect collection suspended, as the `key?`-guarded re-walk does.
      def keep_narrowed_marks(scope, edges)
        return edges if edges.nil? || edges.all? { |edge| marks_kept?(scope, edge) }

        lost = %i[local ivar].flat_map { |kind| probeable_marks(kind, scope, edges) }
        lost.reduce(edges) do |kept, (kind, name, mark)|
          probed = unobserved { yield(miss_probe(kind, scope, name, mark), kind, name) }
          kept.each_with_index.map do |edge, index|
            next edge if bound_marks(kind, edge).key?(name) || (probed && miss_fails?(kind, probed[index], name))

            remark(kind, edge, name, mark)
          end
        end
      end

      # Whether `edge` holds both mark tables of `scope` untouched, so no narrowing dropped a mark on it.
      def marks_kept?(scope, edge)
        edge.optimistic_locals.equal?(scope.optimistic_locals) && edge.optimistic_ivars.equal?(scope.optimistic_ivars)
      end

      # The `[kind, name, mark]` of each mark of `scope` an edge lost and whose miss answer is recorded.
      def probeable_marks(kind, scope, edges)
        bound_marks(kind, scope).filter_map do |name, mark|
          next if bound_miss(mark).equal?(UNKNOWN_MISS) || edges.all? { |edge| bound_marks(kind, edge).key?(name) }

          [kind, name, mark]
        end
      end

      # Runs the block with nothing it types recorded by `rigor trace` or into the file's effect collection.
      def unobserved(&) = FlowTracer.suspended { Effects::Collector.suspended(&) }

      def bound_marks(kind, scope) = kind == :local ? scope.optimistic_locals : scope.optimistic_ivars

      # `scope` with `name` bound to its miss answer, on private side tables.
      def miss_probe(kind, scope, name, mark)
        isolated = scope.with_isolated_side_tables
        type = Type::Combinator.constant_of(bound_miss(mark))
        kind == :local ? isolated.with_local(name, type) : isolated.with_ivar(name, type)
      end

      # Whether the probe's `edge` reads `name` as `bot`: the miss answer fails the narrowing there.
      def miss_fails?(kind, edge, name) = (kind == :local ? edge.local(name) : edge.ivar(name)).is_a?(Type::Bot)

      def remark(kind, edge, name, mark)
        cause = bound_cause(mark)
        miss = bound_miss(mark)
        if kind == :local
          edge.with_optimistic_local(name, cause, miss: miss)
        else
          edge.with_optimistic_ivar(name, cause, miss: miss)
        end
      end

      # The effective optimistic-nil-free cause of an expression under `scope`, or nil when its nil-freeness is
      # a property of the value rather than a bet. The single owner of the judgment: `ExpressionTyper`,
      # `StatementEvaluator` and `AlwaysTruthyConditionCollector` all route here, so the three consumers the
      # spec binds cannot drift apart.
      #
      # Resolution order — the mark recorded on the node itself, then the binding a bare local / ivar read resolves
      # through, then a write in value position and a safe-navigation call and the predicate-fold derivation issue
      # #313 added.
      def resolve(node, scope)
        return nil if node.nil? || scope.nil?

        recorded = scope.optimistic_origin(node)
        return recorded if recorded

        resolve_node(node, scope)
      end

      # The shape dispatch {.resolve} applies once the node-level mark is ruled out. Total: a node no arm names
      # takes the last one, which answers {DERIVED} when anything evaluated inside the node carries a doubt.
      def resolve_node(node, scope)
        case node
        when Prism::LocalVariableReadNode then scope.optimistic_local(node.name)
        when Prism::InstanceVariableReadNode then scope.optimistic_ivar(node.name)
        when Prism::LocalVariableWriteNode, Prism::InstanceVariableWriteNode,
             Prism::GlobalVariableWriteNode, Prism::ClassVariableWriteNode,
             Prism::MultiWriteNode, Prism::LocalVariableOrWriteNode,
             Prism::InstanceVariableOrWriteNode, Prism::ClassVariableOrWriteNode,
             Prism::GlobalVariableOrWriteNode, Prism::LocalVariableAndWriteNode,
             Prism::InstanceVariableAndWriteNode, Prism::ClassVariableAndWriteNode,
             Prism::GlobalVariableAndWriteNode
          resolve_write_form(node, scope)
        when Prism::AndNode, Prism::OrNode then stronger_cause(resolve(node.left, scope), resolve(node.right, scope))
        when Prism::CallNode then resolve_call(node, scope)
        when Prism::ParenthesesNode then resolve_through_parentheses(node, scope)
        when Prism::StatementsNode, Prism::IfNode, Prism::UnlessNode, Prism::ElseNode, Prism::BeginNode
          resolve_copy(node, scope)
        when Prism::CaseNode then resolve_case(node, scope)
        when Prism::DefNode, Prism::LambdaNode then nil
        when Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode then resolve_class_body(node)
        else derived(resolve_children(node, scope))
        end
      end

      # A call: the precise rules first (an attribute write, `&.`, a nil-collapsing predicate), then the default arm
      # over its receiver (launder row L1), each argument and its block (docs/internal-spec/inference-engine.md
      # § "The launder table"). Each part is resolved once: a nil-collapsing predicate's answer is its operand's
      # whole doubt (it takes no argument and no block), and a `&.` receiver that holds none has none for row L1
      # to drop either, since {.resolve} answers whenever {.operand} does.
      #
      # `recv.nil?` / `!recv` / `recv == nil` is a statement about `recv`, so it is exactly as optimistic as `recv`.
      # `recv&.m` is `nil` exactly when `recv` is (or when `m` answers `nil`), so it is as optimistic as `recv`.
      # Only the call carrying the `&.` is so: Ruby skips that one call and no more, so `recv&.m.n` sends `n` to the
      # `nil` and raises (or answers `NilClass#n`), which is row L1's question, not this one's.
      def resolve_call(node, scope)
        precise = resolve_attribute_write(node, scope)
        return precise if precise

        predicate = nil_question_operand(node, scope)
        return resolve(predicate, scope) if predicate

        if node.safe_navigation?
          cause = resolve(node.receiver, scope)
          return cause if cause
        else
          cause = receiver_doubt(node, scope)
        end
        node.arguments&.arguments&.each { |argument| cause ||= operand(argument, scope) }
        cause ||= resolve(node.block, scope) if node.block
        derived(cause)
      end

      # Launder row L1: a plain call on a receiver whose miss is `nil` raises `NoMethodError` unless `nil` answers
      # the method, so the call's value exists on a hit only and its own type is the proof. A receiver whose
      # recorded miss is not `nil` (`h[k].to_s`, a mark that recorded no answer) passes the doubt on.
      def receiver_doubt(node, scope)
        receiver = node.receiver
        cause = operand(receiver, scope)
        return nil if cause.nil?
        return nil if miss_answer(receiver, scope).nil? && !nil_answers?(node.name, scope, node)

        cause
      end

      # The copies through control flow: a sequence's last statement, an `if` / `unless` / ternary arm, an `else`, a
      # `begin` body. Each answers {COPIED} for its kept part's precise or copied cause, {DERIVED} for a derived one.
      def resolve_copy(node, scope)
        case node
        when Prism::StatementsNode then copied(resolve_sequence(node, scope))
        when Prism::ElseNode then node.statements && resolve(node.statements, scope)
        when Prism::BeginNode then resolve_begin(node, scope)
        else copied(resolve_conditional(node, scope))
        end
      end

      # Launder row L2: an `if` / `unless` (a ternary included) is its arms' value, so the predicate's doubt is
      # dropped and an arm's is kept. A predicate that binds a name an arm reads is followed first (the binder guard,
      # {.bindings_after}). Each arm is read under the edge it runs on ({Narrowing.predicate_scopes}): the truthy
      # edge drops the mark of a carrier the predicate proves non-nil, so `v ? v : d` copies no doubt, while the
      # falsey edge keeps it.
      def resolve_conditional(node, scope)
        pending = bindings_after(node.predicate, scope, nil)
        return DERIVED if pending == false

        edges = Narrowing.predicate_scopes(node.predicate, with_pending(scope, pending))
        arms = node.is_a?(Prism::IfNode) ? [node.statements, node.subsequent] : [node.else_clause, node.statements]
        arms.each_with_index.reduce(nil) do |cause, (arm, index)|
          next cause if arm.nil? || edge_reread?(arm, node.predicate, index.zero?)

          stronger_cause(cause, operand(arm, edges[index]))
        end
      end

      # Launder row L2 for a `case` / `when`: its value is one of the arms', so the subject's doubt is dropped where the
      # arm a miss takes is in the type. {CertaintyGate} keeps it there for a subject that may be the carrier itself;
      # over a subject computed from one it keeps the type's verdict, which may have dropped that arm, so such a doubt
      # is passed on. So is one over a `case` with a test Rigor cannot decide for a miss, which types no arm for it
      # ({ExpressionTyper::MissedClause.arm}), and any doubt with no `else`: a total `case` may have dropped the `nil`
      # of matching no clause ({Narrowing.exhausted_when_case?}). Without a subject every arm is typed, so each test's
      # doubt is dropped. A subject or a test that binds is followed first (the binder guard), a test over a subject
      # keeps its doubt, and an arm's is {DERIVED}: an arm is not read under the edge its clause runs on.
      def resolve_case(node, scope)
        subject = node.predicate
        doubt = subject && operand(subject, scope)
        return DERIVED if doubt && (doubt == DERIVED || !missed_arm_typed?(node, scope))

        tests = node.conditions.flat_map(&:conditions)
        pending = bindings_after_all([subject, *tests].compact, scope)
        return DERIVED if pending == false

        inner = with_pending(scope, pending)
        parts = [*(tests if subject), *node.conditions.map(&:statements), node.else_clause].compact
        DERIVED if parts.any? { |part| operand(part, inner) }
      end

      def missed_arm_typed?(node, scope)
        !node.else_clause.nil? && !ExpressionTyper::MissedClause.arm(node, scope).nil?
      end

      # {.bindings_after} over `parts` run in order, each read under what the ones before it bound.
      def bindings_after_all(parts, scope)
        parts.reduce(nil) do |pending, part|
          break false if pending == false

          bindings_after(part, with_pending(scope, pending), pending)
        end
      end

      # Whether `arm` re-reads a call the predicate proves truthy on the edge `arm` runs on (`m[k] ? m[k] : d`,
      # `!m[k] ? d : m[k]`, `m[k] && c ? m[k] : d`). A local or instance variable is the edge scope's to drop; a
      # call's mark is recorded on its node, so the same reading is matched by its source. A call whose second answer
      # differs from its first (`xs.shift ? xs.shift : d`) keeps the type's verdict there, as it did before slice S2.
      def edge_reread?(arm, predicate, truthy)
        arm = single_statement(arm.is_a?(Prism::ElseNode) ? arm.statements : arm)
        arm = single_statement(arm.body) while arm.is_a?(Prism::ParenthesesNode)
        return false unless arm.is_a?(Prism::CallNode)

        proven_truthy(predicate, truthy).any? { it.slice == arm.slice }
      end

      # The calls `predicate` proves truthy on its truthy (`truthy`) or falsey edge: both operands of an `&&` on its
      # truthy edge and of an `||` on its falsey one, a `!`'s operand on the other edge, a call on its truthy edge.
      def proven_truthy(predicate, truthy)
        case predicate
        when Prism::ParenthesesNode then proven_truthy(single_statement(predicate.body), truthy)
        when Prism::AndNode, Prism::OrNode
          return [] unless truthy == predicate.is_a?(Prism::AndNode)

          proven_truthy(predicate.left, truthy) + proven_truthy(predicate.right, truthy)
        when Prism::CallNode
          return proven_truthy(predicate.receiver, !truthy) if predicate.name == :! && predicate.receiver

          truthy ? [predicate] : []
        else []
        end
      end

      def single_statement(node) = node.is_a?(Prism::StatementsNode) && node.body.size == 1 ? node.body.first : node

      # A `begin` body with no `rescue`, `else` or `ensure` clause is a copy of its statements' value. A clause's
      # value can follow a binding the body made before it raised, which the binder guard does not follow across a
      # raise, so such a `begin` derives from all its parts (the default arm).
      def resolve_begin(node, scope)
        return derived(resolve_children(node, scope)) if node.rescue_clause || node.else_clause || node.ensure_clause

        node.statements && resolve(node.statements, scope)
      end

      # Launder row L3: a statement sequence is its last statement's value, so an earlier statement's doubt is
      # dropped past the binder guard, as in L2.
      def resolve_sequence(node, scope)
        pending = nil
        statements = node.body
        statements.each_with_index do |statement, index|
          current = with_pending(scope, pending)
          return operand(statement, current) if index == statements.size - 1

          pending = bindings_after(statement, current, pending)
          return DERIVED if pending == false
        end
        nil
      end

      # What `node` binds for the code after it, as far as the resolver follows a binding without the engine:
      # `pending` with the name of a plain local or instance-variable write set to the `[cause, miss]` of its value
      # (nil for a value with no doubt). False when `node` holds a doubt and binds in a way the resolver does not
      # follow, so the caller fails closed.
      def bindings_after(node, scope, pending)
        write = plain_write(node)
        return binds?(node) && any_doubt?(node, scope) ? false : pending if write.nil?
        return false if binds?(write.value) && any_doubt?(write.value, scope)

        cause = resolve(write.value, scope)
        return pending if cause.nil? && pending.nil?

        key = [write.is_a?(Prism::LocalVariableWriteNode) ? :local : :ivar, write.name]
        (pending || {}).merge(key => cause && [cause, miss_answer(write.value, scope)])
      end

      # `scope` with every pending mark it does not already hold. A scope that postdates the bindings holds them
      # already (the write sites); one that predates them (the collectors) gets them here.
      def with_pending(scope, pending)
        return scope if pending.nil?

        pending.each do |(kind, name), mark|
          next if mark.nil?

          cause, miss = mark
          if kind == :local
            scope = scope.with_optimistic_local(name, cause, miss: miss) unless scope.optimistic_local(name)
          else
            scope = scope.with_optimistic_ivar(name, cause, miss: miss) unless scope.optimistic_ivar(name)
          end
        end
        scope
      end

      # The plain local or instance-variable write `node` is, through single-statement parentheses, or nil.
      def plain_write(node)
        while node.is_a?(Prism::ParenthesesNode) && node.body.is_a?(Prism::StatementsNode) && node.body.body.size == 1
          node = node.body.body.first
        end
        node if node.is_a?(Prism::LocalVariableWriteNode) || node.is_a?(Prism::InstanceVariableWriteNode)
      end

      LOCAL_BINDERS = [
        Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
        Prism::LocalVariableAndWriteNode, Prism::LocalVariableTargetNode
      ].freeze
      IVAR_BINDERS = [
        Prism::InstanceVariableWriteNode, Prism::InstanceVariableOperatorWriteNode,
        Prism::InstanceVariableOrWriteNode, Prism::InstanceVariableAndWriteNode, Prism::InstanceVariableTargetNode
      ].freeze
      NEW_SCOPES = [Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode].freeze
      private_constant :LOCAL_BINDERS, :IVAR_BINDERS, :NEW_SCOPES

      # Whether evaluating `node` can rebind a local or an instance variable that code after it reads. `nesting`
      # counts the blocks and lambdas between `node`'s own scope and the write: a local write binds outside the
      # node only when its Prism `depth` reaches that scope.
      def binds?(node, nesting = 0)
        return true if IVAR_BINDERS.any? { |klass| node.is_a?(klass) }
        return true if LOCAL_BINDERS.any? { |klass| node.is_a?(klass) } && node.depth >= nesting
        return false if NEW_SCOPES.any? { |klass| node.is_a?(klass) }

        nesting += 1 if node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode)
        found = false
        node.rigor_each_child { |child| found ||= binds?(child, nesting) }
        found
      end

      # Whether any node inside `node` carries a mark, with no launder row applied.
      def any_doubt?(node, scope)
        return true if scope.optimistic_origin(node)
        return true if node.is_a?(Prism::LocalVariableReadNode) && scope.optimistic_local(node.name)
        return true if node.is_a?(Prism::InstanceVariableReadNode) && scope.optimistic_ivar(node.name)

        found = false
        node.rigor_each_child { |child| found ||= any_doubt?(child, scope) }
        found
      end

      # Arm K. A `class` / `module` / `class << self` body is typed under a fresh scope with its own mark table, so
      # no doubt inside it can be read from the scope the resolver is given. Its value is its last statement's: a
      # `def` (a Symbol), `self` and an empty body (`nil`) are proof by form; anything else fails closed.
      def resolve_class_body(node)
        body = node.body
        last = body.is_a?(Prism::StatementsNode) ? body.body.last : body
        last.nil? || last.is_a?(Prism::DefNode) || last.is_a?(Prism::SelfNode) ? nil : DERIVED
      end

      # The default arm: the value of a form no other arm names is computed from its children, so it is doubtful
      # when any child is. Totality is over the marks the typer records: a part it never types records none.
      def resolve_children(node, scope)
        cause = nil
        node.rigor_each_child { |child| cause ||= operand(child, scope) }
        cause
      end

      # Rule O1: the doubt an arm above reads for one of its inputs. An index or attribute `||=` records its implicit
      # read's mark on itself, but a miss of that read is falsey and yields the right-hand side, so the write's value
      # is as doubtful as its receiver, arguments and right-hand side and no more (the rule {.resolve_or_write}
      # follows for a local). An operator write holds the same where `nil` does not answer the operator, since
      # `nil + 1` raises (row L1 on the implicit read). The node's own answer, read as a whole predicate through
      # {.resolve}, is unchanged.
      def operand(node, scope)
        inner = node
        while inner.is_a?(Prism::ParenthesesNode) && inner.body.is_a?(Prism::StatementsNode) &&
              inner.body.body.size == 1
          inner = inner.body.body.first
        end
        case inner
        when Prism::IndexOrWriteNode, Prism::CallOrWriteNode then nil
        when Prism::IndexOperatorWriteNode, Prism::CallOperatorWriteNode
          return resolve(node, scope) if nil_answers?(inner.binary_operator, scope, inner)
        else return resolve(node, scope)
        end

        cause = nil
        inner.rigor_each_child { |child| cause ||= operand(child, scope) }
        derived(cause)
      end

      # Whether `nil` answers `name` called with an explicit receiver at `node`, so a miss does not raise: a method
      # `NilClass` declares that is not private (a private `Kernel` function such as `select` raises on an explicit
      # receiver), a source definer on `NilClass` or one of its ancestors, a `method_missing` on one, a refinement in
      # effect that may give `nil` the method, or no RBS environment. Each unknown answers yes, which keeps the doubt.
      def nil_answers?(name, scope, node)
        definition = Rigor::Reflection.instance_definition("NilClass", scope: scope)
        return true if definition.nil?

        declared = definition.methods[name]
        return true if declared && declared.accessibility != :private

        source_nil_definer?(name, scope) || source_nil_definer?(:method_missing, scope) ||
          nil_refined?(name, scope, node)
      end

      # ADR-121 WD7, the question `call.possible-nil-receiver` asks through
      # `ReceiverPredicates.refined_method_in_effect?`, read off the scope's in-effect list (the resolver has no
      # lexical sites): a refinement of `NilClass` or an ancestor that defines `name`, an unknown activation, or a
      # module whose refinements Rigor cannot read, in effect at `node`.
      def nil_refined?(name, scope, node)
        list = scope.in_effect_refinements(node)
        return false if list.empty?
        return true if list.include?(InEffectRefinements::UNKNOWN) || InEffectRefinements.opaque_in?(scope, list)

        modules = InEffectRefinements.refining_modules(scope, "NilClass", name, :instance)
        !modules.nil? && modules.intersect?(list)
      end

      NIL_ANCESTORS = %w[NilClass Object Kernel BasicObject].freeze
      private_constant :NIL_ANCESTORS

      # A source `def` (`def nil.x` included, which the indexer files on `NilClass`), a discovered method, a
      # `pre_eval:` patch or an `Object` mixin that may give `nil` the method. A mixin whose surface Rigor cannot read
      # may (the `opaque` answer `call.undefined-method` skips counts here); a private or `module_function` one does
      # not, on an explicit receiver. Each reader files its own dependency edge (ADR-46). `NilClass`'s chain alone
      # misses `Kernel` and `BasicObject`, hence the four owners.
      def source_nil_definer?(name, scope)
        # Loaded on first use: `rigor check` has it already, but `rigor sig-gen` and `rigor coverage` load no check
        # rule, and requiring it when this leaf file loads would make the file depend on the analysis layer.
        unless defined?(Analysis::CheckRules::ReceiverPredicates)
          require_relative "../analysis/check_rules/receiver_predicates"
        end
        NIL_ANCESTORS.any? do |owner|
          scope.discovered_method_through_ancestors?(owner, name, :instance) ||
            !scope.user_def_through_ancestors(owner, name).first.nil?
        end ||
          Rigor::Analysis::CheckRules::ReceiverPredicates.project_patched_through_ancestors?(
            scope, "NilClass", name, :instance
          ) ||
          !ObjectMixins.answer(scope, name, skip: NIL_MIXIN_SKIP).nil?
      end

      NIL_MIXIN_SKIP = %i[private_rbs singleton_function].freeze
      private_constant :NIL_MIXIN_SKIP

      # The write forms in value position: the plain and multiple writes whose value is the
      # right-hand side, and the `||=` / `&&=` spellings whose old binding participates.
      def resolve_write_form(node, scope)
        case node
        when Prism::LocalVariableOrWriteNode, Prism::InstanceVariableOrWriteNode,
             Prism::ClassVariableOrWriteNode, Prism::GlobalVariableOrWriteNode
          resolve_or_write(node, scope)
        when Prism::LocalVariableAndWriteNode, Prism::InstanceVariableAndWriteNode,
             Prism::ClassVariableAndWriteNode, Prism::GlobalVariableAndWriteNode
          resolve_and_write(node, scope)
        else
          resolve_write(node, scope)
        end
      end

      # Issue #2617 — a write in value position (`if (v = h[k])`) yields its right-hand side, so the write's own
      # optimism is the RHS's. The binding lookup alone could not see it from the scope a certainty consumer
      # reads: the `if`'s entry scope predates the predicate's evaluation, so `if (v = h[k])` found no mark for
      # `v` there and `flow.always-truthy-condition` fired on the optimistic read. Resolving `node.value` reaches
      # the mark recorded on the read itself, which lives in the side table every scope shares; the binding lookup
      # stays as the fallback for the post-write scope `branch_certainty` passes.
      def resolve_write(node, scope)
        stronger_cause(resolve(node.value, scope), optimistic_write_binding(node, scope))
      end

      # Only locals and ivars carry a binding mark; a global or class-variable write, and a
      # multiple assignment's slots (marked through {.destructuring_marks} instead), have no
      # `optimistic_*` table entry to fall back to, so they answer nil here.
      def optimistic_write_binding(node, scope)
        case node
        when Prism::LocalVariableWriteNode then scope.optimistic_local(node.name)
        when Prism::InstanceVariableWriteNode then scope.optimistic_ivar(node.name)
        end
      end

      # Issue #3054 — `v ||= rhs` yields the OLD binding whenever it is truthy, so the write's
      # value is the right-hand side's only on the paths where the old value is falsey. When the
      # old binding is provably always truthy — its type has no falsey inhabitant and it carries
      # no optimistic mark — the right-hand side is never reached and the expression's verdict is
      # the old value's own proof, so resolving through `node.value` would silence a correct
      # always-truthy verdict (`v = "x"; if (v ||= h[k])` still folds to `"x"`). Otherwise the
      # verdict, when one folds, rests on the right-hand side's bet.
      def resolve_or_write(node, scope)
        binding_type, binding_mark = or_write_binding(node, scope)
        if always_truthy_type?(binding_type)
          return nil if binding_mark.nil?
          # A computed old binding: the right-hand side runs only on its unknown miss, so its doubt is derived too.
          return DERIVED if binding_mark == DERIVED
        end

        resolve(node.value, scope)
      end

      # Issue #3054 — `v &&= rhs` yields the right-hand side whenever the old binding is truthy;
      # the old value itself wins only on its falsey edge, a result no always-truthy verdict can
      # rest on. So the right-hand side's mark covers every constant verdict the expression folds
      # to, joined by the old binding's own mark for the case where the miss — not the rvalue — is
      # what makes the condition live (`v = h[k]; if (v &&= "lit")`).
      def resolve_and_write(node, scope)
        stronger_cause(resolve(node.value, scope), and_write_binding_mark(node, scope))
      end

      # The `[type, mark]` pair an `||=` reads its old value through: the scope binding and the
      # optimistic mark it carries. Class- and global-variable or-writes have no mark table — the
      # mark channel covers locals and ivars only — so their mark is always nil.
      def or_write_binding(node, scope)
        case node
        when Prism::LocalVariableOrWriteNode
          [scope.local(node.name), scope.optimistic_local(node.name)]
        when Prism::InstanceVariableOrWriteNode
          [scope.ivar(node.name), scope.optimistic_ivar(node.name)]
        when Prism::ClassVariableOrWriteNode
          [scope.cvar(node.name), nil]
        when Prism::GlobalVariableOrWriteNode
          [scope.global(node.name), nil]
        end
      end

      # The old binding's optimistic mark for an `&&=` — the same two tables {.or_write_binding}
      # reads, with no type: `&&=` needs the mark alone.
      def and_write_binding_mark(node, scope)
        case node
        when Prism::LocalVariableAndWriteNode then scope.optimistic_local(node.name)
        when Prism::InstanceVariableAndWriteNode then scope.optimistic_ivar(node.name)
        end
      end

      # Issue #3054 — `recv.x = rhs` and `recv[i] = rhs` yield the assigned value, which Prism
      # spells as the call's last argument (`x=` takes it alone, `[]=` trails the indices). The
      # compound spellings never reach here: `+=` / `[]=` operators and `||=` / `&&=` on an
      # attribute or index are `CallOperatorWriteNode` / `IndexOperatorWriteNode` /
      # `CallOrWriteNode` / `CallAndWriteNode` / `IndexOrWriteNode` / `IndexAndWriteNode`, not
      # `CallNode`, and their value is the old slot's, not the right-hand side's.
      def resolve_attribute_write(node, scope)
        resolve(node.arguments&.arguments&.last, scope) if node.attribute_write?
      end

      # Whether `type` proves every inhabitant truthy — the empty falsey fragment of
      # `Narrowing.narrow_falsey`, mirrored carrier for carrier so this leaf module need not
      # require `Narrowing` (which already requires this file). A `nil` binding (unbound) and every
      # carrier the falsey fragment cannot empty (`Top`, `Dynamic`) answer false: only a proof counts.
      def always_truthy_type?(type)
        case type
        when Type::Constant then !(type.value.nil? || type.value == false)
        when Type::Nominal then !%w[NilClass FalseClass].include?(type.class_name)
        when Type::Union then type.members.all? { |member| always_truthy_type?(member) }
        when Type::Singleton, Type::Tuple, Type::HashShape, Type::FloatRange, Type::DataClass, Type::StructClass
          true
        when Type::IntegerRange then !size_bound?(type)
        when Type::Intersection then truthy_intersection?(type.members)
        when Type::Difference, Type::Refined then always_truthy_type?(type.base)
        else type.is_a?(Type::Bot)
        end
      end

      # `non-negative-int` is the type of every size call, and `Range#size` answers `nil` for a range that does not
      # count (#4315). {REPORT_ONLY} marks that read, but not every way its value travels, so the range proves nothing.
      # `min` is the Symbol `NEG_INFINITY` for a range open below, so the bound is compared with `eql?`, not with an
      # Integer method that would raise on the Symbol.
      def size_bound?(range) = range.min.eql?(0) && range.max == Type::IntegerRange::POS_INFINITY

      # An intersection is never falsey when a member proves it and no member is unknown. A member declared
      # `Object`, `Kernel` or `BasicObject` proves nothing: `nil` is one (#4262).
      def truthy_intersection?(members)
        return false if members.any?(Type::Dynamic)

        members.any? { |member| truthy_witness?(member) }
      end

      def truthy_witness?(type)
        case type
        when Type::Nominal then !NILABLE_CLASS_NAMES.include?(type.class_name)
        when Type::Union then type.members.all? { |member| truthy_witness?(member) }
        when Type::Difference, Type::Refined then truthy_witness?(type.base)
        else always_truthy_type?(type)
        end
      end

      NILABLE_CLASS_NAMES = (NIL_ANCESTORS + %w[FalseClass]).freeze
      private_constant :NILABLE_CLASS_NAMES

      # The operand a nil-collapsing predicate restates the nil-ness of, or nil when `node` is not one. A block
      # or any argument means `nil?` / `!` is not the unary predicate it looks like (`x.!(y)` is a user-defined
      # operator). A comparison needs exactly one positional argument and exactly one `nil` literal side, and
      # answers the other side (`nil == nil` states nothing about a carrier).
      def nil_question_operand(node, scope)
        return nil unless node.block.nil?

        arguments = node.arguments&.arguments || []
        if NIL_COLLAPSING_PREDICATES.include?(node.name) ||
           (PRESENCE_PREDICATES.key?(node.name) && nil_class_declares?(node.name, scope))
          node.receiver if arguments.empty?
        elsif NIL_COMPARISONS.include?(node.name) && arguments.size == 1
          nil_comparison_operand(node.receiver, arguments.first)
        end
      end

      def nil_comparison_operand(receiver, argument)
        if argument.is_a?(Prism::NilNode) && !receiver.nil? && !receiver.is_a?(Prism::NilNode)
          receiver
        elsif receiver.is_a?(Prism::NilNode) && !argument.is_a?(Prism::NilNode)
          argument
        end
      end

      # What a marked expression answers when the carrier its mark rests on misses, or {UNKNOWN_MISS}. The
      # carrier itself — the read the mark is recorded on, or a `recv&.m` over a marked receiver — answers `nil`,
      # and each nil-collapsing predicate over it answers what it answers for that value: `!` its negation,
      # `nil?` / `== nil` whether it is `nil`, `!= nil` the reverse. A local / ivar read answers what its binding
      # recorded beside the mark ({BoundMark}, issue #1302): `nil` for `x = h[k]` and for `x = recv&.m?`. An
      # `&&` / `||`, a binding that recorded nothing, and anything else is unknown. `ExpressionTyper` widens a
      # predicate's folded boolean only when the miss answers the other boolean (or cannot be told), so
      # `!recv&.empty?` — `!false` on a hit, `!nil` on a miss — stays `true`, and so does `x = recv&.empty?; !x`.
      def miss_answer(node, scope)
        return nil if scope.optimistic_origin(node)

        case node
        when Prism::LocalVariableReadNode then scope.optimistic_local_miss(node.name)
        when Prism::InstanceVariableReadNode then scope.optimistic_ivar_miss(node.name)
        when Prism::CallNode then miss_answer_of_call(node, scope)
        when Prism::ParenthesesNode
          body = node.body
          body.is_a?(Prism::StatementsNode) && body.body.size == 1 ? miss_answer(body.body.first, scope) : UNKNOWN_MISS
        else UNKNOWN_MISS
        end
      end

      def miss_answer_of_call(node, scope)
        if node.safe_navigation? && resolve(node.receiver, scope)
          return miss_answer(node.receiver, scope).nil? ? nil : UNKNOWN_MISS
        end

        operand = nil_question_operand(node, scope)
        inner = operand ? miss_answer(operand, scope) : UNKNOWN_MISS
        return UNKNOWN_MISS if inner.equal?(UNKNOWN_MISS)

        case node.name
        when :! then !inner
        when :!= then !inner.nil?
        when :present?, :blank? then presence_answer(node.name, inner)
        else inner.nil?
        end
      end

      # #3322 — a presence predicate restates a miss only where `nil` answers it (ActiveSupport's `NilClass#present?`,
      # which rigor-activesupport-core-ext and gem_rbs_collection declare). Without that declaration a miss raises
      # `NoMethodError` instead — the element-read rule above — so the fold over a hit stands as proof.
      def nil_class_declares?(name, scope)
        definition = Rigor::Reflection.instance_definition("NilClass", scope: scope)
        !definition.nil? && !definition.methods[name].nil?
      end

      # What `present?` / `blank?` answers for a carrier whose value is `inner`: the falsey answer for `nil` /
      # `false`, its negation for `true` (the only other miss answers a derivation produces).
      def presence_answer(name, inner)
        falsey = PRESENCE_PREDICATES.fetch(name)
        inner ? !falsey : falsey
      end

      # `(x.nil?)` — a single-statement parenthesised body is its own value, and authors do parenthesise a
      # composed guard. A multi-statement body's value is its last statement, but the earlier statements can
      # rebind, so only the single-statement form is derived.
      def resolve_through_parentheses(node, scope)
        body = node.body
        return resolve(body, scope) unless body.is_a?(Prism::StatementsNode) && body.body.size == 1

        resolve(body.body.first, scope)
      end

      # The mark a multiple assignment's right-hand side hands to the slots it fills, in the shape
      # `MultiTargetBinder.bind_marked`'s `optimistic:` takes. `true` when the whole right-hand side resolves
      # to a mark: a miss makes it `nil`, and `k, v = nil` binds `nil` to every fixed slot, so each slot's
      # nil-freeness is the same bet (the rule a nested target under an optimistic slot already follows). A
      # literal array right-hand side (`x, y = h[k], 1`) is judged element-wise instead — an Array of each
      # element's own marks, nested for a nested literal — since each element is its slot's value, and is judged so
      # before the whole is resolved, which would mark every slot. A splat element makes the slot positions
      # unknowable, so such a literal is resolved whole and marks every slot when any part is doubtful. `false`
      # when nothing is marked.
      def destructuring_marks(node, scope)
        return !resolve(node, scope).nil? unless literal_destructure?(node)

        marks = node.elements.map { |element| destructuring_marks(element, scope) }
        marks.any? { |mark| mark != false } ? marks : false
      end

      # The `[miss, cause]` the slots of the multiple write `node` mark record ({.destructuring_miss},
      # {.destructuring_cause}); `marks` is {.destructuring_marks}'s answer, and when it marks nothing neither is read.
      def destructuring_slot_mark(node, marks, scope)
        return [nil, IMPLICITLY_RETURNS_NIL] if marks == false

        [destructuring_miss(node.value, scope), destructuring_cause(node, node.value, scope)]
      end

      # The cause the binder records for the marked name `name`: `cause` itself, or from a {.destructuring_cause}
      # map, the name's own, else the lookup's (a name marked for the binder's own short-array bet).
      def slot_cause(cause, name) = cause.is_a?(Hash) ? cause.fetch(name, IMPLICITLY_RETURNS_NIL) : cause

      # A right-hand side whose elements are the slots' values one for one: a literal array with no splat.
      def literal_destructure?(node) = node.is_a?(Prism::ArrayNode) && node.elements.none?(Prism::SplatNode)

      # The cause the slots of `target` (a multiple write or a nested target) record for `value`. A non-literal
      # right-hand side is one value every slot shares, so its own cause stands for all of them. A literal's slots
      # each take their own element's: `{ name => cause }`, by the offsets the binder reads (`lefts` from the front,
      # `rights` from the back, a nested target through its own element), so `a, b = h[k], h[k].to_s` keeps the
      # lookup's cause on `a` and a derived one on `b`. Only a marked element's slot is listed: a name the binder
      # marks for its own bet (a short array) takes the lookup's ({MultiTargetBinder.apply_bindings}).
      def destructuring_cause(target, value, scope)
        return resolve(value, scope) || IMPLICITLY_RETURNS_NIL unless literal_destructure?(value)

        causes = {}
        slot_elements(target, value.elements).each do |slot, element|
          if slot.is_a?(Prism::MultiTargetNode)
            nested = destructuring_cause(slot, element, scope)
            nested.is_a?(Hash) ? causes.merge!(nested) : slot_names(slot).each { |name| causes[name] = nested }
          elsif (name = slot_name(slot)) && (cause = resolve(element, scope))
            causes[name] = cause
          end
        end
        causes
      end

      # Each fixed slot of `target` with the element it binds, at `MultiTargetBinder`'s `slot_offsets`: the `rights`
      # after a rest start no earlier than the `lefts` end. A slot past the literal's end binds an exact `nil` that
      # no mark qualifies, so it is left out.
      def slot_elements(target, elements)
        lefts = target.lefts
        back_start = [elements.size - target.rights.size, lefts.size].max
        pairs = lefts.each_with_index.map { |slot, i| [slot, elements[i]] }
        pairs.concat(target.rights.each_with_index.map { |slot, i| [slot, elements[back_start + i]] })
        pairs.select { |_, element| element }
      end

      def slot_name(slot)
        slot.name if slot.is_a?(Prism::LocalVariableTargetNode) || slot.is_a?(Prism::InstanceVariableTargetNode)
      end

      def slot_names(target)
        (target.lefts + target.rights).flat_map do |slot|
          slot.is_a?(Prism::MultiTargetNode) ? slot_names(slot) : [slot_name(slot)].compact
        end
      end

      # Issue #1302 — the miss answer every slot {.destructuring_marks} marks records: `nil` when each marked
      # part of the right-hand side answers `nil` on a miss, since `nil` destructures to `nil` in every slot, and
      # {UNKNOWN_MISS} otherwise. A marked right-hand side a miss makes a boolean (`a, b = !h[k]`) binds it to
      # the first slot only, so its slots are not told apart and all of them record nothing.
      def destructuring_miss(node, scope)
        unless literal_destructure?(node)
          return resolve(node, scope) && !miss_answer(node, scope).nil? ? UNKNOWN_MISS : nil
        end

        node.elements.all? { |element| destructuring_miss(element, scope).nil? } ? nil : UNKNOWN_MISS
      end

      # Whether the overload the selector actually picked carries the ignored annotation. The judgment is
      # per-overload, which is what makes it precise: `Array#first` is optimistic while `Array#first(3)` is
      # not, and `String#[]` / `Enumerable#find` are honest because they already spell the miss as `?`.
      #
      # @param method_type — the overload {OverloadSelector.select} returned
      def optimistic_overload?(method_definition, method_type)
        type_def = matching_type_def(method_definition, method_type)
        return false unless type_def.respond_to?(:overload_annotations)

        type_def.overload_annotations.any? { |annotation| annotation.string == ANNOTATION }
      end

      # `RBS::Definition::Method#defs` runs parallel to `#method_types`, and the selector returns one of the
      # latter's elements verbatim (`ReceiverAffinity.reorder` permutes the array without copying its
      # members), so identity resolves the overload exactly. Equality is a fallback for any future path that
      # rebuilds the method type.
      def matching_type_def(method_definition, method_type)
        return nil unless method_definition.respond_to?(:defs)

        defs = method_definition.defs
        defs.find { |type_def| type_def.type.equal?(method_type) } ||
          defs.find { |type_def| type_def.type == method_type }
      end
    end
  end
end
