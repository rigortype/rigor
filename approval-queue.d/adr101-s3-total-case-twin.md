# A total `case` over a lookup that can miss agrees with its `if` / `elsif` twin until #3773 S8

- **PR:** [#3988](https://github.com/rigortype/rigor/pull/3988)
- **Issue:** [#3773](https://github.com/rigortype/rigor/issues/3773)
- **Class:** open-choice
- **Precedent:** [#3817](https://github.com/rigortype/rigor/pull/3817)
- **Decided:** 2026-12-13

## Background

Slice S3 routes every certainty verdict through one gate, which declines where the value judged may be a lookup's
missing `nil`. One reader was on no list: `Narrowing.exhausted_when_case?`, which drops the `nil` of a `case` with no
`else` once its clauses cover the subject's type. Gating it for every subject added a false report to a correct
program:

```ruby
v = %i[a b].sample
r = case v when :a then 1 when :b then 2 end
r + 1 # call.possible-nil-receiver, although r is never nil
```

Its twin, `if v == :a then 1 elsif v == :b then 2 end`, reports nothing.

## Options and trade-offs

- **Decline for every total `case`.** It follows the rule for a marked subject to the letter, and adds the false
  report above.
- **Leave the reader out of the gate.** It adds no report, but `v = h[k]; case v when String then 1 end` goes on
  answering `1` for a missing key, where `if v.is_a?(String) then 1 end` answers `1 | nil`.
- **Agree with the twin.** Decline when the test that leaves the subject no value names a class, and keep the verdict
  when it is a literal or a range. It costs the missed `nil` of a literal total `case`: `v = h[k]; case v when 1 then 1 end`
  over a `Hash[Symbol, 1]` types as `1`, and a missing key answers `nil`.

## Decision

Agree with the twin. #3817 decided the same question for `if` (its finding 1 and D10): a reader that types the program
does not decline on a value computed from a lookup, because declining types the other arm into the program. `v == :b`
is such a value, so a `case` a literal completes keeps its verdict. Mixed patterns were measured rather than assumed:
`when String then … when :a then …` keeps the verdict and `when :a then … when Symbol then …` declines, each as its
twin does.

The verdict also stands where a clause matches `nil` (`when String … when nil …`). The class twin of that shape does
report, but no run of the `case` matches nothing, so declining would type a `nil` that never occurs.

Row L2 follows from this: a `case` drops its subject's doubt only when the doubt is the lookup's own or a copy's, and
only past an `else`, since a total `case` may have dropped its `nil`.

## To undo

Remove `Narrowing.miss_exhausts?` to decline for every total `case`, or the gate's question in
`Narrowing.exhausted_when_case?` to leave the reader out. #3773 S8 replaces the literal half: a comparison's miss
answer is then known, so both the `case` and its twin decline.
