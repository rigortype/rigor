# frozen_string_literal: true

require "prism"

require_relative "../source/node_children"
require_relative "captured_locals"
require_relative "ensure_entry_doubt"
require_relative "last_status"
require_relative "match_rebinding"

module Rigor
  module Inference
    # Issues #1375, #1439 — the doubt a loop casts on the match globals and `$?` at its head. The body and a `while`
    # predicate run again after they ran, and what they bound then is not followed back to the head:
    # `line =~ /(\d+)/; for s in rest; puts $1.upcase if $1; s =~ /(z)/; end` reads `$1` as a String on every pass,
    # where the second reads what `s =~ /(z)/` left.
    #
    # No type changes. Where the loop may rebind them, the bound match globals take a `:match` {ReportDoubt} mark at
    # the head, and a bound `$?` a `:status` one where the loop may leave a rescue that found it nil. The question is a
    # scan of the loop, not a pass over it: the one a block's entry asks ({MatchRebinding.may_match?}), and the matches
    # it passes over ({MatchRebinding::Calls.past_scan?}). A lookup whose key may be a Regexp for all the analyzer
    # knows (`row[key]`) is no match by either.
    #
    # Issue #2244 — so with any other global and with a class variable the loop writes, which no fixpoint follows
    # ({LoopRebinds.names}): `$n = 0; while true; $n += 1; break $n if $n > 2; end`. A bound one takes a `:loop` mark at
    # the head, and past the loop ({.past}), where the type misses what a later pass or a `break` left. The question is
    # which names the loop's own code writes ({.writes}).
    module LoopHeadDoubt
      # The globals a program can write that have rules of their own.
      SPECIAL_GLOBALS = Set[:$_, :$~].freeze
      PLAIN_WRITES = Set[Prism::GlobalVariableWriteNode, Prism::ClassVariableWriteNode].freeze
      private_constant :SPECIAL_GLOBALS, :PLAIN_WRITES

      module_function

      # `head`, the scope a loop is entered with, marked for the `regions` that run again: its body, and the predicate
      # of a `while` or `until`.
      def apply(head, *regions)
        regions.compact!
        head = doubt_match_globals(head) if head.match_globals_bound? && matches?(head, regions)
        head = regions.reduce(head) { |acc, region| doubt_written(acc, region) } if variables?(head)
        LastStatus.doubt_reentered(head, *regions)
      end

      # `scope`, the one past a loop over `body`, with the mark on each bound name `body` writes.
      def past(scope, body) = variables?(scope) ? doubt_written(scope, body) : scope

      # `scope`, the one a loop's `predicate` leaves, with the mark on each name it writes whose type holds a literal
      # value: the predicate is walked once, so that is what its first run stored (`while ($x = list[i += 1])`).
      def past_predicate(scope, predicate)
        return scope unless variables?(scope)

        doubt_written(scope, predicate) { |type| Type::Combinator.widen_value_pinned(type) != type }
      end

      # Issue #4492 — `scope` with the match globals, and their marks, as `source` holds them.
      def with_match_globals_of(source, scope)
        return scope unless scope.match_globals_bound? || source.match_globals_bound?

        held = source.globals.select { |name, _| source.match_data_global?(name) }
        marks = source.report_doubts.select { |(_, name), _| source.match_data_global?(name) }
        bound = held.reduce(scope.forget_match_globals) { |acc, (name, type)| acc.with_global(name, type) }
        marks.reduce(bound) { |acc, (ref, reasons)| acc.with_report_doubt(ref, *reasons) }
      end

      def variables?(scope) = !scope.globals.empty? || !scope.cvars.empty?

      # `scope` with the mark on each bound name `region` writes, but for one {.seeded?}, or on those whose type the
      # block accepts.
      def doubt_written(scope, region)
        written = scope.match_frame&.loop_writes(region) || writes(region)
        written.reduce(scope) do |acc, (name, plain)|
          type = CapturedLocals.bound_type(acc, name)
          next acc if type.nil? || (block_given? ? !yield(type) : plain && seeded?(acc, name, type))

          acc.with_report_doubt([:reentered, name], :loop)
        end
      end

      # Whether `type` is what all the program's writes of `name` give it, the loop's among them. That holds of a name
      # written plainly alone: a global's seed leaves out `$g += 1`.
      def seeded?(scope, name, type)
        EnsureEntryDoubt.seed_of(CapturedLocals.variable_kind(name), name, scope) == type
      end

      # The class variables and ordinary globals written under `node`, in a block or lambda too but not in a `def`,
      # whose body runs only when it is called. Each maps to whether every such write is a plain one (`$g = v`).
      def writes(node, found = {})
        return found if node.instance_of?(Prism::DefNode)

        if CapturedLocals::NON_LOCAL_WRITE_NODES.include?(node.class) && ordinary?(node.name)
          found[node.name] = found.fetch(node.name, true) && PLAIN_WRITES.include?(node.class)
        end
        node.rigor_each_child { |child| writes(child, found) }
        found
      end

      def ordinary?(name)
        name.start_with?("@@") || (name.start_with?("$") && !SPECIAL_GLOBALS.include?(name))
      end

      # `Scope#doubt_match_globals` under refs of their own, so that dropping one takes no mark another rule set.
      def doubt_match_globals(head)
        names = head.globals.keys.select { |name| head.match_data_global?(name) }
        names.reduce(head) { |acc, name| acc.with_report_doubt([:reentered, name], :match) }
      end

      def matches?(head, regions)
        regions.any? do |region|
          MatchRebinding.may_match?(region, head) || MatchRebinding::Calls.past_scan?(region, head)
        end || matching_closure?(head)
      end

      # Whether the frame makes a closure that matches, by the types `head` has. `Scope#match_rebinding_closure?` keeps
      # the first answer for the whole body, and the head asks before the walk would: a key that is a Regexp only once
      # the loop has run (`cell[@unit]`) would then be none for the walk too, which forgets a binding on the answer.
      def matching_closure?(head)
        frame = head.match_frame
        !frame.nil? && frame.closure_matches_now?(head)
      end
      private_class_method :doubt_match_globals, :matches?, :matching_closure?, :variables?, :doubt_written, :seeded?,
                           :ordinary?
    end
  end
end
