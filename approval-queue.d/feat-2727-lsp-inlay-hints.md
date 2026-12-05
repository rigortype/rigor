# Inlay hints default off, and a project switches kinds off with `lsp.inlay_hints` in `.rigor.yml`

- **PR:** [#3492](https://github.com/rigortype/rigor/pull/3492)
- **Issue:** [#2727](https://github.com/rigortype/rigor/issues/2727)
- **Class:** open-choice
- **Precedent:** [#3491](https://github.com/rigortype/rigor/pull/3491)
- **Decided:** 2026-12-01

## Background

#2727 adds `textDocument/inlayHint` with four kinds (`variableTypes`, `blockParameterTypes`, `returnTypes`,
`parameterNames`). The coordinator settled the kinds and their suppressions, and left two choices to the
implementation: the spelling of the `.rigor.yml` key through which a project switches kinds off (the editor
cannot switch them back on, per #2726), and whether each kind defaults on, which was to follow a latency
measurement: on only if a warm full-file request stays in hover's latency class.

## Options and trade-offs

The precedent is #3491's editor-settings channel and its project-over-editor precedence; `sig_gen:` is the
precedent for a `.rigor.yml` block only one command reads.

- Key placement: a top-level `inlay_hints:` is shorter, but names an editor feature beside analysis keys; an
  `lsp:` block mirrors `sig_gen:` (a block named after the one command that reads it) and leaves room for later
  presentation switches. An `editor:` block reads as personal settings, which `.rigor.yml` is not.
- Kind spelling: the editor's camelCase (`variableTypes`) keeps one name everywhere but is the only camelCase in
  `.rigor.yml`; snake_case (`variable_types`) matches every other key, and the server maps it to the wire name.
- An invalid value: a load error, as `sig_gen:` does, or ignored. A misspelled kind loaded as its default leaves
  on what the project meant to switch off, so the load error follows `sig_gen:`.
- Cache: the block changes no diagnostic, so it stays out of `Configuration#to_h` (the run-cache key), as
  `sig_gen:` and `test_paths:` do.
- Default: measured warm on the `parser` survey checkout (private copy), 20 requests each:

  | File | Lines / bytes | inlayHint full file p50 / p95 | 60-line range p50 / p95 | hover p50 / p95 |
  | --- | --- | --- | --- | --- |
  | `lib/parser/source/rewriter.rb` | 513 / 16,897 | 99.8 / 114.1 ms | 88.7 / 95.9 ms | 90.4 / 103.7 ms |
  | `lib/parser/builders/default.rb` | 2,351 / 63,705 | 2,281.1 / 2,504.8 ms | 2,169.5 / 2,349.5 ms | 2,127.3 / 2,219.7 ms |

  Both requests type the whole buffer (`seeded_scope_for` + `ScopeIndexer.index`), which is the cost; the
  hint walk adds about 10%. The request is in hover's latency class, which first put every kind on. Review
  round 1 reversed that (coordinator ruling): the class is not the whole cost. VS Code sends `inlayHint` on open,
  after every edit pause and on scroll, where it sends a hover only when asked; the server handles requests
  serially on its main loop, has no `$/cancelRequest` handling, and keeps no per-(uri, version) index cache. On the
  2,351-line file each typing pause therefore queues an uncancellable 2–3 s request, and hover, completion and
  signature help wait behind it.

## Decision

`lsp: { inlay_hints: { variable_types:, block_parameter_types:, return_types:, parameter_names: } }`, Booleans,
default `true`; `false` switches the kind off for every editor, `true` leaves it to the editor. Any other key or a
non-Boolean value (`inlay_hints: false` included) is a load error. The block stays out of the run-cache key.

Every kind defaults off, in the server and in the VS Code extension's `rigor.inlayHints.<kind>` settings; the
settings and `Rigor: Toggle Inlay Hints` turn them on. Default on waits on both a per-(uri, version) cache of the
scope index (shared with hover) and request cancellation in the server loop. Both landed, and
[#3728](https://github.com/rigortype/rigor/pull/3728) turns every kind on (`perf-3493-inlay-hints-default.md`);
the key placement above stands.

## To undo

Renaming the key changes `Configuration::Defaults`, `Coercion.coerce_lsp_inlay_hints`, the schema, manual
chapters 3 and 9 and `docs/internal-spec/language-server.md`. Defaulting a kind on changes
`InlayHintProvider::DEFAULT_KINDS`, `INLAY_HINT_DEFAULT` and the `rigor.inlayHints.*` defaults in the extension's
`package.json` (a test pins the two agree), and the docs that say "off".
