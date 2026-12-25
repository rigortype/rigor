# A statement list used as an expression reads as untyped when its last statement reads what the list wrote

- **PR:** [#4253](https://github.com/rigortype/rigor/pull/4253)
- **Issue:** [#4145](https://github.com/rigortype/rigor/issues/4145)
- **Class:** open-choice
- **Precedent:** [#3882](https://github.com/rigortype/rigor/pull/3882)
- **Decided:** 2026-12-26

## Background

`c = nil; (c = 5; c) + 1` reported `undefined method '+' for nil`: the typer reads the last statement of a `(…)` or a
`begin` from the scope the expression was entered from, before the list's own writes. The issue asks for the value after
them.

## Options and trade-offs

- **Evaluate the list.** This gives the value. It also added false reports in each of the four review rounds, from a
  stale entry scope or from a literal the list built and a later call changed.
- **Withhold the value when the last statement reads what the list may have written.** It cannot add a report, since the
  answer is the old type or an unknown. It gives up true reports such as the one on `c = 5; (c = nil; c).upcase`.

## Decision

The second option. Three choices inside it:

- A `when`, `in`, `else`, `rescue` or `ensure` arm keeps its old answer. Withholding it would make methods that end in a
  `case` untyped in `rigor sig-gen`.
- Any call, `yield` or `super` in the list withholds an instance, class or global variable or a match reference, since
  the called code may write it.
- A local handed to a call (`(check(v); v)`) keeps its old answer, as does one a stored closure or an `eval` writes.

On 32 one-line programs that raise in Ruby, 26 were reported before and 3 are now. The precedent also answered `Dynamic`
where the engine could not follow a change, for a different construct.

## To undo

In `type_of_sequence` of `lib/rigor/inference/expression_typer/sequences.rb`, delete the line that calls
`rewritten_read?`. The issue's false report comes back, and eight examples of
`spec/rigor/inference/statement_list_value_spec.rb` fail. Nothing else depends on the decision.
