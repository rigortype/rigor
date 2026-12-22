# Reflection Facade — `Rigor::Reflection`

Status: **Public read shape.** Read-only, additive facade over Rigor's three reflection sources. Direct reads on `Rigor::Scope` and `Rigor::Environment::RbsLoader` continue to work.

## Reflection sources joined

| Source | What it provides | Mutability |
| --- | --- | --- |
| `Rigor::Environment::ClassRegistry` | Ruby `Class` / `Module` objects (`Integer`, `Float`, `Set`, `Pathname`, …) registered at boot. | Static during a `rigor check` run. |
| `Rigor::Environment::RbsLoader` | RBS-side declarations: instance/singleton methods, class hierarchy, constants. | Loaded on demand from `sig/` and bundled stdlib RBS. |
| `Rigor::Scope` discovered facts | Source-side discoveries from `Rigor::Inference::ScopeIndexer`: user-defined classes/modules, in-source constants, discovered method nodes, class ivar/cvar declarations. | Per-scope; immutable value object. |

The facade does not cache; underlying sources already cache (`RbsLoader` memoises definitions; `ClassRegistry` is constant; `Scope` is immutable).

## Public API

### Existence and ordering

- `Rigor::Reflection.class_known?(class_name, scope: Scope.empty)` — `true` when ANY source recognises the class/module name.
- `Rigor::Reflection.rbs_class_known?(class_name, scope: nil, environment: nil)` — `true` only when RBS defines the class (ignoring source-discovered `class Foo; end`). Use when walking RBS method tables.
- `Rigor::Reflection.class_ordering(lhs, rhs, scope: Scope.empty)` — `:equal` / `:subclass` / `:superclass` / `:disjoint` / `:unknown` (delegates to `Environment#class_ordering`).

### Type carriers

- `Rigor::Reflection.nominal_for_name(class_name, scope: Scope.empty)` — `Rigor::Type::Nominal` or `nil`.
- `Rigor::Reflection.singleton_for_name(class_name, scope: Scope.empty)` — `Rigor::Type::Singleton` or `nil`.

### Constants

