# The references ledger names a lookup it cannot close by the WD4 code for its cause, and reads signature words as unparsed

- **PR:** [#3697](https://github.com/rigortype/rigor/pull/3697)
- **Issue:** [#3567](https://github.com/rigortype/rigor/issues/3567)
- **Class:** open-choice
- **Precedent:** [#3687](https://github.com/rigortype/rigor/pull/3687)
- **Decided:** 2026-12-05

## Background

ADR-136 WD3 says a call row is bound only when every lookup from its receiver lands in the family and
`Reflection.method_definers(...).closed?` holds, and unresolved "with a reason" otherwise. It names the `site.*`
reasons for receivers, but not the reason a row carries when the receiver is typed and its lookup's candidate set is
not closed (a taint, a decline, a block `def`). WD4 lists `surface.open`, `surface.incomplete-hierarchy` and
`definer.unowned` as family-level refusals for rename. R2 left the words of `.rbs` files and rbs-inline comments with
no verdict for tier 2, and no WD4 code names a signature. Further readings were open: a receiver typed as an
instance of `Object`, `BasicObject` or `Kernel`, whose descendants no table records; a module outside the family
that defines the name and whose includer set is open; a module a descendant includes, which WD2's `H` (the
ancestors and descendants of `F`'s sides) leaves out; and, from the review of #3697, a receiver a descendant's
override produces (`make.label` where a subclass's `make` returns another class), which WD3 names no code for.

## Options and trade-offs

- **The lookup's reason.** One catch-all code says nothing a reader can act on. A new `site.*` code per taint grows a
  table the ADR says only grows with a fixture. WD4's own definitions already name each cause: `surface.open` for a
  removal, a rewritten surface or an unnamed mixin; `surface.incomplete-hierarchy` for a decline, a cut chain or a
  mixin a hook or an object extension may add; `definer.unowned` for a `def` no owner files. Using them at the row
  level makes the corpus's reasons line up with what rename will refuse on (`D8`, `g1` `surface.open`; `h5`, `h6`,
  `ty2` `surface.incomplete-hierarchy`; `h1`, `h3` `definer.unowned`).
- **Signature words.** A new `mention.signature` code, or `mention.unparsed`, whose WD4 row already covers "an
  untyped file, an `@rbs!` block". The second adds no code; R7 will type `sig/` edits.
- **`Object` receivers.** Treat as every project class (correct, and costly: every class's lookup), or as
  `site.unresolved-class` (the type stands for any class, which the tables cannot enumerate: most classes have no
  superclass edge to `Object`).
- **An open module outside the family.** Ignore it (A5b's shape: `[Item].each { |k| k.prepend(Shouting) }` is
  recorded nowhere, so `Item`'s set is closed and the call would read bound while Ruby calls `Shouting#label`), or
  refuse every bound and foreign verdict of the name while one exists.
- **A descendant's mixin.** Widen `H` to the project ancestors of the family's descendants (override-connected), or
  keep WD2's letter (the mixin's `def` is `definer.unowned`, a call landing on it `foreign` and left out). The
  coordinator decided the widening in the review of #3697: the descendants of an ancestor that does not define the
  name are still never read. `Object`, `Kernel` and `BasicObject` join `H` where the project defines the name on one,
  being every class's ancestors.
- **An overridable receiver.** A new `site.*` code, or `site.lower-bound-receiver`, whose meaning (the receiver's
  type is a lower bound of what runs) the shape is. How far to follow it: the receiver chain's links only (the fix
  round), or the receiver's value through locals, parentheses, branches, the rescue modifier and the writes of an
  instance variable in `self`'s class and its project ancestors. The second review found `x = make; x.label`,
  `(make).label` and an ivar written from an overridden `build` still bound (x1, x2, x4); the coordinator aligned the
  reading with #3701's: follow the value, downgrade where any written value holds a call a project descendant,
  includer or extender may override, and downgrade too where a read cannot be followed and the receiver is typed.
  The third review found the same class again in new spellings (wrapper hops, `send` on `self`, an ivar another
  object writes), as each round before it had. The coordinator replaced the precision with a coarse rule: a value
  that may come from `self` (a receiverless or `self.` call, `send`/`public_send`/`__send__`, `method(...).call`, an
  ivar read, through any local, wrapper or self-method hop) is a lower bound wherever `self`'s class or module has any
  project descendant, includer or extender that defines any method or writes any ivar; an ivar that
  `instance_variable_set` or an `instance_eval`/`instance_exec` block anywhere in the corpus writes is one too (a
  computed name, every ivar). The precise checks on other receivers stay, so the rule is a superset of the earlier
  rounds'; following an ivar's writes is gone.
- **Visibility.** The target's own visibility (the fix round), or the first entry for the name along the receiver's
  chain. The second review found a subclass's `private :label`, with no def of its own, read as public (v1); Ruby's
  ZSUPER method entry is that first entry, so it is read.

## Decision

The WD4 codes by cause, in that order of precedence, so a set with an unnamed mixin reads `surface.open` (`g1`);
`mention.unparsed` for signature words; `site.unresolved-class` for an `Object`, `BasicObject` or `Kernel` instance;
an open module outside the family that defines the name on its instance side makes every bound or foreign verdict
`surface.incomplete-hierarchy`; the widened `H`; `site.lower-bound-receiver` for an overridable receiver, so the
table gains no code. Each choice only moves a row toward unresolved or leaves it
out of the answer, which is the direction the false-positive rule allows, and every reason is one WD4 already
defines. The precedent is R0's corpus entry, which made the sidecar's shape by the same reading of the design
record.

## To undo

Change the precedence in `References::Lookups#unsure_reason`, the signature row in `References::Ledger#decide`,
`References::ReceiverClasses::ROOTS`, `References::Ledger#interceptors`, `References::Family#hierarchy_of` or
`References::ReceiverReads#overridable?`, with the
examples in `spec/rigor/references/ledger_spec.rb` and the binding text in `docs/internal-spec/language-server.md`
§ "References". The corpus's tier-2 reason check reads these codes.
