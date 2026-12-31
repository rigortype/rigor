# frozen_string_literal: true

require "prism"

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
    module LoopHeadDoubt
      module_function

      # `head`, the scope a loop is entered with, marked for the `regions` that run again: its body, and the predicate
      # of a `while` or `until`.
      def apply(head, *regions)
        regions.compact!
        head = doubt_match_globals(head) if head.match_globals_bound? && matches?(head, regions)
        LastStatus.doubt_reentered(head, *regions)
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
      private_class_method :doubt_match_globals, :matches?, :matching_closure?
    end
  end
end
