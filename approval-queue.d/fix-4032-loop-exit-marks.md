# A lookup stored in a `while` / `until` body withholds condition reports after the loop, and the loop's types stay as they were

- **PR:** [#4354](https://github.com/rigortype/rigor/pull/4354)
- **Issue:** [#4032](https://github.com/rigortype/rigor/issues/4032)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

A loop binds each name its body rebinds without the ADR-101 optimistic-read mark, so a lookup stored in the body reads as proof that the value is there: `v ? :hit : :miss` after the loop types `:hit`, and a condition built on it is reported. #4032 asks for the type. The change goes into a patch release, which may remove reports and must add none.

## Options and trade-offs

- **Give such a name the report doubt (taken).** Bindings keep their types and marks. Only `flow.always-truthy-condition` and `flow.unreachable-clause` ask for the doubt, so no report is added. It does not fix the type: `v ? :hit : :miss` still reads `:hit`, and the rules that read the type still report on it. #4032 stays open for that.
- **Carry the mark across the loop's edges (rejected for a patch release).** It fixes the type, and it makes the `nil` of a lookup visible to `call.possible-nil-receiver` when a later join meets it, so correct programs that were silent report, in seven loop shapes:
  1. `v = s.h[:zzz] || 0` stored in the body.
  2. `v = s.h[:a]; next unless v; v = v.succ` in the body.
  3. `v = s.h[:zzz]`, then a loop whose body always runs and always stores `s.int`.
  4. The same with `until done`.
  5. A plain read, `v = s.h[:a]`, stored in the body.
  6. A test of `v` at the top of the body, the lookup stored last, the loop ended by a flag.
  7. An index walk: `while i < items.size`, a test of `v`, `i += 1; v = items[i]`.

  A rough syntactic count over 916 survey files found 646 loops. Shape 1 is written in 9 of them, shapes 2 to 4 in none, a plain read in 197. The variable is tested for `nil` after the loop, in the same method, once, for a plain read. That version is commit `df7862818` of the PR.

## Decision

The loop gives the report doubt. Of the 36 false reports the rejected version removes in a matrix of 11 loop forms, it removes the 27 that are conditions, and it adds none.

### Known limits

True reports are lost. Of 1,268 condition reports judged in a set of programs the adversarial review generated, 35 true ones (about 3%) and 85 false ones go. The doubt survives a guard and spreads to what is computed from the value:

```ruby
v = s.int
while s.flag
  v = s.m[:x]
end
return 0 unless v
x = v ? :a : :b
if x == :b        # never true in Ruby; reported before, not now
end
```

The same holds after `v ||= 0`, `raise … if v.nil?` or `v = v.to_s`, and where the loop's exit condition proves the value (`until v; v = h[:x]; end`).

They stay where the lookup or its copy is not seen: a chain of two or more copies whose types settle early (`v = a; a = b; b = s.h[:x]`); a `while` inside a block, tested after the block; a `for` with a copy or a `break` after the lookup; `v &&= h[:x]`; `v = while true; break h[:x]; end`; `case h[:x] in w` in the body; and `$v` and `@@v`.

## To undo

Revert the PR's commits. That removes `lib/rigor/inference/loop_report_doubt.rb`, its calls in `statement_evaluator.rb`, the spec, the specification paragraph and the changelog fragment, and this entry.

Tested on a scratch clone: reverting the PR's commits leaves the tree identical to the one before them.
