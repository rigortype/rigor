# references applies the any-document ContentModified rule alone, types at most a hundred files, and reports only what it leaves out

- **PR:** [#3697](https://github.com/rigortype/rigor/pull/3697)
- **Issue:** [#3567](https://github.com/rigortype/rigor/issues/3567)
- **Class:** open-choice
- **Precedent:** [#3662](https://github.com/rigortype/rigor/pull/3662)
- **Decided:** 2026-12-05

## Background

ADR-136 WD7: "A `didChange` for any document queued behind a `references` or `rename` request answers
`ContentModified`." WD10: unresolved rows are "counted in one `window/showMessage` per symbol and token, with the
unclassified files that mention the name". Rename today is R1's local rename, which reads one buffer. WD10 does not
say whether a complete answer gets a message, nor how an open document other than the request's, with unsaved
edits, is read. The issue names the cursor targets only as "the definer under the cursor".

## Options and trade-offs

- **ContentModified.** Apply the any-document rule to `rename` now (every local rename is refused while another
  document is being typed in, for no reason its answer has), or to `references` alone until method rename (R5b/R6)
  reads more than one buffer.
- **The message.** Send it on every request (noise on a complete answer), or only when a row is left out or an
  unclassified file mentions the name, once per symbol and world token.
- **Other unsaved buffers.** Overlay them (the fold reads one buffer, so the family would read declarations from
  disk and calls from the buffer), or read the disk and leave their rows out as `world.unsaved`, as ADR-124 WD2 says
  an unsaved buffer other than the request's is not an input, and as the definition lane answers `target_moved`.
- **Targets.** A `def` name and a call's message (a call, an attribute or compound write, a multiple-assignment
  target); a `super` keyword and a symbol answer `null` (`no_target`).
- **A typing budget.** None (measured on a private redmine copy: `to_s` took 78 s and `params` 18 s, with the
  server's single loop blocked meanwhile), or a cap on the files one request types, the rest of whose call rows read
  `world.incomplete` (WD4: "a budget stops"). A file-count cap is deterministic where a time cap is not; 100 files
  types in a few seconds on redmine.

## Decision

`references` alone; the message only when something is left out; other unsaved buffers' rows as `world.unsaved`;
the two targets; a 100-file typing budget. Each leaves the answer partial and labelled rather than wrong, and the rename half of WD7 lands
with the slice whose rename reads the project.

## To undo

`Loop::PROJECT_REQUESTS`, `ReferencesProvider#report`, `ReferencesProvider::TYPING_BUDGET` and `Request#unsaved`, with their examples in
`spec/rigor/language_server/loop_spec.rb` and `references_provider_spec.rb` and the binding text in
`docs/internal-spec/language-server.md` § "Request order and cancellation" and § "References".
