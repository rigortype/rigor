# effects.lsp stays out of the effects identity, and the write-signature action declines only on a written effects: block

- **PR:** [#3673](https://github.com/rigortype/rigor/pull/3673)
- **Issue:** [#3665](https://github.com/rigortype/rigor/issues/3665)
- **Class:** open-choice
- **Precedent:** [ADR-103](../docs/adr/103-effect-labels.md)
- **Decided:** 2026-12-04

## Background

#3665 asked for an `effects.lsp` key (default false), a `Configuration#for_editor` that drops effects unless it is on, and the write-signature code action restored under effects on by default. Two choices it left open: whether the new key belongs to the `effects:` block's digest (the effects cache identity and the snapshot header's `config_digest` hash the whole block), and what the code action should decline on once the editor's own configuration never has effects on.

## Options and trade-offs

- Digest: keep hashing the whole block, so toggling `lsp:` regenerates every effects cache entry and marks the committed snapshot as written under different rules; or leave `lsp` out, since it decides where collection runs and not what a summary means.
- Code action: decline on the editor configuration's `effects_enabled?` (never true unless `lsp: true`, so the action would write a signature without the `%a{pure}` that `rigor sig-gen` adds under a written block); or decline on whether the project writes an `effects:` block (`Configuration#effects_written?`), which is where sig-gen annotates once #3666 lands.

## Decision

`lsp` is left out of `Effects::Identity.config_digest` (`EDITOR_ONLY_KEYS`); a block without it digests as before. The action declines on `effects_written?`: offered under default-on with no block, still declined under a written block, so it never writes a line that differs from `rigor sig-gen`'s. ADR-103 WD13 already keeps `effects:` out of the diagnostics identity on the same reasoning: only what changes a summary's meaning belongs in its identity.

## To undo

Drop `EDITOR_ONLY_KEYS` from `config_digest` (toggling `lsp:` then regenerates effects caches and the snapshot header), and switch `SignatureAction#provide` back to `effects_enabled?`, with the matching lines in `docs/internal-spec/language-server.md`.
