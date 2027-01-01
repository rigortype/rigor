# What is read out of a mutated slot value keeps its type, and only the reports are held back

- **PR:** [#4502](https://github.com/rigortype/rigor/pull/4502)
- **Issue:** [#3109](https://github.com/rigortype/rigor/issues/3109)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2027-01-01

## Background

After `h[:k] ||= [1]; h[:k] << "s"` the slot's type still reads `Array[1]`, so `h[:k].last.upcase` was reported although Ruby runs it. The issue asks for the slot to be dropped or widened, as a local's contents are. A mark on the slot already held back reports on conditions, and the specification let other reports stand.

## Options and trade-offs

- **Widen the slot by the mutation's argument.** The type becomes honest. Every type computed from the slot changes with it, which can add reports on correct programs, and a mutation in a block, a helper or an alias needs an answer too.
- **Decline every call report on a marked slot.** Simple, but `h[:k].lst` is a true report whatever the array holds, and it would go.
- **Decline only on what is read out of the slot's value.** No type or message changes, and no report is added but `suppression.unused`, an info row on a `# rigor:disable` comment that silenced a report now held back. Three kinds of true report are lost:
  - on an element, where the new contents are like the old;
  - on any expression that merely mentions the slot, even where its class is plain (`ArgumentError.new("bad #{h[:k]}").mesage`, `[h[:k], 5].nope`, `h[:k].size / 0`);
  - on what is read out of a sibling slot of the same Hash (`h[:j].last.upcase` after `h[:k] << "s"`).

## Decision

The third: a false report on a correct program outranks a lost true one (ADR-5), and the marks for guarded `in` clauses ([#4327](https://github.com/rigortype/rigor/pull/4327)) and value captures ([#4382](https://github.com/rigortype/rigor/pull/4382)) made the same choice. A type that says nothing of the contents is left out, so the reports after `h[:k] ||= []; h[:k] << x` stay. `def.return-type-mismatch` declines only on a call or a variable as the method's last expression: an `if` or `begin` may return something else beside the slot, so its reports stay, the false ones included. On eleven projects, `lib`, redmine, mastodon and rails among them, no row went.

## To undo

Revert the commit that adds `SlotContentsDoubt`.
