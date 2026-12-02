# Reflection Facade — `Rigor::Reflection`

Status: **Public read shape, landed v0.0.7 and unchanged since.** This
module is the unified read-side facade over Rigor's three reflection
sources; per
[`docs/design/20260505-v0.1.0-readiness.md`](../design/20260505-v0.1.0-readiness.md),
landing the facade was the highest-leverage cold-start slice for
v0.1.0 readiness. The v0.1.0 plugin API was designed against it, and
none of the three extensions § *Future evolution* anticipated for that
release has been built — see the marker there.

The module is **read-only and additive**. Existing call sites that
read directly from `Rigor::Scope` or
`Rigor::Environment::RbsLoader` continue to work unchanged; they
migrate to the facade at their own pace.

## Reflection sources joined

| Source | What it provides | Mutability |
| --- | --- | --- |
| `Rigor::Environment::ClassRegistry` | Ruby `Class` / `Module` objects (Integer, Float, Set, Pathname, …) registered at boot. | Static during a `rigor check` run. |
| `Rigor::Environment::RbsLoader` | RBS-side declarations: instance / singleton methods, class hierarchy, constants. | Loaded on demand from the project's `sig/` directory and the bundled stdlib RBS. |
| `Rigor::Scope` discovered facts | Source-side discoveries from `Rigor::Inference::ScopeIndexer`: user-defined classes / modules, in-source constants, discovered method nodes, class ivar / cvar declarations. | Per-scope; threaded through the inference engine. |

The facade joins these sources without caching; underlying sources
already cache where it matters (`RbsLoader` memoises class
definitions; `ClassRegistry` is constant; `Scope` is an immutable
value object).

## Public API (v0.0.7 first pass)

### Existence and ordering

- `Rigor::Reflection.class_known?(class_name, scope: Scope.empty)` — `true` when ANY source recognises the class / module name.
- `Rigor::Reflection.rbs_class_known?(class_name, scope: nil, environment: nil)` — RBS-only variant of `class_known?`: `true` only when RBS defines the class, independent of source-discovered `class Foo; end` declarations. Use when a rule must walk RBS method tables and so needs an RBS-defined receiver specifically.
- `Rigor::Reflection.class_ordering(lhs, rhs, scope: Scope.empty)` — `:equal` / `:subclass` / `:superclass` / `:disjoint` / `:unknown` ordering between two class names. Delegates to `Environment#class_ordering`.

### Type carriers

- `Rigor::Reflection.nominal_for_name(class_name, scope: Scope.empty)` — `Rigor::Type::Nominal` for the class name, or `nil` when no source knows the class.
- `Rigor::Reflection.singleton_for_name(class_name, scope: Scope.empty)` — `Rigor::Type::Singleton` for the class name's class object, or `nil`.

### Constants

- `Rigor::Reflection.constant_type_for(constant_name, scope: Scope.empty)` — type of the named constant. Joins in-source constants (recorded by `ScopeIndexer`) and RBS-side constants. **In-source wins on collision** because the user's source is the authoritative declaration.

### Methods

