# Navigation Commands: `navigation/v0`

Status: **Draft, experimental.** Binding specification for agent navigation CLI commands ([ADR-142](../adr/142-agent-navigation-commands.md)). `navigation/v0` is not frozen: breaking changes bump `revision`, and commands/flags stay outside compatibility guarantees ([`docs/compatibility.md`](../compatibility.md)).

Keywords MUST, MUST NOT, SHOULD, and MAY follow [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119).

## Computation and Targets

Navigation commands evaluate disk files inside a single request scope matching `rigor lsp`'s world computation ([`language-server.md`](language-server.md)). For identical disk state and position, CLI and editor MUST agree.

`TARGET` is a symbol or `FILE:LINE:COL` (1-based `LINE`, 1-based byte `COL`; out-of-bounds line/col is a usage error):
- `Foo`, `Foo::Bar`, `::Foo` → class, module, or constant
- `Foo#bar` (+ `?`/`!`/`=`/operators) → instance method; `Foo.baz` → singleton method; `Foo::bar` → usage error hinting `Foo.bar`
- **Symbol resolution:** Matches project-declared classes, modules, and assigned constants (exact qualified match wins; else trailing `::` segment matches list candidates and exits `2`; leading `::` matches exact only; zero matches → `unknown_symbol`; RBS/gem-only names and undeclared `Object` never outrank project candidates). Value/alias constants refuse `site_unrecoverable` (or `opaque_receiver` for methods).

## Commands

### `rigor definition [--format=text|json] [--overrides] [--config=PATH] TARGET`

- **Position:** Identical sites and closed refusal reasons to `textDocument/definition` ([`language-server.md`](language-server.md#definition-textdocumentdefinition)), keeping byte columns.
- **Symbol:** Exact class lookup (`for_method` follows ancestors without call-site visibility/plugin/refinement checks; `for_declaration` returns headers and class-creating constant writes). Refusals are all-or-nothing (closed list + `unknown_symbol`; `attr_*`/`define_method`/`alias` → `site_unrecoverable`).
- **`--overrides`:** Widens method symbols across recorded project descendants in configured files (`overrides_scope: "configured_files"`), also reporting `includers_open` (for module instance methods) and `outside_definers_possible` (both `false` are conservative, not proofs).

### `rigor references [--format=text|json] [--limit=N] [--offset=N] [--mentions] [--verdict=NAME] [--deadline=SECONDS] [--config=PATH] TARGET`

Runs the tier-2 name ledger ([`language-server.md`](language-server.md#references-textdocumentreferences)) on disk files (`TARGET` is method symbol or position; class/constant → usage error; operators → `no_target`):
- **Defaults:** No typing deadline unless `--deadline SECONDS` is given (`world.incomplete` for cut files); no open buffers (`world.unsaved` absent); `--limit 200`, `--offset 0`.
- **Groups & paging:** Prints `bound` (definitions, calls) → `unresolved` non-`mention.*` → `mention.*` (first 5 rows unless `--mentions` or zero `bound`/unresolved call/super rows) → `foreign` / `inert` / `other_name` (listed when `--verdict NAME`), plus unclassified/unreadable/binary file lists. Source lines truncate at 160 chars.
- **Mandatory disclosure (`not_seen`):** Every `ok` answer MUST state what the ledger cannot see (runtime names, external/vendored/gitignored callers, implicit calls like `.new`→`initialize`, `x.()`, interpolation, `for`, `&x`, pattern matching) and always pair `bound` counts with `unresolved` counts.

### `rigor symbols [--format=text|json] [--limit=N] [--offset=N] [--config=PATH] QUERY`

Searches configured-file discovery fold declarations case-insensitively by literal substring `QUERY` (no type environment built; `--limit 200`, `--offset 0`):
- **Rows & names:** Emits `class`, `module`, `method`, and `constant` rows (`Class.new`/`Module.new`/`Struct.new` emit `class`/`module`; `module_function` emits both sides; non-`def` definitions emit `line: null` with a note). Emits only UTF-8 names round-trippable by `TARGET` grammar. Exact case-insensitive matches sort first, then `(name, kind, path, line)`.
- **Mandatory disclosure (`not_seen`):** Every answer (including empty) MUST state omissions (RBS/gem-only, runtime-generated, `delegate`/`attr`/`autoload`/`Struct` writers, excluded/outside-`paths:`/unreadable files, top-level/nested-in-`def`/`refine`/non-project methods, inherited/included/extended views, `class << self` internals, non-UTF-8/unspellable names) and that empty results are not proof of absence.

## `navigation/v0` JSON Document and Exit Status

`--format=json` writes one document on all exit codes except `64` and `70` (all fields present; `null` or `[]` when inapplicable):

- **Shared envelope:** `schema` (`"navigation/v0"`), `revision` (`1`), `command`, `target` (`{argument, kind, path, line, column, class, method, scope}`), `status` (`ok` | `refused` | `ambiguous`), `reason`, `candidates`.
- **`definition` fields:** `overrides`, `overrides_scope`, `includers_open`, `outside_definers_possible`, `sites` (`[{path, line, column, mechanism, source, source_truncated}]` with `mechanism`: `def` | `block_def` | `unattributed_def` | `header` | `superclass_header` | `constant_write` | `local`).
- **`references` fields:** `name`, `family`, `deadline`, `counts` (`{bound_definitions, bound_calls, unresolved, foreign, inert, other_name, total}`), `groups` (`[{verdict, kind, reason, total, rows}]`), `rows` (`[{path, line, column, shape, source, source_truncated}]`), `files` (`{unclassified, unreadable, binary}`), `page` (`{limit, offset, listed, printed}`), `not_seen`.
- **`symbols` fields:** `symbols` (`[{kind, name, side, path, line, note}]`), `page`, `not_seen` (`status` always `ok`).

**Exit codes:** `0` answered (even with 0 `bound`/symbol rows); `1` refused (or unsupported `target_ruby` with no JSON); `2` ambiguous symbol; `64` usage/config error (no JSON); `70` fatal crash (no JSON).
