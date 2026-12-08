# A signature file whose wildcard `use` names no declared namespace is quarantined whole, not stripped of the clause

- **PR:** [#3837](https://github.com/rigortype/rigor/pull/3837)
- **Issue:** [#3828](https://github.com/rigortype/rigor/issues/3828)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-08

## Background

A `use Nope::*` in a `signature_paths:` file, where no declaration lives under `Nope`, made RBS raise `KeyError` while resolving the environment, and the CLI exited. The first fix dropped only the clause. Review report 1 on the PR showed that this rebinds the file's bare names to same-named top-level types: `def q: () -> Queue` meant `Nope::Queue`, a Ruby-only class, and read as `Thread::Queue`, which gave a false `call.undefined-method` on `b.q.latency`.

## Options and trade-offs

- **Drop the clause (rejected).** It keeps every declaration, but a name the clause was meant to import binds to an unrelated top-level type and reports a false positive. It is silent, and a cache hit replays the false positive.
- **Quarantine the whole file (taken).** The file's declarations are absent, so its names fall back to `Dynamic` and nothing is reported against them. The rest of the environment loads, and `rbs.coverage.quarantined-signature` names the file and the clause on cold and warm runs. It costs coverage of the file, which the diagnostic states.

## Decision

Quarantine the whole file through the existing quarantined-signature path, as an unparseable file is, for every `signature_paths:` entry (project, gem, plugin, collection or overlay). The quarantine cascades: a reader whose namespace only a quarantined file declared is quarantined too, and a narrow backstop recovers any use-map `KeyError` the pass missed. This follows ADR-5: a fact that cannot be trusted is withheld rather than guessed, which costs coverage and never adds a false positive. The coordinator ruled this in fix round 1 of #3837. The precedent is the parse-error quarantine. The inline `# @rbs use` path (ADR-141, #3826) still drops the clause from inline sources; this entry does not change it, and the same rebinding concern applies there, which the coordinator should weigh.

## To undo

Revert the PR. Projects that adopt quarantine would then see the crash again. The replacement would be a clause drop, which needs the rebinding false positive fixed first.
