# A statement list used as an expression keeps its type, and reports on it are withheld where that type may be a stale `nil` or `false`

- **PR:** [#4253](https://github.com/rigortype/rigor/pull/4253)
- **Issue:** [#4145](https://github.com/rigortype/rigor/issues/4145)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-30

## Background

`c = nil; (c = 5; c) + 1` reported `undefined method '+' for nil`: the typer reads the last statement of a `(…)` or a `begin` from the scope the expression was entered from, before the list's own writes. The issue asks for the value after them.

## Options and trade-offs

- **Evaluate the list.** This gives the value. It added false reports in four review rounds, from a stale entry scope or from a literal the list built and a later call changed.
- **Read the value as untyped.** An unknown passes guards the old type did not. Even limited to an old type of `nil` or `false`, it gave 225 of 1,217 programs that run a report `master` does not give.
- **Keep the type and withhold the reports, on every stale list.** It adds no report and clears 34 false ones in the spec's programs. It also takes away 23 of the 27 true reports in the reviewer's set.
- **Keep the type and withhold the reports only where it is `nil`, a union with `nil`, or `false`.** It adds no report, clears 33 of those 34 and takes away 3 of the 27 true ones. The last of the 34, `puts(1) if (c = 5; c) && c`, is a condition that is always true. Counting an unknown type as well would lose true reports on ordinary `begin` blocks, `x ||= begin; y = [1]; y << 2; y; end; x.zork`.

## Decision

The last option. The typer records the doubt on the list's node when it types the list as `nil` or `false`, and a rule reads that record; the question types nothing. A list typed more than once, from different scopes, is in doubt once one typing gave `nil` or `false`, so the answer does not depend on the order of the typings.

The alternative was to let the last typing decide. It keeps more true reports where the list writes the `nil` itself: it took away 2 of the reviewer's 27 and 7 of the 26 in the spec's older programs, against 3 and 24 here. Of the 1,217 programs that run, 8 more keep a report. One of the 8 is stale, `c = (ARGV.join if ARGV.size > 1); x = [1].map { (c = 'a'; c) }.first; x.nil? ? x.foo : 1`. The maintainer chose marks over a change of type; the limit to `nil` and `false` is the choice made here. False reports stay where one class replaces another, `c = 1; (c = 'a'; c).upcase`, where a lambda the expression calls holds the list, and where the list changes a value through a call or another object, `l = []; (push(l); l.first) + 1`. True reports go where some typing of the list gave `nil` or `false`: the old value, or one the list writes itself, as in `c = 5; [(c = nil; c)].last.nope`; and also on a value whose class the list does not decide, `[(c = 5; c)].zork`. One such report was pinned before: `n = 1.to_s; if (n = 1.to_s; n == nil)`, always false in Ruby too. The five controls of that form in `always_truthy_condition_collector_spec.rb` now expect no report, and five beside them pin that `(n == nil)`, without the write, keeps its own. A second one was pinned too: a method called on parentheses that first set a flag and then pick a value by it, `c = true; (c = false; c ? name : 1).upcase` with `nil` passed for `name`. Ruby raises there, and line 57 of the program in `parameter_inference_check_walk_spec.rb` now gets no report. The same list written to a local first, `x = (c = false; c ? name : 1); x.upcase`, is still reported.

Unlike the other reasons of a mark, this one also covers a value built from the list, `[(c = 5; c)].last + 1`.

The line budget of `lib/rigor/scope.rb` goes from 3400 to 3500. #4338 adds 16 lines and this change 28 (the table, its record and its two questions), which makes 3,410. They stay in `Scope` because the other side tables are declared, stored and read there.

## To undo

Let `SequenceDoubt.record` in `lib/rigor/inference/sequence_doubt.rb` return the type and record nothing. The issue's false report comes back, and 23 examples fail: sixteen of `spec/rigor/inference/sequence_doubt_spec.rb`, the five controls named above, whose expectation goes back to one report, the one for line 57 of `parameter_inference_check_walk_spec.rb`, which reports again, and the one of `spec/integration/incremental_sequence_doubt_spec.rb`. The file, its two calls in `ExpressionTyper`, the `sequence_doubts` table of `Scope`, the `:sequence` row of `DECLINING_RULES` and those specs can then go. The `:redo` and slot marks do not depend on it.