- `Rigor::Reflection.instance_method_definition(class_name, method_name, scope: nil, environment: nil)` — RBS `RBS::Definition::Method` for the instance method, or `nil` when the class or method is not in RBS.
- `Rigor::Reflection.singleton_method_definition(class_name, method_name, scope: nil, environment: nil)` — RBS-side singleton (class-side) method definition, or `nil`.
- `Rigor::Reflection.instance_definition(class_name, scope: nil, environment: nil)` — the full instance-side `RBS::Definition` (whole method table / member list), or `nil`. For callers that walk the class rather than one method.
- `Rigor::Reflection.singleton_definition(class_name, scope: nil, environment: nil)` — the full singleton-side `RBS::Definition`, or `nil`.
- `Rigor::Reflection.class_type_param_names(class_name, scope: nil, environment: nil)` — the RBS-declared type-parameter names as `Array<Symbol>` (e.g. `[:Elem]` for `Array[Elem]`), or `[]` for a non-generic or unknown class. Used when binding generic method types to a concrete receiver.
- `Rigor::Reflection.project_declared_class?(class_name, scope: nil, environment: nil)` — `true` when the class's RBS declaration lives under the project's own `signature_paths:` rather than in bundled core / stdlib / gem RBS, or when every declaration of the class is either there or synthesized from the project's own source by a source RBS synthesizer such as `rigor-rbs-inline` ([#1934](https://github.com/rigortype/rigor/issues/1934)); a bundled class an inline-annotated file reopens keeps its bundled declaration and stays outside. The distinction is one of AUTHORITY: a bundled signature describes a class the project does not own, so a project `def` on it is a monkey-patch; a project sidecar describes the very source under analysis, so a `def` in another of the project's files is that class's own definition. Attribution is by declaration buffer name and MUST answer `false` whenever it cannot be determined (no loader, no environment, an environment blob predating buffer-name preservation) — the fail-soft answer is the one that changes no diagnostic.

The RBS-consulting methods accept **either** `scope:` **or** `environment:` (the latter for dispatcher call sites that carry no `Scope`); when neither is given they fall back to `Scope.empty`'s environment.

### Source-side discoveries

