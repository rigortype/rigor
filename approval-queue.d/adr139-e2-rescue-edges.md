# A rescue clause reads every name the body moved as untyped, with six consequences E2 accepts

- **PR:** [#3992](https://github.com/rigortype/rigor/pull/3992)
- **Issue:** [#3789](https://github.com/rigortype/rigor/issues/3789)
- **Class:** open-choice
- **Precedent:** [ADR-139](../docs/adr/139-control-flow-edges-from-source-scopes.md)
- **Decided:** 2026-12-13

## Background

ADR-139 R2 enters a rescue clause with what every raise source of the body agrees on, and `Dynamic[top]` for the
rest. Slice E2 builds that for rescue clauses and rescue modifiers. The ADR left #2493's `buf` to E2, and its text did
not say what happens to a constant's narrowing, to the match variables and `$_`, to the readers other than
`rigor check`, or to true positives that some fixtures pinned.

## Options and trade-offs

- **#2493's `buf`** (`buf = ""; begin; buf << "x"; Integer(s); rescue; buf; end`): read `Dynamic[top]` as R2 says, or
  keep master's `String` through a content rule of its own. The second keeps a name scan for one carrier.
- **A constant's narrowing:** `Scope` holds no binding for a constant, so the identity test drops `return unless LIMIT`
  whenever the body tests `LIMIT` again. Keeping it while every source holds the guard's own record costs one more
  comparison and cannot outlive a rebind, because a rebind drops the record.
- **`$~`, `$1` and its kind, and `$_`:** let them follow R2 as any other global, or exempt them and keep the value they
  had before the `begin`. The exemption keeps a wrong value: where `s =~ /(b)/` narrowed them and the body then runs
  `t =~ /z/`, master's clause kept the first match, and Ruby reads the second.
- **Readers off the check path** (`type-of`, the language server, parameter inference, sig-gen, the scanners): one entry
  for every reader, a split by reader, or the split #1837 made. One entry brings back #1837's false positive, a
  `possible-nil-receiver` inside a callee whose parameter an arm passes a written local to. A split by reader is a
  change of its own, #3989.
- **A mutation inside an operand** (`work(fill!(xs), s)`): an operand call applies no effect (#1257), so the identity
  test keeps `xs` at `[]`. Leave the false positive to #1257, or keep master's content scan beside R2 until then.
- **Lost true positives:** a join at the clause would keep them and report values no raise carries (#1397).

## Decision

`buf` reads `Dynamic[top]`. A constant's narrowing survives on its guard record. The match variables
and `$_` follow R2: they read `Dynamic[top]` where the body may have matched or read a line, and keep their type where
it did not. The readers off the check path keep #1837's split, so `type-of` can print a type that `check` withholds
until #3989 lands. Master's content scan stays as a supplement (`ClauseContentFloor`) that goes away with #1257. The
lost true positives are accepted, `rebinding_paths.rb`'s `rescue_clause` among them, as ADR-139's Consequences already
say. This follows the ADR's order of costs: a withheld value reports nothing, and a kept one reported on correct
programs. All of this holds at statement level: an operand-position clause keeps master's typing, after review report 5,
and #TBD-operand takes it up.

## To undo

Revert the pull request: the two edges then read `ClauseWidening`'s scan again, and the false positives of #2691 and
#2806 return. To undo one choice, change `Scope#keep_raised_constants` for the constants or
`StatementEvaluator#raised_entries` for the other readers. Slice E3 reuses `Scope#at_raise_edge`.
