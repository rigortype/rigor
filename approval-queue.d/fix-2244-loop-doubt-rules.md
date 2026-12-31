# The mark a loop puts on a global or class variable also withholds three rules no other mark stops

- **PR:** [#4491](https://github.com/rigortype/rigor/pull/4491)
- **Issue:** [#2244](https://github.com/rigortype/rigor/issues/2244)
- **Class:** open-choice
- **Precedent:** [ADR-101](../docs/adr/101-optimistic-carrier-branch-elision.md)
- **Decided:** 2026-12-31

## Background

Each reason a report mark carries lists the rules that decline on it. The marks before this one list at most the undefined-method, possible-`nil`, argument-type and return-type rules. A value from before a loop also gives false reports by three others: `$z = 0; for i in 0..1; puts 10 / $z if i > 0; $z = 2; end` is reported as always raising `ZeroDivisionError`, and Ruby prints 5. A wrong arity and a `raise` of a non-exception come about the same way.

## Options and trade-offs

- **Leave the three out**, as the other marks do. Less code, and those false reports stay.
- **Add them to the `:loop` row alone.** One line in each rule. The other reasons' rows stay as they are, so no report changes for them.
- **Add them to every row.** The same false reports exist for some of the other reasons, but that is outside this issue and would withhold reports nobody has measured.

## Decision

The second. The rules read the variable's type as the others do, so nothing sets them apart for a reader who meets the false report. `call.block-not-accepted` and `def.method-visibility-mismatch` still report over a marked name.

## To undo

Remove the three rule names from the `loop:` row of `ReportDoubt::DECLINING_RULES` and the `ReportDoubt.declines?` calls in `always_raises.rb`, `wrong_arity.rb` and `raise_non_exception.rb`. The three examples named after the rules in `spec/rigor/inference/loop_head_doubt_spec.rb` fail.