- `Rigor::Reflection.constant_type_for(constant_name, scope: Scope.empty)` — joins in-source constants (`ScopeIndexer`) and RBS constants. **In-source wins on collision.**
- `Rigor::Reflection::ConstantBinding.resolve(name, scope: Scope.empty, rooted: false)` → `ConstantBinding(name, kind)` or `nil` ([#3563](https://github.com/rigortype/rigor/issues/3563)) — **engine-facing**, stateless constant-reference resolver for declaration readers ([`language-server.md`](language-server.md) § "Definition"). Walks Ruby's lookup order (`Module.nesting`, project entries of innermost `:constants` chain, then bare/rooted name) after asking `resolve_constant_type`. Returns the first known binding only if rooted `resolve_constant_type` for that name matches the reference's type; otherwise `:undecided` (nil `name`), which is also returned when `resolve_constant_type` resolved through an unwalked rung (ancestor of path head, unsettled chain breadth-first order, or stop behind an RBS-only mixin). Readers that list MUST refuse on `:undecided`. `kind` precedence: `:class`, `:project_class`, `:value`, `:rbs_constant`, `:written` (`Scope#shadowing_constant_names`). *Pinned:* `spec/rigor/reflection/constant_binding_spec.rb`, `spec/rigor/reflection/definition_sites/buffer_keys_spec.rb`.

### Methods

RBS-consulting methods accept **either** `scope:` **or** `environment:` (defaulting to `Scope.empty`'s environment):

- `Rigor::Reflection.instance_method_definition(class_name, method_name, scope: nil, environment: nil)` — `RBS::Definition::Method` or `nil`.
- `Rigor::Reflection.singleton_method_definition(class_name, method_name, scope: nil, environment: nil)` — `RBS::Definition::Method` or `nil`.
- `Rigor::Reflection.instance_definition(class_name, scope: nil, environment: nil)` — full instance `RBS::Definition` or `nil`.
- `Rigor::Reflection.singleton_definition(class_name, scope: nil, environment: nil)` — full singleton `RBS::Definition` or `nil`.
- `Rigor::Reflection.class_type_param_names(class_name, scope: nil, environment: nil)` — `Array<Symbol>` (e.g. `[:Elem]`), or `[]`.
- `Rigor::Reflection.project_declared_class?(class_name, scope: nil, environment: nil)` — `true` when every RBS declaration of `class_name` lives under project `signature_paths:` or is synthesized from project source (e.g. `rigor-rbs-inline`, [#1934](https://github.com/rigortype/rigor/issues/1934)); a bundled class reopened inline stays `false`. Answers `false` whenever attribution cannot be determined (no loader/environment, or cached blob lacking buffer names).

### Source-side discoveries

- `Rigor::Reflection.discovered_class?(class_name, scope: Scope.empty)` — `true` when analyzed source declares the class/module (does NOT consult RBS).
- `Rigor::Reflection.discovered_method?(class_name, method_name, kind: :instance, scope: Scope.empty)` — `true` when `ScopeIndexer` recorded a `def` with matching kind (`METHOD_KIND_BOTH` MUST answer `true` for either kind). A **miss** MUST record the ADR-46 negative dependency `method:<Class>#<name>` (`method:<Class>.<name>` for `:singleton`) when `Analysis::DependencyRecorder` is active (`Analysis::IncrementalSession#negative_key_for`). Across files, `kind: :instance` covers accessor/alias/`define_method` and singleton definitions, withholding plain instance `def`s (ADR-17, `ScopeIndexer#finalize_def_index` — use `Scope#user_def_for` when plain instance `def`s are needed). However, `call.undefined-method` MUST NOT fire for a project-defined `def` or `alias_method` when `project_declared_class?` is `true` (instead carrying `pre_eval:` advice). Top-level pseudo-class is keyed `toplevel:<name>` (not probed today).
- `Rigor::Reflection.project_method_defined(class_name, method_name, kind:, source:, scope:)` → `Rigor::Trinary` (ADR-128 WD1) — checks whether `class_name` or a project-declared ancestor defines `method_name`. `kind:` is `:instance` or `:singleton`, `source:` is `:def`, `:discovered`, or `:either` (three-valued OR; invalid values raise `ArgumentError`). `nil` `class_name` → `no`.
  - Returns `yes` if found, `no` if not found and `ResolutionChain` was not truncated, `maybe` if truncated at budget (ADR-41 WD4).
  - `:discovered` (and `:either`) also returns `maybe` if no definer is found and a chain entry carries an open-names mark (`ENVELOPE_OPEN_NAMES_MARK`, `ENVELOPE_OPEN_INSTANCE_NAMES_MARK`, `ENVELOPE_OPEN_SINGLETON_NAMES_MARK`; [#2968](https://github.com/rigortype/rigor/issues/2968)), or for `kind: :instance` when the chain has an unnamed mixin (`Scope::DiscoveryIndex.unnamed_mixin_on_chain?`, [#2994](https://github.com/rigortype/rigor/issues/2994)). Callers preserve walk semantics by testing `yes?` for `:def` and `!no?` for `:discovered`/`:either`.
  - On a miss while `DependencyRecorder` is active, records ADR-46 negative dependencies: for each project entry, `method:<Entry>#<name>` (`.` for class objects on singleton chain; `#` for modules) and `class:<Entry>`; for each external entry, `class:<last segment>` (#2689).
- `Rigor::Reflection.rbs_method_defined(class_name, method_name, kind:, scope:)` → `Rigor::Trinary` — walks `class_name`'s `ResolutionChain` and checks RBS on each entry (and candidate spellings of external entries). `kind:` is `:instance` or `:singleton` (`ArgumentError` otherwise); `nil` `class_name` → `no`. Files ADR-46 edges of `ResolutionChain#search`.
- `Rigor::Reflection.ancestry_reaches(class_name, ancestor_names, kind:, scope:)` → `Rigor::Trinary` — whether project ancestry reaches any qualified name in `ancestor_names` (leading `::` ignored; external ancestors match by candidate spelling). Same `Trinary`, `kind:`, and recording as `rbs_method_defined`.
- `Rigor::Reflection.method_definers(class_name, method_name, kind:, scope:)` → `Rigor::Reflection::MethodDefiners` ([ADR-119](../adr/119-discovery-fact-certainty.md) § "Amendment 2026-12-02", [#3560](https://github.com/rigortype/rigor/issues/3560)) — **engine-facing** (not plugin API).
  - `candidate_set`: `Inference::DefinerResolution::Candidates` (`hits`, `unnamed`, `extended`, `externals`, `implicit_tail`, `known`, `tainted`, `declined`, `incomplete`).
  - `targets`: deduplicated `Array<Rigor::Reflection::SymbolId>` (`owner`, `name`, `side` `:instance`/`:singleton`; `to_s` → `Owner#name` / `Owner.name`) in order: hits, unnamed mixins, object-extended modules.
  - `known?`: `candidate_set.known`. `closed?`: `known? && tainted.empty? && !unowned_def?` (must stay separate from `known?`: edits read `closed?`, listing reads neither alone).
  - Optional `sites:` (`DefinitionSites`): alters only `unowned_def?`. Without `sites:`, `true` if any file's range rows have a matching side-less row (`def`, literal `define_method`/`alias_method`). With `sites:`, `true` if `DefinitionSites#ownerless` has anything for `name` (concern-block definitions withhold `closed?` globally until [#3606](https://github.com/rigortype/rigor/issues/3606) tracks dynamic `include`s).
- `Rigor::Reflection.implicit_tail_definers(method_name, scope:)` → `Array[Rigor::Reflection::SymbolId]` ([#3562](https://github.com/rigortype/rigor/issues/3562)) — returns project-defined `Object#name`, `Kernel#name`, `BasicObject#name` (in order, top-level `def`s counting as `Object#name`) omitted by `method_definers`. Listing readers MUST consult this when `method_definers` declines as `:absent` or sets `implicit_tail`.
- `Rigor::Reflection::DefinitionSites` (`require "rigor/reflection/definition_sites"`, [ADR-119](../adr/119-discovery-fact-certainty.md) A6–A8, [#3562](https://github.com/rigortype/rigor/issues/3562)) — **engine-facing** byte-range locator built via `DefinitionSites.for_fold(fold, source:)`:
  - **Inputs:** Reads only the fold's per-file bundles, compact-header renames, `source.call(path)` bytes, and `Scope::DiscoveryIndex#uncertain_def_slot?` over `Fold#discovery` (never project-wide tables, `discovered_def_sources`, folded def-node tables, or `DefNodeResolver`).
  - **Bytes & strict read:** Parses a file at most once, only when `Digest::SHA256` of `source.call(path)` matches the bundle's digest (never `Cache::FileDigest.hexdigest`; mismatch/unreadable = *moved*). `def` handle rows `[node_id, name, fingerprint, nesting]` drop unless `node_id` matches `def` name, `ParseContext.def_fingerprint`, and `DefNestingsCollector` nesting.
  - **`Site(path, digest, range, selection, mechanism)`:** `mechanism` is `:def`, `:block_def`, `:unattributed_def`, `:header`, `:superclass_header`, or `:constant_write`.
  - **`method_sites(owner, name, side)`** → `KeySites(sites, status)`: `status` is `:moved`, `:unrecoverable`, `:member_reader` (missing/aliased handle, `uncertain_def_slot?`, non-`def` row, adjacent `attr_*`/`Struct`/`Data` member, or uncovered handle `def`), `:whole`, or `:absent`. `sites` is empty for `:moved`/`:unrecoverable`/`:absent` and ordered by `(path, offset)` otherwise.
  - **`ownerless(name)`** → `Ownerless(block_definitions, unattributed, placements, member_rows, unread)`: separates `ActiveSupport::Concern` `included`/`prepended`/`class_methods` `def`s (`block_definitions`) from other side-less `def`s (`unattributed`, with `Placement(site, owner, side)` hints), non-`def` rows (`member_rows`), and moved files (`unread`). `placed?` is `unattributed.empty? && unread.empty? && !member_rows`.
  - **`block_definers(class_name, name, scope:)`:** `block_definitions` keys whose owner appears on `class_name`'s instance/singleton `ResolutionChain` (all keys if truncated). Listing aid only; `closed?` does not read it.
  - **`header_sites(name)`** → `KeySites`: `class`/`module` headers and class-creating constant writes (`Class.new`, `Struct.new`, `Data.define`, `Module.new`).
  - **`concern_shaped?(name)`** (A7): `true` iff every declaring file's body holds only side-effect-free constant writes, nested `class`/`module`, `extend ActiveSupport::Concern`, and receiverless/argless `included`/`prepended`/`class_methods` blocks (with at least one `extend`, no `rescue`/`ensure`, no moved files).
  - **`extend self`:** Singleton-side reads for `extend self` modules fall back to the instance key (`Scope#singleton_extends_of`), refusing only when both are `:absent`. Compact headers (`class Outer::Leaf` in `module Wrap`, [#722](https://github.com/rigortype/rigor/issues/722)) query under the fold key and match per-file row names.
  - **Position reads** ([#3563](https://github.com/rigortype/rigor/issues/3563)): `reads?(path)`, `def_key(path, start, finish)` → `DefKey(owner, name, sides)` or `nil`, `method_owners(name, side)`, `classes_named(segment)`, `dynamic_constant?(path, segment)`, `dynamic_constant_of?(owner, segment)` (only parses files whose digest-verified bytes spell `const_set`/`autoload`), `object_singleton_defs(name)` → `[sites, unread paths]`, `declared_name(path, start, finish)`, `lexical_place(path, offset)` → `LexicalPlace(nesting, side)` (`#over(scope)`). *Pinned:* `spec/rigor/reflection/definition_sites_spec.rb`, `buffer_keys_spec.rb`, `definition_witness_spec.rb`, `project_context_spec.rb`.
- `Rigor::Reflection::DefinitionAnswer` (`require "rigor/reflection/definition_answer"`, [#3563](https://github.com/rigortype/rigor/issues/3563)) — **engine-facing** answer table for [`language-server.md`](language-server.md) § "Definition" returning `Answer(sites, reason, tainted, closed)`:
  - `for_method(class_name, name, sides, scope:, sites:, refined: nil)`: unions `sides`, enforcing precedence (`incomplete` → `refined` → implicit tail → externals → `unsettled_no_definer`/`no_definer` → sites, including concern-block defs, `object_singleton_defs`, unattributed defs, and `extend self` fallback).
  - `self_sides(owner, sides, scope:)`, `for_constant(name, scope:, sites:, rooted: false, buffer: nil)` (with `DefinitionAnswer::Constants` syntactic-lane checks), `for_declaration(name, sites:)`, `for_key(key, scope:, sites:)`. *Pinned:* `definition_answer_spec.rb`, `definition_answer/constants_spec.rb`, `definition_position_witness_spec.rb`.
- `Rigor::Reflection.class_declarations_in(root) { |declared_call| … }` → `Array[Rigor::Reflection::ClassDeclaration]` (#2708) — public per-file declaration walk over `Prism::Node`:
  - Yields `ClassDeclaration(name, nesting, node)` in source order for named `class` headers (excluding `module`, `class << self`, `Class.new`, headers below `class << self`; dynamic-base headers like `class foo::Bar` are unspecified).
  - With a block, yields `DeclaredCall(node, owner)` outer-first for calls in statements, `class`/`module`/`class << self` bodies, and blocks (excluding header expressions, `K = Class.new { … }` factory/tail calls, and `P::K = …` constant-path parents; pinned in `spec/rigor/reflection_class_declarations_in_spec.rb`). Does not expose `DeclarationWalk::Context` or `Collector`.

## Stability

Method signatures are a stable public read shape (renaming/removing requires a minor/major bump). Underlying caching/dispatch strategies may change without notice (`constant_type_for` precedence stays stable).

## Future evolution

> **Status — none of the three axes below shipped ([ADR-92](../adr/92-normative-status-fidelity.md) WD2).** Recorded as intent only, not contract:

- **Provenance:** `(value, source_family)` pairs on reads.
- **Unified `MethodDefinition` carrier:** joining source `def`s, RBS sigs, and plugin dynamic members.
- **Cache slice descriptors:** declarative cache keys per read ([ADR-2](../adr/2-extension-api.md)).
