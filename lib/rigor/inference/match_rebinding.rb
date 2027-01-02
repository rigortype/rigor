# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "../type"
require_relative "block_call_timing"
require_relative "class_body_globals"
require_relative "deferred_capture_writes"
require_relative "fresh_frame_blocks"
require_relative "guard_rebinding"
require_relative "project_method_ownership"
require_relative "self_preserving_block"
require_relative "stored_block_call"
require_relative "match_rebinding/frame"
require_relative "match_rebinding/operands"
require_relative "match_rebinding/calls"
require_relative "match_rebinding/operators"
require_relative "match_rebinding/self_calls"
require_relative "match_rebinding/yielding_match"
require_relative "last_line"
require_relative "last_status"

module Rigor
  module Inference
    # Which code may rebind the regex match globals (`$~` and the `$&` / `` $` `` / `$'` / `$+` / `$1`..`$N` family
    # derived from it) that a scope's narrowing speaks for. Ruby keeps them in the method frame's special-variable
    # slot, and every block and closure made in the method reaches that same slot, so a match a block body runs
    # rebinds the enclosing method's `$~` (issue #1358). A `def`, class or module body runs in a frame of its own,
    # and so does every call into a method defined in Ruby: a match in the callee writes the callee's slot, never
    # its caller's (issue #1364). A thread, fiber or ractor keeps a slot of its own for the root block it runs
    # ({FreshFrameBlocks}, issue #1361), so no scan here counts what that block runs; what it makes can still reach
    # this frame's slot from the creator's thread, so the frame-wide rules keep reading inside it.
    #
    # The block and closure scans are syntactic, resolving only constants and the variables a lookup argument
    # names, through the scope they are given. The code a statement runs outside a block is read call by call
    # ({Calls}, {.value_may_rebind?}; issue #1365): a call the old name table forgot on keeps forgetting unless its
    # literal arguments prove it match-free, and any other forgets only when it is known to match. The scans
    # short-circuit without a `return` out of a child block, which would allocate once per frame it unwinds.
    module MatchRebinding # rubocop:disable Metrics/ModuleLength
      # The block and closure scans read calls on narrower terms than the statement-level rule ({Calls}), because
      # inside a block `[]`, `split` and `index` are overwhelmingly lookups on hashes, arrays and strings whose key
      # the scan cannot type, and counting them dropped the narrowing on correct code
      # (`fields.each { |f| out[f] = row[f] }; $1.upcase`).
      #
      # These rebind `$~` whatever their argument: `sub` / `gsub` / `scan` with a String pattern still set it, and
      # `!~` runs `=~`.
      ALWAYS_MATCHING = Set[:=~, :!~, :match, :sub, :sub!, :gsub, :gsub!, :scan].freeze
      # These rebind it only with a Regexp argument, so they count only when an argument is known to be one
      # ({Operands.regexp_argument?}). `match?` never sets `$~`.
      REGEXP_ARGUMENT = Set[
        :[], :slice, :slice!, :index, :rindex, :partition, :rpartition, :split, :grep, :grep_v,
        :start_with?, :byteindex, :byterindex, :any?, :all?, :none?, :one?
      ].freeze
      # `grep` / `grep_v` rebind the caller's `$~` only in their block form.
      BLOCK_FORM_ONLY = Set[:grep, :grep_v].freeze
      # `&:name` block arguments that rebind `$~`: the method runs on the element in the caller's frame. `===` with
      # an unknown operand may be a Regexp's. Compared as Strings, as {SelfCalls} explains.
      MATCHING_SYMBOL_PROCS = (ALWAYS_MATCHING | Set[:===]).to_set(&:to_s).freeze
      # The broad reading ({.broad_may_match?}) also counts these with any argument that may be a Regexp.
      BROAD_ARGUMENT = (REGEXP_ARGUMENT | Set[:[]=]).freeze
      # The names issue #1364 added to the block scan. The entry of a `tap` / `then` / `yield_self` block reads its
      # body without them ({.block_entry}).
      ADDED_NAMES = Set[:!~, :start_with?, :byteindex, :byterindex, :any?, :all?, :none?, :one?].freeze
      # The calls on the method's own `&block` parameter that run it, which the broad reading counts.
      BLOCK_INVOCATIONS = Set[:call, :yield, :[], :===].freeze

      # A body that runs in a frame of its own, or never runs (`defined?` evaluates nothing): every walk of what a
      # frame runs stops there, `$_`'s ({LastLine}) included.
      OWN_FRAME_NODES = Set[
        Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode, Prism::DefinedNode
      ].freeze
      # A bare regex condition (`if /re/`) matches against `$_`.
      LAST_LINE_MATCHES = Set[Prism::MatchLastLineNode, Prism::InterpolatedMatchLastLineNode].freeze
      GLOBAL_WRITES = Set[
        Prism::GlobalVariableWriteNode, Prism::GlobalVariableOperatorWriteNode, Prism::GlobalVariableOrWriteNode,
        Prism::GlobalVariableAndWriteNode, Prism::GlobalVariableTargetNode
      ].freeze
      # The writes {.written_names} reads, of a local or an instance variable.
      NAME_WRITES = Set[
        Prism::LocalVariableWriteNode, Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
        Prism::LocalVariableAndWriteNode, Prism::LocalVariableTargetNode, Prism::InstanceVariableWriteNode,
        Prism::InstanceVariableOperatorWriteNode, Prism::InstanceVariableOrWriteNode,
        Prism::InstanceVariableAndWriteNode, Prism::InstanceVariableTargetNode
      ].freeze
      private_constant :ALWAYS_MATCHING, :REGEXP_ARGUMENT, :BLOCK_FORM_ONLY, :MATCHING_SYMBOL_PROCS, :BROAD_ARGUMENT,
                       :ADDED_NAMES, :BLOCK_INVOCATIONS,
                       :LAST_LINE_MATCHES, :GLOBAL_WRITES, :NAME_WRITES

      module_function

      # True when running `node` may run a regex match in the frame it runs in, anywhere in `node` but a nested
      # `def`, class or module body: a call {.call_matches?} counts; so does a `when` condition of a `case` with a
      # subject, or an `in` / `=>` pattern value, that may be a Regexp ({Operands}); a bare regex condition; a
      # write to `$~`; or a block argument {.block_argument_may_match?} counts. A block or lambda inside `node`
      # counts, since it runs in the same frame. `scope` resolves constants and the variables a lookup argument
      # names, and names the frame; the answer for a node is kept on that frame while those bindings stay the same.
      def may_match?(node, scope = nil)
        return false unless node.is_a?(Prism::Node)

        remember(node, scope) { scan(node, scope) }
      end

      # Issue #4131 — true when `block_node`'s body {.may_match?}, and every construct the block scan counts in it is
      # judged to run no match ({Operators.judged_read?}).
      def inert_only?(block_node, scope)
        body = block_node.body
        may_match?(body, scope) &&
          remember(body, scope, :judged) { !scan(body, scope, written: written_names(block_node)) }
      end

      # Every local and instance variable `block_node` writes, and every name it or a nested block or lambda declares:
      # the type such a name has where the block is written says nothing about what a run of the block reads.
      def written_names(block_node, names = Set.new)
        case block_node
        when Prism::BlockNode, Prism::LambdaNode then names.merge(block_node.locals)
        else names << block_node.name if NAME_WRITES.include?(block_node.class)
        end
        block_node.rigor_each_child { |child| written_names(child, names) }
        names
      end
      private_class_method :written_names

      # The answer the block gives for `node`, kept on `scope`'s frame under `kind` ({Frame#memo}) when a body
      # stamped one.
      def remember(node, scope, kind = nil, &)
        frame = scope&.match_frame
        frame.nil? ? yield : frame.memo(node, scope, kind, &)
      end

      # `base` reads the body without {ADDED_NAMES}. `written`, a block's {.written_names}, leaves out what is judged
      # to run no match ({Operators.judged_read?}).
      def scan(node, scope, base: false, written: nil)
        return true if matching_node?(node, scope, base: base, written: written)
        return false if OWN_FRAME_NODES.include?(node.class)

        FreshFrameBlocks.any_frame_child?(node, scope) { |child| scan(child, scope, base: base, written: written) }
      end
      private_class_method :scan

      # `broad` reads an unresolved constant as a possible Regexp ({Operands}).
      def matching_node?(node, scope, broad: false, base: false, written: nil)
        case node
        when Prism::CallNode then call_matches?(node, scope, broad: broad, base: base, written: written)
        when Prism::CaseNode then case_matches?(node, scope, broad: broad, written: written)
        when Prism::BlockArgumentNode then block_argument_may_match?(node, scope, base: base)
        # `case … in`, `expr in pat` and `expr => pat` run `===` on each value in the pattern.
        when Prism::InNode, Prism::MatchPredicateNode, Prism::MatchRequiredNode
          Operands.pattern_matches?(node.pattern, scope, broad: broad, written: written)
        else
          LAST_LINE_MATCHES.include?(node.class) || (GLOBAL_WRITES.include?(node.class) && node.name == :$~)
        end
      end
      private_class_method :matching_node?

      # A call that rebinds `$~` in the frame it is made in: an {ALWAYS_MATCHING} name, a {REGEXP_ARGUMENT} name
      # with a known Regexp argument, or `===` on a receiver that may be a Regexp — `a === b` is `a`'s method, so
      # `String === re` runs no match.
      def call_matches?(node, scope, broad: false, base: false, written: nil)
        name = node.name
        return false if base && ADDED_NAMES.include?(name)
        return true if ALWAYS_MATCHING.include?(name)

        if name == :===
          receiver = node.receiver
          return receiver.nil? || Operands.pattern_value?(receiver, scope, broad: broad, written: written)
        end
        arguments = node.arguments&.arguments
        return false unless arguments && REGEXP_ARGUMENT.include?(name)
        return false if BLOCK_FORM_ONLY.include?(name) && node.block.nil?

        arguments.any? { |argument| Operands.regexp_argument?(argument, scope) }
      end

      # A `case` with a subject runs `condition === subject` for each `when` condition. One without a subject tests
      # each condition for truth, which runs no `===`; a match inside a condition is scanned like any other code.
      def case_matches?(node, scope, broad: false, written: nil)
        return false if node.predicate.nil?

        node.conditions.any? do |clause|
          clause.is_a?(Prism::WhenNode) &&
            clause.conditions.any? do |condition|
              Operands.pattern_value?(condition, scope, broad: broad, written: written)
            end
        end
      end
      private_class_method :call_matches?, :case_matches?

      # True when an implicit-self call's arguments may run a match in this frame (issue #1364), outside a block or
      # lambda, which {.value_may_rebind?} and the frame's closure rules answer for: a call the table or
      # {SelfCalls} names on any receiver, unless its syntax proves it cannot match ({Calls.forgets_by_name?}, issue
      # #1365: `log(row[:name])` keeps the narrowing, `log(row[key])` does not); a Symbol or String literal naming
      # one (`inject(:=~)`), which the implicit-self call may run from C; a `yield`; or any other construct the
      # block scan counts, an unresolved constant read as a possible Regexp. An implicit-self call used to forget
      # whatever it called, and this keeps it forgetting wherever it forgot then but on that proof; a call in an
      # argument that is known to match forgets by itself too ({.operands_may_rebind?}).
      def operand_may_match?(node, scope = nil)
        return false unless node.is_a?(Prism::Node)

        case node
        when Prism::BlockNode, Prism::LambdaNode then return false
        when Prism::CallNode
          return true if Calls.base_named?(node, implicit: true) && Calls.forgets_by_name?(node, scope)
        when Prism::YieldNode then return true
        else
          return true if SelfCalls.method_name_literal?(node) || matching_node?(node, scope, broad: true)
        end
        return false if OWN_FRAME_NODES.include?(node.class)

        FreshFrameBlocks.any_frame_child?(node, scope) { |child| operand_may_match?(child, scope) }
      end

      # True when `node`, a frame's body or parameters, hands its match globals to code the analyzer does not trace,
      # so an implicit-self call in the frame keeps forgetting them as every one did before issue #1364: a block or
      # lambda literal whose body may match by the broad reading ({.broad_may_match?}), since the call it is passed
      # to may keep it and run it from any later call; `binding` in any spelling, whose `eval` runs in this frame
      # wherever it is called; or a forward of the method's own block (`&blk` for the method's `&blk`, `&`, `...`),
      # which may be a C-function proc such as `&:=~`. `block_name` is the method's `&block` parameter. The root block
      # of a thread, fiber or ractor ({FreshFrameBlocks.root_block}) is not handed to such code: it runs with a slot
      # of its own. A block, lambda or `binding` inside it is read as anywhere else, since it may be handed back to
      # this frame's thread (`Thread.new { -> { s =~ re } }.value.call` rebinds the creator's `$~`).
      def self_call_fallback?(node, block_name, scope = nil)
        hands_out_slot?(node, block_name, scope) { |body| broad_may_match?(body, scope, block_name) }
      end

      # The walk under {.self_call_fallback?}, shared with `$_` ({LastLine.fallback?}): the block answers whether a
      # block or lambda body may rebind the special it asks about.
      def hands_out_slot?(node, block_name, scope, &)
        return false unless node.is_a?(Prism::Node)
        return true if handoff_node?(node, block_name, &)
        return false if OWN_FRAME_NODES.include?(node.class)

        FreshFrameBlocks.any_frame_child?(node, scope, into_root: true) do |child|
          hands_out_slot?(child, block_name, scope, &)
        end
      end

      def handoff_node?(node, block_name)
        case node
        when Prism::BlockNode, Prism::LambdaNode then yield(node.body)
        when Prism::CallNode then node.name == :binding || SelfCalls.sends_binding?(node)
        when Prism::ForwardingArgumentsNode then true
        when Prism::BlockArgumentNode
          expression = node.expression
          expression.nil? || (expression.is_a?(Prism::LocalVariableReadNode) && expression.name == block_name)
        else false
        end
      end

      # {.may_match?} on broad terms, where over-counting costs no more than an implicit-self call forgetting as it
      # did before issue #1364: a {BROAD_ARGUMENT} name counts with any argument that may be a Regexp — a block
      # parameter, a method's return value, a constant that does not resolve (#1373) — and so does a call {SelfCalls}
      # reads by name, a literal naming one, a `yield`, or a call that runs the method's own `&block` (`block_name`),
      # either of which may run a C-function proc such as `&:=~` in this frame.
      def broad_may_match?(node, scope = nil, block_name = nil)
        return false unless node.is_a?(Prism::Node)
        return true if broad_matching_node?(node, scope, block_name)
        return false if OWN_FRAME_NODES.include?(node.class)

        FreshFrameBlocks.any_frame_child?(node, scope) { |child| broad_may_match?(child, scope, block_name) }
      end

      def broad_matching_node?(node, scope, block_name)
        return true if node.is_a?(Prism::YieldNode)
        unless node.is_a?(Prism::CallNode)
          return matching_node?(node, scope, broad: true) || SelfCalls.method_name_literal?(node)
        end
        return true if call_matches?(node, scope, broad: true) || SelfCalls.named_match?(node)
        return true if own_block_call?(node, block_name)

        arguments = node.arguments&.arguments
        !arguments.nil? && BROAD_ARGUMENT.include?(node.name) &&
          arguments.any? { |argument| Operands.pattern_value?(argument, scope, broad: true) }
      end

      def own_block_call?(call_node, block_name)
        receiver = call_node.receiver
        !block_name.nil? && receiver.is_a?(Prism::LocalVariableReadNode) && receiver.name == block_name &&
          BLOCK_INVOCATIONS.include?(call_node.name)
      end
      private_class_method :handoff_node?, :broad_matching_node?, :own_block_call?

      # True when the block `call_node` passes may rebind the frame's match globals while the call runs: a block
      # literal whose body {.may_match?}, or a block argument that {.block_argument_may_match?}. The root block of a
      # thread, fiber or ractor never does ({FreshFrameBlocks.root_call?}); a root `&expr` argument's expression runs
      # here first, as an operand does ({.value_may_rebind?}).
      def block_may_match?(call_node, scope = nil)
        block = call_node.block
        if FreshFrameBlocks.root_call?(call_node, scope)
          return block.is_a?(Prism::BlockArgumentNode) && value_may_rebind?(block.expression, scope)
        end

        case block
        when Prism::BlockNode then may_match?(block.body, scope)
        when Prism::BlockArgumentNode then block_argument_may_match?(block, scope)
        else false
        end
      end

      # True when a `&expr` block argument may pass a proc made in this frame. Not an anonymous `&`, nor the method's
      # own `&block` parameter while the body never rebinds or shadows it ({Frame#forwarded_block?}): either
      # forwards the block the caller made, in the caller's frame. Not a `&:name` whose method cannot match
      # ({MATCHING_SYMBOL_PROCS}).
      def block_argument_may_match?(block_argument, scope, base: false)
        expression = block_argument.expression
        case expression
        when nil then false
        when Prism::SymbolNode
          name = expression.unescaped
          MATCHING_SYMBOL_PROCS.include?(name) && !(base && name == "!~")
        when Prism::LocalVariableReadNode
          frame = scope&.match_frame
          frame.nil? || !frame.forwarded_block?(expression.name)
        else true
        end
      end

      # True when `program`, a String of code an eval runs in this frame, may match, on the block scan's terms: its
      # statements run here, and a `def` or class in it runs in a frame of its own. The caller keeps the answer.
      def program_may_match?(program, scope) = scan(program, scope)

      # True when running a call's receiver chain and arguments, which Ruby does before the method, may rebind the
      # frame's match globals ({.value_may_rebind?}), kept on the frame as {Frame#memo} keeps a scan.
      def operands_may_rebind?(call_node, scope)
        remember(call_node, scope, :operands) do
          value_may_rebind?(call_node.receiver, scope) || value_may_rebind?(call_node.arguments, scope)
        end
      end

      # True when evaluating `node` for its value — a call's receiver chain or arguments, an array, hash or
      # interpolation literal, a `rescue` modifier, a `super` or `yield` — may rebind the frame's match globals
      # (issue #1365). No call there forgot before, so each forgets only when it is known to match
      # ({Calls.rebinds?}): `[u.index(/(q)/)]` does, `out << row[key]` and `x = [h[k], 1]` do not. So does an index
      # write whose index is known to be a Regexp (`s[re] ||= v`), a block literal on a call there whose body
      # {.may_match?}, a block argument {.block_argument_may_match?} counts, or any other construct the block scan
      # counts (a `when` or `in` value that may be a Regexp, a bare regex condition, a write to `$~`). An
      # implicit-self call there is read the same way: the frame-wide fallback of {Calls.statement_rebinds?} stays with
      # statement-position calls, as before, where an operand's `value.upcase` would otherwise forget at every
      # attribute read. A lambda literal does not run where it is written ({.matching_closure?} answers for it),
      # and a `def`, class or module body or a `defined?` operand does not run in this frame.
      def value_may_rebind?(node, scope)
        return false unless node.is_a?(Prism::Node)

        case node
        when Prism::BlockNode then return may_match?(node.body, scope)
        when Prism::LambdaNode then return false
        when Prism::CallNode, Prism::IndexOrWriteNode, Prism::IndexAndWriteNode, Prism::IndexOperatorWriteNode
          return true if Calls.rebinds?(node, scope)
        else return true if matching_node?(node, scope)
        end
        return false if OWN_FRAME_NODES.include?(node.class)

        FreshFrameBlocks.any_frame_child?(node, scope) { |child| value_may_rebind?(child, scope) }
      end

      # True when `node`, a frame's body or parameters, makes a closure that may rebind the frame's match globals
      # whenever it is invoked: a `->` literal, or the block of a call that keeps it to run later
      # ({StoredBlockCall}: `lambda`, `proc`, `Proc.new`, `define_method`, …), whose body {.may_match?}.
      # Invocations are not traced — the closure can be called through any later call, or run by a method it was
      # handed to — so {Frame} answers for the whole frame. The root block of a thread or fiber is kept too, but it
      # only ever runs as that thread's or fiber's root, with a slot of its own ({FreshFrameBlocks}); a closure made
      # inside it still counts, since it may be handed back to this frame's thread.
      def matching_closure?(node, scope = nil) = makes_closure?(node, scope) { |body| may_match?(body, scope) }

      # The walk under {.matching_closure?}, shared with `$_` ({LastLine.closure?}): the block answers whether a
      # closure body may rebind the special it asks about.
      def makes_closure?(node, scope, &)
        return false unless node.is_a?(Prism::Node)
        return false if OWN_FRAME_NODES.include?(node.class)
        return true if node.is_a?(Prism::LambdaNode) && yield(node.body)
        return true if node.is_a?(Prism::CallNode) && stored_block_rebinds?(node, scope, &)

        found = false
        node.rigor_each_child { |child| found ||= makes_closure?(child, scope, &) }
        found
      end

      # The nodes under `node`, a frame's body or parameters, that {.makes_closure?} asks about: each `->` literal, and
      # each call that keeps its block to run later. The source alone decides them; whether one matches is asked with a
      # scope ({.closure_site_matches?}).
      def closure_sites(node, sites = [])
        return sites if !node.is_a?(Prism::Node) || OWN_FRAME_NODES.include?(node.class)

        sites << node if node.is_a?(Prism::LambdaNode) ||
                         (node.is_a?(Prism::CallNode) && node.block.is_a?(Prism::BlockNode) &&
                          StoredBlockCall.stores_block?(node))
        node.rigor_each_child { |child| closure_sites(child, sites) }
        sites
      end

      def closure_site_matches?(site, scope)
        return may_match?(site.body, scope) if site.is_a?(Prism::LambdaNode)

        !FreshFrameBlocks.root_call?(site, scope) && may_match?(site.block.body, scope)
      end

      def stored_block_rebinds?(call_node, scope)
        block = call_node.block
        block.is_a?(Prism::BlockNode) && StoredBlockCall.stores_block?(call_node) &&
          !FreshFrameBlocks.root_call?(call_node, scope) && yield(block.body)
      end
      private_class_method :stored_block_rebinds?

      # The scope a block or lambda body enters with: `scope` with its match globals forgotten when the body may
      # match, or when the frame makes a closure that may. The body can run on a later iteration, after an earlier
      # one — or a call to that closure — rebound them, so no iteration may read the narrowing the call site holds.
      # A body with neither keeps it: blocks share the frame, so `s =~ /(\d+)/; items.map { $1 }` reads the
      # guard's `$1`. The block of a call named `tap`, `then` or `yield_self` ({BlockCallTiming}) is read as the scan
      # read every block before issue #1364, without {ADDED_NAMES}, so its entry is what it was: the name alone
      # cannot show the block runs once (a user `then` may keep it, and a loop runs the call again, #1375). With
      # the owning `call_node`, the entry also forgets when the call's receiver chain or arguments may rebind them
      # ({.operands_may_rebind?}, issue #1365): Ruby runs those before the method yields, so
      # `[u.index(/(q)/)].map { $1 }` reads the rebound `$1`. Every block-entry pass enters through here:
      # {StatementEvaluator#build_block_entry_scope} and the block-return and `break` passes in {ExpressionTyper}
      # pass the call. The per-element fold and the captured-local fixpoint pass none; they run under
      # `ExpressionTyper#rebound_operand_typer`, whose scope has already forgotten the globals when the operands
      # may rebind them, so no pass disagrees. Neither runs for the block of a call {FreshFrameBlocks} names, which is
      # no iterator's; that block enters as {FreshFrameBlocks.entry} gives (issue #1361): a thread's, fiber's or
      # ractor's root block with the globals unbound, since it reads a slot of its own, and a `define_method` body
      # with a narrowed global untyped, since it reads the definer's slot whenever the method is called. `$_`, which
      # shares the slot, enters on the same terms ({LastLine.block_entry}, issue #1359). A closure's body, which runs
      # whenever it is called, enters with `$!`, `$@` and `$?` unbound ({FreshFrameBlocks.closure_entry}, issue #1360),
      # and with the match globals unbound whatever its body does ({FreshFrameBlocks.proc_body?}, issue #1371): the
      # narrowing where a lambda or proc is written proves nothing about the `$~` it reads when it is called. The
      # block of `Enumerator.new` or `Hash.new` on the core class runs later too, but often in the statement that
      # makes it, so where none of the rules above forgets them it enters with a narrowed global untyped
      # ({FreshFrameBlocks.deferred_constructor?}, issue #3195).
      #
      # Issue #1429 — the entry also restores a guard's narrowing of a global or constant where the body may run after
      # code that rebinds it ({GuardRebinding.block_entry}).
      #
      # Issue #1439 — and with a report doubt on `$?` where the body may run after a rescue in it
      # ({LastStatus.doubt_reentered}).
      #
      # Issue #4508 — and with a global a class body entered with untyped where the body may run after code that
      # rebinds it ({ClassBodyGlobals.block_entry}).
      #
      # Issue #2443, #1371 — the block of a call that matches before every yield (`scan`, `gsub`, `sub`, … on a String
      # or untyped receiver, `grep` and `grep_v` with a regex literal) enters with that call's own match edge in place
      # of the entry above ({YieldingMatch}); a match its body runs still rebinds them through the statement-level
      # rules.
      #
      # Issue #3759 — a deferred body also reads a captured local its frame writes after the closure as `Dynamic[top]`
      # ({DeferredCaptureWrites.entry}).
      #
      # Issue #4131 — a body whose only matching constructs are judged to run no match ({.inert_only?}), and which no
      # other rule here forgets for, enters with the narrowed globals forgotten and marked.
      def block_entry(scope, block_node, call_node = nil)
        operand_scope = scope
        scope = ClassBodyGlobals.block_entry(scope, block_node, call_node)
        scope = GuardRebinding.block_entry(DeferredCaptureWrites.entry(scope, block_node, call_node), block_node,
                                           call_node)
        return FreshFrameBlocks.entry(scope, call_node) if FreshFrameBlocks.fresh_entry?(call_node, scope)

        scope = FreshFrameBlocks.closure_entry(scope, block_node, call_node)
        scope = LastStatus.doubt_reentered(LastLine.block_entry(scope, block_node, call_node), block_node.body)
        YieldingMatch.entry(frame_entry(scope, block_node, call_node), block_node, call_node, operand_scope)
      end

      def frame_entry(scope, block_node, call_node)
        return scope unless scope.match_globals_bound?

        if entry_forgets?(scope, block_node, call_node)
          forgotten = scope.forget_gated_match_globals
          return forgotten unless inert_entry?(scope, block_node, call_node)

          return forgotten.doubt_forgotten_match_globals(Operators.match_names(scope))
        end

        FreshFrameBlocks.deferred_constructor?(block_node, call_node, scope) ? scope.untyped_match_globals : scope
      end

      def entry_forgets?(scope, block_node, call_node)
        FreshFrameBlocks.proc_body?(block_node, call_node, scope) ||
          scope.match_rebinding_closure? || entry_may_match?(block_node.body, scope, call_node) ||
          (call_node.is_a?(Prism::CallNode) && operands_may_rebind?(call_node, scope))
      end

      # True when the body's own constructs are the only reason {.entry_forgets?} holds, and all are judged.
      def inert_entry?(scope, block_node, call_node)
        !scope.match_rebinding_closure?(keep: false) &&
          !(call_node.is_a?(Prism::CallNode) && operands_may_rebind?(call_node, scope)) &&
          inert_only?(block_node, scope)
      end

      def entry_may_match?(body, scope, call_node)
        return may_match?(body, scope) unless call_node.is_a?(Prism::CallNode) &&
                                              BlockCallTiming.candidate_name?(call_node.name)

        body.is_a?(Prism::Node) && scan(body, scope, base: true)
      end
      private_class_method :frame_entry, :entry_forgets?, :inert_entry?, :entry_may_match?
    end
  end
end
