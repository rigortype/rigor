# Navigation commands: `navigation/v0`

Status: **Draft, experimental.** Binding specification for the commands an agent with no editor runs to navigate a project ([ADR-142](../adr/142-agent-navigation-commands.md)). `rigor definition`, `rigor references` and `rigor symbols` are the ones so far. `navigation/v0` is not frozen: a breaking change bumps `revision`, and the commands and flags are outside compatibility guarantees ([`docs/compatibility.md`](../compatibility.md)).

The keywords MUST, MUST NOT, SHOULD and MAY are used as in [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119).

## Computation

A navigation command builds the world `rigor lsp` builds (a `LanguageServer::ProjectContext` over the loaded configuration) for one request, inside a request scope, from the files as they are on disk. It adds no analysis and keeps nothing for the next run. For the same files on disk and the same position, a command and the editor MUST read one computation.

## Targets

`rigor definition` and `rigor references` take a `TARGET`; `rigor symbols` takes a free `QUERY`.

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

## `rigor references`

```text
rigor references [--format=text|json] [--limit=N] [--offset=N] [--mentions] [--verdict=NAME] [--deadline=SECONDS] [--config=PATH] TARGET
```

Every spelling of a method's name, grouped by verdict: the name ledger of [`language-server.md`](language-server.md) § "References" (`References::Ledger`, [ADR-136](../adr/136-references-and-rename.md)), read on the bytes on disk. `TARGET` is a method symbol or a position; a class or constant symbol (`Foo`) is a usage error.

- **Position.** A `def` name or a call's name. The `bound` rows MUST equal the locations `textDocument/references` answers for the same bytes on disk with no deadline, definitions included (`includeDeclaration`). A refusal carries the reason the editor logs.
- **Method symbol.** The class resolves as for `definition`. The lookup is the class's, on the instance side for `#` and the singleton side for `.`:
  - Where the first definer on the class's chain (or, where the chain holds no definer, on the implicit `Object` tail) records a `def`, the family is seeded from that definer's owner and side, as a cursor on the `def` is: `Sub#inherited` seeds from `Base`. A top-level `def` refuses `definer.unowned`, as the cursor on it does.
  - A name no `def` defines is seeded as a call on an exact receiver of the class is, over its project descendants, and refuses with the reason that call would: an `attr_*` name answers where a call binds, and a `define_method` name refuses `definer.unowned`. A name no table holds refuses with the lookup's reason.
  - An operator name (`==`, `[]`) refuses `no_target`: the ledger searches for identifiers only.
- **Typing.** No deadline by default: every file with an open call of the name is typed, as far as the ledger's tier 2 reads it ([`language-server.md`](language-server.md) § "The ledger's tier 2"). `--deadline SECONDS` restores the editor's cut, and the call rows of files left untyped are `world.incomplete`.
- **Disk only.** No buffer is open, so no row is `world.unsaved`.

### What is printed

The groups cover the ledger: every row is printed or counted, and each header carries the number of all its rows. In order:

1. `bound` definitions (`def` rows), then `bound` calls (calls and `super`). A header of a `bound` group also carries the number of unresolved rows.
2. One group per unresolved reason code that is not a `mention.*`, in code order, then one per `mention.*` code.
3. One counted line each for `foreign`, `inert` and `other_name`, which `--verdict NAME` lists as well.

Rows of a group are sorted by path, then byte offset. Beside the groups, outside their sum, the files the scan could not classify, the files it could not read (or whose path is not UTF-8) and the binary files it skipped are listed by path. An unclassified text file also has `mention.unclassified-file` rows, so it shows in both places.

- **Mentions.** A `mention.*` group lists its first **5** rows and its total; `--mentions` lists all. Where no `call`-shaped or `super` row of the ledger is `bound` or unresolved (a definition does not count), every `mention.*` group is listed in full, and the default `--limit` does not apply.
- **Paging.** `--limit` (default **200**) and `--offset` page the listed rows in print order, across groups. A row left out of the page is still counted in its group's header, and a text answer that printed fewer rows than it listed says so.
- **Source lines** are cut at **160 characters** as for `definition`, and then printed without their indentation, with no caret under the name ([ADR-142](../adr/142-agent-navigation-commands.md), amendment 2026-12-24).

### What the ledger cannot see

