# The MCP navigation tools take the CLI's arguments under the CLI's names

- **PR:** [#4217](https://github.com/rigortype/rigor/pull/4217)
- **Issue:** [#4181](https://github.com/rigortype/rigor/issues/4181)
- **Class:** open-choice
- **Precedent:** [ADR-142](../docs/adr/142-agent-navigation-commands.md)
- **Decided:** 2026-12-24

## Background

ADR-142 WD5 says `rigor_definition`, `rigor_references` and `rigor_symbols` return the `navigation/v0` document of their command, dispatched in-process. It and #4181 left the argument schemas and the wording of the descriptions to the implementation. The commands are experimental, so each can still change.

## Options and trade-offs

- **The target.** One `target` string as the CLI takes it, or separate `file`, `line`, `col` and `symbol` properties as `rigor_type_of` has. Two shapes need a second grammar and a rule for a call that gives both, and the column counts bytes either way.
- **The query of `rigor_symbols`.** `query`, as the command names its operand, or `target` like the other two. It is free text matched against names, not the symbol-or-position grammar.
- **Option names and defaults.** Properties named as the flags with the CLI's defaults (`limit` 200), or a lower limit for MCP. A lower one makes the tool's document differ from the command's for the same arguments, which #4181's acceptance rules out.
- **A value the schema's type excludes.** Pass a non-boolean `mentions` or `overrides` to the command so it refuses it, or read it for truthiness, or drop it. Dropping it answers a question the caller did not ask.
- **`verdict`.** An `enum` in the schema, as `params` has, or free text the command checks.
- **Rule 3 in the descriptions.** #4181 asks each description for two statements: unresolved rows are not proven non-callers, and no rows is not evidence a method is unused. Say both on all three, or each only where the tool's document has the thing spoken of. `rigor_definition` and `rigor_symbols` return no unresolved rows.

## Decision

- `rigor_definition` and `rigor_references` take one `target` string; `rigor_symbols` takes `query`. Both are required, and an empty `query` reaches the command, which refuses it. A `target` or `query` that is not a string is `-32602`, as a `files` that is not a list is for `rigor_lens`.
- Properties are named as the flags (`limit`, `offset`, `mentions`, `verdict`, `deadline`, `overrides`, `config`) and carry no server-side default.
- A non-boolean switch is passed as `--flag=value` and comes back as the command's usage error.
- `verdict` has an `enum`, pinned by a spec to `Navigation::Listing::DECIDED`.
- `rigor_references` says both statements and names `not_seen`. `rigor_definition` says a refusal or an answer with no sites is not evidence of disuse. `rigor_symbols` says no rows is not evidence a name does not exist or is unused, and names `not_seen`.

## To undo

The schemas are the three entries of `Rigor::MCP::Server::TOOLS` and the argument mapping is `NAVIGATION_TOOLS`; each choice has its sentence in `docs/internal-spec/mcp.md` § "Navigation tools" and its example in `spec/rigor/mcp/server_navigation_spec.rb`. Nothing outside the server reads them.
