# Appendix — Protocols, interfaces, and structural typing

If you arrived from Python, "protocol" means `typing.Protocol` (PEP
544)—**structural typing**, where a class qualifies by *having the right
methods* with no inheritance required.

In Rigor, that instinct is right, but the *word* is a trap. Rigor's
structural-typing feature is the RBS **`interface`**. Meanwhile,
**"protocol"** (or **protocol contract**) names a different feature: a
framework plugin's path-scoped *behavioural contract*. This appendix
untangles the two so you reach for the right one.

> **The one-line version.** Rigor's `interface` is **structural**—like
> Go's `interface` and Python's `Protocol`. A class fits by *having the
> methods*; there is **no `implements`** clause. Rigor's docs qualify it
> as **"structural interface"** or **"RBS interface"** on first use so
> it isn't confused with Java/PHP nominal interfaces.

## Two things called "protocol"

| You mean… | The Rigor word | What it is | Lives where |
| --- | --- | --- | --- |
| "Static duck typing" — a class fits if it has the methods (Python `Protocol`) | **interface** | A structural *type* in the type lattice. | RBS `interface _Foo`, read from `sig/` |
| "Every action under `app/actions/` must define `#handle`" — a framework convention enforced by tooling | **protocol contract** | A *behavioural contract* bound to classes by file path, declared by a plugin. | A plugin's `protocol_contracts:` manifest field |

The quick discriminator: an **interface** is a *type* you name in a
signature (`def f: (_Closable) -> void`), checked where it is mentioned;
a **protocol contract** is *never mentioned in a signature*, and a
plugin applies it implicitly to classes under a directory.

## Structural typing: RBS interfaces

RBS has had structural `interface _Foo` since its first release; Rigor
reads them from `sig/` and checks arguments passed to an interface
parameter structurally:

```python
# Python (PEP 544)
class SupportsClose(Protocol):
    def close(self) -> None: ...
```

```rbs
# RBS — the same idea
interface _SupportsClose
  def close: () -> void
end
```

A class that defines `close` satisfies `_SupportsClose` with **no
`include`, no superclass, and no runtime marker**. Given `def shut:
(_SupportsClose x) -> void`, `shut(1)` reports
`call.argument-type-mismatch` because `Integer` has no `close`.

What Rigor checks today has practical boundaries:

- Method *names* are compared, not full parameter/return signatures.
- The argument's class must be declared in RBS (`rigor sig-gen --write`
  generates declarations for Ruby-only classes).
- Rigor only reports where a direct call (`call.undefined-method`) would
  also fail—classes with `method_missing` or Ruby-defined methods
  omitted from RBS are not flagged.
- Union arguments, `untyped` arguments, and class objects are not
  checked.
- Only interfaces declared in your own `sig/` (or inline RBS) are
  checked, unless a core/stdlib/gem interface method has multiple
  overloads.

Rigor applies structural matching at **boundaries** (passing to an RBS
interface, checking an inferred object shape against an interface,
direct sends on a known shape, or plugin-added members) while keeping
ordinary `Foo`/`Bar` class compatibility **nominal**, since Ruby's
`is_a?` and RBS declarations depend on class identity.

### Object shapes and capability roles

Alongside named RBS interfaces, Rigor infers **anonymous** structural
types (*object shapes* like `HashShape` and `Tuple`) and ships built-in
**capability roles** for common IO-like contracts: `_Reader`, `_Writer`,
`_RewindableStream`, `_ClosableStream`, and `_Callable`. These keep `IO`
and `StringIO` distinct nominally while letting methods accept any
object providing the required capability.

## The word vs the semantics, across languages

Smalltalk (1970s) originally called the set of messages an object
understands its *protocol*—the ancestor of Ruby's duck typing. Later
languages reused both words ("protocol" and "interface") across both
conformance models (structural/implicit vs nominal/explicit), which is
why intuitions clash:

