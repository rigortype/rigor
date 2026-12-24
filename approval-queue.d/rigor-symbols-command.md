# `rigor symbols` fixes its open choices: limit 200, exact name first, an empty query refused, no match exits 0, and unreadable names left out

- **PR:** [#4216](https://github.com/rigortype/rigor/pull/4216)
- **Issue:** [#4180](https://github.com/rigortype/rigor/issues/4180)
- **Class:** open-choice
- **Precedent:** [ADR-142](../docs/adr/142-agent-navigation-commands.md)
- **Decided:** 2026-12-24

## Background

The issue names the command, its rows and its paging, and leaves the rest open: the default limit, the order of rows, what an empty query does, how a row with no line reads, the JSON field names and the exit status of an empty answer.

## Options and trade-offs

- **Default limit.** 200, as `references` pages, against printing everything, which on a large tree is tens of thousands of lines.
- **Order.** Rows whose name equals the query first, then name, kind, path and line, against fold order, which depends on the file listing.
- **Empty query.** A usage error, against listing every declaration, which is a different command.
- **No match.** Exit `0` with a line saying it is not proof, as `references` exits `0` with no `bound` row, against a non-zero status that would read as "does not exist".
- **Line-less rows.** `path (no line: …)` in text; `line: null` with `note` in JSON.
- **JSON.** The `navigation/v0` envelope with `target.kind` `query`, then `symbols` rows `{kind, name, side, path, line, note}`, `page` and `not_seen`.
- **Names that would not round-trip** (a top-level method, an unspellable or non-UTF-8 name, a method of a name no project file declares) are left out, against printing a name `definition` rejects. The answer's `not_seen` names them.
- **Declarations not listed.** Classes and constants written in `class << self` (the fold does not record them), inherited and mixed-in members, names some other calls make (`delegate`, `attr`, `autoload`, `Struct` member writers) and the rest of the specification's list are named in `not_seen`, against listing them through a new walk or a change to the census, which typing reads.
- **Git-ignored files.** The answer does not claim they are unseen: `symbols` reads the configured files, which git ignore rules do not filter.

## Decision

The first option of each item, as `docs/internal-spec/navigation.md` § "`rigor symbols`" states them.

## To undo

Change `Navigation::Symbols`, `CLI::SymbolsCommand`, the specification section and `spec/rigor/cli/symbols_command_spec.rb` together. The MCP tool (#4181) and the skill (#4182) would read the document shape.