- `Rigor::Reflection.discovered_class?(class_name, scope: Scope.empty)` — `true` when the analyzed source contains a class / module declaration. Does NOT consult the RBS loader (use `class_known?` for the union).
- `Rigor::Reflection.discovered_method?(class_name, method_name, kind: :instance, scope: Scope.empty)` — `true` when `ScopeIndexer` recorded a `def` for the given method on the given class with the matching kind. The underlying table holds one value per method name, so a name defined on BOTH sides of a class (`def helper` plus a `class << self` twin) records `Scope::DiscoveryIndex::METHOD_KIND_BOTH` and MUST answer `true` for either kind — a writer that overwrites the other side's kind instead produces a false `call.undefined-method` on code that runs. A **miss** MUST record the ADR-46 negative dependency `method:<Class>#<name>` (`method:<Class>.<name>` for `kind: :singleton`) whenever `Analysis::DependencyRecorder` is active: this facade is the read a plugin's project-definition gate consults, and a contribution tier answers before dispatch reaches the engine's own recording accessors (`Scope#user_def_for` / `#singleton_def_for`), so nothing else records the edge and a warm `--incremental` re-check would serve the plugin's answer after the project defined the method. The key grammar is the one `Analysis::IncrementalSession#negative_key_for` inverts against. Across files the `kind: :instance` answer covers only the names the indexer publishes to the cross-file table — accessor / alias / `define_method` names and the singleton half; a plain instance `def` is deliberately withheld there (the ADR-17 monkey-patch contract, `ScopeIndexer#finalize_def_index`), so a gate that must see a project's plain instance `def` consults the engine's dispatch (`Scope#user_def_for`) rather than this predicate. That withholding is about the TABLE, not about every consumer: `call.undefined-method` MUST NOT fire for a method the project defines in any of its own files when the receiver's declaration is a project sidecar or the project's inline annotations (`project_declared_class?`), on either side, whether the project defines it with a `def` or an `alias_method` — there the "patch" is the class's own second file, and the `pre_eval:` advice the diagnostic carries asks the user to pre-evaluate their own application. The top-level pseudo-class is keyed `toplevel:<name>` by the engine, not `method:<toplevel>#<name>`; no caller probes it today — unify the two before adding one.
- `Rigor::Reflection.project_method_defined(class_name, method_name, kind:, source:, scope:)` → `Rigor::Trinary` (ADR-128 WD1) — does the project define `method_name` on `class_name` or on an ancestor the project itself declares? `kind:` is `:instance` or `:singleton` and each walks its own chain; any other value raises `ArgumentError`, as does an unknown `source:`. `source:` names the walk outright, with that walk's existing order and settling:
  - `:def` — the first project `def` (`Scope#user_def_through_ancestors`; `Scope#singleton_def_through_ancestors` for `kind: :singleton`). It does not count `attr_*` or `define_method`.
  - `:discovered` — the discovery table (`Scope#discovered_method_through_ancestors?`), which also counts `attr_*` and `define_method`.
  - `:either` — their union as a three-valued OR: `yes` wins, then `maybe`, then `no`.

  The answer is `yes` where the walk found a definer, `no` where it found none and its `ResolutionChain` was not truncated, and `maybe` where the chain was truncated at its budget (ADR-41 WD4) before a definer was found; a definer found inside a truncated chain is still `yes`. The `:discovered` walk (and so `:either`) also answers `maybe` where it found no definer but an entry of the walked chain carries an open-names mark for the walked side — `ENVELOPE_OPEN_NAMES_MARK`, or `ENVELOPE_OPEN_INSTANCE_NAMES_MARK` / `ENVELOPE_OPEN_SINGLETON_NAMES_MARK` for `kind: :instance` / `:singleton`, the marks `call.undefined-method` reads as an open side: a splatted `Struct.new(*FIELDS)`, `attr_accessor(*NAMES)`, a `define_method` under a computed name define methods no table names ([#2968](https://github.com/rigortype/rigor/issues/2968)). For `kind: :instance` it also answers `maybe` there when the walked chain mixes in a module no table names (`Scope::DiscoveryIndex.unnamed_mixin_on_chain?`: `ResolutionChain#unnamed_mixin?` on the chain, or on the own chain of a project class that sits on it as an external entry; `include(*MODS)`, `include helper`, a hook's `base.include`), since that module may define the name ([#2994](https://github.com/rigortype/rigor/issues/2994)). The engine's top-level-`def` veto reads the same mark, so a plugin that stands down on this `maybe` does not hand the call to a top-level `def`. The two existing walks read a cut differently — the def walk as absent (`[nil, nil]`), the discovery walk as present (`true`) — and keep doing so. A caller keeps its walk's reading by testing `yes?` for `:def` and `!no?` for `:discovered` and `:either`. A `nil` `class_name` answers `no`. A miss read while `Analysis::DependencyRecorder` is active MUST record, for every project entry on the walked chain, the ADR-46 negative dependencies `method:<Entry>#<name>` (`method:<Entry>.<name>` for a class object on the singleton chain; a module there answers with its instance methods, so `#`) and `class:<Entry>`, and for every EXTERNAL entry — an ancestor the project declares with no methods, does not declare yet, or takes from RBS — `class:<last segment of the name as written>`, the key a file newly declaring that name fires; this is what `discovered_method?` above does for its single class, widened to the chain: a plugin gate that reads a `no` keeps its answer only until a later edit defines the method on the chain or a new file declares or reopens a class or module on it, and a warm `--incremental` run must re-check it then (#2689). The `:def` walk files these through `Scope#user_def_for` / `#singleton_def_for`, `ResolutionChain#settle` and `ResolutionChain#record_external_absence`, the `:discovered` walk through `Scope#discovered_method_through_ancestors?`, which files none of them on a hit: existence is a union, so no other entry gaining the method turns a found answer.
- `Rigor::Reflection.rbs_method_defined(class_name, method_name, kind:, scope:)` → `Rigor::Trinary` — does RBS declare `method_name` on `class_name` or on an ancestor its project ancestry reaches? A project class is rarely in RBS itself, so the RBS reads above, keyed on its name, miss what it inherits from an RBS-known superclass or module (`class ArticlesController < ActionController::Base`); this walks the same `ResolutionChain` as `project_method_defined` and asks RBS of each entry, every candidate spelling of an external one, on the side the entry sits. `yes` where an entry's RBS declares it, `no` where none does and the chain was not truncated, `maybe` where the chain was cut at its budget (ADR-41 WD4) before one did. `kind:` is `:instance` or `:singleton`, any other value raises `ArgumentError`; a `nil` `class_name` answers `no`. The walk files the ADR-46 edges of `ResolutionChain#search`.
- `Rigor::Reflection.ancestry_reaches(class_name, ancestor_names, kind:, scope:)` → `Rigor::Trinary` — does the project ancestry of `class_name` reach any of `ancestor_names` (qualified names; a leading `::` is ignored)? An external ancestor counts by any candidate spelling, so a superclass the project names but does not declare (`ActionController::Base` with no RBS loaded) is found. The same `Trinary`, `kind:` and recording as `rbs_method_defined`.
- `Rigor::Reflection.method_definers(class_name, method_name, kind:, scope:)` → `Rigor::Reflection::MethodDefiners` ([ADR-119](../adr/119-discovery-fact-certainty.md) § "Amendment 2026-12-02", [#3560](https://github.com/rigortype/rigor/issues/3560)) — the project classes and modules that may define `method_name` for a receiver whose static class is `class_name`, on `kind`'s side (`:instance` or `:singleton`; any other value raises `ArgumentError`). It is **engine-facing**: the language server's definition provider and the references ledger read it, the drift spec pins its signature, and it is not part of the plugin contract (`public-api.md` does not list it), so its members may change with those readers.
  - `candidate_set` is the `Inference::DefinerResolution::Candidates` value ([`inference-engine.md`](inference-engine.md), the `candidate_set` entry): `hits`, `unnamed`, `extended`, `externals`, `implicit_tail`, `known`, `tainted`, `declined`, `incomplete`.
  - `targets` is every project candidate as a `Rigor::Reflection::SymbolId`, in the order hits, unnamed mixins, object-extended modules, without duplicates. A `SymbolId` is a `Data` value with `owner` (a String), `name` (a Symbol) and `side` (`:instance` or `:singleton`; any other raises `ArgumentError`), built with keywords, and `to_s` spells it as [ADR-46](../adr/46-incremental-dependency-graph.md) spells a symbol: `Owner#name` on the instance side, `Owner.name` on the singleton side. Two are equal when their members are. A hit keeps the side of its chain entry, so a method a class reaches through `extend` is `Module#name`.
  - `known?` is `candidate_set.known`, ADR-119's `Known` under the `:site` question. `closed?` is `known?`, an empty `tainted`, and `unowned_def?` false; it MUST be false wherever `known?` is. The two MUST stay separate members: a feature that edits reads `closed?`, and a feature that lists reads neither alone.
  - `unowned_def?` is true when some project file's range rows hold a row of that name with no side: a `def`, or a literal `define_method`, written in a block (a top-level `def` has a side). It is asked of the name alone, in every file, and does not tell a block `def` a def handle attributes to a class from one nothing attributes, so it only ever withholds `closed?`. The site reader ([#3562](https://github.com/rigortype/rigor/issues/3562)) narrows it.
- `Rigor::Reflection.class_declarations_in(root) { |declared_call| … }` → `Array[Rigor::Reflection::ClassDeclaration]` (#2708) — the per-file declaration walk for plugins, over a parsed file's `Prism::Node` (`Prism.parse(source).value`). It is the public face of the internal `Rigor::Inference::DeclarationWalk`, which a plugin does not reach.
  - Each `class` header whose body a qualified name reaches yields a `ClassDeclaration` in source order: `name` (the `Module.nesting`-correct qualified name the body is keyed under, never empty), `nesting` (`Module.nesting` where the header is written, innermost first, not counting the class itself; `[]` at the top level; a frozen Array) and `node` (the `Prism::ClassNode`). A class reopened in the file appears once per header. A `module`, a `class << self`, and a class no name reaches (`Class.new { … }`, a header below `class << self`) yield nothing. For a header whose base is dynamic and is neither a constant nor `self` (`class foo::Bar`, `class Foo.bar::Baz`), `name`, `nesting` and the owner of the calls in its body are unspecified: the engine names it by a lenient render today (`Outer::Bar`, or `Bar` at the top level) where Ruby names it `#<Module:…>::Bar`, and a later release may withdraw such a header ("no name reaches it"). No spec pins the current names. Modules would arrive as a separate method, not in this array.
  - With a block, the walk also yields a `DeclaredCall` (`node`: the `Prism::CallNode`; `owner`: the qualified name of the innermost `class` / `module` the call is lexically inside, or `nil` where none is — the top level, or below a bare header in a `class << self` body) for each call the declaration walk visits, outer calls before the calls inside them. The block sees the calls in statements and in the bodies of `class` / `module` / `class << self` and of blocks. The owner is lexical, not `self`: a call in `class << self` or in a `Class.new { … }` block reports the class around it. Without a block, no call is dispatched.
  - The block does **not** see every call node of the file. It never sees: the calls in a `class` / `module` header's own expressions (the superclass, as in `class Foo < Struct.new(:a)`, and the constant path, as in `class foo::Bar`); the factory call a constant write binds (`K = Class.new { … }`, whose receiver, arguments and block body are walked); the tail of such a write (`K = Class.new { x }.freeze` yields `x`, not `freeze`); and the constant-path parent of a write target (`P` in `P::K = …`). These positions are pinned in `spec/rigor/reflection_class_declarations_in_spec.rb`; yielding them would change what a plugin built on this sees.
  - The walk's context rules (`self`, the cref, eval-family and factory blocks, `Module.nesting`) are the engine's; the facade exposes their answer and neither `DeclarationWalk::Context`, `Collector`, nor the `DESCEND` / `DECLINE` constants. A field added to `DeclaredCall` later (call-site context such as body, `def` or `class << self`) does not break a caller that reads `node` and `owner`.

## Provenance

The provenance side of the API (which source family contributed
each fact) is explicitly **out of scope for the v0.0.7 first
pass**, and remains unbuilt — it was to be a separate concern of
the plugin API, per ADR-2 § "Plugin Diagnostic Provenance" and
the readiness analysis's recommendation to keep the facade narrow
until plugin authors require provenance for diagnostic
explanations. No plugin author has asked, so the facade is still
narrow; see the marker under § *Future evolution*.

## Stability

The facade's method signatures are stable as a v0.0.x public read
shape. Adding new methods is an additive change; renaming or
removing existing methods is a breaking change requiring a major
or minor version bump.

The underlying source-of-truth dispatch may change without notice.
For example, the in-source vs RBS preference rule for
`constant_type_for` is a documented contract and stays stable;
how each source caches its lookups internally is not.

## Future evolution

> **Status — none of the three axes below shipped (as of this writing).** They were anticipated for
> the v0.1.0 plugin API; that release came and went, and `lib/rigor/reflection.rb` still carries no
> provenance surface, no Rigor-side `MethodDefinition` carrier, and no cache-slice descriptors. They
> are recorded here as intent, not as contract — a reader implementing against this document (the
> `rigor-rs` port in particular) must not expect them. Per
> [ADR-92](../adr/92-normative-status-fidelity.md) WD2 the intent is marked rather than deleted.

Three axes were called out in
[`docs/design/20260505-v0.1.0-readiness.md`](../design/20260505-v0.1.0-readiness.md):

- **Provenance** — every read returns a `(value, source_family)`
  pair so plugin diagnostics can explain why a fact came from
  source / RBS / generated / plugin.
- **Unified `MethodDefinition` carrier** — `instance_method_definition`
  returns the raw `RBS::Definition::Method`; the axis was a Rigor-side
  carrier joining source `def` nodes, RBS sigs, and plugin dynamic
  members under one shape.
- **Cache slice descriptors** — each read returns or accepts a
  cache key derived from the typed-slot schema in ADR-2 § "Cache
  Invalidation Needs a Declarative API", so plugin facts that
  depend on a reflection lookup invalidate cleanly when the
  underlying source changes.

These are not part of the v0.0.x contract.
