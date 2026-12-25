# Structural Interfaces and Object Shapes

Rigor models Ruby duck typing through RBS interfaces, internal object shapes, and a curated catalog of capability roles. Class and module names remain nominal; structural typing applies only at specific boundaries.

An RBS interface type, such as `_Closable`, is a **named structural contract**. An **internal object shape** is an anonymous structural type inferred from local definitions, singleton methods, module members, included modules, plugin facts, or control-flow guards. A nominal type or object shape is assignable to an interface when Rigor can prove that it provides all required members with compatible types.

This document defines:

- the boundary at which structural typing applies;
- assignability and member-compatibility rules;
- visibility, reader/writer capability, and `respond_to?` semantics;
- the schema for object-shape entries and `MethodEntry` records;
- the capability-role catalog and the discipline that bounds role inference;
- the diagnostic-versus-hint escalation rule.

The specific rules for plugin-supplied facts and `RBS::Extended` annotations are in [rbs-extended.md](rbs-extended.md).

## Where structural typing applies

Rigor MUST NOT make ordinary class-to-class compatibility TypeScript-style structural by default. Class and module names remain nominal because RBS uses those names as declarations about Ruby constants and because Ruby runtime checks such as `is_a?` and `kind_of?` depend on class/module relationships.

Structural typing applies at these boundaries:

- assigning or passing a value where an RBS interface is expected;
- checking whether an inferred object shape satisfies an interface;
- checking a direct method send against a known shape;
- using plugin-provided dynamic reflection to add members to a shape or nominal type.

This gives Rigor a pseudo-protocol model without adding new surface syntax:

```rbs
interface _Closable
  def close: () -> void
end
```

```ruby
class Resource
  def close
    @handle.close
  end
end

def close_all(items)
  items.each(&:close)
end
# If Rigor knows `items` is `Array[_Closable]`, `Resource` can satisfy `_Closable`
# structurally. No Ruby inheritance or runtime marker is required.
```

