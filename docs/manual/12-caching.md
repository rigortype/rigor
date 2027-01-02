# Caching

Rigor caches parsed RBS environments and per-file analysis products so
unchanged runs are fast. Entries are content-keyed and invalidated
automatically, so you never need to clear the cache for correctness.

## Where it lives

The cache lives in `.rigor/cache` relative to the project root. Change
it with `cache.path` and add the directory to `.gitignore`:

```yaml
cache:
  path: tmp/rigor-cache
```

## What invalidates an entry

Each entry is keyed by a hash of everything its result depends on:

- the **content** of the source and `.rbs` files that fed it,
- the **gems** in play (name and locked version), plus Rigor's own `rbs` and `prism` versions,
- the active **plugins** (ID and version),
- the **Ruby** running Rigor (so results cached on Ruby 4.0 are not served to Ruby 4.1),
- the relevant **configuration** and **Rigor** itself (gem version, plus
  Rigor's own source hash when running from a git checkout).

Corrupt or unreadable entries are treated as misses and overwritten.
Schema upgrades purge stale caches on the first writable run.

## Effect summaries

[Effect labels](19-effect-labels.md) are cached under their **own**
identity (vocabulary, built-in catalogue, and your `effects:` block):

- Turning `effects:` on or off does not invalidate your diagnostics
  cache, and a catalogue upgrade re-reads effects without re-running
  `rigor check`.
- `rigor effects` shares summaries with `rigor check` (except when
  `effects: false`, which collects under an implicit empty block and
  writes no shared cache).

Effect judgments (`effect.envelope-exceeded`) are recomputed on every
run from the cached summaries, so editing an envelope, `tolerated:`, or
`%a{pure}` takes effect immediately on a warm run. Declaring any
envelope opts out of the analyzer-skipping fast path (about 1 s instead
of ~0.25 s on a mid-sized Rails app).

## How a file is checked for changes

By default (`validation: auto`), Rigor checks **stat metadata** (size,
nanosecond mtime/ctime, inode) locally and only re-hashes a file when
metadata changes. Content hashes remain the sole authority on whether
content changed (a `touch`ed file re-hashes once and still hits).

In detected CI environments—where fresh checkouts reset timestamps and
inodes—`auto` switches to `digest` (hashing every file) so restored
caches hit. Force either mode in config or per run:

```yaml
cache:
  validation: digest    # always hash (untrusted timestamps/inodes)
  # validation: stat    # always stat (e.g. self-hosted CI with reused workspace)
```

For a single run, `RIGOR_STRICT_VALIDATION=1` forces `digest` and
`RIGOR_CI_DETECT=0` disables CI detection.

## Controlling the cache

| Flag | Effect |
| --- | --- |
| `rigor check --no-cache` | Skip reading and writing the persistent cache (and incremental snapshot). |
| `rigor check --clear-cache` | Delete the cache directory, then run. |
| `rigor check --cache-stats` | Print cache inventory at end of run (on stderr when `--format` is not `text`). |
| `rigor check --incremental` | Re-analyse only changed files and their dependents; serve the rest from the snapshot. |

To avoid persistent caching habitually, point `cache.path` at a
disposable directory. With `--incremental --no-cache` and an editor
buffer (`--tmp-file` with `--instead-of`), only the buffer is analysed.

## Size and eviction

An active cache is a few megabytes (~10 MB for a Mastodon-sized Rails
app). Least-recently-used orphaned entries are evicted at the end of a
run once the directory exceeds `cache.max_bytes` (default **256 MB**):

```yaml
cache:
  max_bytes: 67108864   # tighten to 64 MB, or `null` to disable eviction
```

## Incremental analysis

`rigor check --incremental` re-analyses **only edited files and the
files that depend on them**, serving unchanged files from a snapshot in
`.rigor/cache` and producing diagnostics identical to a full run.

- **Precision:** If an edit leaves a file's declaration shape (method
  signatures, superclass, includes) and inferred return types
  unchanged, dependents are not re-checked.
- **Safety:** Snapshots key on analysis roots (e.g. `["lib"]`), config,
  locked gems, `sig/` RBS, Rigor version/source, and plugin cross-file
  contributions. Adding or removing files under roots updates
  incrementally; changing config, gems, or plugin contributions drops
  the snapshot for a clean full run.
- **Parallelism:** Honours `--workers=N`, `RIGOR_RACTOR_WORKERS`, and
  `parallel.workers:`.

When nothing has changed since the last run, `rigor check` (unless a
plugin compiles view templates) and `rigor check --incremental` serve the
previous answer without starting the analyzer (~0.25 s on a mid-sized
Rails app). The shortcut stands aside under `--workers=N` (or
`parallel.workers:`), `--explain`, `--cache-stats`, `--coverage`, editor
buffers, active effect envelopes, or cross-filesystem cache paths, and
disables itself after un-tracked changes or interrupted runs until the
next full analysis (`rigor check --incremental --clear-cache` re-enables
it).

Warm `--incremental` runs report on stderr how many files were
re-analysed out of the analysed set, plus any view templates re-run
(e.g. `rigor: --incremental warm — re-analysed 3 of 1295 files (1 changed), reused the rest`).

## Concurrency

The cache is safe to share: parallel workers (`--workers=N`) use
atomic locked writes, and editor LSP sessions open the cache read-only.
