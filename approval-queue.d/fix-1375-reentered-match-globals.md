# A match global or `$?` that a later pass of a loop may rebind keeps its type, and reports over it are withheld

- **PR:** [#4346](https://github.com/rigortype/rigor/pull/4346)
- **Issue:** [#1375](https://github.com/rigortype/rigor/issues/1375)
- **Class:** open-choice
- **Precedent:** [ADR-101](../docs/adr/101-optimistic-carrier-branch-elision.md)
- **Decided:** 2026-12-26

## Background

After `return if s =~ /(\d+)/`, the loop body `puts $1.upcase if i > 0; items[i] =~ /(z)/` is reported as calling `upcase` on `nil`. Ruby prints `Z`, because the second pass reads the body's own match. [#1439](https://github.com/rigortype/rigor/issues/1439) is the same for `$?`, which a rescued subprocess leaves `nil` for the next pass. Both issues ask for the type at the head to change: `String?` for `$1`, `Dynamic[top]` for `$?`.

## Options and trade-offs

Each was built and run over the same review programs, against master. "True reports lost" is out of 12 programs that raise in Ruby. The mark options were counted together with [#4296](https://github.com/rigortype/rigor/pull/4296), whose mark accounts for two of the reports removed.

| Option | Reports removed | Reports added on correct code | True reports lost |
| --- | --- | --- | --- |
| Read the globals as `Dynamic[top]` where an evaluated pass over the loop rebinds them | 82 | 34 | 4 |
| Keep the type, mark on the same evaluated pass | 97 | 0 | 5 |
| Keep the type, mark at every loop | 100 | 0 | 10 |
| Keep the type, mark where a scan of the loop finds a match | 87 | 0 | 6 |
| The same scan, widened as below | 95 | 0 | 6 |

- **The floor** adds reports because a test of an unknown value keeps both arms: `name = $1 ? "k" : nil; name.upcase` in such a loop then reports a possible `nil`. It adds 342 lines to `lib/`.
- **The evaluated pass** is the most exact trigger. It evaluates each loop once more, which allocates up to 29% more on eight nested loops, and needs 400 lines.
- **Marking always** costs nothing to decide and loses nearly every true report.
- **The scan** needs about 130 lines and no measurable time. It misses a match by a lookup or eval whose pattern or code the analyzer does not know.

Four ways to widen the scan were measured, each on ten false reports it missed. The half that knows the name, code or Regexp (`send(:match, …)`, `eval("…")`, `cell[/(z)/] = "q"`) removes seven and loses no true report. The half that does not (`item.public_send(name, 1)`, `eval(code)`, `out[item] = 1`, `row[item]`) removes two more, both by the lookup, and loses five true reports.

## Decision

The mark with the scan, widened by the known half alone. It adds no report, since no type changes, and removes more than the floor does. The loss is a true report on a read that the first pass already makes wrong, such as `$1.no_such_method` at the top of a loop that matches. The mark also outlives a `while` or `until`: a later match ends it where it is a condition, and a true report is lost where it is a statement, a value or in a block ([#4474](https://github.com/rigortype/rigor/issues/4474)). The types stay the first pass's, a known deviation the type specification records, and #1375 and #1439 stay open for them.

## To undo

Make `LoopHeadDoubt.apply` return `head`, and drop the `LastStatus.doubt_reentered` call in `MatchRebinding.block_entry`. The reports of master come back. The examples in `spec/rigor/inference/loop_head_doubt_spec.rb` that expect none fail. To read the globals as `Dynamic[top]` instead, bind each bound one so in `apply` rather than marking it; the examples under "a test on the group that the type closes" then fail with the reports this decision avoids.
