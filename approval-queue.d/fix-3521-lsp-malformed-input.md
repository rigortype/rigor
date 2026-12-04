# rigor lsp answers a malformed frame or a raising handler and keeps serving, where either used to end the session

- **PR:** [#3696](https://github.com/rigortype/rigor/pull/3696)
- **Issue:** [#3521](https://github.com/rigortype/rigor/issues/3521)
- **Class:** open-choice
- **Precedent:** [#3518](https://github.com/rigortype/rigor/pull/3518)
- **Decided:** 2026-12-04

## Background

Issue #3521 asked that a header without `Content-Length` be answered with `ParseError` (or dropped and logged) and
the session continue "if the stream can resynchronise". The spec then said a framed body that is not valid JSON
stops reading after the `ParseError`, and a body that parses to a JSON array or scalar crashed the server; neither
was in the issue's list. The fix replaces the gem's frame reader, so each of these needed a rule.

The coordinator also asked, in the same PR, that any exception a handler or provider raises be answered with
`InternalError` (-32603) for a request, or logged and dropped for a notification, so that a member of the wrong type
(a completion `context` sent as a String) or a provider defect no longer ends the session.

## Options and trade-offs

- Keep stopping at a non-JSON body. Costs the editor session for one bad message although the frame's length kept the
  stream in sync; buys nothing a client can rely on.
- Continue after every frame the reader can delimit, answering it in place. A frame without `Content-Length` cannot
  be delimited: the server answers it, skips to the next `\r\n\r\n`, and finds the next `Content-Length` anywhere in
  the following header block, as the gem's unanchored match already did. A body sent without a length is then
  skipped as the prefix of the next header; a body that itself holds `\r\n\r\n` could misalign one more frame, which
  is answered the same way.
- Drop a frame without `Content-Length` silently. The client gets no answer, but it sent no id either.
- For a raising handler: let it end the session (the old behaviour, loud for a defect but costing every open buffer);
  rescue `Exception` (would swallow signals and `exit`); or rescue `StandardError` around the dispatch only, so a
  failing writer, a signal and `exit` still end the process.

## Decision

Continue after every malformed frame: `ParseError` with `id: null` for a missing `Content-Length` or a non-JSON body,
`InvalidRequest` with `id: null` for a JSON value that is not an object, each written in its place, and a log line
on STDERR. JSON-RPC 2.0 § 5 gives both codes with a null id for exactly these cases, and ADR-5 asks that a malformed
input degrade only the message that carried it. #3518 (for #3493) set the precedent of answering in arrival order. A raising
handler is caught as `StandardError` around `Server#dispatch` only, logged with its backtrace head so a defect stays
visible in the editor's server output, and answered -32603; cancellation and `ContentModified` are decided before
the dispatch and answer as before.

Fix round 1 added three rules on the same footing:

- **Header lines ending in a bare `\n` are read like `\r\n` ones.** The base protocol says `\r\n`, but a reader that
  splits on `\r\n\r\n` swallowed the next frame without a word. Reading each line and dropping either line end
  accepts the shape rather than answering -32700, on the precedent of the gem reader's leniency it replaces (a
  case-insensitive `Content-Length` match) and ADR-5's robustness principle. Answering -32700 instead would need the
  reader to find where such a frame ends, which is the same work.
- **A method-less object is a response only when it carries `result` or `error`.** The review asked to answer one
  whose `id` no outstanding server request holds. The server tracks no outstanding ids, and JSON-RPC 2.0 says a
  response is never answered, so the rule keys off the response's shape: `{}` and `{"id": 5}` answer -32600, and a
  `result` for an unknown id is dropped as before (#2728's pin sends one for `rigor-1` without a request).
- **A `didChange` the server cannot read marks the document desynchronised,** and a range edit no longer clears that
  mark; the design doc (`docs/design/20260517-language-server.md` § "Superseded") already said only a full-text change
  or a re-open does.

## To undo

Make `Loop#reject` stop the loop after writing, and restore the "stops reading" bullet in
`docs/internal-spec/language-server.md` § "Malformed input". Remove the `rescue` from `Loop#dispatch` and the
`InternalError` bullet there to let a raising handler end the session again.
