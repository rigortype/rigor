# Navigation commands: `navigation/v0`

Status: **Draft, experimental.** Binding specification for the commands an agent with no editor runs to navigate a project ([ADR-142](../adr/142-agent-navigation-commands.md)). `rigor definition` is the only one so far. `navigation/v0` is not frozen: a breaking change bumps `revision`, and the commands and flags are outside compatibility guarantees ([`docs/compatibility.md`](../compatibility.md)).

The keywords MUST, MUST NOT, SHOULD and MAY are used as in [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119).

## Computation

A navigation command builds the world `rigor lsp` builds (a `LanguageServer::ProjectContext` over the loaded configuration) for one request, inside a request scope, from the files as they are on disk. It adds no analysis and keeps nothing for the next run. For the same files on disk and the same position, a command and the editor MUST read one computation.

## Targets

`TARGET` is a symbol or a position. An argument ending in `:` and digits is a position.

| Argument | Reading |
| --- | --- |
| `Foo`, `Foo::Bar`, `::Foo` | a class, module or constant |
| `Foo#bar`, `Foo#bar?`, `Foo#bar!`, `Foo#bar=`, `Foo#==`, `Foo#[]`, `Foo#<=>` | instance method |
| `Foo.baz`, `Foo::Bar.baz` | singleton method |
| `Foo::bar` (lowercase last segment) | usage error, with the hint `Foo.bar` |
| `FILE:LINE:COL` | position |

**Position.** `LINE` and `COL` are 1-based. `COL` counts bytes, as `rigor type-of` counts it. A line the file does not have, and a column more than one past the end of its line, are usage errors.

**Symbol resolution** (ADR-113 WD3). The class part is matched against the names the project's configured files declare or write: every class and module, and every constant a file assigns (any right-hand side, `||=`, multiple assignment, an alias), under the name the write spells with its lexical prefix. An exact qualified match wins. With none, every project name whose trailing `::` segments equal the written name is a candidate: the command lists them and exits `2`, also where there is exactly one. A name written with a leading `::` matches exactly or not at all. No candidate is `unknown_symbol`. A name only RBS or a gem declares, and `Object` where no project file declares it, are unknown, and never stand ahead of a project candidate.

**A constant no file declares as a class or module** (a value, or an alias such as `Al = Real`) answers as a reference to it does: the symbol itself refuses `site_unrecoverable`, and a method of it (`Al#m`) refuses `opaque_receiver`. The constant is typed only where a reference is written, so a position inside the writing file MAY resolve a call through it.

## `rigor definition`

```text
rigor definition [--format=text|json] [--overrides] [--config=PATH] TARGET
```

- **Position.** The sites MUST equal the locations `textDocument/definition` answers for the same bytes on disk, and a refusal carries the reason the editor logs ([`language-server.md`](language-server.md) § "Definition"). The command only converts the column to the protocol's UTF-16 one.
- **Method symbol.** `Reflection::DefinitionAnswer.for_method` for the exact class, on the instance side for `#` and the singleton side for `.`. It is a lookup of the class's method, not a call: it follows ancestors, and it applies none of a call's checks (visibility, members a plugin supplies, refinements, mixins the tables cannot place, `method_missing`, `Foo.new` reading `initialize`), so a call may refuse where the symbol answers.
- **Class or constant symbol.** `Reflection::DefinitionAnswer.for_declaration`: every `class` / `module` header and class-creating constant write. A value constant or an alias refuses with `site_unrecoverable`.
- **Refusals** are all or nothing: no partial site is printed. The reasons are the editor's closed list, and `unknown_symbol`, which is this command's alone. A name no `def` defines (`attr_*`, `define_method`, `alias`) refuses with `site_unrecoverable`.
- **`--overrides`** adds, for a method symbol, the definitions that the project classes and modules holding the class in their ancestry put ahead of it (`DefinitionAnswer.with_descendants`). **Only the configured files are read for overrides**, and no site is listed from another file (a test's subclass, a support module): the answer says so in both formats (`overrides_scope`). A descendant whose definition cannot be listed refuses the whole answer, among the descendants the tables record: a class they do not see, such as `Anon = Class.new(User) do def anon … end`, is silently absent here and in the editor ([#4188](https://github.com/rigortype/rigor/issues/4188)). For a position, and for a symbol with no method, the flag changes nothing. A widened answer states what it may miss; neither statement refuses it:
  - `includers_open`, for a module's instance method only: `true` where a mixin the tables cannot place may include the module (`References::ReverseAncestry#open?`, over every Ruby file under the configuration's directory), or where a file outside the configured ones includes, prepends or extends the module or one of its recorded includers, or subclasses one (the editor's reading of those files; names are compared by their last segment). `false` is not proof that no other includer exists (a framework that mixes a helper into its views writes no call). It is `null` for a class and for a module's singleton method.
  - `outside_definers_possible`: `true` where the editor's scan of the files outside the configured ones finds a class or module that may define the name on a descendant of the target, one of the checks on which the editor refuses a call; a declaration there that mixes in a module no such file declares counts. `false` is not proof either: that scan reads names, not values.

## Output

**Text** is the default and its layout is not contract. A widened answer ends with the line `overrides read from the configured files only`, and a line for each of `includers_open` and `outside_definers_possible` that is `true`. Each site is `path:line:col`, the source line and a caret under the name. A source line is cut at **160 characters**; where the name sits past the first 120, the cut starts 40 characters ahead of it. A candidate is printed one per line. A refusal prints `rigor definition: <reason>` on stderr.

**`--format=json`** writes one document to stdout, for every exit status but `64` and `70`. Every field is present on every object of its kind (`null` or `[]` when empty or inapplicable).

| Field | Content |
| --- | --- |
| `schema`, `revision` | `"navigation/v0"`, `1`. |
| `command` | `"definition"`. |
| `target` | `{argument, kind, path, line, column, class, method, scope}`: `argument` as passed; `kind` is `position` (`path` as written, `line`, `column`) or `symbol` (`class` without a leading `::`, `method`, `scope` `instance` or `singleton`). |
| `overrides` | Whether `--overrides` was given. |
| `status` | `ok`, `refused` or `ambiguous`. |
| `reason` | The refusal's reason, else `null`. |
| `overrides_scope` | `"configured_files"` where `--overrides` widened a method symbol's answer, else `null`. |
| `includers_open` | `true` or `false` where it widened a module's instance method, else `null`. |
| `outside_definers_possible` | `true` or `false` where it widened a method symbol's answer, else `null`. |
| `candidates` | The symbols to ask again with, else `[]`. |
| `sites` | `[{path, line, column, mechanism, source, source_truncated}]`, in the editor's order, `[]` unless `ok`. |

A site's `path` is relative to the working directory, with `/` separators (`..` for a file outside it). `line` and `column` are 1-based and locate the name; `column` counts bytes. `mechanism` is `def`, `block_def`, `unattributed_def`, `header`, `superclass_header`, `constant_write` or `local`.

## Exit status

| Status | Meaning |
| --- | --- |
| `0` | Answered. |
| `1` | Refused. The JSON document is still written. |
| `2` | Ambiguous symbol. The JSON document is still written. |
| `64` | Usage error: a target that is neither form, a file or place that does not exist, an unknown flag, an unreadable configuration. No document. |
| `70` | The run crashed (`CLI::FATAL_ERRORS`). No document. |

A configuration naming a `target_ruby` the parser does not support exits `1` with the diagnostic `rigor check` gives and no document.
