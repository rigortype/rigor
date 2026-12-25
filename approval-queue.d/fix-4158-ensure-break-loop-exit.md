# Past an endless loop with a `break` in an `ensure`, every name the loop writes reads untyped

- **PR:** [#4264](https://github.com/rigortype/rigor/pull/4264)
- **Issue:** [#4158](https://github.com/rigortype/rigor/issues/4158)
- **Class:** open-choice
- **Precedent:** [#4098](https://github.com/rigortype/rigor/pull/4098)
- **Decided:** 2026-12-25

## Background

The issue asks that such a `break` carry every state the protected body can stop in. The scope the engine
records there does not say which of those states a name is in, and no union it can build today is both
complete and free of values Ruby cannot reach.

## Options and trade-offs

- Read the written names as `Dynamic[top]`, as the `loop do` form already answers. Every false positive on
  the issue's shapes goes away. Every type-based true positive after such a loop goes too, for any name the
  loop writes, including one written outside the protected body: the independent review found three shapes
  where the engine reported a possible `nil` and Ruby does raise.
- Keep the continuation's join (pre-loop, body end and arms). It keeps some precision, but misses the state
  at the protected body's entry and adds the pre-loop value where Ruby cannot reach it, which made
  return-type, argument-type and possible-nil rules report on running programs.

## Decision

Untyped. False positives outrank precision, and the review's scan of the survey checkouts, Rigor's `lib` and
`references/ruby/lib` found no literal-endless loop with a `break` under an `ensure`. The `loop do` form's
answer is the model: #4098 keeps its floor past a `break`. Precision returns with
[#3106](https://github.com/rigortype/rigor/issues/3106).

## To undo

Delete the `return floor_ensure_rebinds(...)` line of `EndlessLoopExit.apply` and the
`EndlessLoopExit.floor_ensure_rebinds` line of `StatementEvaluator#untracked_loop_exit`, then run
`UPDATE_SNAPSHOTS=loop_entry_exit bundle exec rspec spec/integration/precision_snapshot_spec.rb` and move the
`Dynamic[top]` assertions of `spec/integration/fixtures/loop_entry_exit.rb` back to what the engine answers.
Done on the branch: the snapshot spec passes after the re-record, and the fixture reports the issue's
`condition is always falsey` rows again. The `untracked_loop_exit` cause, `floor_ensure_rebinds` and
`break_in_ensure?` can then be removed.
