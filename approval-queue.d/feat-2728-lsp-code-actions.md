# Suppression code actions decline a line that already ends in another comment, and are offered only on the published buffer version

- **PR:** [#3494](https://github.com/rigortype/rigor/pull/3494)
- **Issue:** [#2728](https://github.com/rigortype/rigor/issues/2728)
- **Class:** open-choice
- **Precedent:** [#3492](https://github.com/rigortype/rigor/pull/3492)
- **Decided:** 2026-12-01

## Background

#2728's first part adds "suppress on this line", "suppress in this file" and "open the rule's documentation" code
actions to `rigor lsp`. The coordinator settled the scope and the markers, and left to the implementation what the
line action does on a line that already ends in a non-Rigor comment (`foo # note`), "decided by what the suppression
parser actually accepts". Making the actions work also needed three choices nobody had made: how a plugin's
diagnostic names its rule on the wire, when an edit's version may be trusted, and what the documentation command is
called and does on a client without `window/showDocument`.

## Options and trade-offs

- A line ending in `foo # note`. The parser honours a marker only as the first thing in a comment
  (`LINE_SUPPRESSION_PATTERN` is anchored at the comment's `#`), and a trailing comment runs to the end of the line,
  so appending (`foo # note  # rigor:disable r`) is never honoured. Inserting before the note
  (`foo  # rigor:disable r # note`) is honoured, since the rule list stops at the next `#`, but moves the note out of
  first place: an rbs-inline `#: Integer` (which Rigor itself reads) or a `# rubocop:` directive there stops working.
  Inserting only before "plain prose" needs a list of every tool's directive syntax. Declining costs the line action
  on such lines; the file action remains.
- A plugin row's LSP `code` was its bare rule (`unknown-column`), which no marker reaches (plugin rows answer only to
  `plugin.<id>.<rule>` or `plugin.<id>`). Keeping it means no plugin row can be suppressed from the editor; the
  qualified id is what `rigor check`'s text, JSON, SARIF and baseline outputs already print.
- Versions: the client's `context.diagnostics` carry no version. Computing the edit on the current buffer whatever
  version the diagnostics came from risks writing the marker on a line that has moved under a pending re-check;
  recording the version of the last publish per URI and offering edits only when it equals the buffer's version costs
  the actions for the debounce-plus-analysis window after an edit.
- The command: a `rigor.*` name collides with the VS Code extension's own commands (`rigor.explainRule` exists), which
  the language client would refuse to register; a `rigor.server.*` namespace does not. Without `showDocument`
  support, the options are an error, nothing, or a `window/showMessage` naming the URL.

## Decision

Decline the line action on a line ending in any comment that is not a `# rigor:disable` line marker (and extend that
marker when it is); the file action is offered there. Emit `Diagnostic#qualified_rule` as the LSP `code`. Offer
suppression edits only when the last published version for the URI equals the buffer's current version, as versioned
`documentChanges`, and only to a client that declares `documentChanges`. Name the command
`rigor.server.openRuleDocumentation`; it sends `window/showDocument` (`external: true`) when supported, else an Info
`window/showMessage` with the URL. #3492's precedent is the conservative reading: withhold an answer that might be
wrong rather than substitute a weaker one.

## To undo

Inserting the marker before an existing comment changes `SuppressionEdits#line_edit` (the `comment_on` branch), the
"declines a line that already ends in a comment" example and the spec's withholding list. Reverting the qualified code
changes `DiagnosticPublisher#to_lsp_diagnostic` and drops plugin rows from the suppression actions
(`CodeActionProvider.suppressible?`). Relaxing the version check changes `CodeActionProvider#suppressions` and
`DiagnosticPublisher#published_version`. Renaming the command changes `CodeActionProvider::OPEN_DOCUMENTATION_COMMAND`,
the spec and manual ch. 9.
