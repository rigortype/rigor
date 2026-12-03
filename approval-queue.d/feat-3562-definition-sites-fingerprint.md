# The incremental snapshot fingerprint includes the Prism version

- **PR:** [#3647](https://github.com/rigortype/rigor/pull/3647)
- **Issue:** [#3562](https://github.com/rigortype/rigor/issues/3562)
- **Class:** open-choice
- **Precedent:** [#291](https://github.com/rigortype/rigor/pull/291)
- **Decided:** 2026-12-04

## Background

The issue's gate lists "the snapshot fingerprint moves with `Prism::VERSION`", and the design record asks for a
spec that pins it, "for the day a server is seeded from disk". A seed bundle's def handles name their nodes by
Prism's node ids, which depend on the parser as well as on the bytes. `IncrementalSnapshot.fingerprint` did not
include the Prism version: it covers `Rigor::VERSION`, the snapshot `SCHEMA`, and the analysed project's
lockfile, which pins the Prism Rigor runs under only when Rigor is in that bundle. So the spec could not be
written as a pin; the fingerprint had to change for it to pass.

## Options and trade-offs

- **Add a `prism:` part.** Every fingerprint changes once, so the first `--incremental` run after the upgrade is
  cold. A new Rigor version already does that, because `Rigor::VERSION` is a part. After that, a snapshot is
  dropped when Prism changes under an unchanged Rigor, which is when its node ids may no longer be the bundle's.
- **Leave the fingerprint and drop the gate.** A handle read from a snapshot written under another Prism then
  resolves by `DefNodeResolver`'s name fallback today, and would be dropped by the strict read of
  `DefinitionSites` (a refusal, not a wrong answer). The gate would be unmet.
- **Bump `SCHEMA`.** Does not make the fingerprint move with Prism.

## Decision

Add the part. It is one more row of the same kind the fingerprint already holds for the engine's own source
(the `engine-source` part of #291, and the `collection-sig:` part of #3478): an input that changes what the cached rows mean and that no
analysed file's digest sees. It is not a new cache format: the payload and its schema are unchanged.

## To undo

Remove the `prism:` row from `IncrementalSnapshot.fingerprint`, its sentence in `docs/internal-spec/cache.md`
§ "Two-level gating", and the "moves with Prism::VERSION" example of
`spec/rigor/reflection/definition_sites_spec.rb`.
