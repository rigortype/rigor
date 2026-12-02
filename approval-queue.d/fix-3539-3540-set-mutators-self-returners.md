# A receiver or argument result read by name is a may-alias, which floors only gradually

- **PR:** [#3594](https://github.com/rigortype/rigor/pull/3594)
- **Issue:** [#3540](https://github.com/rigortype/rigor/issues/3540)
- **Class:** open-choice
- **Precedent:** [#2335](https://github.com/rigortype/rigor/issues/2335)
- **Decided:** 2026-12-03

## Background

Issue #3540 asked the alias floor to treat a call whose result is its receiver (`b = a.to_ary`, `b = a.each { }`) or
one of its arguments (`b = h.fetch(:k, a)`) as making `b` a second name for `a`'s object. The floor's scan reads the
AST with no receiver types, so it reads these calls by name on any receiver. But such a call may answer a new object:
a project class's `each`, `+@` on a frozen or chilled String, `capitalize` on a non-empty String, or `fetch` of a key
that is present. The first version of the PR floored the linked local as it floors a plain copy. Review round 1 found
that this puts findings on correct code. A literal String fell to `String`, so `s[0].upcase` reported. A remover on
the other name made a `HashShape`'s keys optional, so `h[:a].upcase` reported. That falsified the first version's
claim that recording an alias cannot produce a false positive.

## Options and trade-offs

- **Floor a may-alias as a copy.** This is the most precise reading where the alias is real. It puts
  `possible-nil-receiver` findings on correct programs, and false positives outrank everything (AGENTS.md).
- **Read only the identity names** (`tap`, `itself`, `freeze`). This leaves every false positive in #3540 in place.
- **Make the scan type-aware.** This is exact, but it changes the memoised per-body scan. It belongs to S1 (#3559).
- **Floor a may-alias gradually (taken).**
  - A target reached only through a link made by a name other than `tap` / `itself` / `freeze` floors gradually.
  - Its unknown store keeps no optional-key `HashShape`.
  - A class-level answer with no gradual part is replaced by the binding joined with `Dynamic[top]`.
  - A plain copy and `itself` / `tap` keep today's floors.
  - The callee write census has no gradual channel, so it reads only its old six names and no argument result.

## Decision

Gradual flooring. It removes every #3540 false positive and every round-1 repro. A true alias through a plain copy
still reports where Ruby raises (`g = h; g.delete(:a); h[:a].upcase`).

As a bonus, the old `to_a` / `to_h` false alias is fixed too (`b = box.to_h; box.clear; b[:a].upcase` reported on
master).

The cost is lost true positives where the may-alias was a new object:

- `a = [1]; s = a.to_set; s << "x"; a.last.bytesize` raises in Ruby, and is now silent.
- A callee that hands a receiver result to a writing helper still reports where Ruby's write did reach the caller's
  object.
- A project class's `each` result floors gradually after a mutator on the receiver.

The tables come from a Ruby identity oracle, not a hand list. The precedent is #2335's `to_a` / `to_h` / `to_s`, which
were always read by name.

## To undo

- Drop names from `CalleeWriteCensus::RECEIVER_RESULTS` / `ARGUMENT_RESULTS`. The oracle spec then names each form Ruby
  answers the receiver from, and the #3540 fixtures report again.
- Or remove `AliasMutationFloor.may_names`. The round-1 fixtures in
  `spec/integration/receiver_and_argument_results_spec.rb` then report again.
- The Known-limit pins in that file flip when the scan learns receiver classes, or when the census gains a gradual
  channel.
