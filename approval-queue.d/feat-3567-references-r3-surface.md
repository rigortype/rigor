# references applies the any-document ContentModified rule alone, types against a two-second deadline from the request's start, and reports what it leaves out once per family and token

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
  server's single loop blocked meanwhile), a cap on the files one request types, or a wall-clock deadline; the call
  rows of the files left untyped read `world.incomplete` (WD4: "a budget stops"). The first push took a 100-file cap;
  the review of #3697 measured that typing still dominated (redmine `to_s` 15.6 s with 14 s typing), and the
  coordinator decided a deadline of about 2 s after the cursor's file: the answer depends on the machine's speed,
  and the message says when the deadline cut it short. The second review (m-C) moved the clock's start to the
  request's: the cursor's file is always typed, every other one only within the deadline.
- **When the message is sent.** Once per symbol and token (the first push: alternating families re-toast, and a file
  outside `paths:` the token does not cover never re-toasts), once per family, token and set of counts (the fix
  round), or once per family and token. The second review (m-B) found the counts re-toast a repeated request only
  because the deadline cut it at another file; the coordinator chose family and token. The trade-off, which the
  coordinator kept in the third review: a request whose counts moved in the same world (a file outside `paths:`
  the token does not cover saved, or the deadline cutting it elsewhere) shows no new message; the log carries the
  current counts on every request. A refusal is shown too, as a short message naming its reason (review of #3697,
  m3).

## Decision

`references` alone; the message only when something is left out, keyed per family and token; a refusal's
message; other unsaved buffers' rows as `world.unsaved`; the two targets; the two-second typing deadline from the
request's start, the cursor's file always typed. Each leaves the answer partial and labelled rather than wrong, and the rename half of WD7 lands
with the slice whose rename reads the project.

## To undo

`Loop::PROJECT_REQUESTS`, `ReferencesProvider#report`, `ReferencesProvider::TYPING_DEADLINE` and `Request#unsaved`, with their examples in
`spec/rigor/language_server/loop_spec.rb` and `references_provider_spec.rb` and the binding text in
`docs/internal-spec/language-server.md` § "Request order and cancellation" and § "References".