| Language | Spelling | Conformance | Same as Rigor? |
| --- | --- | --- | --- |
| Smalltalk | "protocol" | (dynamic; duck typing) | Ancestor of the idea |
| **Rigor / RBS** | **`interface`** | **structural / implicit** | — |
| Python (PEP 544) | `Protocol` | structural / implicit | ✅ same model, different word |
| Go | `interface` | structural / implicit | ✅ same model, same word |
| Java / PHP | `interface` | nominal / explicit `implements` | ❌ same word, opposite model |
| Swift / Objective-C | `protocol` | nominal / explicit adoption | ❌ different word *and* model |

If you are coming from Python or Go, RBS `interface` is already your
`Protocol` / `interface`. If you are coming from Java, PHP, or Swift,
remember that Ruby has no `implements` or explicit protocol-adoption
clause—conformance to an RBS `interface` is always implicit.

## Protocol contracts

Framework conventions—like "every serializer under `app/serializers/`
must define `#call(record)` returning a `String`"—cannot be expressed
with an RBS interface, because application classes never reference such
an interface in their signatures. Framework plugins fill this gap using
**protocol contracts** in their manifest:

```ruby
# inside a framework plugin's manifest — an illustrative serializer contract
protocol_contracts: [
  Rigor::Plugin::ProtocolContract.new(
    path_glob:        "app/serializers/**/*.rb", # which files
    method_name:      :call,                      # the method every class must define
    param_types:      [{ index: 0, type_name: "ActiveRecord::Base" }],
    return_type_name: "String",
    severity:         :error
  )
]
```

The engine runs **provide-and-check**:

- **Provide:** When binding `def call(record)` in a matching file,
  `param_types` replaces the usual `Dynamic[top]` for un-annotated
  parameters, so mistakes inside the body (like `record.no_such_column`)
  surface as `call.undefined-method` and the return type is inferred
  precisely.
- **Check:** The plugin verifies every matching class defines the method
  (else `missing-protocol-method`) and its inferred return conforms to
  `return_type_name` (else `protocol-return-mismatch`).

As an application developer, you never write `protocol_contracts:`
yourself—write plain Ruby methods and the framework plugin supplies the
contract and emits plugin-namespaced diagnostics when it is broken.
Worked examples live in
[`examples/rigor-web/`](../../examples/rigor-web) and
[`plugins/rigor-hanami/`](../../plugins/rigor-hanami).

## Interface vs protocol contract

| | RBS `interface` (structural type) | Protocol contract (plugin convention) |
| --- | --- | --- |
| **What it is** | A type in the lattice | A tooling-enforced convention; *not* a type |
| **Cross-language analogue** | Python `Protocol`, Go `interface` | Smalltalk "required message set," bound by **file path** |
| **How a class opts in** | Structurally — just have the methods | Implicitly — defined under `path_glob` |
| **Where it's referenced** | Named in a signature (`(_Closable) -> void`) | Named *nowhere*; bound by file path |
| **Where the check fires** | At a call passing an argument to the interface parameter | At the contracted `def` (provide) + per class (check) |
| **Provides parameter types?** | No | **Yes** — into an un-annotated `def` |
| **Diagnostics** | `call.argument-type-mismatch` at the argument | `missing-protocol-method`, `protocol-return-mismatch` (plugin) |

## Which one do I want?

- **Accept anything with `#close` in a method:** Declare an RBS
  **`interface _Closable`** and annotate against it (see [Chapter 7 —
  RBS and `RBS::Extended`](07-rbs-and-extended.md)).
- **Enforce that every class in a directory implements a framework
  method:** Author a **protocol contract** in a plugin (see [Chapter 9 —
  Plugins](09-plugins.md) and [`examples/`](../../examples/README.md)).
- **Using a framework with an existing plugin:** Do neither
  explicitly—write idiomatic Ruby and let the plugin check your classes.

## What's next

- [Chapter 7 — RBS and `RBS::Extended`](07-rbs-and-extended.md) — how to
  write RBS interfaces.
- [Chapter 9 — Plugins](09-plugins.md) and
  [`examples/`](../../examples/README.md) — authoring protocol
  contracts.
- [Appendix — mypy /
  Pyright](appendix-mypy.md#protocols--rbs-interfaces) — mapping Python
  `Protocol` to RBS `interface`.
- [Appendix — Connections to type theory](appendix-type-theory.md) —
  nominal vs structural typing in the broader landscape.
