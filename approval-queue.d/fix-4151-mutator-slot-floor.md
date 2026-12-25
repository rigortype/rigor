# A write on a whole receiver floors a slot narrowing only where dropping it would report a filled slot

- **PR:** [#4329](https://github.com/rigortype/rigor/pull/4329)
- **Issue:** [#4151](https://github.com/rigortype/rigor/issues/4151)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

A write on a whole receiver dropped every `receiver[key]` narrowing on it, so the slot read the declared value type and could report a slot the program had filled. A floor to `Dynamic[top]` is also an entry in the narrowing table, and it takes part in joins and replaces a declared type that was never nilable. The issue left open how widely to floor, and which way the writes go whose object-effects row does not say what they leave at one key.

## Options and trade-offs

- Floor on every write not proven to empty or replace the slot. Review found reports this adds on correct code: a slot whose fact may itself be `nil`, and a slot whose declared element is never `nil`.
- Floor only where the fact cannot be `nil` and the element read may be. Elsewhere the write drops the fact, as before.
- `Hash#merge!`, `#update`, `#store` and `Array#fill` rows list `adds` with `rewrites`. Dropping on them keeps the reports for a `nil` argument and keeps reporting `h.merge!({ z: 1 })`, which is correct code. Reading a literal-keyed argument as `[]=` is read would keep both and is new precision ([#4321](https://github.com/rigortype/rigor/issues/4321)).
- `default=` and `compare_by_identity` list `reconfigures`. Dropping on them reports `h.default = 3` on correct code.

## Decision

The narrower floor, with keyed stores, fills and reconfigurations floored. After `h[:k] ||= 0` on a `Hash[Symbol, Integer?]`, `h.merge!({ k: nil })`, `h.update(k: nil)` and `h.store(:k, nil)` no longer report `h[:k].succ`; Ruby raises. A floored slot also stops reporting a wrong method, and a later `h[:k] &&= nil` on it stays silent. A lost report is preferred to a report on correct code.

## To undo

All in `lib/rigor/inference/indexed_narrowing/slot_write.rb`; each flips the examples named for it in `spec/rigor/inference/indexed_narrowing/slot_write_spec.rb`.

- The whole floor: have `settle` drop every fact of the receiver.
- A fact that may be `nil`: remove the `value_may_be_nil?(fact)` condition from `settle`.
- A never-`nil` element: remove `element_may_be_nil?` from `settle`.
- Keyed stores and fills: remove `&& !writes.include?("adds")`.
- Reconfigurations: add `reconfigures` to `EMPTYING_WRITES`.
- `compact!`: remove the `["nil"]` line from `leaves_filled_slot?`.