Every `ok` answer, in both formats and also when it holds nothing but the definition, MUST state that the ledger does not see names built at run time, callers outside the corpus (a gem, the framework, a vendored directory, a submodule), git-ignored files, and calls that do not spell the name (`Foo.new` for `initialize`, `x.()` for `call`, interpolation for `to_s`, `for` for `each`, `&x` for `to_proc`, pattern matching for `deconstruct` and `deconstruct_keys`; [ADR-136](../adr/136-references-and-rename.md) WD6). A count of `bound` rows is never printed without the count of unresolved rows beside it. No row count is proof that a method is unused.

## `rigor symbols`

```text
rigor symbols [--format=text|json] [--limit=N] [--offset=N] [--config=PATH] QUERY
```

The declarations of the configured files whose name, as printed, contains `QUERY` case-insensitively ([ADR-142](../adr/142-agent-navigation-commands.md) WD1).

- **Query.** Matched literally against the whole qualified name, so `#`, `.` and `::` are text (`Issue#clos`). It is not a `TARGET`. It is read as UTF-8; an empty one, one that is not valid UTF-8, or a count of arguments other than one is a usage error.
- **Reading.** Only the discovery fold's per-file bundles, and a parse of each file that declares a match. No type environment, project scan or scope is built and nothing is typed: the command takes the fold from `ProjectContext#discovery_fold_for`, not the fold view a position reads (which builds the environment).
- **Rows.** One per declaration site, each a kind (`class`, `module`, `method`, `constant`), a name, the side of a method and the file with the line of the name. Every site the fold holds is listed, reopenings and both files of a method included. A constant write that creates a class or module (`K = Class.new`, `M = Module.new`, `S = Struct.new(:a)`) is listed by its `class` or `module` row, not as a constant. A method a bare `module_function` covers is listed on both sides.
- **No line.** A method that no `def` in a file defines there (`attr_*`, `define_method`, `alias`, a `Struct` or `Data` member, `def_delegators`, `class_attribute`) is listed once for that file without a line, and says a call or an alias made it, not a `def` the command can place. A file with both an `attr_*` and a `def` of the name shows the `def`'s line, and so does a `def` whose name an `alias` or `alias_method` later takes, except one written in a block (`included do`), whose row has no owner. A declaration the file no longer yields (its bytes moved since the fold read them) has no line either, and a type so lost is listed as a `constant`.
- **Names.** A name is listed only where the symbol grammar reads it back as the same class, method and side, and the resolver of § "Targets" matches it exactly, so it can be passed back to `rigor definition` and `rigor references` unchanged; those may still refuse it (`rigor references` refuses a class or constant and an operator name, `rigor definition` refuses a value constant). Left out for that reason: a name the grammar cannot spell (`define_method("a b")`, an anonymous class), a method of a name no project file declares, a top-level method, and a name held in another encoding than UTF-8. A constant under a compact header the fold re-anchors is named as the class is.
- **Order.** Rows whose name equals the query (ignoring case) first; then by name, kind, path and line.
- **Paging.** `--limit` (default **200**) and `--offset`, checked as `references` checks them. The total is printed ahead of the rows, and a cut page says which rows it holds.
- **Rule 3.** Every answer, empty or not, states in both formats, with the same items, what the list does not hold:
  - names only RBS or a gem declares;
  - names built at run time (`define_method` or `attr_*` with a computed name, `const_set`);
  - names some other calls make (`delegate`, `attr`, a literal `autoload`, `Struct` member writers);
  - files outside `paths:`, files `exclude:` drops and files that cannot be read (a file with a syntax error is listed as far as the parser recovers it);
  - top-level methods, `def`s in a `def` or a `refine` block, and methods of an object or of a class no project file declares (`def String.shout`);
  - inherited, included or extended methods under the receiving name (a subclass's, or `M.x` after `extend self`): a method is listed where it is written;
  - classes and constants written in `class << self`, with the class's methods: the walks behind the fold do not record them;
  - constants written by path in a multiple assignment or `rescue =>`, or through a computed base (`klass::X = 1`);
  - names the symbol grammar cannot spell or that are not UTF-8.

  An empty answer also says that no match is not proof that no such name exists. It exits `0`, as a `references` answer with no `bound` row does.

## Output

**Text** is the default and its layout is not contract. A widened answer ends with the line `overrides read from the configured files only`, and a line for each of `includers_open` and `outside_definers_possible` that is `true`. Each site is `path:line:col`, the source line and a caret under the name. A source line is cut at **160 characters**; where the name sits past the first 120, the cut starts 40 characters ahead of it. A candidate is printed one per line. A refusal prints `rigor definition: <reason>` on stderr.

The rest of this section is about `definition`, except the field table's envelope, which every command writes.

For `references`, the text of an `ok` answer names the family, prints the counts of the five verdicts, the groups (each `path`, then one `line:col source` line per row), the file lists, and the statement above. A row has no caret: its column locates the name in the file, counted in bytes. It is not a count into the printed text, which has lost its indentation and may be cut.

**`--format=json`** writes one document to stdout, for every exit status but `64` and `70`. Every field is present on every object of its kind (`null` or `[]` when empty or inapplicable).

| Field | Content |
| --- | --- |
| `schema`, `revision` | `"navigation/v0"`, `1`. |
| `command` | `"definition"`, `"references"` or `"symbols"`. |
| `target` | `{argument, kind, path, line, column, class, method, scope}`: `argument` as passed; `kind` is `position` (`path` as written, `line`, `column`), `symbol` (`class` without a leading `::`, `method`, `scope` `instance` or `singleton`) or, for `symbols`, `query` (every other field `null`). |
| `overrides` | Whether `--overrides` was given. |
| `status` | `ok`, `refused` or `ambiguous`. |
| `reason` | The refusal's reason, else `null`. |
| `overrides_scope` | `"configured_files"` where `--overrides` widened a method symbol's answer, else `null`. |
| `includers_open` | `true` or `false` where it widened a module's instance method, else `null`. |
| `outside_definers_possible` | `true` or `false` where it widened a method symbol's answer, else `null`. |
| `candidates` | The symbols to ask again with, else `[]`. |
| `sites` | `[{path, line, column, mechanism, source, source_truncated}]`, in the editor's order, `[]` unless `ok`. |

`references` writes the envelope (`schema`, `revision`, `command`, `target`, `status`, `reason`, `candidates`) and:

| Field | Content |
| --- | --- |
| `name` | The method name, `null` unless `ok`. |
| `family` | The `Owner#name` / `Owner.name` definers the rows are verdicts against, `[]` unless `ok`. |
| `deadline` | The `--deadline` in seconds, else `null`. |
| `counts` | `{bound_definitions, bound_calls, unresolved, foreign, inert, other_name, total}`, `null` unless `ok`. `total` is the sum of the others and of all groups' `total`. |
| `groups` | `[{verdict, kind, reason, total, rows}]` in the order above; `kind` is `definitions` or `calls` for a `bound` group, else `null`; `reason` is set for an `unresolved` group. The `bound` and decided groups are present with `total` 0; an unresolved group only where it holds rows. `[]` unless `ok`. |
| `rows` | `[{path, line, column, shape, source, source_truncated}]`, those the budget and the page print. `shape` is the ledger's occurrence shape (`def`, `call`, `super`, `symbol`, …). |
| `files` | `{unclassified, unreadable, binary}`, each a list of paths, `[]` unless `ok`. |
| `page` | `{limit, offset, listed, printed}`, `null` unless `ok`. `limit` is `null` where nothing cuts the list; `listed` counts the rows selected before the page. |
| `not_seen` | What the ledger cannot see, a list of sentences, on every document. |

`symbols` writes the envelope (with `status` always `ok`, `reason` `null` and `candidates` `[]`) and:

| Field | Content |
| --- | --- |
| `symbols` | `[{kind, name, side, path, line, note}]`, the page's rows. `kind` is `class`, `module`, `method` or `constant`; `side` is `instance` or `singleton` for a method, else `null`; `line` is `null` and `note` says why where no line is read. |
| `page` | `{limit, offset, listed, printed}`; `listed` is the total number of matching rows. |
| `not_seen` | What the list does not hold, a list of sentences, on every document. |

A site's `path` is relative to the working directory, with `/` separators (`..` for a file outside it). `line` and `column` are 1-based and locate the name; `column` counts bytes. `mechanism` is `def`, `block_def`, `unattributed_def`, `header`, `superclass_header`, `constant_write` or `local`.

## Exit status

| Status | Meaning |
| --- | --- |
| `0` | Answered. |
| `1` | Refused. The JSON document is still written. |
| `2` | Ambiguous symbol. The JSON document is still written. |
| `64` | Usage error: a target that is neither form, a file or place that does not exist, an unknown flag, an unreadable configuration. No document. |
| `70` | The run crashed (`CLI::FATAL_ERRORS`). No document. |

An answer with no `bound` row is `0`.

A configuration naming a `target_ruby` the parser does not support exits `1` with the diagnostic `rigor check` gives and no document.
