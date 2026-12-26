# frozen_string_literal: true

require "prism"

require_relative "../analysis/self_call_resolution_recorder"
require_relative "../type"
require_relative "../typing_state"
require_relative "captured_locals"
require_relative "dynamic_origin"
require_relative "loop_rebinds"
require_relative "match_rebinding/container_lookups"
require_relative "narrowing"
require_relative "optimistic_origin"

module Rigor
  module Inference
    # Issue #1375, #1439 — the match globals and `$?` at the head of a region control returns to: a `while` / `until`
    # predicate and body, and a `for` body. Such a region runs again after it ran, so its head reads a match global
    # the scope before it narrowed, or a bound `$?`, only when one pass over the region returns to the head with that
    # binding unchanged ({.settle}). Otherwise every pass enters with each bound match global reading `Dynamic[top]`
    # and with `$?` unbound: the narrowing held on the first pass only, and neither it nor the `String?` an unbound
    # match global reads is claimed for the later ones. A test of such an unknown value keeps both arms, so
    # `name = $1 ? "k" : nil; name.upcase` past it is reported, as it is for any other unknown value.
    #
    # The pass is evaluated, not scanned: what rebinds a match global or `$?` is whatever the statement rules say
    # ({MatchRebinding}, {LastStatus}), with no second list of spellings here. The evaluator runs each part of it
    # (`StatementEvaluator#probe_pass`) from {.pass_entry}, recording nothing ({.unrecorded}) and reaching no jump sink.
    module ReenteredSpecials
      LAST_STATUS = :$?
      # The specials {.widened} leaves as the head binds them: the ones the pass is asked about, and `$_`, which the
      # head has already forgotten where the region may set it ({LastLine.forget_if_set}).
      KEPT = %i[$? $_].freeze
      private_constant :LAST_STATUS, :KEPT

      # Installed around a pass, so that a loop inside it floors its head and asks for no pass of its own ({.settle}):
      # one at every level would multiply the walks of a nest. A callee's body runs without it
      # ({StatementEvaluator::CALLER_SINKS}), since its loops are read the same way from every call.
      IN_PASS = TypingState.frame(
        :in_loop_pass, reason: "a flag installed around the unrecorded pass that settles a loop's head",
                       witness: "spec/fixtures/typing_state_witnesses/loop_pass.rb"
      )

      module_function

      # The head of the `while` / `until` loop `node`, settled ({.settle}) over a pass from {.pass_entry}. `pass`
      # evaluates one part of the loop from a scope and answers the scope it ends with: `pass.call(part, from, body)`,
      # where `body` says `part` is the loop's statements, whose `next`s return to the head as its end does, and not
      # its predicate. A `begin … end while` runs its body before the predicate, so it returns on the predicate's
      # continue edge; any other loop returns from the end of its body.
      def loop_head(head, node, pass)
        settle(head) do |entry|
          from = pass_entry(entry, node.statements, node.predicate)
          from = body_pass(node, from, pass) if node.begin_modifier?
          truthy, falsey = Narrowing.predicate_scopes(node.predicate, pass.call(node.predicate, from, false))
          edge = node.is_a?(Prism::UntilNode) ? falsey : truthy
          [node.begin_modifier? ? edge : body_pass(node, edge, pass)]
        end
      end

      # The scope the `for` loop `node` enters its body with, settled over a pass of the body.
      def for_head(head, node, pass)
        settle(head) { |entry| [body_pass(node, pass_entry(entry, node.statements), pass)] }
      end

      def body_pass(node, from, pass)
        node.statements ? pass.call(node.statements, from, true) : from
      end

      # `head` with the bindings no pass can rely on floored. The block runs one pass over the region from the head it
      # is given and answers an Array of the scopes that return to it. It is asked only when `head` holds something a
      # pass could change ({.tracked?}), so a region entered with no narrowed match global and no `$?` costs nothing.
      # A pass that keeps the match globals but not `$?` read a `$?` the later passes do not have, and a match behind a
      # test of it may not have run, so the match globals are asked for once more from the head without it. Inside a
      # pass ({IN_PASS}) the head is floored unasked.
      def settle(head)
        return head unless tracked?(head)
        return head.untyped_match_globals.forget_last_status if TypingState.current[IN_PASS]

        back = unrecorded { yield(head) }
        kept = same_match_globals?(head, back)
        unless back.all? { |scope| scope.global(LAST_STATUS) == head.global(LAST_STATUS) }
          head = head.forget_last_status
          kept &&= !tracked?(head) || same_match_globals?(head, unrecorded { yield(head) })
        end
        kept ? head : head.untyped_match_globals
      end

      # Runs a pass with every recorder of what typing decided suspended, since a pass types code from bindings the
      # program may never hold: the effect collection and `rigor trace` ({OptimisticOrigin.unobserved}), and the
      # unresolved self-calls. The origin tables are private to it ({.pass_entry}). The dependency recorder is not
      # suspended: what the pass read decided the head, so an edit to it must re-check this file.
      def unrecorded(&)
        OptimisticOrigin.unobserved do
          Analysis::SelfCallResolutionRecorder.suspended { TypingState.current.with(IN_PASS, true, &) }
        end
      end

      # True when `head` binds `$?`, or a match global to anything but `Dynamic[top]`, which is already the floor.
      def tracked?(head)
        head.globals.any? do |name, bound|
          name == LAST_STATUS || (head.match_data_global?(name) && !Type::Combinator.untyped?(bound))
        end
      end

      # Whether each scope in `back` binds every match global `head` binds, to an equal type. Types are value objects
      # and a pass rebuilds them, so they are compared with `==`.
      def same_match_globals?(head, back)
        head.globals.all? do |name, bound|
          !head.match_data_global?(name) || back.all? { |scope| scope.global(name) == bound }
        end
      end

      # The scope a pass over `regions` starts from: {.widened}, on side tables and a match frame of its own
      # ({.own_frame}), but a local the regions only mutate in place, never rebind, stays the Array or Hash it is proven
      # to be ({MatchRebinding::ContainerLookups.widest}), so that `items[i] = x; items[j]` runs no match in the pass
      # either.
      def pass_entry(entry, *regions)
        rebound = regions.flat_map { |region| LoopRebinds.local_writes(region, entry).first }
        mutated = regions.flat_map { |region| CapturedLocals.loop_content_mutations(region, entry).keys }
        from = own_frame(widened(entry, *regions).with_isolated_side_tables)
        (mutated - rebound).uniq.reduce(from) do |acc, name|
          widest = MatchRebinding::ContainerLookups.widest(entry.local(name), acc.local(name))
          widest ? acc.with_local(name, widest) : acc
        end
      end

      # `scope` in a match frame of the same body and parameters that holds no answer yet. A frame keeps what its scans
      # answered ({MatchRebinding::Frame}), and a scan reads the types a lookup's argument has in the asking scope,
      # which the pass floors: with `@unit` read as `Dynamic[top]`, `cell[@unit]` is no known match, where the walk
      # reads a Regexp and finds one. On one frame the first to ask would answer for both.
      def own_frame(scope)
        frame = scope.match_frame
        frame.nil? ? scope : scope.with_match_frame(frame.body, frame.parameters)
      end

      # `entry` with what a pass over `regions` (a loop's body and predicate) may change unknown: every instance
      # variable, class variable and global it binds, and every local a region writes or mutates in place, read as
      # `Dynamic[top]`. From the bindings of the first pass a branch a later pass takes is dead (`m =~ re unless
      # first` under `first = true`), and so is one a called method's write opens, which is why the variables are
      # not asked what the region does to them. The match globals, `$_` and `$?` stay as `entry` binds them.
      def widened(entry, *regions)
        names = entry.ivars.keys + entry.cvars.keys + entry.globals.keys.reject { |name| special?(entry, name) }
        regions.each do |region|
          names.concat(LoopRebinds.local_writes(region, entry).first)
          names.concat(CapturedLocals.loop_content_mutations(region, entry).keys)
        end
        floor = DynamicOrigin.untyped(DynamicOrigin::ANALYZER_BUDGET_CUTOFF)
        names.uniq.reduce(entry) do |acc, name|
          CapturedLocals.local_name?(name) ? acc.with_local(name, floor) : CapturedLocals.bind(acc, name, floor)
        end
      end

      def special?(entry, name) = KEPT.include?(name) || entry.match_data_global?(name)

      # Issue #4089 — the bound of `StatementEvaluator#redo_back_edge` for a `redo` loop inside another: iterating at
      # every level multiplies the passes, so no `redo` scope is collected. Such loops are rare, so the bound is blunt
      # and asks nothing of the body about what it calls: {.widened} over the body, with `$~`, `$_` and `$?`
      # forgotten.
      def redo_bound(statements, entry)
        widened(entry, statements).forget_match_globals.forget_last_line.forget_last_status
      end
      private_class_method :body_pass, :unrecorded, :same_match_globals?, :pass_entry, :own_frame,
                           :special?
    end
  end
end
