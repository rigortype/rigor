# `rigor lens` Output: `lens/v0`, Revision 1

Status: **Draft, experimental.** Binding specification for `rigor lens` ([ADR-113](../adr/113-rigor-lens.md)). Excluded from compatibility guarantees until `lens/v1` ([`docs/compatibility.md`](../compatibility.md)); breaking changes bump `revision`. Type strings and diagnostic firing are never contract (ADR-50).

Keywords MUST, MUST NOT, SHOULD, and MAY follow [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119).

## Computation, Invocation, and Conventions

```text
rigor lens [--format text|json] [--config FILE] [--workers N] FILE...
```

- **Computation:** Runs `--incremental` (sharing snapshot with `rigor check --incremental`, forcing targets into the analysed set). Diagnostics (pre-baseline) and declaration facts MUST match `rigor check --no-cache`. Cannot be served from `analysis.run-diagnostics`.
- **Arguments & exit status:** Duplicate targets produce one `files` entry per arg (subsequent copies report `status: "duplicate"`). Exit `0`: `>= 1` target `ok`; `1`: none `ok` (JSON still written); `64`: usage/config error (no JSON); `70`: fatal crash (no JSON; single-target failures report `status: "failed"`).
- **Conventions:** Paths are working-directory-relative with `/` separators (no computed absolute paths; documents are cwd-bound). Spans are `{start_line, start_column, end_line, end_column, start_offset, end_offset}` (1-based line, 0-based end-exclusive byte column/offset). Digests are `xxh3-64:<16 lowercase hex>`. Every field of each object kind is always present (`null` or `[]` when empty); absent fields denote missing capabilities.

## Document and Context

Top-level JSON: `schema` (`"lens/v0"`), `revision` (`1`), `producer` (`{name, version, engine_source}`), `context`, `capabilities` (`["class", "module", "method", "attribute", "constant", "module_function", "builder", "alias", "body_return", "diagnostics", "inputs", "claims", "extrbs"]`), `files`, `members`, `claims` (`null` unless `--claims`, [`lens-claims.md`](lens-claims.md)).

- **`context`:** `config`, `target_ruby`, `rbs_version`, `signature_roots`, `signature_digest`, `plugins` (`[{id, version}]`), `lockfiles` (`[{path, digest}]`), `digest` (opaque equality digest over all other `context` fields).

## `files` Entries

Each entry has `argument`, `path`, `status` (`ok` | `not_found` | `not_ruby` | `outside_project` | `duplicate` | `parse_error` | `failed`), `reason`, `digest`, `complete` (`omissions.empty?`), `omissions`, `sites`, `diagnostics` (`[{rule, severity, message, line, column}]`, 1-based), and `inputs` (`[{path, digest}]` of read project Ruby files; excludes signatures/gems/plugins, so unchanged `inputs` is not proof of unchanged facts).

- **Modelled sites:** `class` / `module` bodies; `def` / `def self.x` / `class << self` `def` / top-level `def` (`Object` instance `private`); direct `attr_*`; direct bare `X = value` (`constant`); direct `Foo = Data.define(:a, ...)` / `Struct.new(:a, ...)` (`builder`, emitting `class` + `attribute` field sites + block methods); direct `alias` / `alias_method` with literal names (`alias`); direct `def` after bare `module_function` in a module (`module_function: true`).
- **Omissions (`[{kind, owner, scope, name, span, reason: "unsupported_kind"}]`):** Compound/path/non-direct constant writes, non-modelled `Data`/`Struct` forms, computed/wrapped/control-flow `alias`, `define_method`, non-`self` `def`, declarations inside blocks, `class << obj`, `refine`, plugin-synthesized members, and named/toggled/control-flow `module_function`. Omissions with `(owner, scope)` and `name: null` count as project definitions of every member on that side.

## `sites`

Fields: `key` (`<path>:<start_offset>-<end_offset>:<ordinal>`, ephemeral), `kind` (`class` | `module` | `method` | `attribute` | `constant`), `name`, `owner`, `scope` (`instance` | `singleton` | `null`), `attribute` (`reader` | `writer` | `accessor` | `null`), `members`, `builder` (`"data"` | `"struct"` | `null`), `alias_of`, `value` (constant slot), `module_function`, `ordinal`, `span`, `contract_span`, `anchor`, `visibility` (`public` | `protected` | `private` | `null`), `contract` (`"inline"` | `null`), `params`, `block`, `body_return`.

- **Constant `value`:** Cross-file inferred value (`inferred`), else RBS declaration (`sig` / `library` / trailing `inline` in same file), else `unavailable` (`not_computed`).
- **`visibility`:** File-local visibility calls (`initialize*`/`respond_to_missing?` default `private`; top-level `def` `private`; conditional/dynamic/partial calls → `null`); constants follow direct `private_constant`.
- **`contract`:** `"inline"` iff site has a contract comment (incl. `@extrbs`) AND defines a member with a non-defaulted inline declaration (`inferred-signature` and block-only annotations stay `null`).

## `members` and `slots`

One entry per `(owner, scope, name)` defined in requested files (`module_function` emits both sides; singleton return drops if body touches `self`/`super`/ivars/cvars or returns `owner`).

- **Member fields:** `owner`, `scope`, `name`, `kind` (`method` | `attribute`), `visibility` (common visibility or `null`), `sites`, `also_defined_at` (`[{path, line}]`), `basis` (`contract` | `single_site` | `contested`), `overloads` (`[{rbs, params, block, return}]`).
  - `params`: `[{name, kind, type}]` (`kind`: `required` | `optional` | `rest` | `post` | `keyreq` | `key` | `keyrest`; `name` is `null` if unnamed; `type` is a slot, with undeclared params reading `dynamic` `provenance: "inferred"` / `cause: "inferred_return_untyped"`), or `null` for `...` / `(?)` / unreadable contracts.
  - `block`: `{required, type}` (`type` is a slot carrying the block's RBS function type inside braces, e.g. `(::Integer) -> void`), or `null` if none declared/detected (`&blk` or non-nested `yield` without contract emits `{required: false, type: <dynamic>}`; defaulted `?{ (?) -> untyped }` blocks are not read as declared).
  - `rbs`: `sig-gen` spelling with authored `%a{rigor:v1:…}` annotations first, or `null` if any slot is `unavailable`.
- **Defaulted inline marks:** `rigor:v1:inferred-signature` is not a contract; `rigor:v1:inferred-return` has `basis: "contract"` with inferred `return` (`unavailable` if `contested`).
- **Slot states:**
  - `typed`: `{type, provenance, path, from_site}` (`provenance`: `sig` | `inline` | `inferred` | `plugin:<id>` | `library`).
  - `dynamic`: `{type: "untyped", provenance, path, from_site, cause}` (ADR-75 `cause` or `null`).
  - `unavailable`: `{reason}` (`contested` | `not_computed` | `definition_build_failed`; never spelled `"untyped"`).

## Anchors

`anchor` is `<1-based first line>:<low 16 bits xxh3-64 hex>` hashed over: (1) contiguous leading contract comments (`#:`, `#[`, `# @rbs`, `# @extrbs`, plus indented `@rbs`/`@extrbs` continuations; excluding `#:nodoc:`/prose/magic), (2) declaration span bytes, and (3) trailing `#:` on the declaration's last line (builder fields hash only trailing `#:` off the assignment's first line). Consumers MUST re-associate whenever file `digest` moves.

*Revision 1 omits:* named-type references, inherited members, symbol queries, plugin-synthesized members, separate `@extrbs` provenance, inferred refinements, effect labels, source bodies, and callers.
