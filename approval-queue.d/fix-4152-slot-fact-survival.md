# A slot narrowing that unfollowed code may have made stale keeps its type, and only constant-condition reports on it are withheld

- **PR:** [#4353](https://github.com/rigortype/rigor/pull/4353)
- **Issue:** [#4152](https://github.com/rigortype/rigor/issues/4152)
- **Class:** open-choice
- **Precedent:** [ADR-101](../docs/adr/101-optimistic-carrier-branch-elision.md)
- **Decided:** 2026-12-26

## Background

After `h[:k] ||= 0` the slot reads `0`. Code that never names `h` as its receiver or bare argument can still write the
slot: `f(c ? h : {})` ([#4152](https://github.com/rigortype/rigor/issues/4152)), or `o[:a][:k] = 1` after `h = o[:a]`
([#4144](https://github.com/rigortype/rigor/issues/4144)). Rigor then reported `if h[:k] == 1` as always falsey where
Ruby takes the branch. #4152 asks only for that report to go. #4144 also expects the write to floor the slot, as a
write through a direct alias does, and this entry decides against that part.

## Options and trade-offs

- **Floor the slot to `Dynamic[top]`** at each such use, as a bare hand-off already does. The floor opens the other arm
  of every test on the slot. After `h[:k] ||= 0; log(c ? h : {})`, the lines `y = nil; y = 1 if h[:k]; y.succ` then
  report a possible `nil` receiver, and Ruby never sees one. It trades one false report for another.
- **Floor the slot only where an analysis of where `h` came from says the code can reach it.** This was built. The
  analysis has to be exact, since each needless floor can add the report above, and it was not:
  `h = o.inject({ a: 1 }) { |a, _| a }` is a new Hash, the analysis tied it to `o`, and `log(o)` then produced the
  possible `nil`. `invert` and `sum({}) { … }` broke it in the same way.
- **Keep the type and withhold the report.** The slot is marked, the mark follows the value into the variables written
  from it, and only `flow.always-truthy-condition` and `flow.unreachable-clause` read it. No report can be added,
  because no type changes. The cost is on the other side. A true constant-condition report is lost where the code did
  not write the slot (`f(h.dup)`, `f(h.keys)`), and a false report of another kind stays: an undefined method on the
  class the slot had, a possible `nil` on it, or a report behind an arm the stale value chose.

## Decision

Keep the type and withhold the report. A false report costs more than a lost true one, and this is the only option of
the three that cannot add one, so its trigger may be a short syntactic rule. ADR-101 already separates the two kinds of
reader for an optimistic lookup: a doubt can silence a report while the type stands. This mark goes one step further
than that precedent, since here the kept type may be wrong and not only too narrow, and ADR-135 asks for a floor in that
case. The type specification records it as a known deviation.

## To undo

To report again on such a slot, delete the `ReportDoubt.doubtful?` clause from the `:report` branch of
`CertaintyGate.doubtful?`, which other marks share, and the `ReportDoubt.doubtful_within?` line from
`AlwaysTruthyConditionCollector`; the marks then have no reader and can go with `ReportDoubt`. To floor the slot instead,
replace `scope.with_report_doubt(ref)` in `DoubtTrigger.mark_slots` with a `with_indexed_narrowing` of
`SlotNarrowingEscape.floor`. Six examples of `spec/rigor/inference/slot_narrowing_escape_spec.rb` then fail, "changes
no type, and adds no possible `nil`" with the two reports the options above name among them; the others pin the kept
type, or a mark that no longer reaches a local or an operand. Nothing else depends on the marks yet.
