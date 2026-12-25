# A keyed or filling store and a lookup reconfiguration floor a slot narrowing, even where Ruby then reads nil

- **PR:** [#4329](https://github.com/rigortype/rigor/pull/4329)
- **Issue:** [#4151](https://github.com/rigortype/rigor/issues/4151)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

A write on a whole receiver now floors each `receiver[key]` narrowing to `Dynamic[top]` and drops it only where the write is proven able to empty or replace the slot. The object-effects rows do not say what two kinds of write leave at one key, so the issue left open which way they go.

## Options and trade-offs

- `Hash#merge!`, `#update`, `#store` and `Array#fill` rows list `adds` with `rewrites`. Dropping them keeps the reports for a `nil` argument and keeps reporting `h.merge!({ z: 1 })`, which is correct code. Reading a literal-keyed argument as `[]=` is read would keep both and is new precision ([#4321](https://github.com/rigortype/rigor/issues/4321)).
- `default=` and `compare_by_identity` list `reconfigures`. Dropping them reports `h.default = 3` on correct code.

## Decision

Both floor. After `h[:k] ||= 0`, `h.merge!({ k: nil })`, `h.update(k: nil)` and `h.store(:k, nil)` no longer report `h[:k].succ`, and `a.fill(nil)` no longer reports `a[0].succ`; Ruby raises in all four. So does `h["k"] ||= 0; h.compare_by_identity; h["k"].succ` without frozen string literals, which is now silent. A store of a non-`nil` value under a key that is not one literal also floors a slot that already records `nil`: after `h[:k] ||= 0; h[:k] &&= nil; h[key] ||= 2`, `h[:k].succ` is silent and raises for any other key. A lost report is preferred to a report on correct code.

## To undo

In `lib/rigor/inference/indexed_narrowing/slot_write.rb`, remove `&& !writes.include?("adds")` to drop on keyed and filling stores, or add `reconfigures` to `EMPTYING_WRITES` to drop on a reconfiguration. Each flips the examples named for those writes in `spec/rigor/inference/indexed_narrowing/slot_write_spec.rb`.
