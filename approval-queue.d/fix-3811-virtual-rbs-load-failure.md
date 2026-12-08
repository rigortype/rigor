# An inline-RBS source the loader drops is reported as `rbs.coverage.inline-rbs-dropped`, a new rule

- **PR:** [#3843](https://github.com/rigortype/rigor/pull/3843)
- **Issue:** [#3811](https://github.com/rigortype/rigor/issues/3811)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-09

## Background

The engine skipped a virtual (inline-RBS) source whose rendered text does not parse, and one that declares a name another signature source already declares, with no diagnostic. Every annotation in the file vanished and the run read as clean. Two routes reproduce it on `master`: the `rbs-inline` reader renders `Struct.new` as `class SS < Struct[]`, which does not parse, and a `sig/` constant collides with the lib file's inline declaration. The issue asked for a warning that names the file and the RBS error. The coordinator asked for a diagnostic on cold and warm runs, reusing the quarantined-signature path if it fit.

## Options and trade-offs

- **Reuse `rbs.coverage.quarantined-signature` (rejected).** Its message says "file(s) under `signature_paths:`", and `rigor doctor` and the `reject-unparseable-signatures` promotion select on it. An inline source is a virtual buffer named after a `.rb` file, so the message would be wrong, and promoting inline drops to `:error` would be a separate decision.
- **A new rule `rbs.coverage.inline-rbs-dropped` (taken).** One row per run, naming each source file, with the RBS error's first line for an unparseable one. Severity `:warning`, as the quarantine rule is, so a green build does not turn red on upgrade.
- **Open the signature-state gate for inline synthesizers (taken).** The new row needs the built environment. The gate that opens it previously required `signature_paths:` or a plugin signature path, so a project with inline annotations and no `signature_paths:` was never covered (route 1). The gate now also opens when an inline-RBS synthesizer is registered. Projects that have one read the environment on an empty-closure warm recheck, which they would otherwise skip.
- **Report the stderr banner only (rejected).** This is the status quo for collisions, and it is not a diagnostic, so `--format json`, SARIF and the LSP never see it.

## Decision

Take the new rule and the gate change above. The stderr banner also names unparseable sources now, as the quarantine banner does. Derivation is from the loader's inputs and the built environment, so a cache hit reports the same rows. Type answers are unchanged: a dropped source's names still read as they did before.

## To undo

Remove the row and the rule and restore the gate predicate. Projects would go back to silent drops, and the empty-closure warm recheck would stop building the environment for inline-only projects.
