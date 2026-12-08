# A method-chain fact survives a re-read of a core reader on a direct read of its object-effects row

- **PR:** [#3838](https://github.com/rigortype/rigor/pull/3838)
- **Issue:** [#3807](https://github.com/rigortype/rigor/issues/3807)
- **Class:** open-choice
- **Precedent:** [ADR-135](../docs/adr/135-mutable-value-floor.md)
- **Decided:** 2026-12-09

## Background

#3807 asks that re-reading a narrowed chain (`return unless o.r.is_a?(String); x = o.r; s = o.r`) stop dropping
the narrowing, and leaves the rule open: keep on the reader's own call with exceptions, or let a purity or
`attr_reader` signal decide. The lane's brief chose the second and named three signals: object-effects purity,
`attr_reader` discovery, and `%a{pure}`.

For a core reader, no engine seam read a row of the object-effects table (`data/effects/object_effects.yml`):
every consumer read a named projection, pinned as a selector list in `spec/fixtures/object_effects/`.

An earlier form of this entry also queued an RBS attribute proof. The first head of the PR kept the fact across a
name the class defines with no `def` when the owner's RBS declared it with an `attr_reader` or `attr_accessor`
member. Review withdrew it. The discovery tables record an `attr_*`, a `define_method`, an alias and a delegator
alike, as a name with no body, and an RBS member says nothing about which the source wrote or about a macro, a
mixin hook or an `inherited` hook that redefines the name after it (`attr_reader :r; include Tracker`, whose
`included` runs `base.define_method(:r)`). The fact was kept across a call that answers another value. A body-less
name now proves nothing, and only `%a{pure}` on every overload keeps the fact across one. No decision of that kind
remains in the PR.

## Options and trade-offs

- **A new projection.** Follows the existing consumers, but pins about two hundred selectors as a list, which is
  the new reader list the batch's plan forbids.
- **Read the row.** `ChainReadStability.core_reader?` asks `ObjectEffects::TABLE.row` whether the row is
  `receiver: [reads]` and nothing else and who owns it, and asks the effect catalogue for an empty, non-mutating
  entry. No list is kept, and a row added later is read as it is written.

## Decision

Read the row. The coordinator accepted it on PR #3838. Reading a row is what ADR-135 WD2 plans for the table; this
is the first seam to do it, and `docs/internal-spec/effect-summaries.md` § "The object-effects table" says so. The
fit is close: the ADR plans the read, and leaves which seam does it first to a later slice.

## To undo

Replace `core_reader?`'s `TABLE.row` query with a projection and pin it in `spec/fixtures/object_effects/`; restore
the "No seam reads a row" sentence in `effect-summaries.md`.
