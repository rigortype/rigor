# The head of a loop that rebinds the match globals reads them as `Dynamic[top]`, not `String?`, and one that may leave a rescue reads `$?` unbound

- **PR:** [#4346](https://github.com/rigortype/rigor/pull/4346)
- **Issue:** [#1375](https://github.com/rigortype/rigor/issues/1375)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

A `while` / `until` predicate and body, and a `for` body, kept whatever the scope before the loop bound for `$~`, `$1` and the other match globals, and for `$?`. A second pass runs after the first one's body, so a body that matches read a stale `String` (or a stale `nil`, which reported `undefined method 'upcase' for nil` on a loop Ruby runs), and a body that may leave a rescue read a stale `Process::Status` ([#1439](https://github.com/rigortype/rigor/issues/1439)). Issue #1375's acceptance asks for the head to read `String?`. The issue also names the problem with that: a loop that carries its own match from one pass to the next (`return [] unless s =~ /(\d+)/; while ok; out << $1.upcase; ok = rest.shift =~ /(\d+)/; end`) would then draw `call.possible-nil-receiver` on a read that is never nil. Which of the two the head reads is a choice the issue left to the fix.

Two more things the issue did not settle were decided with it. How the loop is found to rebind them: by evaluating one pass or by scanning the body for matchers. And what the pass starts from: a branch only a later pass takes (`items[i] =~ /(z)/ unless first` under `first = true`) is dead from the first pass's bindings.

## Options and trade-offs

- **`String?` at the head**, as the issue's acceptance reads. It reports a first-pass read that is in fact nil (`return if s =~ /(\d+)/; until …; $1.upcase; …`), and it reports every carried-match loop, which is correct Ruby. Rigor ranks the second cost above the first.
- **`Dynamic[top]` at the head** (taken). No report on either shape: the carried match stays quiet, and so does the genuinely nil first-pass read, which reported before this change. `$?` has no nilable binding to fall back on, so the same floor for it is "unbound", which reads `Dynamic[top]` like any `$?` the analyzer has not seen set.
- **A syntactic scan for matchers in the body** instead of an evaluated pass. Cheaper, but it has to restate the whole rule for what rebinds a match global (a block's own frame, a kept block, a lookup with a pattern argument, a callee), and where the two readings drift the head is wrong in one direction or the other. The evaluated pass asks the rules that already decide it for a statement.
- **The pass from the head as bound, or from a widened head.** From the bound head a flag-guarded match is dead and the head stays stale. The pass therefore starts with every local the predicate or body writes or mutates, and every bound instance variable, class variable and global, read as `Dynamic[top]`. The cost is a head given up where a precise binding would have shown the match cannot run.

## Decision

The head keeps a narrowed match global, or a bound `$?`, only when one evaluated pass over the loop, from the widened head, returns to it with that binding unchanged; otherwise each bound match global reads `Dynamic[top]` and `$?` is unbound. This departs from the wording of #1375's acceptance (`String?`) and follows its stated concern, on the false-positive discipline of [ADR-0](../docs/adr/0-concept.md): a head read that reports on a correct loop costs more than a quiet one on a wrong loop. It is the reading [ADR-139](../docs/adr/139-control-flow-edges-from-source-scopes.md) gives a rescue clause, which reads every name the body moved as untyped because the clause is entered from more points than the walk models; that ADR does not cover a loop's back edge, so this entry names no precedent. The two most recent merged changes to how the match globals are read, [#4124](https://github.com/rigortype/rigor/pull/4124) and [#4142](https://github.com/rigortype/rigor/pull/4142), carried no queue entry, so neither is a ratified decision to follow.

The pass is unrecorded and runs out of reach of every jump sink, so it adds no diagnostic and moves no inferred return type. It runs only where the head binds `$?` or a match global to something other than `Dynamic[top]`.

The same PR gives a block body that holds a rescue the `$?`-unbound entry (#1439's block half), by a syntactic test, since a block's later runs have no back edge in the walk to evaluate.

## To undo

Replace `Scope#untyped_match_globals` with `Scope#forget_match_globals` in `Rigor::Inference::ReenteredSpecials.settle` to read `String?` at those heads: the carried-match examples in `spec/rigor/inference/reentered_specials_spec.rb` and the `LOOP-HEAD-1375` rows of `spec/integration/fixtures/regex_global_narrowing.rb` then report. To drop the reading altogether, remove the two `ReenteredSpecials` calls in `StatementEvaluator#loop_entry_scope` and `#for_body_entry`; the binding text is the loop paragraph of `docs/type-specification/control-flow-analysis.md` § "Regexp match-predicate narrowing" and the `$?` sentences of § "Rescue and subprocess globals". Four post-loop rows of `spec/integration/fixtures/case_eq_regex_match_globals.rb` moved from `Dynamic[top] | String` to `Dynamic[top]` with this and would move back.
