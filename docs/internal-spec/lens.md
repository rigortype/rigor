# `rigor lens` output: `lens/v0`, revision 1

Status: **Draft, experimental.** Binding specification for `rigor lens` ([ADR-113](../adr/113-rigor-lens.md)). `lens/v0` is not frozen: breaking changes bump `revision`, and the command and flags are excluded from compatibility guarantees until `lens/v1` ships ([`docs/compatibility.md`](../compatibility.md)). Type strings and diagnostic firing are never part of the contract (ADR-50 § Decision 3).

The keywords MUST, MUST NOT, SHOULD and MAY are used as in [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119).

## Computation

A lens is `rigor check` for its targets, rendered as a map:

- The session is `--incremental`, rooted at configured `paths:` (sharing the snapshot with `rigor check --incremental`).
- Targets are forced into the analysed set and analysed in the lens process; rows are computed from the same seeded scope index the check rules read.
- A lens MUST report, per target, the diagnostics `rigor check --no-cache` reports (before baseline filtering). Declaration facts (sites, members, contracts) MUST agree with `check`. Inferred types are narrower than `check`'s (§ Sites).
- A lens cannot be answered from the run-result slot: a cold lens costs a full `check`, and a warm lens costs the engine's warm recheck floor once per invocation regardless of target count.

## Invocation

```text
rigor lens [--format text|json] [--config FILE] [--workers N] FILE...
```

- Each `FILE` resolves against the working directory; multiple targets share one run. Duplicate targets (in any spelling) produce one `files` entry per argument: the first carries the answer and later ones read `duplicate`, keeping every site key unique.
- `--format json` writes one JSON document to stdout after computation; progress and errors go to stderr. Text format layout is not a contract, except for anchor token syntax (§ Anchors).
- Exit status (exit `2` is reserved for an ambiguous symbol query, absent in revision 1):

  | Status | Meaning |
  | --- | --- |
  | `0` | At least one target has `status: "ok"`. Code diagnostics never change exit status. |
  | `1` | No target has `status: "ok"`. The JSON document is still written. |
  | `64` | Usage error (no target, unknown flag, unreadable configuration). No document is written. |
  | `70` | Run crashed (`CLI::FATAL_ERRORS`). No document is written. Single-target failures report `status: "failed"`, not exit 70. |

## Serialization conventions

- **Root.** The working directory. Rigor auto-detects `sig/`, `Gemfile.lock`, and `rbs_collection.lock.yaml` there; configured paths resolve to absolute first, then relative to the root.
- **Paths** are root-relative with `/` separators (using `..` for paths outside root). Paths, site keys, and `context.digest` depend on the working directory: consumers MUST NOT reuse a document from another working directory. No computed absolute path appears in the document; `argument` echoes the caller's input.
- **Spans** are `{start_line, start_column, end_line, end_column, start_offset, end_offset}` (Prism locations). Lines are 1-based; columns and offsets are 0-based, end-exclusive **byte** counts with no newline normalisation.
- **Digests** are `xxh3-64:<16 lowercase hex>` over exact bytes. `context.digest` is opaque (compare for equality only).
- **Field presence.** Every listed field is present on every object of that kind (`null` or `[]` when empty/inapplicable). Fields added in later revisions are absent here; an absent field means the capability is unavailable, never an empty answer.

## Document

```json
{
  "schema": "lens/v0",
  "revision": 1,
  "producer": { "name": "rigor", "version": "0.4.3", "engine_source": null },
  "context": { "...": "§ Context" },
  "capabilities": ["class", "module", "method", "attribute", "constant", "module_function", "builder", "alias", "body_return", "diagnostics", "inputs", "claims", "extrbs"],
  "files": [ { "...": "§ Files" } ],
  "members": [ { "...": "§ Members" } ],
  "claims": null
}
```

