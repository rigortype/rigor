# A project sig file's unresolvable wildcard `use` is dropped and named, not quarantined with the file

- **PR:** [#3837](https://github.com/rigortype/rigor/pull/3837)
- **Issue:** [#3828](https://github.com/rigortype/rigor/issues/3828)
- **Class:** open-choice
- **Precedent:** [ADR-141](../docs/adr/141-builtin-inline-rbs-reader-default.md)
- **Decided:** 2026-12-08

## Background

A `use Nope::*` in a project `sig/` file, where no declaration lives under `Nope`, made RBS raise `KeyError` while resolving the environment, and the CLI exited. The issue left open how a project file should be treated: quarantine the whole file, or drop only the clause.

## Options and trade-offs

- **Quarantine the whole file.** The file's declarations disappear, which the `use` clause alone does not justify.
- **Drop the clause and name it (taken).** The clause imports no name, so dropping it changes no resolution. The file's other declarations load. The dropped clause is reported once per run, derived from the env so a cache hit reports it too.

## Decision

Drop the clause and name it. This extends the inline-source rule from ADR-141 to project `signature_paths:` files, which previously kept what they wrote. The precedent covers inline sources only; this decision extends it to project files.

## To undo

Revert the PR. Projects that adopt the dropped-clause behaviour would then see the crash again, so a fallback to whole-file quarantine would be the replacement to pick.
