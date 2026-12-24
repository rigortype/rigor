# Commands, MCP tools and documents

Experimental (`navigation/v0`, `revision` 1). `rigor <command> --help` is the
authority for the installed version.

## Commands

```text
rigor definition [--format=text|json] [--overrides] [--config=PATH] TARGET
rigor references [--format=text|json] [--limit=N] [--offset=N] [--mentions] [--verdict=NAME] [--deadline=SECONDS] [--config=PATH] TARGET
rigor symbols    [--format=text|json] [--limit=N] [--offset=N] [--config=PATH] QUERY
```

- What is read: `definition` by name and `symbols` take declarations from the
  `paths:` files; `references` reads every project file git does not ignore
  (vendored directories excluded). `references` ends with `not seen:`,
  `symbols` with `not listed:`; `definition` prints no such statement (only, with
  `--overrides`, that overrides come from the configured files), so a
  class reopened outside `paths:` is silently missing from it.
- `TARGET`: `Foo`, `Foo::Bar`, `Foo#bar`, `Foo.baz` or `FILE:LINE:COL`
  (1-based, the column in bytes, as `rigor type-of` counts). `references`
  refuses `Foo` alone as a usage error. `Foo::bar` is a usage error; write
  `Foo.bar`.
- `QUERY`: any part of a full name, case-insensitive, `#`, `.` and `::` literal.
- `--overrides`: adds the definitions in project descendants. Only the files in
  `paths:` are read for them. The text ends with `overrides read from the
  configured files only`; read `includers_open` and
  `outside_definers_possible` lines when printed.
- `--limit` defaults to 200. Headers keep the totals; a cut page ends with
  `rows printed: ...`. Page with `--offset`.
- Verdicts: `bound`, `unresolved` (with a reason code; `mention.*` codes are
  the mentions, counted inside the unresolved total), and the decided ones:
  `foreign` (another method of the name), `inert` (a word that is not a call,
  prose comments and strings included), `other_name` (a variable or another
  name with the same stem, and for `bar=` the `attr_*` line). A comment is a
  mention only where it reads as code; a string only when the whole string is
  the name or the name follows `.`, `#` or `:`.
- After the groups, `unclassified files:`, `unreadable files:` and
  `binary files skipped:` list files the scan could not account for. Search
  them yourself.
- `--mentions`: every `mention.*` row, not the first 5 of each group (all of
  them are listed anyway when no call row is `bound` or unresolved).
- `--verdict foreign|inert|other_name`: list those rows too.
- `--deadline`: stop typing files early; the rows left out are
  `world.incomplete`. Leave it off when you are about to edit.

Each command builds the project world, so a call can take seconds to tens of
seconds on a large project.

## Exit status

| Status | Meaning |
| --- | --- |
| `0` | Answered, also with no `bound` row or no match. |
| `1` | Refused. The reason is on stderr and in the JSON document. |
| `2` | Ambiguous name; the candidates are listed. |
| `64` | Usage error. No document. |
| `70` | The run crashed. No document. |

## Refusals

A refusal prints `rigor <command>: <reason>`, exits `1` and gives no partial
answer. It is not an empty answer. `symbols` never refuses.

| Reason | From | Meaning | Next step |
| --- | --- | --- | --- |
| `unknown_symbol` | both, by name | No `paths:` file declares that class (a gem's, an RBS-only name, a top-level method). | Check with `rigor symbols`; otherwise search the text. |
| `no_definer` (`definition`), `site.unresolved-class` (`references`) | by name | The class has no such method that Rigor can see. It may be defined outside `paths:`, or by a library. | Check the spelling with `rigor symbols`, then search. |
| `site_unrecoverable` | `definition` | There is no single `def` to point at: `attr_*`, `define_method`, `alias`, a value constant, or a `def` beside a mixin Rigor cannot place. | Ask `references` (not for a constant); search. |
| `definer.unowned` | `references` | The definer has no settled owner: `define_method`, `alias_method`, a `def` in a `refine` block or at top level. | Search. |
| `definer.outside-analysis` | `references`, by position | The `def` is in a file outside `paths:`, often a real override. | Ask by name about the class inside `paths:`, and search. |
| `surface.open`, `surface.incomplete-hierarchy` | `references`, by name or position | The set of methods is not closed: a mixin or superclass Rigor cannot follow. A reader nothing defines can give it too (`bar` where only `attr_writer :bar` exists). Common on real projects. | Asking again another way rarely helps. Search. |
| `unsettled_no_definer`, `external_unknown`, `rbs_site_unavailable` | `definition` | The method may come from a mixin or superclass Rigor cannot read, or from a library's signatures. | Search; for a library method, its callers may be in the library. |
| `external.declares` | `references`, by name | A library ancestor declares the method (`message` on a `StandardError` subclass). | Search; its callers may be in the library. |
| `site.forwarding-receiver` | `references` | `method_missing` answers the name. | Search. |
| `opaque_receiver`, `unknown_self` (`definition`); `site.untyped-receiver`, `site.unknown-self` and other `site.*` (`references`) | by position | The receiver is not known. | Ask by name. |
| `opaque_receiver` | by name | The "class" is a constant no file declares as a class (a value, an alias). | Ask about the real class; search. |
| `refined` | `definition` | A refinement may change which method runs. | Search. |
| `no_target` | both | Nothing to look up at that position. From `definition` also a call in a file outside `paths:`; from `references` also an operator name (`==`, `[]`). | Point at the name. Outside `paths:`, ask by name, or run `references` at the same position. For an operator, search. |
| `implicit_local` | `definition` | `it` or a numbered block parameter, not a method. | Nothing to look up. |
| `syntax_error` | by position | The file does not parse. | Fix it first. |
| `outside_project` | `references`, by position | The file is outside the project. | Run from that project's root. |
| `chain_truncated`, `stray_copy`, `singleton_hook`, `target_moved`, `generated` | `definition` | Rigor cannot give the whole set of definitions (or a plugin generates the method). | Search. |

## MCP tools

| Tool | Required | Optional |
| --- | --- | --- |
| `rigor_definition` | `target` | `overrides`, `config` |
| `rigor_references` | `target` | `limit`, `offset`, `mentions`, `verdict`, `deadline`, `config` |
| `rigor_symbols` | `query` | `limit`, `offset`, `config` |

Each returns the document of its command. A refused or ambiguous answer is a
normal result (`isError: false`): read `status`.

## Document fields

Every document: `schema`, `revision`, `command`, `target`, `status` (`ok`,
`refused`, `ambiguous`), `reason`, `candidates`.

- `definition`: `sites` (`path`, `line`, `column`, `mechanism`, `source`,
  `source_truncated`), `overrides`, `overrides_scope`, `includers_open`,
  `outside_definers_possible`.
- `references`: `name`, `family`, `deadline`, `counts`
  (`bound_definitions`, `bound_calls`, `unresolved`, `foreign`, `inert`,
  `other_name`, `total`), `groups` (`verdict`, `kind`, `reason`, `total`,
  `rows`), `files` (`unclassified`, `unreadable`, `binary`), `page`,
  `not_seen`. Rows carry `path`, `line`, `column`, `shape`, `source`,
  `source_truncated`. Read `total`, not the length of `rows`: a group's rows
  may be capped or paged.
- `symbols`: `symbols` (`kind`, `name`, `side`, `path`, `line`, `note`),
  `page`, `not_seen`.
