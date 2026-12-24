# Commands, MCP tools and documents

Experimental (`navigation/v0`, `revision` 1). `rigor <command> --help` is the
authority for the installed version.

## Commands

```text
rigor definition [--format=text|json] [--overrides] [--config=PATH] TARGET
rigor references [--format=text|json] [--limit=N] [--offset=N] [--mentions] [--verdict=NAME] [--deadline=SECONDS] [--config=PATH] TARGET
rigor symbols    [--format=text|json] [--limit=N] [--offset=N] [--config=PATH] QUERY
```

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

## Refusals you will meet

| Reason | Meaning and next step |
| --- | --- |
| `unknown_symbol` | No project file declares that class. Check the spelling with `rigor symbols`; a gem's or RBS-only name is not answered. |
| `site_unrecoverable` | No `def` to point at (`attr_reader`, `define_method`, `alias`, a value constant). Use `references`, then search. |
| `opaque_receiver`, `unknown_self` | A position whose receiver is not known. Ask by symbol. |
| `site.untyped-receiver` and other `site.*` | The same, from `references`. Ask by symbol. |
| `definer.unowned` | The `def` has no single owner (top level, `define_method`). Search by text. |
| `no_target` | Nothing searchable there, or an operator name (`==`, `[]`). Search by text. |

A refusal prints no partial answer. It is not an empty one.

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