- `producer.engine_source`: engine source identity when running from a checkout (`EngineSource.process_identity`), `null` for an installed gem, `"unknown"` if uncomputable. Matching `version` with differing or `"unknown"` `engine_source` may mean different engines.
- `capabilities`: row kinds and optional fields this revision emits. Consumers MUST NOT treat a missing capability as an empty answer. `extrbs` indicates `@extrbs` lines are read as part of inline contracts ([#1073](https://github.com/rigortype/rigor/issues/1073)); consumers comparing `contract` across producers MUST NOT read its presence vs absence as a code change.
- `claims`: `null` unless `--claims` is passed ([`lens-claims.md`](lens-claims.md)).

## Context

| Field | Content |
| --- | --- |
| `config` | Configuration file relative to root, or `null`. |
| `target_ruby` | Parsed Ruby version (configured `target_ruby` or resolved default). |
| `rbs_version` | Loaded `rbs` gem version (source of core/stdlib signatures). |
| `signature_roots` | Active project signature roots, relative to root. |
| `signature_digest` | Digest over all `.rbs` files under `signature_roots` (sorted by relative path; unreadable files—symlink loop, dangling symlink, directory, no read permission—contribute `unreadable`). |
| `plugins` | `[{id, version}]` by manifest id (matching `plugin:<id>` provenance), sorted by `id`. Bundled plugins report Rigor's version; others report their defining gem's version or `null`. `[]` when no target was read. |
| `lockfiles` | `[{path, digest}]` for resolved Bundler and `rbs collection` lockfiles, when present. |
| `digest` | Digest over all other `context` fields. |

## Files

One entry per requested target, in request order.

| Field | Content |
| --- | --- |
| `argument` | Target as passed by caller. |
| `path` | Root-relative path, or `null` if it does not resolve to a file. |
| `status` | `ok`, `not_found` (missing or non-regular file), `not_ruby` (not `.rb`, including view templates), `outside_project` (outside `paths:` or matched by `exclude:`), `duplicate` (same file as an earlier argument, named in `reason`), `parse_error`, or `failed`. |
| `reason` | Human-readable message, or `null` for `ok`. For `failed`, names the read error (never alters `check`'s answer or snapshot). |
| `digest` | File digest over exact bytes read (prose included). `null` unless `ok` or `parse_error`. |
| `complete` | `true` if `omissions` is empty, `false` otherwise. `null` unless `ok`. |
| `omissions` | § Omissions. `null` unless `ok`. |
| `sites` | § Sites, in file order. `null` unless `ok`. |
| `diagnostics` | `[{rule, severity, message, line, column}]` matching `rigor check --format json` (1-based `line` and `column`, in `check`'s order). Present for `ok` and `parse_error`; `null` otherwise. |
| `inputs` | `[{path, digest}]` of other project Ruby files whose facts this target read (from incremental dependency record), sorted by `path`; `null` unless `ok`. Incomplete (excludes signatures, gems, plugins covered by `context`): an unchanged `inputs` list MUST NOT be treated as proof that target facts are unchanged. |

### Kinds in revision 1

A declaration is never attached to a neighbouring site as a fallback.

- **Sites (`class`, `module`, `method`, `attribute`, `constant`, `builder`, `alias`, `module_function`):**
  - `class` and `module` bodies.
  - `method`: `def name`, `def self.name`, `def` inside `class << self`, and top-level `def` (owner `Object`, scope `instance`, visibility `private`).
  - `attribute`: each name of `attr_reader`, `attr_writer`, `attr_accessor` written directly in a class/module body. "Directly" includes visibility wrappers (`private def x`, `private attr_reader :x`) and bodies of `Struct.new(…)` / `Data.define(…)` classes.
  - `constant` (capability `constant`): `X = value` (bare constant name, not `Foo::X =` or `::X =`), written directly in a namespace body or top level (not in a block, method, builder block, or `class << self`). Owner is enclosing namespace (`Object` at top level); `value` is a slot (§ Sites).
  - `builder` (capability `builder`): `Foo = Data.define(:a, …)` and `Foo = Struct.new(:a, …)` (optionally ending with `keyword_init:` only), written as a plain constant assignment directly in a namespace body (not in a block, method, builder block, or `class << self`), with unique valid symbol field names (not ending in `=`). Emits a `class` site (`builder: "data" | "struct"`) spanning the assignment; each field is an `attribute` site spanning its name (`reader` for `Data`, `accessor` for `Struct`, `public`; Ruby-forced private names like `initialize_copy` are `private` for `Data` and `null` for `Struct` since its writer stays public), whose only contract comment is a `#:` trailing it on its own line of a multi-line call (§ Anchors). Its block is read as the class body for its methods (`class_eval`ed); classes/modules/constants or `class << self` inside the block stay lexical/singleton in Ruby and are omissions.
  - `alias` (capability `alias`): `alias new old` or `alias_method :new, :old` with two literal names, as a direct statement of a class, module, or builder body (not wrapped in visibility, under control flow, in a block/method/`class << self`/top level, or while bare `module_function` is on). Emits a `method` site named `new` (`scope: "instance"`, `alias_of: "old"`).
  - `module_function` (capability `module_function`): a `def` written directly in a module body after a bare `module_function` there (`module_function: true`).
- **Omissions:**
  - `constant`: `||=`, `&&=`, operator writes, multi-assignment, `for`/`rescue =>` targets, path writes (`Foo::X =`, `::X =`, `self::X =`), or writes in blocks/methods/builder blocks/`class << self`.
  - `data_class` / `struct_class`: non-modeled `Data.define`/`Struct.new` forms (compound writes, non-symbol/non-literal fields, `Struct.new("Name", …)`, extra kwargs, duplicate/rejected fields, `&block`, or nested in block/method/builder/`class << self`) and all members in their blocks.
  - `alias`: computed/interpolated names, `alias_method` with block, visibility-wrapped, under control flow, or in block/method/`class << self`/top level/active `module_function`.
  - `define_method`; `def` with receiver other than `self`; any declaration inside a block; `class << obj` (except `self`); `refine` blocks and everything inside them; plugin-synthesized members (`capabilities` has no `plugin`).
  - `module_function`: `def` after bare `module_function` once a bare `private`/`public`/`protected` follows (Ruby ends the mode, `check` does not); `def` under control flow while mode is on; all `def`s after a bare `module_function` in control flow or a second bare `module_function` after a toggle; visibility-wrapped `def` while mode is on; any `module_function` in a class; and named forms (`module_function :x`, `module_function %i[x]`, `module_function def x`, non-literal args). Named forms read `visibility: null` on both sides and count as project definitions, making those members `contested`.

### Omissions

`[{kind, owner, scope, name, span, reason}]`. An omission with `owner` and `scope` set and `name: null` (`module_function(*NAMES)`) counts as a project definition of every member of that `(owner, scope)`.

- `kind`: `class`, `module`, `method`, `attribute` (when inside a block; `method` also for non-`self` receiver), `singleton_class` (`class << obj`), `constant`, `data_class`, `struct_class`, `alias`, `define_method`, `module_function`, `refine`.
- `owner` and `scope`: set when Rigor can determine the target member (`alias_method :b, :a` in `class Foo` → `Foo` / `instance` / `b`), `null` otherwise.
- `reason`: `unsupported_kind`.

## Sites

One source declaration in a requested file.

| Field | Content |
| --- | --- |
| `key` | `<path>:<start_offset>-<end_offset>:<ordinal>`. Unique in document; not stable across edits. |
| `kind` | `class`, `module`, `method`, `attribute`, or `constant`. |
| `name` | Qualified name for `class`/`module`/`constant`; method name for `method`; attribute name as written (`name`, not `name=`) for `attribute`. |
| `owner` | Qualified owner class/module for `method`/`attribute`/`constant`; `null` for `class`/`module`. |
| `scope` | `instance` or `singleton` for `method`/`attribute`; `null` otherwise. |
| `attribute` | `reader`, `writer`, or `accessor` for `attribute`; `null` otherwise. |
| `members` | Member names defined (`[name]` for `method`, `name` and/or `name=` for `attribute`); `[]` otherwise. |
| `builder` | `"data"` or `"struct"` for builder `class` sites; `null` otherwise. |
| `alias_of` | Original name as written (`old`) for alias `method` sites; `null` otherwise. |
| `value` | Slot (§ Slots) for `constant`; `null` otherwise. See rules below. |
| `module_function` | `true` for module functions (`scope: "instance"`, `visibility: "private"`, listed under both instance and singleton members); `false` otherwise. |
| `ordinal` | 0-based index among sites sharing one span (`attr_reader :a, :b` → `0`, `1`); `0` otherwise. |
| `span` | Declaration node span. |
| `contract_span` | Span from first to last contract comment (§ Anchors steps 1–2), or `null`. |
| `anchor` | § Anchors. |
| `visibility` | `public`, `protected`, `private`, or `null`. See rules below. |
| `contract` | `"inline"` or `null`. See rules below. |
| `params`, `block` | For `method`: parameter/block shape as written (with every `type` `null`). Alias copies original's if exactly one site above it in the file defines `old` for `owner`, is a `def` (or copying alias), and no omission names `old`; else `null`. `null` for other kinds. |
| `body_return` | For `method`: slot (§ Slots) of body return with declared/unknown params, resolving calls against `check`'s seeded index. Body-less `def` returns `nil`; `initialize` reads `void`. Alias copies original's under `params` rule unless either name is `initialize` (which reads `unavailable`/`not_computed`). Otherwise `unavailable` (`not_computed`). `null` for other kinds. |

**Site field rules:**

- **`value` (constants):** The type `check` reads for the constant from another file (per constant, not per assignment; defining-file readers may see a narrower literal or `untyped` if mutated):
  1. If project source publishes the value, `check` reads all writes joined (widened if mutated) with provenance `inferred` (`10`, `["a", "b"]`, `dynamic`).
  2. Else if an RBS declaration names it, its declared type with provenance (`sig`, `library`, or `inline` when the site's one contract comment is a trailing `#:` on the assignment). Inline declarations apply only in the file that defined them (a second file's site reads `unavailable`). Defaulted `rbs-inline` constant declarations read their literal type (spelled as inferred, `[]` → `Array[untyped]`, non-literal → `dynamic`) with provenance `inferred`.
  3. Else `unavailable` with `not_computed` (including `Class.new(…)` / `Module.new` writes or unreadable declarations).
- **`visibility`:**
  - `method` / `attribute`: from this file's visibility calls. Aliases take the original's visibility at the alias (last site above it defining `old`, or `null` if none or an omission names `old`); later `private :new` revises it, `private :old` does not. Instance `def`/alias named `initialize`, `initialize_copy`, `initialize_clone`, `initialize_dup`, or `respond_to_missing?` is `private` unless revised by wrapping/later `public` (an attribute with such a member is `null`). Otherwise: wrapping `private def x`, else running default (`private`/`protected`/`public` directly in body), revised by direct `private :x` / `private %i[x y]` / `private_class_method :x`. Class default ignores `def self.x`; top-level `def` is `private`. Reads `null` when: bare toggle under `if`/`begin`/block; named call not directly in body; non-literal args (`private *NAMES`); `private def self.x`; or attribute partially covered by named calls.
  - `constant`: `public`, or `private` after direct `private_constant :X` (`null` if non-direct or non-literal arg). Reassignment keeps prior visibility. `private_constant` in `class << self` or builder block targets that class, not these constants. Other files are not read.
  - `class` / `module`: `null`.
- **`contract`:** `"inline"` when the site has a contract comment (including `@extrbs`, [#1073](https://github.com/rigortype/rigor/issues/1073)) AND a member it defines has a non-defaulted (`inferred-signature`) inline declaration from this file; else `null`. Multiple such sites in one file all read `"inline"`. `sig/` and library contracts belong to members, not sites. An annotated block on an otherwise defaulted declaration does not make the site `"inline"`.

## Members

One `(owner, scope, name)` defined by a site in a requested file, sorted by `(owner, scope, name)`. `attr_accessor :a` defines `a` and `a=`; a `module_function` site defines `(owner, instance, name)` and `(owner, singleton, name)`. For the singleton copy, `visibility` is `public` (revised by direct `private_class_method :name` or `class << self` `private :name`, or `null` for non-direct calls), and `return` is `body_return` unless the body reads `self`, `super`, an ivar/cvar, or returns a type naming `owner` (then `unavailable` / `not_computed`).

| Field | Content |
| --- | --- |
| `owner`, `scope`, `name` | `name` is the Ruby method name (`a=` for writer). |
| `kind` | `method` or `attribute`. |
| `visibility` | Common `visibility` of its sites, or `null` if any is `null` or they differ. |
| `sites` | Keys of defining sites in requested files. |
| `also_defined_at` | `[{path, line}]` for every other project definition outside requested files (any kind), sorted by `path`. `line` is `null` if discovery recorded none (`attr_*`, `define_method`); for aliases, points to the aliased `def`. |
| `basis` | `contract`, `single_site`, or `contested` (see below). |
| `overloads` | `[{rbs, params, block, return}]` (see below). |

**Project definitions** = `sites` + matching omissions in requested files + `also_defined_at` (for `Object` `instance`, includes top-level `def`s).

- **`basis`:**
  - `contract`: declared for its own class (`sig/`, inline, plugin signatures, or library) and not a defaulted inline declaration.
  - `single_site`: no contract, and exactly one project definition (which is a site).
  - `contested`: no contract, and >1 project definition; inferred slots are `unavailable` (`contested`), while each site keeps its `body_return`.
- **Defaulted inline declarations** (keyed on `rbs-inline` marks, not magic comments):
  - `rigor:v1:inferred-signature`: not annotated (except at most its block); not a contract, `basis` follows project definitions.
  - `rigor:v1:inferred-return`: authored params, defaulted return. `basis` is `contract`; `untyped` params read `unavailable` (`not_computed`); return is inferred (`single_site`) or `unavailable` (`contested`).
- **Overloads:**
  - `contract` has one overload per declared method type; `single_site` has one from its site's params; `contested` has `[]`.
  - `single_site` alias copies the aliased `def`'s overload/return only if the original has no contract and one project definition (through alias chains); else `params: null`, `return: unavailable` (`not_computed`). An RBS `alias` of a defaulted declaration carries no marks and is `contract`.
  - `single_site` `attribute` has one overload with `unavailable` (`not_computed`) slots (reader: 0 params; writer: 1 unnamed `required` param).
  - `params`: `[{name, kind, type}]` (`kind`: `required`, `optional`, `rest`, `post`, `keyreq`, `key`, `keyrest`; `name` is `null` if unnamed; `type` is a slot). Undeclared param → `dynamic` (`provenance: "inferred"`, `cause: "inferred_return_untyped"`). `null` for `...` / `(?)` or unreadable contracts (whose `return` is `unavailable` with `not_computed` or `definition_build_failed`).
  - `block`: `{required, type}` (`type` is a slot with the block's RBS function type inside braces, e.g. `(::Integer) -> void`), or `null` if none declared/detected (`&blk` or non-nested `yield` without contract → `{required: false, type: <dynamic>}`). An `inferred-signature` member with an annotated block (`# @rbs &block: …`) takes that declared block (`provenance: "inline"`), leaving params/return inferred and site `contract: null`. Defaulted `?{ (?) -> untyped }` blocks are never read as declared.
  - `return`: a slot.
  - `rbs`: `sig-gen` spelling with authored `%a{rigor:v1:…}` annotations first, or `null` if any slot is `unavailable`.

## Slots

| `state` | Fields | Meaning |
| --- | --- | --- |
| `typed` | `type`, `provenance`, `path`, `from_site` | Resolved type. |
| `dynamic` | `type: "untyped"`, `provenance`, `path`, `from_site`, `cause` | Effective type is `untyped`. `cause` is an ADR-75 cause (`explicit_untyped`, `inferred_return_untyped`, `external_gem_without_rbs`, `framework_dsl_boundary`, `analyzer_budget_cutoff`, `unsupported_syntax`, `untracked_loop_exit`) or `null`. |
| `unavailable` | `reason` | `contested`, `not_computed`, or `definition_build_failed`. Never spelled `untyped`. |

- **Spelling:** Inferred `type` uses `sig-gen` RBS (erasure, elaborated, alias-folded). Contract `type` uses environment spelling with absolute names (`::Integer`). Refinements read as their erasure.
- **`provenance`:** `sig` (project sig root; `path` set), `inline` (`virtual:rbs-inline:…`, or `@extrbs`), `inferred`, `plugin:<id>` (other `virtual:<id>:…` or plugin `signature_paths:`), or `library` (gem, `rbs collection`, stdlib, core). Unclassifiable cached buffers (`<cached>`, empty) yield `unavailable` (`not_computed`). `extrbs` is reserved and not emitted.
- `path` is set only for `sig` (`null` otherwise). `from_site` is set on `inferred` member slots (`null` on `body_return`).

Shared fixture: `spec/integration/fixtures/lens/project/` and `spec/integration/fixtures/lens/expected.json`.

## Anchors

`anchor` is `<line>:<hash>`: 1-based first line of hashed material and low 16 bits of xxh3-64 as 4 lowercase hex digits (`Hashing::XXH3.anchor_hash`). Sites sharing a span share an anchor (distinguished by `ordinal`). Token syntax `<decimal line>:<4 hex>` is stable in text and JSON.

A **contract comment** is an inline comment (`=begin` excluded) starting with `#:`, `#[`, or `#\s*@rbs\b` / `#\s*@extrbs\b` (excluding RDoc `#:word:` directives like `#:nodoc:`).

Hashed material from file bytes:
1. **Leading contract comments:** Walk up from the line above the declaration through contiguous comment-only lines (blank/code line stops). Keep contract comments, plus continuation lines directly below a kept `@rbs`/`@extrbs` line (or its continuation) whose post-`#` indentation exceeds the `@rbs`/`@extrbs` line's. Ignore prose and magic comments.
2. **Trailing contract comment:** A `#:` comment on the declaration's last line after it ends (counts for `contract_span`).
3. **Material:** Each step-1 line from `#` to EOL (no `\n`/`\r\n`) + `\n`, then declaration bytes `[start_offset, end_offset)`, then (if step 2 matched) `\n` + trailing comment to EOL.

Builder fields have no leading comments (those belong to the constant) and only count a trailing `#:` when not on the assignment's first line (a `#:` after the closing `)` on the last field's line counts toward that field's span/anchor even though Ruby/`check` ignore it). For `class`/`module`/`def`, declaration bytes cover the whole body, so body prose edits move the anchor while leading prose edits do not. Because `digest` changes on any edit, consumers MUST re-associate on the current file whenever `digest` moves.

## What revision 1 does not carry

Named-type references, inherited members, symbol queries, plugin-synthesized members, separate `@extrbs` provenance, inferred refinements, effect labels, source bodies, and callers. Documentation claim checking (`--claims`) is specified in [`lens-claims.md`](lens-claims.md).
