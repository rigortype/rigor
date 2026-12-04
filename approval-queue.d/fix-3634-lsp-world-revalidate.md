# A position request revalidates the project's own signature files only, and does so on the uncached route too

- **PR:** [#3661](https://github.com/rigortype/rigor/pull/3661)
- **Issue:** [#3634](https://github.com/rigortype/rigor/issues/3634)
- **Class:** open-choice
- **Precedent:** [ADR-134](../docs/adr/134-read-ledger.md)
- **Decided:** 2026-12-04

## Background

The maintainer decided ADR-134's "option A" on #3567 on 2026-12-04: at the world token's read, on every position request, revalidate each loaded plugin's `IoBoundary` descriptor, the signature roots and the configured path set, and reset the world on a move. The decision left two readings open. "The signature roots" can mean the project's own roots or every root the RBS loader reads. "At token read" names the cached route, while a request that types without the position-index cache reads no token.

## Options and trade-offs

- **Which signature files.** The project's own (the configured `signature_paths:`, or the auto-detected `sig`) are the files a user edits, and they are what the save round's fingerprint digests under `sig:`. Every root the loader reads would add the bundled core, each gem's `sig/` and the `rbs collection` copies: thousands of stats per request on a Rails project, for files that change with a lockfile or a `bundle install`, which the save round already notices.
- **Where it runs.** Only at the token read leaves completion and signature help for a document with no buffer entry, and any future lister that folds a scope directly, on a stale world until some other request reads a token. Running it at `ProjectContext#fold_view_for` as well costs nothing more on the cached route, because the check runs once per request scope.

## Decision

The project's own signature files only, and both routes. The first follows the fingerprint's `sig:` part, the existing definition of "the project's signatures" for the language server's invalidation. The second follows the slice's gate, which asks for the F-4 falsifier to pass on the uncached route. A selected `core_root:`, a gem's `sig/`, a lockfile, `.rigor.yml` and a `pre_eval:` file outside the configured paths still reach a position request through the save round's re-baseline, as before; the pull request lists them as known limits.

## To undo

Widening the signature set is a change to `WorldWatch.signature_files`. Dropping the uncached route's check is one line in `ProjectContext#fold_view_for`, and `spec/rigor/language_server/world_revalidation_spec.rb`'s "asked by direct first" examples pin it. #3567 (2730-R3) will rely on the token read revalidating the world.
