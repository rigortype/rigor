# A method-chain fact survives a re-read of an attribute on the strength of its RBS `attr_reader` declaration, and of a core reader on a direct read of its object-effects row

- **PR:** [#3838](https://github.com/rigortype/rigor/pull/3838)
- **Issue:** [#3807](https://github.com/rigortype/rigor/issues/3807)
- **Class:** open-choice
- **Precedent:** [#2221](https://github.com/rigortype/rigor/pull/2221)
- **Decided:** 2026-12-09

## Background

#3807 asks that re-reading a narrowed chain (`return unless o.r.is_a?(String); x = o.r; s = o.r`) stop dropping
the narrowing, and leaves the rule open: keep on the reader's own call with exceptions, or let a purity or
`attr_reader` signal decide. The lane's brief chose the second and named three signals: object-effects purity,
`attr_reader` discovery, and `%a{pure}`. Two of them did not exist in the form the brief assumed.

The discovery tables do not say which names an `attr_reader` generated. An `attr_*`, a `define_method`, an alias and
a delegator are all recorded as a name with no body and an `OPAQUE` parameter envelope, so the source alone cannot
prove that `o.r` is an attribute read. And no engine seam read a row of the object-effects table
(`data/effects/object_effects.yml`): every consumer read a named projection, pinned as a selector list in
`spec/fixtures/object_effects/`.

## Options and trade-offs

For an attribute the project writes:

- **Prove nothing.** Only a `def` of one instance-variable read and a `%a{pure}` method keep the fact. Sound, but
  the common typed shape (`attr_reader :r` in source, `attr_reader r: String?` in `sig/`) keeps reporting.
- **Add a discovery mark for attr-generated readers.** Airtight, but a discovery schema change (the collector, the
  fold, the seed bundle, the incremental mark diff) in a stabilisation batch whose plan forbids new census tables.
- **Trust the RBS attribute declaration.** Keep when the owner's own RBS declares the name with an `attr_reader` or
  `attr_accessor` member, the source defines it with no `def`, and `SelfCallIvarWrites.sole_definition` (the #1596
  proof) finds that one definer for the class and every project subclass, declared in one file. The residual risk
  is a project whose RBS says `attr_reader r:` over a `define_method(:r)`, an alias or a delegator of the same name
  in that file: the fact is then kept across a call that may answer another value.

For a core reader:

- **A new projection.** Follows the existing consumers, but pins about two hundred selectors as a list, which is
  the new reader list the batch's plan forbids.
- **Read the row.** `ChainReadStability.core_reader?` asks `ObjectEffects::TABLE.row` whether the row is
  `receiver: [reads]` and nothing else and who owns it, and asks the effect catalogue for an empty, non-mutating
  entry. No list is kept, and a row added later is read as it is written.

## Decision

Trust the RBS attribute declaration, and read the row. The coordinator accepted both on PR #3838.

The precedent is #2221 (issue #1406), which already reads an RBS `attr_reader x: T` / `attr_accessor x: T` member
as the declaration of the instance variable `@x` and lets it replace the census of the writes. This decision
trusts the same member for one more thing, that the method reads that variable, and asks for more beside it: a
body-less source definer and the sole-definer proof. The fit is close but not exact, since #2221 trusts the
declared type and this trusts the declared kind of method.

Reading the row is what ADR-135 WD2 plans for the table; this is the first seam to do it, and
`docs/internal-spec/effect-summaries.md` § "The object-effects table" says so.

## To undo

- The attribute proof: drop the body-less arm of `ChainReadStability.project_reader?` (`declared_attribute?`). The
  examples "keeps the fact across the narrowed attribute's own read" and "keeps another reader's fact across an
  attribute read" in `spec/rigor/inference/chain_read_stability_spec.rb` then flip to the drop. A discovery mark for
  attr-generated readers would replace the RBS requirement and close the residual risk.
- The row read: replace `core_reader?`'s `TABLE.row` query with a projection and pin it in
  `spec/fixtures/object_effects/`; restore the "No seam reads a row" sentence in `effect-summaries.md`.
