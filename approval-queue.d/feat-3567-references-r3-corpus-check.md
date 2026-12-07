# The corpus's tier-2 check asks for the named rows and one reason R3 computes, with A3 left to R5b

- **PR:** [#3697](https://github.com/rigortype/rigor/pull/3697)
- **Issue:** [#3567](https://github.com/rigortype/rigor/issues/3567)
- **Class:** gate-row
- **Precedent:** [ADR-136](../docs/adr/136-references-and-rename.md)
- **Decided:** 2026-12-05

## Background

R0's must-not-break corpus recorded each fixture's `tier2` and skipped its check until R3. The sidecar's `reasons`
mix codes R3 computes (`site.*`, `surface.*`, `definer.unowned`, tier 1's `mention.*`) with codes only R5a and R5b
compute (computed names and code, the protocol table, `mention.reflective`, new-name codes). The brief for R3 asked
for `rows` by `path:line` and, for a refusal, at least one reason. A3 lists `mention.string-eval` and
`eval.computed-code`: its code is a constant's value, which tier 1 reads as prose and WD5's code ladder (R5b) reads
as code.

## Options and trade-offs

- Check every listed reason (fails on the R5b codes), check none (no gate), or check that R3's rows hold at least
  one of the listed codes R3 computes, skipping a fixture that lists none.
- For A3, drop `mention.string-eval` from R3's codes (A3b, whose literal tier 1 does read, would go unchecked too),
  or name A3 as R5b's shape.

## Decision

`MustNotBreakCorpus::R3_CODES` selects the codes; a refusal fixture listing one must have it among R3's rows'
reasons; `R5B_SHAPES` names A3 with its reason. The `rename` disposition stays skipped for R5b. Twenty fixtures are
checked by reason and four by row.

The precedent is ADR-136, whose gate table gives the corpus's reason checks (gates 1(b) and 2) to R5b. The fit is
partial: the ADR does not say what R3 checks before then, and this entry fills that gap inside the ADR's split,
checking only codes R3 computes. No ratified entry records an interim corpus check.

## To undo

`R3_CODES`, `R5B_SHAPES` and `r3_reasons` in `spec/support/must_not_break_corpus.rb`; R5b replaces the reason check
with gate 1(b).
