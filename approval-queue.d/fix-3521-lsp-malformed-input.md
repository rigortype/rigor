# rigor lsp answers a malformed frame and keeps reading, where a body that was not JSON used to stop the session

- **PR:** [#3521](https://github.com/rigortype/rigor/issues/3521)
- **Issue:** [#3521](https://github.com/rigortype/rigor/issues/3521)
- **Class:** open-choice
- **Precedent:** [#3493](https://github.com/rigortype/rigor/issues/3493)
- **Decided:** 2026-12-04

## Background

Issue #3521 asked that a header without `Content-Length` be answered with `ParseError` (or dropped and logged) and
the session continue "if the stream can resynchronise". The spec then said a framed body that is not valid JSON
stops reading after the `ParseError`, and a body that parses to a JSON array or scalar crashed the server; neither
was in the issue's list. The fix replaces the gem's frame reader, so each of these needed a rule.

## Options and trade-offs

- Keep stopping at a non-JSON body. Costs the editor session for one bad message although the frame's length kept the
  stream in sync; buys nothing a client can rely on.
- Continue after every frame the reader can delimit, answering it in place. A frame without `Content-Length` cannot
  be delimited: the server answers it, skips to the next `\r\n\r\n`, and finds the next `Content-Length` anywhere in
  the following header block, as the gem's unanchored match already did. A body sent without a length is then
  skipped as the prefix of the next header; a body that itself holds `\r\n\r\n` could misalign one more frame, which
  is answered the same way.
- Drop a frame without `Content-Length` silently. The client gets no answer, but it sent no id either.

## Decision

Continue after every malformed frame: `ParseError` with `id: null` for a missing `Content-Length` or a non-JSON body,
`InvalidRequest` with `id: null` for a JSON value that is not an object, each written in its place, and a log line
on STDERR. JSON-RPC 2.0 § 5 gives both codes with a null id for exactly these cases, and ADR-5 asks that a malformed
input degrade only the message that carried it. #3493 set the precedent of answering in arrival order.

## To undo

Make `Loop#reject` stop the loop after writing, and restore the "stops reading" bullet in
`docs/internal-spec/language-server.md` § "Malformed input".
