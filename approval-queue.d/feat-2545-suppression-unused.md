# `suppression.unused` reports at `info` by default and `warning` under strict, and only a marker naming it silences it

- **PR:** [#PRNUM](https://github.com/rigortype/rigor/pull/PRNUM)
- **Issue:** [#2545](https://github.com/rigortype/rigor/issues/2545)
- **Class:** open-choice
- **Precedent:** [#110](https://github.com/rigortype/rigor/pull/110)
- **Decided:** 2026-12-02

## Background

#2545 asks for a rule that reports a `# rigor:disable` / `# rigor:disable-file` marker suppressing nothing, "opt-in or
behind a flag, like RuboCop's `Lint/RedundantCopDisableDirective`". The coordinator's brief settled the rule id, an
`info` default severity, that a blanket marker (`all` or a family) cannot silence the rule while a marker naming
`suppression.unused` does, and that stricter profiles may raise the severity. Left open: the `lenient` and `strict`
severities, and whether the rule is opt-in.

## Options and trade-offs

- Opt-in (`:off` in every profile, as `static.value-use.void` ships): no user sees a new row on upgrade, but the rule
  mostly helps projects that do not know their markers went stale, and those projects will not opt in.
- `info` in every profile: visible, never fails `--fail-on=warning` (so `make check` and a CI gate stay green), but
  `strict` users, who opted into "report everything", get no stronger signal.
- `info` under `lenient` and `balanced`, `warning` under `strict`: the same default, and `strict` treats an idle
  marker like the other three `suppression.*` rules, which are `warning` in every profile. A `strict` project with
  `--fail-on=warning` will fail on idle markers after upgrading.
- `error` anywhere: an idle marker is clutter, not a defect in the program, so it should not fail a build by default.

## Decision

The precedent is #110, which shipped `suppression.unknown-marker` at `warning` in every profile beside the two other `suppression.*` rules.

`info` / `info` / `warning`. Enabled by default because the false-positive discipline is in the rule itself (it
judges only tokens the run could have reported at that place), so the cost of a row is a comment to delete. `strict`
gets `warning`, matching its sibling `suppression.*` rules, which the manual already describes as "worth telling you
about, but not a reason to fail a build" under a default `--fail-on`.

## To undo

Change the three `"suppression.unused"` entries in `lib/rigor/configuration/severity_profile.rb` and the
`severity_by_profile` of its `RuleCatalog` entry, the `balanced` table and strict note in
`docs/manual/04-diagnostics.md`, and the severity sentence in `docs/type-specification/diagnostic-policy.md` §
"Validity rules". Nothing else depends on the severity.
