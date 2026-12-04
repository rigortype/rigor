# Retire effect.annotations-unchecked by removing its pass and keeping its id

- **PR:** [#3690](https://github.com/rigortype/rigor/pull/3690)
- **Issue:** [#409](https://github.com/rigortype/rigor/issues/409)
- **Class:** open-choice
- **Precedent:** [ADR-8](../docs/adr/8-steep-inspired-improvements.md)
- **Decided:** 2026-12-04

## Background

#409's migration-note checkbox says `effect.annotations-unchecked` is retired when effects become the
default. The rule reported a project whose signatures carry `%a{pure}` / `%a{rigor:v1:effect …}` and
whose `.rigor.yml` has no `effects:` block. After the flip an absent block collects and checks, so the
only configuration left where the pass could fire is an explicit `effects: false`, the kind of
deliberate answer its catalogue entry already listed as silencing it (`effects: {check: false}`).
The issue did not say whether "retired" means deleted or dormant, and the repository has no
retired-rule mechanism.

## Options and trade-offs

- **Keep the pass, firing under `effects: false`.** Costs nothing to write, but its message ("carries
  no `effects:` block") would be false, and it would nag a project for a decision it made.
- **Gate the pass off and keep its plumbing.** Leaves dead code: the run-level carrier fact, the
  pool coordinator's carrier gate and the probe's reproduction all stay for a row nothing emits.
- **Delete the pass, its plumbing and the id.** Cleanest code, but a user's `disable:` entry,
  `severity_overrides:` key or `# rigor:disable effect.annotations-unchecked` token, which the rule's
  own suppression text recommended, would turn into `suppression.unknown-rule` on upgrade.
- **Delete the pass and its plumbing, keep the id catalogued as retired.** No dead code paths; existing
  suppressions keep resolving; the catalogue entry says it never fires.

## Decision

The last option. ADR-8 § "Backward compatibility" keeps a renamed rule's old spelling resolving rather than breaking the `disable:` lists that name it; this applies the same rule to a retired id. `Runner::EffectAnnotationResidualPass`, the `effect_annotation_carrier` run-level fact,
the pool coordinator's `:annotation_carrier` gate, `SignatureSources.annotated_carrier` and the run-cache
probe's reproduction are removed. `RULE_EFFECT_ANNOTATIONS_UNCHECKED` stays in `ALL_RULES`, the
severity profiles and the `suppression.unused` exemption list, and its catalogue entry is rewritten as
retired. It follows ADR-8's rule that an identifier users wrote down keeps resolving.

## To undo

Restoring the rule means reverting the removal in this PR. Dropping the id later is a separate change
that should first decide how a stale `disable:` entry for a removed rule is reported.
