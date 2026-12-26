# A write on a whole receiver withholds the `nil` of a filled slot read into a local, and changes no type

- **PR:** [#4329](https://github.com/rigortype/rigor/pull/4329)
- **Issue:** [#4151](https://github.com/rigortype/rigor/issues/4151)
- **Class:** open-choice
- **Precedent:** [#3770](https://github.com/rigortype/rigor/pull/3770)
- **Decided:** 2026-12-26

## Background

A write on a whole receiver drops every `receiver[key]` narrowing on it, so the slot reads the declared value type again and `call.possible-nil-receiver` can fire on a slot that `||=` filled. The issue asked for those reports to go and left open what the slot should read instead.

## Options and trade-offs

- **Floor the slot to `Dynamic[top]`.** It removes more reports, and it adds some on correct code, because `Dynamic[top]` cannot be narrowed where the declared `T?` could. With `h: Hash[Symbol, (:low | :high)?]`, `h[:l] ||= :low; h.merge!({ o: :high }); x = h[:l]; return unless x; n = { low: 1, high: 2 }[x]; n.succ` reported a possible `nil` receiver on `n`; Ruby answers 2. A guard such as `x.foo if x.is_a?(String)` had its dead body checked.
- **Floor to the element type without its `nil`.** It reports programs where the write does store `nil`: with `o = { k: nil }`, `h[:k] ||= 0; h.merge!(o); x = h[:k]; y = x.nil? ? "none" : 1; y.upcase` reported `upcase` on `1`, while Ruby answers `"NONE"`.
- **Keep the recorded fact.** The slot goes on reading `0` after `h.merge!({ k: 5 })` stored 5, so conditions on it fold on a value the program replaced.
- **Withhold only.** The narrowing is dropped as before and the scope remembers the slot was filled; a local written from it takes the popped-element mark. No type changes, so the change can only remove rows. It reaches only a slot read into a local: a declared return, a ternary value and an instance variable written from the slot report as before.

## Decision

Withhold only. It gives up part of what a floor removes and adds no row, so there is nothing on correct code to accept. Keyed stores (`h.merge!({ k: nil })`) are remembered whatever they write until a literal-keyed argument is read as `[]=` is read ([#4321](https://github.com/rigortype/rigor/issues/4321)), and `default=` and `compare_by_identity` are remembered because their rows change no stored value. A lost report is preferred to a report on correct code.

## To undo

The examples named are in `spec/rigor/inference/indexed_narrowing/slot_write_spec.rb`.

- The whole decision: remove the `filled_read?` term from `StatementEvaluator#withheld_nil?`.
- Keyed stores and fills: remove `&& !writes.include?("adds")` from `SlotWrite.drops?`.
- Reconfigurations: add `reconfigures` to `EMPTYING_WRITES`.
- `compact!`: remove the `["nil"]` line from `leaves_filled_slot?`.
