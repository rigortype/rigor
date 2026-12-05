# Every inlay-hint kind defaults on, in the server and in the VS Code extension

- **PR:** [#3728](https://github.com/rigortype/rigor/pull/3728)
- **Issue:** [#3493](https://github.com/rigortype/rigor/issues/3493)
- **Class:** open-choice
- **Precedent:** [ADR-134](../docs/adr/134-read-ledger.md)
- **Decided:** 2026-12-05

## Background

#3492 (#2727) shipped every inlay-hint kind off by default (the entry `feat-2727-lsp-inlay-hints.md`, still in this
queue). On the `parser` survey checkout's 2,351-line `lib/parser/builders/default.rb` each request then took 2–3 s:
it typed the whole file, the server ran requests one at a time, and none could be cancelled, so the requests VS Code
sends on open, after each edit pause and on scroll queued behind each other and held hover and completion.

#3493 asked for a per-document index cache and `$/cancelRequest`, then a re-measure, and, if a warm range request on
that file then fits the hover-on-demand class, for the defaults to flip on through this queue. The maintainer's
decision 11 of 2026-12-02 ([design horizon](../docs/notes/20261202-v050-design-horizon.md) § "Decisions ratified
2026-12-02") and ADR-134 WD7 add a second condition: the server sends `workspace/inlayHint/refresh`. Cancellation
landed in #3518, the cache in #3629 (ADR-134 O8's first numbers), the world revalidation every position request now
runs in #3661, and this PR adds the refresh. Nobody had decided the flip itself.

## Options and trade-offs

Measured on this PR's branch over stdio, as an editor sends the requests, on a private copy of the `parser` checkout
(timestamps kept, so the stat tier is not in its whole-second strict mode), at a load average under 10; p50 / p95 in
ms, 20 requests per warm row and 10 per edit row. The issue's table, on the #3492 review head, had 2,100–4,200 ms
for every row on the large file.

| Request | `builders/default.rb`, 2,351 lines | `source/rewriter.rb`, 513 lines |
| --- | --- | --- |
| inlayHint, one 60-line range repeated | 5.8 / 26.8 | 0.9 / 1.2 |
| inlayHint, 60-line ranges scrolling through the file | 15.9 / 60.8 | 2.2 / 8.5 |
| inlayHint, whole file | 56.4 / 84.5 | 10.2 / 14.8 |
| hover | 0.9 / 10.2 | 0.7 / 5.0 |
| inlayHint, 60-line range, sent at once after an edit | 248.7 / 497.2 | 55.3 / 165.2 |
| hover, sent at once after an edit | 236.3 / 390.0 | 44.5 / 100.9 |
| inlayHint, first request after open (cold) | 8,754 | 627 |

A repeat run on the large file, at the same load, gave 8.2 / 20.1, 14.6 / 74.2, 73.2 / 116.6, 1.2 / 14.1,
326.9 / 624.7, 310.3 / 550.9 and 10,086 ms for the same rows. It printed each scrolling sample: the slowest (539 ms)
was the first one after the open's diagnostics publish landed, and the other 19 took 7–74 ms. A warm 60-line request
is in hover's class (the manual's hover target is p95 < 100 ms), and so is the first request after an edit, which
costs what a hover after the same edit costs. Retained memory per open document stays flat across repeated requests
and across edits, and drops on close (the PR body has #2457's measurement).

- **Keep every kind off.** Nothing runs that the user did not ask for, but a user finds the hints only through a
  setting, and the reason they were off is gone: a warm 60-line request on the large file now costs what a warm
  hover costs.
- **Every kind on.** The requests an editor sends on its own cost a cache hit on an unchanged buffer. What remains is
  the first request after an edit: it types the file once, as a hover or a completion on that version then would,
  and a request already running is not interrupted, so a completion right after an edit pause can wait behind it for
  up to that time. The cold first request after open builds the environment, as the first hover does.
- **Some kinds on.** Every kind shares one walk over one cached index, so switching one off saves almost nothing; a
  kind's precision is what its withholding rules (`docs/internal-spec/language-server.md` § "Inlay hints") already
  decide.

## Decision

Every kind on: `InlayHintProvider::DEFAULT_KINDS`, the extension's `INLAY_HINT_DEFAULT` and the four
`rigor.inlayHints.<kind>` defaults in its `package.json`. The precedent is ADR-134 WD7, which names this decision and
its two conditions, and the ratified decision 11; both conditions hold on this PR's head. This revises the default
half of `feat-2727-lsp-inlay-hints.md`; its key placement (`lsp.inlay_hints`) stands. A project still switches a kind
off for every editor with `lsp.inlay_hints`, and an editor with its setting or `Rigor: Toggle Inlay Hints`.

## To undo

Set the three back to `false`, and restore the specs and docs that say on:
`spec/rigor/language_server/inlay_hint_provider_spec.rb` ("switches every kind on by default"), the extension's
`test/editorSettings.test.ts` and `test/inlayHints.test.ts`, `docs/internal-spec/language-server.md` § "Accepted
keys" and § "Inlay hints", `docs/manual/09-editor-integration.md` § "Editor settings", § "Inlay hints" and
§ "Performance expectations", and the extension's README, `package.json` descriptions and CHANGELOG line. The
`workspace/inlayHint/refresh` this PR adds stays either way.