(Generic-container interface argument checks such as `Array[_Closable]` are tracked in [#929](https://github.com/rigortype/rigor/issues/929).)

## Interface-typed values

A value an RBS signature types with an interface is `untyped` (`Dynamic[top]`), with one exception
([ADR-130](../adr/130-interface-typed-values-dispatch-under-untyped-parity.md)): an interface whose absolute name is in
the `::Rigor::Plugin` namespace (`_Scope`, `_Environment`, `_Services`, `_FactStore`, `_Configuration`) is carried as
`Dynamic[Rigor::Plugin::_Scope]`. Every other interface, rbs core's conversion aliases (`int`, `string`, `path`, …)
included, still reads `Dynamic[top]`. Which interfaces carry the facet depends on the interface's name alone.

Such a value is `untyped` to every rule but one. Every check, narrowing, overload selection and leniency that treats
`Dynamic[top]` specially treats it the same way, and a join reads as the join of `Dynamic[top]` reads (facet erasure,
[normalization.md](normalization.md)). The exception is a call of a member the interface declares:

- The call resolves through the member's RBS only when one of its overloads takes the call's shape:
  - a block when the call passes one, and no required block when it does not;
  - the positional count, within required plus optional unless the overload has a rest parameter;
  - no required keyword the call omits. A keyword hash passed to an overload without keywords is its last positional
    argument.

  Overload selection then runs over the overloads that take the shape. A call whose shape the source does not state (a
  splat, a `**` keyword splat, a forwarded `...`) is taken by no overload.
- When more than one overload takes the shape and one of them has a parameter that mentions `self` (`(self other)`,
  `(Array[self] others)`), which one the call reaches depends on whether an argument is the receiver's kind, which no
  class names; the call is typed as the same call on `Dynamic[top]` is. A single overload taking the shape still
  answers.
- A block-pass whose value may be `nil` may make the call block-less at runtime: `&blk` where `blk` is anything but a
  non-nil literal, an instance of a class `nil` is not (a `Proc`, a `Method`), a class object or a shape, so a `top` or
  `Object` value counts; and an anonymous `&`. The call resolves only when both the block-less and the block-ful shape are
  taken and their returns are equal. `&:sym` is never `nil`.
- Inside the member, `self` is the receiver. The interface's type parameters bind from the value's type arguments; one
  left unbound (a defaulted parameter the value does not spell) reads `Dynamic[top]`.
- A call no overload takes is typed as the same call on `Dynamic[top]` is.
- A call of a member the interface does not declare is typed as the same call on `Dynamic[top]` is. It never reports
  `call.undefined-method`, because the value's class is wider than the interface; in plugin source it reports
  `plugin.api-surface` under the bleeding-edge overlay (§ "Calls outside the plugin API").

So in a plugin hook, `scope.type_of(node)` reads `Rigor::Type::t` and `scope.environment` reads
`Dynamic[Rigor::Plugin::_Environment]`, while `scope.not_declared` is silent by default. A member the interface declares as
returning a nilable value (`_Scope#local`, `#self_type`, `#source_path`, `_Environment#nominal_for_name`) reports
`call.possible-nil-receiver` when its result, held in a local variable, is used unguarded, as the same code on a
`Rigor::Scope` receiver does. (That rule reads only local-variable receivers.)

`rigor check`, `type-of`, hover and lens read the declared members this way. `rigor sig-gen` analyses with interface
dispatch switched off, so its output is what erasure gives: it does not write a return it read through an interface a
plugin author never wrote against.

### Calls outside the plugin API

`plugin.api-surface` ([ADR-128](../adr/128-plugin-hook-surface-interfaces.md) WD6, ADR-130 slice 2) reports a call
that works at runtime but is outside what Rigor promises plugins. It fires on a call when all of these hold:

- the receiver is `Dynamic[<Rigor::Plugin interface>]`, or a union of such values with `nil`;
- no interface the receiver carries declares the method, and `Object` (with `Kernel` and `BasicObject`) does not
  declare it either, so `scope.nil?` and `scope.respond_to?(:x)` stay silent. A call that such a guard protects
  (`scope.x if scope.respond_to?(:x)`) still reports: ADR-128 replaces the guard with a promised member;
- the call is plugin source: lexically inside a class whose discovered superclass chain reaches
  `Rigor::Plugin::Base`, and not inside a `Rigor::Plugin::Base` body. The test reads class declarations, never a
  path, because a third-party plugin keeps its plugin under `lib/` as Rigor's engine does. `Base`'s own hooks pass
  interface values to engine helpers and are engine code. A value typed by an interface outside plugin source (an
  engine signature that names one) is not judged.

The rule reads the facet only where it survives. Where a join with an untyped value, a clause widening, a helper
parameter with no signature, or the result of a `&.` call on a value that may be nil drops it, the value reads
`Dynamic[top]` and the call is silent.

The rule is authored `:warning`, resolves `:off` in every profile, and is promoted to `:warning` by the
`plugin-api-surface` bleeding-edge feature ([ADR-50](../adr/50-release-engineering-and-stability-strategy.md)
Decision 3, WD2). A `severity_overrides:` key naming `plugin.api-surface` itself also sets it. A dot-free `plugin`
key does not reach it, as `disable: [plugin]` does not: `plugin.` is otherwise the prefix of plugin rows. A run in
which the rule resolves `:off` does not evaluate it. It graduates at the next hard break.

### Interface values at engine parameters

A plugin passes its hook `scope` (`Dynamic[Rigor::Plugin::_Scope]`) where an engine signature takes the backing
class, `Rigor::Scope`. The value is `untyped` to assignability, so a positional `Rigor::Scope` parameter draws no
`call.argument-type-mismatch` ([ADR-128](../adr/128-plugin-hook-surface-interfaces.md) WD5). `Rigor::Reflection`
takes the scope as the keyword `scope: Scope`, a position `call.argument-type-mismatch` does not check today; once
it does, the same untyped reading keeps those calls passing. The question of an interface value meeting its
backing class returns with structural assignability, which ADR-130 defers.

### An argument passed to an interface parameter

`call.argument-type-mismatch` checks an argument against an interface an RBS parameter names
([ADR-64](../adr/64-non-nil-argument-type-mismatch.md), [#3597](https://github.com/rigortype/rigor/issues/3597)).
It checks that each method the interface requires exists, and no more:

- The argument MUST type to one concrete class (ADR-64 WD3). A union, a `Dynamic` value and a class object are not
  reported.
- The interface refuses the argument only where `call.undefined-method` reports one of the interface's methods called
  on that argument at the same point. One predicate answers both rules, so this one MUST NOT report where that one is
  silent: a class no RBS declares, a method the project's source defines on the class (`def`, `attr_*`, `alias`,
  `define_method`, a mixin, a reopening in another file), a `method_missing`, a mixin or superclass the environment
  does not know, a singleton method or `extend` on the argument's local.
- A method a plugin may answer for the argument's class MUST NOT be reported as missing. `call.undefined-method`
  exempts a call by the record its dispatch left on the call node. An interface method has no call node, and a
  plugin's rule body reads one, so no body is run. Instead the method counts as "cannot tell", which is silence, when
  a loaded plugin has a `dynamic_return` rule whose gate admits it (the rule's `methods:`, `file_methods:` and
  `receivers:`, each one the rule declares), or a synthetic method of that name on the class. A rule with no
  `receivers:` admits its method names on every class, so a project that loads such a plugin gets no report for an
  interface method of one of those names.
- The interface's methods are read from its RBS definition, with those of the interfaces it includes; a generic
  interface is read without its type arguments. A method's arity, parameter types and return type are not compared.
- On a method with one overload, the check applies to a parameter written as an interface, alone (`_Closable`),
  optional (`_Closable?`) or as a member of a union (`_Closable | Integer`, `_Closable | nil`), and only when every
  interface the parameter names is the project's own. An interface is the project's own when each of its
  declarations is in an inline RBS buffer of the project's source, or in a file that `<path>/**/*.rbs` lists for a
  configured `signature_paths:` entry and that is not under the `rbs collection` install directory (the lockfile's
  `path:`, whichever gems the lockfile names) nor under a bundled gem's `sig/` that Rigor loads as a library,
  which it does unless an entry or a plugin's manifest names that `sig/` directory itself ([#3044](https://github.com/rigortype/rigor/issues/3044)). A path through a
  dot-directory is not listed, so with `signature_paths: [.]` the `.gem_rbs_collection/` tree is not the project's.
  An interface that core, stdlib, a gem, an rbs-collection entry or a plugin declares is not checked there: the bundled signatures omit methods
  their classes have at runtime (`URI::Generic#to_str`), so `URI.parse(uri)` would be reported on correct code. A
  parameter written as a type alias of an interface is not checked either
  ([#3591](https://github.com/rigortype/rigor/issues/3591)).
- On a method with several overloads, the check applies to any parameter position that every overload refuses, whoever
  declares the interface. There an optional parameter (`T?`) judges a non-`nil` argument by `T` only where every
  overload of the method is the project's own, as defined above; on a method core, stdlib, a gem, an rbs-collection
  directory, a vendored signature or a plugin declares, even one the project adds a `| ...` overload to, it admits
  every argument ([#4209](https://github.com/rigortype/rigor/issues/4209)). A parameter that is just `nil`, as in
  `(nil) | (Integer)`, admits every argument.
- A `nil` argument is the nil channel's, on the project's own methods and every other: an optional parameter and a
  union with `nil` admit it, and an interface alone refuses it when `NilClass` lacks a required method. A non-nil
  argument is judged against the parameter with its `nil` taken out, except on several overloads, where a union
  spelled with a bare `nil`, such as `(Integer | nil)`, still admits every argument.
- The coerce-dispatched operators are excluded (ADR-64 WD1).

With several overloads, an overload whose parameter is a class takes the argument unless acceptance proves it does
not, and acceptance answers `maybe` for a class the analyzer process has not loaded (a project class). So a project
class passed to `(_Quacker) | (Integer)` is not reported.

## Assignability rules

- A concrete nominal type is assignable to an interface when its instance method shape satisfies every interface member.
- An object shape is assignable to an interface when the shape contains every required member with an assignable signature.
- One interface is assignable to another when the source interface provides all members required by the target interface.
- Interface unions behave like ordinary unions.
- Interface intersections require all members from all intersected interfaces.
- Callable object shapes MAY satisfy proc-like or interface-like call contracts through a known `call` method when the signature is compatible.
- Singleton class and module object shapes MAY satisfy interfaces through singleton methods and module-level members. This SHOULD be implemented after instance-side structural checks.

Member compatibility follows method-type compatibility, not just name existence. Rigor MUST compare visibility, arity, positional parameters, keyword parameters, blocks, overloads, return types, and receiver constraints through the ordinary method-assignability rules once those exist.

## Reader and writer capabilities

Reader and writer capabilities are method capabilities, not field declarations. `attr_reader`, `attr_writer`, and `attr_accessor` are sources of method facts; Rigor models the resulting `x` and `x=` methods as separate entries on the shape.

- A read-only member is represented by a reader method and is **covariant** in its return type.
- A write-only member is represented by a writer method and is **contravariant** in its accepted value type.
- A read-write member, such as an `attr_accessor` pair, combines reader and writer requirements and is effectively **invariant** in the value type.

Accessor syntax is one source of these method facts:

- `attr_reader :x` contributes a public reader method `x` unless surrounding Ruby visibility state changes it.
- `attr_writer :x` contributes a writer method `x=` and does not imply a reader.
- `attr_accessor :x` contributes both methods, but Rigor MUST still model them as two method entries.
- A manually defined or overridden `x` or `x=` method replaces or refines the method fact according to ordinary Ruby method lookup and source order.

Reader and writer capability does **not** imply purity. A reader MAY mutate state, and a writer MAY return any Ruby value unless a signature or implementation proves otherwise.

## Visibility

Visibility is a first-class facet of every method-shape entry. Rigor MUST track at least `public`, `protected`, and `private`, plus the call context in which a member can be used:

- External explicit-receiver sends require a public method.
- Private methods MAY be called only in private-call contexts, not as ordinary explicit-receiver sends.
- Protected methods follow Ruby's protected-receiver restriction and MUST NOT satisfy public structural interface requirements by default.
- Public structural interfaces require public members unless the interface or internal check explicitly asks for another visibility.

## `respond_to?` and method-missing facts

`respond_to?` checks MAY refine an object to an existence-only shape, for example "has public method `close`". That fact is useful for diagnostics and guarded sends, but it does not prove full signature compatibility with an interface unless Rigor also knows the method type.

The optional `include_private` argument MUST affect the visibility fact:

- `obj.respond_to?(:foo)` records a public existence fact for `foo` on the true branch. The true branch also drops the members of `obj`'s type whose class Rigor knows to lack `foo`. When no member may respond, `obj` reads `Dynamic[top]` if a member is a `Nominal`, so the guarded `obj.foo` does not report, and `bot` if every member is a literal carrier ([control-flow-analysis.md](control-flow-analysis.md#class-guards), [#1429](https://github.com/rigortype/rigor/issues/1429)).
- `obj.respond_to?(:foo, false)` is the same as the default when the second argument is statically false.
- `obj.respond_to?(:foo, true)` records an existence fact whose visibility may be public, protected, or private. By itself it does not prove that `obj.foo` is legal as an external explicit-receiver call.
- If the second argument is not statically known, Rigor MUST record a weaker maybe-private visibility fact.

If the method exists only through `respond_to_missing?` or `method_missing`, the fact MUST be recorded with dynamic provenance and an unknown or plugin-provided signature so diagnostics can explain why the call was accepted.

## Object-shape entry schema

Object-shape entries MUST carry enough metadata to avoid confusing Ruby's dynamic surface with a static protocol proof:

- **member kind**, such as method, reader, writer, constant, or index operation;
- **call signature** or readable/writable value type;
- **visibility** and valid call context;
- **source and provenance**, such as source definition, RBS, plugin, `respond_to?`, or `method_missing`;
- **stability and mutation** information;
- **certainty**, such as `yes`, `maybe`, or `no` (see [relations-and-certainty.md](relations-and-certainty.md)).

## Method entries (`MethodEntry`)

The first implementation pairs one method-shape entry with one resolved Ruby method body:

- A `MethodEntry` is one record per `(class-or-module, method name)` and corresponds to the runtime-resolved method body for that name on that class or module. Ruby has no per-signature overloading at runtime, so multiple `def foo` definitions in the same class collapse to a single entry.
- Visibility is stored at the entry level. `private :foo` and similar visibility toggles act on the whole method, not on a particular signature variant.
- Signature variants from RBS overloads, `RBS::Extended` payloads, or plugin contributions are stored as a list of branches inside the entry. Branches share the entry's visibility but MAY carry different argument shapes, return types, predicate effects, and mutation effects.
- Conditional `def`, conditional `private`, and other dynamically constructed method definitions are out of scope for the first implementation. They surface as ordinary diagnostics or dynamic-origin facts.

Open classes, reopens, and monkey patches contribute to the same entry rather than producing parallel ones:

- Each `def foo` across files contributes a candidate definition. The default merge policy follows Ruby's runtime resolution: the candidate that Ruby would actually dispatch wins. Among ordinary same-class redefinitions this is source order with a last-definition-wins resolution; among ancestor chains this is the lookup order Ruby uses for `prepend` over the class over `include`d modules over the superclass chain.
- Strict mode raises a diagnostic when a re-definition changes RBS-visible signature or visibility without an explicit override marker (working name `rigor:v1:override=replace`; see [rbs-extended.md](rbs-extended.md)). Until that marker exists, strict mode reports the suspected silent monkey patch.
- Module includes and refinements are not flattened into the host class's entry. They remain on their owning module and participate in lookup through the ancestor chain.

## Capability roles

Rigor models common Ruby "IO-like" relationships as capability roles, not as global class equivalence.

`IO` and `StringIO` are the motivating example. A `StringIO` is often a good test double for an `IO` object when the code only reads, writes, rewinds, or closes a stream. It is not a subclass of `IO` and does not have the same complete method set. Treating `StringIO` as a subtype of `IO` would erase real runtime differences. Requiring every implementation to write `IO | StringIO` would also miss the point of Ruby duck typing.

The model is:

- `IO` remains a nominal type for APIs that require an actual `IO` object or file-descriptor-backed behavior.
- `StringIO` remains a separate nominal type.
- Both classes MAY satisfy smaller structural interfaces such as readable, writable, seekable, flushable, or closable stream roles.
- A method that only calls stream capability methods SHOULD be inferred as requiring the corresponding object shape or named interface, not the whole nominal `IO` type.
- A method that calls `IO`-specific members such as file-descriptor operations SHOULD require `IO` or a more specific file-descriptor-backed role.

### Core role catalog

Rigor MUST ship an opinionated core catalog of common standard-library capability roles. The catalog reuses existing RBS-defined interfaces wherever Ruby and the standard library already provide them, and adds a small set of Rigor-specific roles only where existing interfaces are missing or would conflate distinct capabilities.

Reused RBS interfaces (matched by their existing RBS shape, not redefined by Rigor):

| Interface | Use |
|---|---|
| `_Each[T]` | Enumerable iteration over `T` |
| `_Reader` | Stream-like read access |
| `_Writer` | Stream-like write access |
| `_ToS` | Implicit string conversion through `to_s` |
| `_ToStr` | Explicit string coercion through `to_str` |
| `_ToInt` | Explicit integer coercion through `to_int` |
| `_ToProc` | Block conversion through `to_proc` |
| `_ToHash[K, V]` | Hash coercion through `to_hash` |
| `_ToA[T]` | Array conversion through `to_a` |
| `_ToAry[T]` | Strict array coercion through `to_ary` |
| `Enumerable[T]` | Broad collection protocol, treated as a nominal interface for role matching |
| `Comparable` | Ordering protocol, treated as a nominal interface for role matching |

Rigor-specific roles added in the first milestone, each shipped with an explicit RBS interface in Rigor's bundled signatures:

| Role | Purpose | Required members |
|---|---|---|
| `_RewindableStream` | Stream-like objects that can be replayed from the start | `read`, `rewind` |
| `_ClosableStream` | Stream-like objects whose lifetime can be closed | `close`, `closed?` |
| `_FileDescriptorBacked` | Real OS-backed streams that justify diagnostics requiring an actual `IO` | `fileno` |
| `_Callable` | Anything that responds to `call`, distinct from `_ToProc` | `call` |

`_Callable` is **not** generic. It was first drafted as `_Callable[**A, R]`, which is not RBS grammar — `**A` has no meaning in a type-parameter list — so the shipped role takes no parameters; a generic form is a future extension, gated on RBS gaining the syntax.

Plugins MAY add framework roles, additional conformance facts, role-specific exclusions, and `maybe` conformance, but they MUST NOT silently replace either the reused RBS interfaces or the Rigor-specific roles in this catalog.

These ARE the shipped signatures. Rigor loads them from `data/capability_roles/`, so a default run resolves every role above with no configuration and a `%a{rigor:v1:conforms-to _ClosableStream}` is actually checked. Parameter and return types are deliberately the loosest honest reading — a role says which members a value answers, and narrowing them here would reject conforming classes rather than describe them:

```rbs
interface _Closable
  def close: () -> untyped
end

interface _RewindableStream
  def read: (*untyped) -> String?
  def rewind: () -> untyped
end

interface _ClosableStream
  def close: () -> untyped
  def closed?: () -> bool
end

interface _FileDescriptorBacked
  def fileno: () -> Integer
end

interface _Callable
  def call: (*untyped) -> untyped
end
```

`_Reader` above is upstream RBS's, not Rigor's, and is reused unchanged.

The catalog is added to the environment AFTER the project's own `signature_paths:`, one declaration at a time: a project that declares its own `interface _Closable` keeps its own, and still gets the four roles it did not declare. A `conforms-to` naming an interface the environment does not hold is reported — see [diagnostic-policy.md](diagnostic-policy.md).

```ruby
def slurp(stream)
  stream.rewind
  stream.read
end
# Inferred requirement: _RewindableStream
# `IO` and `StringIO` can both satisfy that requirement if their signatures match.
```

(Capability-role requirement inference from method bodies is deferred; tracked in [#930](https://github.com/rigortype/rigor/issues/930).)

This avoids comparing total method sets. Structural subtyping asks whether a value provides the target role's required members; it does not require the source object and target object to expose the same complete surface.

### Generic preservation

When a method returns the same stream object it receives, Rigor SHOULD preserve the concrete input type through generics rather than widening to a role:

```rbs
def reset: [S < _RewindableStream] (S stream) -> S
```

Generic preservation is a separate rule from role extraction. If a method returns the same parameter object it received, Rigor SHOULD prefer a type variable such as `[S < _RewindableStream] (S stream) -> S` when the body preserves object identity. It MUST NOT widen the return to `_RewindableStream` merely because the parameter requirement is structural. If the body MAY replace the value, branch between unrelated objects, or return a delegated object, Rigor SHOULD fall back to the ordinary inferred return type.

Unions remain useful when the implementation genuinely has class-specific behavior. If the method branches on `IO` versus `StringIO`, calls members unique to each class, or returns class-specific values, then `IO | StringIO` is a faithful type. For ordinary duck-typed stream consumption, capability roles are the preferred model.

### Erasure

RBS erasure SHOULD prefer a matching named interface when one exists. Anonymous object shapes that do not match a known interface erase to a conservative nominal base or `top`. The erasure algorithm is in [rbs-erasure.md](rbs-erasure.md).

## Capability-role inference discipline

Capability-role inference MUST be bounded. Rigor SHOULD infer a per-method requirement summary for each parameter and receiver rather than repeatedly reanalyzing every call site. A summary contains the members the method body actually requires, including method names, visibility, arity, keyword and block requirements, return-use constraints, mutation requirements, and provenance. It is an anonymous object-shape requirement until Rigor proves that a named interface or small intersection of named interfaces is a good representation.

The first implementation SHOULD keep the inference local and monotone:

- Analyze the method body once per relevant method version and cache the requirement summary.
- Use existing signatures or cached summaries for direct calls; do not recursively inline callees by default.
- For recursive methods or mutually recursive summaries, start with an unknown or widening placeholder and iterate only to a small fixed-point budget.
- Treat `send`, `public_send`, unknown `method_missing`, and dynamic delegation as dynamic requirements unless a plugin or signature provides a precise target.
- Widen large requirement shapes by keeping the member set needed for diagnostics and dropping low-value details such as long overload expansions when they exceed a budget.

### Named-interface matching

Named-interface matching SHOULD be indexed, not a scan of every interface. Rigor MAY maintain an index from required member names and visibility to candidate interfaces. A candidate interface is compared only when it shares at least one required member and passes cheap arity or visibility filters. If the candidate set is too large, Rigor SHOULD keep the anonymous shape and avoid a generalization hint instead of performing an expensive global search.

When multiple named interfaces match, selection MUST be deterministic and conservative:

1. Prefer an exact member-signature match.
2. Prefer a configured standard-library role over an unrelated coincidental interface.
3. Prefer fewer extra required members.
4. Then a stable lexical name order.
5. If several candidates remain meaningfully ambiguous, keep the anonymous shape internally and do not emit a named-interface suggestion.

Intersections of named roles are useful, but Rigor MUST NOT solve an unbounded set-cover problem to find the mathematically smallest role expression. The first implementation MAY use only exact single-interface matches, explicit standard role bundles, or a small greedy intersection under a strict candidate limit. Otherwise it keeps the anonymous shape.

The candidate limit is `budgets.interface_candidates`; see [inference-budgets.md](inference-budgets.md).

## Escalation rule

Explicit declarations still matter. If an external RBS signature says a parameter is `IO`, Rigor MUST treat that as the public nominal contract. If the implementation and observed call sites only require `_Reader`, Rigor MAY report that the declared type is narrower than the inferred capability requirement and suggest generalizing the signature to a structural interface. It MUST NOT silently rewrite a public `IO` contract into a structural one.

The escalation rule used when the inferred role and the declared type disagree is explicit:

- **Diagnostic.** A call that does not satisfy the declared parameter type is always reported, regardless of how the body is implemented. This level is independent of any configuration.
- **Hint.** When the body's inferred role is strictly smaller than the declared nominal type and a generalization to a structural interface would still type-check, Rigor MAY emit a `hint.role-generalization.*` diagnostic. Hints are gated by the `style.suggest_role_generalization` configuration switch and default to off so libraries that intentionally chose a nominal contract are not nudged out of it.
- **Silent.** Otherwise the inference result is retained internally and available to callers, refactor tooling, and the plugin `Scope` API, but no diagnostic is emitted.

The three levels are mutually exclusive at any given site. Rigor MUST never both reject a call and offer a hint for the same parameter, and MUST never silently rewrite a public nominal contract into a structural one.
