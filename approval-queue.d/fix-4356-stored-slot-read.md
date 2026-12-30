# A store into a slot withholds the `nil` of the next read into a local, and changes no type

- **PR:** [#4443](https://github.com/rigortype/rigor/pull/4443)
- **Issue:** [#4356](https://github.com/rigortype/rigor/issues/4356)
- **Class:** open-choice
- **Precedent:** [#3770](https://github.com/rigortype/rigor/pull/3770)
- **Decided:** 2026-12-31

## Background

A plain store into a literal slot drops its narrowing, so the slot reads the declared value type again and `call.possible-nil-receiver` fires on `x = h[:k]; x.succ` right after `h[:k] = 1`. The issue asked for the slot to read `Dynamic[top]` after such a store.

## Options and trade-offs

- **Read `Dynamic[top]`.** It also quiets a slot read in place or returned. `Dynamic[top]` cannot be narrowed where the declared `T?` could, so a guard on the value can then fold or check differently and add a report on correct code.
- **Record the stored value's type.** It states something new about every store, and conditions on the slot would fold on it.
- **Record the filled entry.** The slot keeps its declared type and only a local written from it has its `nil` withheld. It can only remove rows, and reaches only a slot read into a local.

## Decision

Record the filled entry, the mechanism already used after a write on the whole receiver. A lost report is preferred to a report on correct code.

What is lost: after a plain store, a later `h.store(:k, nil)`, `h.merge!({ k: nil })` or `h.update(k: nil)` goes unreported (with `&&=` after it too), as it already does after `||=` since [#4329](https://github.com/rigortype/rigor/pull/4329), and so does `a.fill(nil)`. A value read optimistically (`xs.first`, or a slot of `h[:j], h[:k] = xs` on an `Array[T]` that may be short) is stored as its type says, without a `nil`. A call that empties the receiver through another handle (`h.tap(&:clear)`, a second run of a block that reads and then clears) is not seen either.

## To undo

Revert the pull request. Removing the `SlotWrite.stored_slot` call in `IndexedNarrowing.invalidate_indexed_write` turns the recording off.
