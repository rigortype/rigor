# `rigor references` answers the presentation and symbol questions ADR-142 and #4179 left open

- **PR:** [#4203](https://github.com/rigortype/rigor/pull/4203)
- **Issue:** [#4179](https://github.com/rigortype/rigor/issues/4179)
- **Class:** open-choice
- **Precedent:** [ADR-142](../docs/adr/142-agent-navigation-commands.md)
- **Decided:** 2026-12-24

## Background

ADR-142 WD3 fixed what `references` prints: groups that cover the ledger, rows with their source line and a caret, a first-rows limit for mentions, `--limit` and `--offset`. It left the numbers, the meaning of paging, the JSON field names and a few symbol cases to the specification. The command is experimental and its document is `navigation/v0`, so each can still change.

## Options and trade-offs

- **The numbers.** A source line cut at 160 characters, as `definition` cuts it, or narrower to save bytes. Five mention rows per group, or fewer. A default `--limit` of 200, or none: with none a large answer is unbounded, and with a small one `rigor references` on a busy method needs a second call.
- **What `--limit` pages.** The listed rows in print order across groups, or each group apart. Per group, one flag multiplies by the number of reason codes.
- **A mention group that is the only evidence, past the default limit.** Cut it at 200 like any row, or exempt it. #4179 says such a method prints every mention by default.
- **The row.** `path:line:col` on each row as `definition` prints it, or the path once over its rows with the indentation of the source line left out. The second is shorter, which ADR-142's comparison with `grep` asks for.
- **A class or constant symbol.** A refusal (exit `1`) or a usage error (`64`): it names no method, so no ledger could be asked.
- **A symbol whose `def` is at the top level.** Seed it as `Object`'s, or refuse `definer.unowned` as the cursor on that `def` does. A symbol with a `def` is said to be that cursor.
- **`--verdict`.** Accept the three decided verdicts, adding their rows to the answer, or any verdict as a filter. A filter would print `bound` rows without the unresolved ones.

## Decision

- 160 characters, five mention rows, a default limit of 200 listed rows paged across groups.
- The default limit does not apply where no call or `super` row is `bound` or unresolved; an explicit `--limit` does.
- Rows are printed under their path, without indentation, as `line:col source` with no caret: with one, `Issue#visible?` on `redmine` printed more bytes than `grep` (ADR-142, amendment 2026-12-24).
- A class or constant symbol is a usage error. A top-level `def` refuses `definer.unowned`, and an operator name `no_target`.
- `--verdict` takes `foreign`, `inert` or `other_name` and adds their rows.
- The JSON document adds `name`, `family`, `deadline`, `counts`, `groups`, `files`, `page` and `not_seen` to the envelope, and its rows follow the same budget and page as the text.

## To undo

The numbers are `Navigation::Listing::DEFAULT_LIMIT`, `MENTION_ROWS` and `Navigation::Excerpt::WIDTH`; the row is `ReferencesCommand#row_line`; each choice has its sentence in `docs/internal-spec/navigation.md` and its example in `spec/rigor/cli/references_command_spec.rb`. Nothing outside the command reads them.
