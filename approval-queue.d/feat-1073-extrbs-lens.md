# `rigor lens` reads an `@extrbs` site as an inline contract and drops the `extrbs_contract` claim reason

- **PR:** [#3792](https://github.com/rigortype/rigor/pull/3792)
- **Issue:** [#1073](https://github.com/rigortype/rigor/issues/1073)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-06

## Background

`rigor lens` excluded `@extrbs` comments when deciding whether a site's contract is `inline`, and
`--claims` answered `unknown` / `extrbs_contract` for any site carrying one, both because Rigor did not
read `@extrbs` (the docs said so, citing #1073). Once it does, the contract the lens holds is the one the
author wrote.

## Options and trade-offs

- Keep `extrbs_contract`: every claim on an `@extrbs` site stays `unknown` though Rigor now knows the
  contract.
- Drop it: a refined `@extrbs` slot answers `refined_contract`, as the same `%a{}` written by hand does,
  and a plain one is compared. The reason code disappears from `lens-claims/v0`, which a consumer
  enumerating codes would notice; a line Rigor did not read is reported by `check`, not by the lens.

## Decision

Drop it: the site reads `contract: inline`, provenance stays `inline` (the reserved `extrbs`
provenance is not emitted), and the claim reason `extrbs_contract` is no longer produced or listed.
The `lens_claims` fixture's `@extrbs` site moved to `lib/inline.rb`, because the line now opts
`lib/formatter.rb` into synthesis, which would have changed the `namespace-shadow` row the fixture
exists to pin.

## To undo

Restore the two predicates in `lib/rigor/lens/members.rb` (`mark_inline_sites`) and
`lib/rigor/lens/claims.rb` (`member_reasons`), the reason in `REASONS`, its row in
`docs/internal-spec/lens-claims.md`, and the fixture verdict.
