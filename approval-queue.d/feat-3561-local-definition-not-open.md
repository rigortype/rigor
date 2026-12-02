# Go to definition on a document that is not open answers `null` with the reason `buffer_unsynced`

- **PR:** [#3608](https://github.com/rigortype/rigor/pull/3608)
- **Issue:** [#3561](https://github.com/rigortype/rigor/issues/3561)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-03

## Background

The internal spec requires every `null` to be logged with a reason from a closed list. The list names
`buffer_unsynced` for a buffer the server could not keep in sync, and nothing for a document the client never
opened (a URI with no file path or no `didOpen`).

## Options and trade-offs

- Add a new reason (`not_open`). Widens a list the ADR-119 amendment fixed for one rare client behaviour.
- Read the file from disk. The local lane then answers against bytes the client may not show.
- Log `buffer_unsynced`: the server holds no copy of the text in step with the client's, which is what the reason
  says.

## Decision

`buffer_unsynced`, keeping the list closed and the lane on the client's own text.

## To undo

Add a reason to the internal spec's list and log it in `DefinitionProvider#provide` when `buffer_for` misses because
the buffer is not open.
