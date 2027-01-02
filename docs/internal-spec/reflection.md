# Reflection Facade — `Rigor::Reflection`

Status: **Public read shape.** Read-only facade unifying `Environment::ClassRegistry`, `Environment::RbsLoader`, and `Scope` discovered facts ([`public-api.md`](public-api.md)). Does not cache; underlying sources cache or are immutable.

## Public API (drift-pinned)

RBS-consulting queries accept **either** `scope:` **or** `environment:` (defaulting to `Scope.empty`'s environment).

### Existence, ordering, and type carriers

- `class_known?(class_name, scope: Scope.empty)` — `true` if any source recognises the class/module.
- `rbs_class_known?(class_name, scope: nil, environment: nil)` — `true` only when RBS defines the class.
- `class_ordering(lhs, rhs, scope: Scope.empty)` — `:equal` | `:subclass` | `:superclass` | `:disjoint` | `:unknown`.
- `nominal_for_name(class_name, scope: Scope.empty)` / `singleton_for_name(class_name, scope: Scope.empty)` — `Rigor::Type::Nominal` / `Singleton` or `nil`.
- `constant_type_for(constant_name, scope: Scope.empty)` — joins in-source constants and RBS constants; **in-source wins on collision**.

### Methods and class metadata

- `instance_method_definition(class_name, method_name, scope: nil, environment: nil)` / `singleton_method_definition(...)` — `RBS::Definition::Method` or `nil`.
- `instance_definition(class_name, scope: nil, environment: nil)` / `singleton_definition(...)` — `RBS::Definition` or `nil`.
- `class_type_param_names(class_name, scope: nil, environment: nil)` — `Array<Symbol>` or `[]`.
- `project_declared_class?(class_name, scope: nil, environment: nil)` — `true` when every RBS declaration of `class_name` lives in project `signature_paths:` or project-synthesized inline RBS (returns `false` when attribution is unavailable).

### Source-side discoveries

- `discovered_class?(class_name, scope: Scope.empty)` — `true` when analyzed source declares the class/module (ignores RBS).
- `discovered_method?(class_name, method_name, kind: :instance, scope: Scope.empty)` — `true` when `ScopeIndexer` recorded a matching definition (`METHOD_KIND_BOTH` matches both). Misses record ADR-46 `method:` negative dependencies when recording is active.
- `project_method_defined(class_name, method_name, kind:, source:, scope:) -> Rigor::Trinary` ([ADR-128](../adr/128-plugin-hook-surface-interfaces.md)) — checks whether `class_name` or a project-declared ancestor defines `method_name` (`kind:` `:instance`/`:singleton`; `source:` `:def`/`:discovered`/`:either`; raises `ArgumentError` on invalid values). Returns `maybe` on chain budget truncation, open-names marks (`:discovered`/`:either`), or unnamed instance mixins. Misses record ADR-46 `method:` and `class:` edges.
- `rbs_method_defined(class_name, method_name, kind:, scope:) -> Rigor::Trinary` — walks `ResolutionChain` checking RBS on each entry and records chain edges.
- `ancestry_reaches(class_name, ancestor_names, kind:, scope:) -> Rigor::Trinary` — checks whether project ancestry reaches any qualified name in `ancestor_names`.
- `class_declarations_in(root) { |declared_call| … } -> Array<ClassDeclaration>` — yields `ClassDeclaration(name, nesting, node)` in source order for named `class` headers (excluding `module`, `class << self`, `Class.new`) and, with a block, outer-first `DeclaredCall(node, owner)` entries.

## Engine-facing surfaces (not plugin API)

- `Rigor::Reflection::ConstantBinding.resolve(name, scope: Scope.empty, rooted: false)` — stateless constant-reference resolver returning `ConstantBinding(name, kind)` (`:class`, `:project_class`, `:value`, `:rbs_constant`, `:written`), `:undecided`, or `nil`. Listing consumers MUST refuse on `:undecided`.
- `Rigor::Reflection.method_definers(class_name, method_name, kind:, scope:, sites: nil) -> MethodDefiners` ([ADR-119](../adr/119-discovery-fact-certainty.md)) — returns `candidate_set`, deduplicated `targets` (`SymbolId`), `known?`, and `closed?` (`known? && tainted.empty? && !unowned_def?`). Listing features ignore `closed?`; editing features require it.
- `Rigor::Reflection.implicit_tail_definers(method_name, scope:) -> Array<SymbolId>` — project-defined `Object`/`Kernel`/`BasicObject` definitions omitted by `method_definers`.
- `Rigor::Reflection::DefinitionSites.for_fold(fold, source:)` — byte-range locator reading only fold bundles, compact-header renames, and `source.call(path)` bytes verified by SHA-256 (mismatch/unreadable = `:moved`; never reads project-wide tables or persists positions). Exposes `method_sites`, `ownerless`, `block_definers`, `header_sites`, `concern_shaped?`, `reads?`, `def_key`, `method_owners`, `classes_named`, `dynamic_constant?`, `dynamic_constant_of?`, `object_singleton_defs`, `declared_name`, `lexical_place`.
- `Rigor::Reflection::DefinitionAnswer` — answer builder (`for_method`, `self_sides`, `for_constant`, `for_declaration`, `for_key`) backing [`language-server.md`](language-server.md) § "Definition" and [`navigation.md`](navigation.md).

## Stability

Public query signatures are stable within a minor/major boundary (removing/renaming requires a bump); internal caching and lookup strategies MAY evolve. Note: `Reflection` provenance pairs, unified `MethodDefinition` carriers, and per-read cache descriptors remain unimplemented ([ADR-92](../adr/92-normative-status-fidelity.md)).
