# An inline-RBS source the loader drops is reported as `rbs.coverage.inline-rbs-dropped`, a new rule

- **PR:** [#3843](https://github.com/rigortype/rigor/pull/3843)
- **Issue:** [#3811](https://github.com/rigortype/rigor/issues/3811)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-09

## Background

The engine skipped a virtual (inline-RBS) source whose rendered text does not parse, and one that collides with a declaration another signature source already made, with no diagnostic. Every annotation in the file vanished and the run read as clean. Two routes reproduce it on `master`: the `rbs-inline` reader renders `Struct.new` as `class SS < Struct[]`, which does not parse, and a `sig/` constant collides with the lib file's inline declaration. The issue asked for a warning that names the file and the RBS error.

Review report 1 on the PR found that a collision row fires on the layout `RBS::Inline` generates, where `sig/` mirrors the inline source declaration for declaration. The source loses nothing there, but the row said calls read `Dynamic[top]`.

## Options and trade-offs

- **Reuse `rbs.coverage.quarantined-signature` (rejected).** Its message says "file(s) under `signature_paths:`", and `rigor doctor` and the `reject-unparseable-signatures` promotion select on it. An inline source is a virtual buffer named after a `.rb` file, so the message would be wrong, and promoting inline drops to `:error` would be a separate decision.
- **A new rule `rbs.coverage.inline-rbs-dropped` (taken).** One row per run, naming each source file, with the RBS error's first line for an unparseable one. Severity `:warning`, as the quarantine rule is, so a green build does not turn red on upgrade. `rigor doctor` reports it as a WARN.
- **Report every collision, as the first cut did (rejected on review).** A source that `sig/` mirrors loses nothing, and reporting it sends the user to a non-problem.
- **Report a collision only when it loses a declaration (taken).** Each class or module, constant, and method member the dropped source carried is checked against the environment built without it. A collision with nothing lost is still a drop in the loader, but it is not reported. A lost declaration is named with the source that holds the name, relative to the project.
- **Open the signature-state gate for inline synthesizers (taken).** The new row needs the built environment. The gate that opens it previously required `signature_paths:` or a plugin signature path, so a project with inline annotations and no `signature_paths:` was never covered (route 1). The gate now also opens when an inline-RBS synthesizer is registered. The cost is an environment build on a warm empty-closure recheck, which the review measured on the herb survey copy (0.70–0.76 s to 0.83–0.93 s). With the gate closed, that same path returned 9 diagnostics warm against 24 cold, so the gate is also a correctness fix on that path, and it stays.
- **Report the stderr banner only (rejected).** This is the status quo for collisions, and it is not a diagnostic, so `--format json`, SARIF and the LSP never see it.

## Decision

Take the new rule, the loss-based report, the gate change and the `rigor doctor` WARN above. Derivation is from the loader's inputs and the built environment, so a cache hit reports the same rows. Type answers are unchanged: a dropped source's names read as they did before.

## To undo

Remove the row, the rule and the doctor check, and restore the gate predicate. Projects would go back to silent drops, and the empty-closure warm recheck would stop building the environment for inline-only projects, which the review found to drop 15 of 24 diagnostics on herb.
