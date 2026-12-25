# RBS::Extended Annotations

Rigor MAY read Rigor-specific metadata from RBS annotations in `*.rbs` files under the provisional name `RBS::Extended`.

RBS already supports `%a{...}` annotations on declarations, members, and method overloads. `RBS::Extended` is Rigor's name for the convention of attaching Rigor metadata to those annotations under a reserved key namespace; the first version reserves `rigor:v1:<directive>` payloads. Annotations on the same node that use unrelated keys belong to other tools and are not consumed by Rigor. Rigor MUST preserve them unmodified during analysis and erasure.

These annotations let users and plugin authors describe types that exceed standard RBS without changing Ruby application code and without breaking ordinary RBS parsers. Standard RBS tools MUST be able to preserve or ignore these annotations. This follows the same compatibility principle as Python's `Annotated[T, metadata]`: the base type remains meaningful to tools that do not understand the metadata.

## Worked examples

```rbs
%a{rigor:v1:return: non-empty-string}
def read_name: () -> String

%a{rigor:v1:param: value is non-empty-string}
def normalize: (String value) -> String

%a{rigor:v1:assert value is non-empty-string}
def assert_present!: (String value) -> void

%a{rigor:v1:assert-if-true value is "foo"}
%a{rigor:v1:assert-if-false value is ~"foo"}
def check: (untyped value) -> bool
```

The right-hand side of `return:`, `param:`, `assert*`, and `predicate-if-*` accepts either an RBS-style class name (`String`, `::Foo::Bar`) or a kebab-case refinement payload from the imported-built-in catalogue ([`imported-built-in-types.md`](imported-built-in-types.md)). The refinement payload supports the parameterised forms `non-empty-array[Integer]`, `non-empty-hash[Symbol, Integer]`, and the numeric range forms `Integer[1..10]` and `Float[0.0...1.0]` (a Ruby range literal: `1...10`, `1..`, `..10` and `nil..nil` are accepted, Float endpoints may also be `Float::INFINITY` / `Float::MAX` with a sign, an empty range declines) through `Builtins::ImportedRefinements::Parser`; the PHPStan-style `int<min, max>` is accepted as a deprecated alias for one deprecation window ([ADR-109](../adr/109-ruby-native-range-notation.md) WD3) and is never displayed. Type-arg positions also accept Symbol and String literal tokens (`:name` / `"name"`) and unions of them with `|` (`:a | :b | "c"`); the parser lifts each literal to a `Constant<value>` and folds unions via `Type::Combinator.union`, so shape-projection heads like `pick_of[T, :a | :b]` or plugin-supplied `Pick[T, "name" | "email"]` round-trip without a synthetic-AST work-around. Class-name directives MAY use `~T` negation; refinement-form directives currently MUST NOT (the difference-against-refinement algebra is reserved for a future slice).

A class name in a payload (a class-name right-hand side, a class name inside a refinement such as `non-empty-array[Inner]`, an `App[…]` argument) MUST resolve where the annotated member is declared, as RBS resolves the signature beside it ([#3795](https://github.com/rigortype/rigor/issues/3795)). The declaration file's `use` clauses apply first. Then the name's first segment is looked up through the lexical context of the declaration holding the member (for an `alias`, the alias member), innermost first, then the top level, and the rest of a qualified name MUST exist under the first segment found, as in Ruby. Inside `module Outer; class User`, `Inner` names `Outer::User::Inner`, then `Outer::Inner`, then `::Inner`. Inside a compact `class Outer::User` it names `Outer::User::Inner`, then `::Inner`. A leading `::` names the top level. A candidate holds when an RBS declaration declares it or the project's Ruby source declares it as a class or module, and the nearest candidate that holds wins. A name no candidate holds, and a bare name that is one of the member's or the declaration's type parameters, MUST NOT resolve to any class: the directive is dropped and reported as `dynamic.rbs-extended.unresolved`. Where no scope is in reach, so the project's source classes are unknown, a name no signature declares keeps its spelling. That happens when overload selection reads a `param:` override, in `rigor lens`, and in parser units without an RBS environment or member declaration.

## Authoring rules

- The ordinary RBS signature remains the compatibility contract.
- `RBS::Extended` annotations refine or explain that contract for Rigor.
- Annotation keys use a versioned `rigor:v1:` namespace, for example `rigor:v1:return` or `rigor:v1:predicate-if-true`.
- The annotation key comes first; the remaining text is a Rigor-specific payload.
- Rigor-generated annotations MUST use the explicit `rigor:v1:` prefix. Unversioned `rigor:` directives MUST NOT be emitted and SHOULD be treated as invalid until a compatibility migration need exists.
- The version prefix is part of the directive identity. Rigor v1 reads only `rigor:v1:` directives; an unsupported `rigor:vN:` directive is preserved by RBS tooling but reported by Rigor as unsupported metadata when it is on a node Rigor analyzes.
- Multiple annotations on the same RBS node MUST be interpreted deterministically and independently of source order.
- Exact duplicate annotations are idempotent.
- Compatible annotations compose by directive kind, target, and flow edge. For example, true-edge and false-edge predicate facts on the same parameter are different effect slots.
- Conflicting annotations are diagnostics. Rigor MUST NOT use first-wins or last-wins behavior. A conflict includes incompatible payload syntax, incompatible versions on the same node, two non-identical singleton directives for the same effect slot, contradictory refinements whose intersection is `bot`, and any annotation whose refinement exceeds the ordinary RBS contract.
- Authors SHOULD prefer `T - U` for explicit user-authored difference types and use `~T` primarily for negative facts and compact diagnostic display (see [type-operators.md](type-operators.md)).
- If an annotation conflicts with the RBS signature, Rigor MUST report a diagnostic. A member-level `rigor:v1:return:` or `rigor:v1:param:` refinement exceeds the ordinary RBS contract when it is proven disjoint from the type its own member declares at that position, in every overload the refinement applies to (`%a{rigor:v1:return: positive-int}` on `def label: () -> ::String`). Rigor reports it as `rbs.contradicting-signature`, an error, from the comparison that checks a `sig/` declaration against an inline one, and "proven disjoint" means what it means there — only absolutely written core or stdlib classes prove it ([overview.md](overview.md), [ADR-112](../adr/112-extrbs-comment-channel.md) WD5). A declared `untyped`, `void` or `top` holds every refinement, and a declared type Rigor cannot compare faithfully (a type alias, an interface, a type variable) proves nothing. An annotation written on one overload (`def m: %a{…} (Integer) -> void | …`) is not carried by `RBS::Definition::Method#annotations`, so call sites do not honour it and the check does not read it.
- Exported plain RBS MUST drop or erase Rigor-only annotations unless the user asks to preserve them.
- The annotation grammar is versioned and SHOULD remain small until implementation experience proves it out. Incompatible grammar changes require a new version prefix rather than changing `rigor:v1:` semantics.

> **Partly implemented as of this writing.** The exceeds check runs on every member an rbs-inline source declares and on each `sig/` member an inline declaration also declares ([#1075](https://github.com/rigortype/rigor/issues/1075)). A refinement on a member only `sig/` declares is not yet compared with its declared type.

> **Accepted, not yet implemented — [ADR-112](../adr/112-extrbs-comment-channel.md).** The payload grammar above becomes a superset of the RBS type grammar, with a `\u{…}` escape for `%a` closers ([#1074](https://github.com/rigortype/rigor/issues/1074)); a `# @extrbs` comment carries the same grammar (§ "Inline `@extrbs` comments" below). The "exported plain RBS" rule narrows to plain-RBS export: `rigor sig-gen` keeps declared refinements as annotations ([#1076](https://github.com/rigortype/rigor/issues/1076)). Each change updates this document when it lands.

## Type predicates and assertions

Rigor models Python `TypeGuard`/`TypeIs`-style predicates, TypeScript-style type guards, and PHPStan-style assertions as **flow effects** attached to RBS method signatures.

### Predicate examples

```rbs
%a{rigor:v1:predicate-if-true value is String}
%a{rigor:v1:predicate-if-false value is ~String}
def string?: (untyped value) -> bool

%a{rigor:v1:predicate-if-true self is LoggedInUser}
def logged_in?: () -> bool
```

### Assertion examples

```rbs
%a{rigor:v1:assert value is String}
def assert_string!: (untyped value) -> void

%a{rigor:v1:assert-if-true value is String}
def valid_string?: (untyped value) -> bool
```

### Directive meanings

| Directive | Effect |
| --- | --- |
| `rigor:v1:return: T` | Overrides the RBS-declared return type with `T` at every call site. |
| `rigor:v1:param: name [is] T` | Tightens the RBS-declared type of parameter `name` to `T`, both at overload selection / argument-type checks AND inside the method body during inference. The `is` glue word is optional. |
| `rigor:v1:predicate-if-true target is T` | Refines `target` to `T` on the **true** branch of a call used as a condition. |
| `rigor:v1:predicate-if-false target is T` | Refines `target` to `T` on the **false** branch. |
| `rigor:v1:assert target is T` | Refines `target` after the method returns normally. |
| `rigor:v1:assert-if-true target is T` | Refines `target` when the method returns a truthy value. |
| `rigor:v1:assert-if-false target is T` | Refines `target` when the method returns `false` or `nil`. |
| `rigor:v1:effect <label-list>` | Declares an **effect envelope** — an upper bound on the effect labels the method's code may perform. Also valid on a `class` / `module` declaration, where it distributes (§ "Effect envelopes"). |
| `rigor:v1:inferred-return` | The declaration states the member's presence and its parameters and says **nothing** about what it returns; Rigor infers the return type from the implementation (§ "Declarations that do not state a return type"). |
| `rigor:v1:inferred-signature` | The declaration states only that a member with this name and shape exists; **every** type on it — every parameter and the return alike — is a placeholder, so nothing about its contract was asserted (§ "Declarations with no authored type at all"). |
| `rigor:v1:opaque` | On a `class` / `module` declaration: the declaration states only that the name exists (and its type parameters), not its superclass or members. Rigor reads the name as it reads a synthesized stub: a call on a value of it is untyped, and the name takes part in no overload-overlap test. The built-in inline-RBS reader writes it for a name it cannot state exactly (ADR-141, WD3 guard 5). |
| `rigor:v1:annotation-not-read` | On a member, or a `class` / `module` declaration and so every member in it: the inline reader dropped an annotation the author wrote there, with a notice. `rigor sig-gen` writes no signature for it (`sig.skipped.inline-not-read`). |

A true-branch-only predicate is sufficient for Python `TypeGuard`-like behavior. A predicate pair that describes both branches is sufficient for Python `TypeIs`-like behavior. The false branch MAY be written as an explicit negative type when that is clearer:

```rbs
%a{rigor:v1:predicate-if-true value is String}
%a{rigor:v1:predicate-if-false value is ~String}
def string?: (untyped value) -> bool
```

### Target grammar

The initial target grammar is intentionally small:

```text
target ::= parameter-name | self
```

`parameter-name` refers to an RBS method parameter name, not an arbitrary Ruby Symbol. RBS parameter names follow `_var-name_ ::= /[a-z]\w*/`, so predicate targets follow that existing identifier style. The hyphenated words in directives such as `predicate-if-true` live inside the annotation payload and are parsed by Rigor, not as Ruby Symbols.

If a predicate needs to refer to an argument, the RBS method type MUST name that argument:

```rbs
# Good: `value` can be referenced.
%a{rigor:v1:predicate-if-true value is String}
def string?: (untyped value) -> bool

# Not enough information for a predicate target.
def string?: (untyped) -> bool
```

Future versions MAY extend targets to instance variables, record keys, shape paths, and block parameters, but those SHOULD use explicit path syntax rather than overloading the annotation directive name.

## Inline `@extrbs` comments

A `# @extrbs` comment in a `.rb` file carries `RBS::Extended` facts for the method below it ([ADR-112](../adr/112-extrbs-comment-channel.md) WD1–WD2). Rigor reads it through its rbs-inline ingestion; a file needs no `# rbs_inline:` magic comment for it, and a file whose only annotation is an `@extrbs` line is ingested as an annotated file.

```ruby
class Reader
  # @extrbs return: non-empty-string
  def read_name = "x"

  # @extrbs (non-empty-string id, ?Integer[1..10]) -> positive-int
  def lookup(id, depth = 1) = 1
end
```

(Executable checking of `# @extrbs` snippets via `handbook_snippets_spec.rb` is tracked in [#3927](https://github.com/rigortype/rigor/issues/3927).)

- **Forms.** An `@extrbs` line has the forms of an `@rbs` line: `name: T`, `return: T`, a method type `(T) -> U`, and `%a{…}`. The rbs-inline reader decides where an item starts and ends, continuation lines included, as for the `@rbs` line it would be with the tag renamed ([ADR-32](../adr/32-rbs-inline-comment-ingestion.md) WD3). A type position is read with the payload grammar above, which is the one place Rigor reads inline grammar itself.
- **Meaning.** Each line means what the matching annotation means on the synthesized member, and the engine reads it through `RBS::Definition::Method#annotations` with nothing else changed: `return: T` is `%a{rigor:v1:return: T}`, `name: T` is `%a{rigor:v1:param: name is T}`, `%a{…}` is that annotation. A method type is read slot by slot: its positionals pair with the `def`'s required and optional positional parameters by position, its keywords with the `def`'s keywords by name, and its return is the `return:` slot.
- **The plain type.** When no `@rbs` / `#:` line states a slot, Rigor declares the slot with the payload's erasure (`String` for `non-empty-string`), so the member has the declaration the annotation refines. When one does, that declaration binds and the annotation narrows it; a refinement proven disjoint from it is `rbs.contradicting-signature` under the rule above.
- **Plain RBS.** A payload that is plain RBS, whose every lowercase alias and `_Interface` name resolves where the member is declared (RBS core, the file's own declarations through the member's lexical nesting, and the enclosing type parameters; a capitalised class name is not checked, and RBS resolves it in the declaring namespace as for the `@rbs` line), and that the refinement grammar either does not read or reads as the same RBS type (`:asc | :desc`, `Array[String]`) is declared as the `@rbs` line it spells, and draws no diagnostic. Beside an `@rbs` / `#:` declaration of the same slot it MUST NOT be applied by either route: the neighbour binds, and Rigor reports the line as `source-rbs-annotation-not-honoured` at `:info`. The consistency rule of [overview.md](overview.md) does not yet compare the two ([#1075](https://github.com/rigortype/rigor/issues/1075)). A plain-RBS payload with an alias or interface that does not resolve at synthesis (one declared in `sig/`) is attached as the annotation only, under the next rule; its class names resolve where the member is declared, as for any payload. A refinement's erasure is declared only when every name in it, class names included, resolves at synthesis.
- **Resolution order.** A payload the refinement grammar reads is a refinement even when it is also an RBS alias by shape (`int_mask[1, 2]`). A class name inside a refinement resolves where the member is declared, as above. A payload neither grammar reads becomes the annotation and nothing else, so the engine resolves it through plugin resolvers and the project's names or reports `dynamic.rbs-extended.unresolved`; it never becomes an RBS type.
- **Placement.** The `@extrbs` lines SHOULD come first in the comment block, spelled `# @extrbs` with one space. A line spelled otherwise is not read. Rigor MUST report it, along with every other `@extrbs` line it does not apply (one not above a `def`, a slot the method does not have, a method type with a splat, a block, a type-parameter list or an overload, a parameter it does not type (post-required, `*rest`, `**rest`, block), a proc type, `(?)` or `(...)` in a method type, a plain-RBS payload beside an `@rbs` / `#:` for the same slot, a second line for one slot, a form other than the four above, a line in an `@rbs skip` block or above a top-level `def`). A file opts in to synthesis through `@extrbs` only when one of its `# @extrbs` lines reads as one of the four forms, as `source-rbs-annotation-not-honoured` at `:info` ([ADR-32](../adr/32-rbs-inline-comment-ingestion.md) WD12). A `#  @extrbs` line below `# @rbs return: T` is the case in point: rbs-inline reads it as a continuation of that annotation.

## Declarations that do not state a return type

A declaration usually contracts both halves of a method: what it accepts and what it returns. `rigor:v1:inferred-return` splits them. It says the member exists, that its parameters are as declared, and that the return type in the signature is a placeholder rather than a contract — so Rigor types the call from the method's implementation, exactly as it would for a method no signature declares.

```rbs
%a{rigor:v1:inferred-return}
def sibling: () -> untyped
```

Everything else the declaration says still holds. The member counts toward the class's method surface, so a call to it is not `call.undefined-method`; its parameter list still governs arity and argument-type checking; and the name resolves for other signatures that reference the class. Only the return type is withheld. (One rule reads a narrower fact than "parameters are as declared": `call.wrong-arity` additionally declines when `rigor:v1:inferred-signature` is also present on the member — see below — because in that case the parameter list is not "as declared" either, it is as defaulted.)

The directive exists because a signature can be generated from source that never stated a return type. Rigor's rbs-inline ingestion writes it on every type slot the reader defaulted rather than read from an annotation ([ADR-93](../adr/93-default-rbs-inline-ingestion.md) WD6): inside a file that carries one annotation, the reader emits a full signature for every unannotated `def` in it too, and without this an annotation on one method would retype all of its siblings to `untyped`. An author MAY write the directive in a hand-written `.rbs` for the same effect — a partial signature that constrains arguments and defers the return.

The directive takes no payload and is read on method members and on `attr_*` members. The directive wins over whatever return type the signature carries, so `untyped` is the only return type worth writing beside it; a real one there is dead text rather than a conflict Rigor reports. It is not read on a `class` / `module` declaration and does not distribute to a declaration's members the way an effect envelope does.

## Declarations with no authored type at all

`rigor:v1:inferred-return` alone cannot distinguish a member whose parameters the author actually wrote from one whose entire signature the synthesizer invented: both default the return, since there is no per-parameter equivalent of the return slot to survive synthesis and say "this one was authored, only the return was not." `rigor:v1:inferred-signature` carries that missing fact: it is present only when the return AND every parameter defaulted, meaning nothing at all was asserted about the member.

```rbs
%a{rigor:v1:inferred-return}
%a{rigor:v1:inferred-signature}
def bare: (untyped num) -> untyped

%a{rigor:v1:inferred-return}
def annotated_param: (Float num) -> untyped
```

The first member carries both directives: a fully bare `def` with no annotation anywhere on it. The second carries only `inferred-return`: its author wrote `# @rbs num: Float`, an assertion about the parameter list, and only the return was left to the synthesizer. The two are indistinguishable under `inferred-return?` alone; `inferred-signature?` is what tells them apart.

`call.wrong-arity` is the reason this directive exists (issue #991). The rule treats a project `def` that also resolves a trustworthy signature as authoritative for arity, on the same terms as `call.argument-type-mismatch` — except when `rigor:v1:inferred-signature` is present, in which case it declines: the synthesized skeleton's arity is faithful by construction (upstream renders the `def`'s real parameter list regardless of what nearby was annotated), so the reason to stay silent is never that the arity might be wrong, but that nobody asserted anything about the member at all — indistinguishable at that point from `define_method`, `method_missing`, an alias, a reopened class, `prepend`, an ADR-17 `pre_eval:` patch, or a plugin-contributed surface, which is [issue #992](https://github.com/rigortype/rigor/issues/992)'s envelope, not this directive's. An authored parameter with a defaulted return carries no such ambiguity, so `inferred-signature` is absent and the rule witnesses normally.

Like `rigor:v1:inferred-return`, this directive takes no payload, is read on method members and `attr_*` members (where it is redundant with `inferred-return`, since an attribute has exactly one type slot), is never read on a `class` / `module` declaration, and never appears without `rigor:v1:inferred-return` alongside it — a member cannot have every slot defaulted without its return being one of them.

## Explicit conformance directive

Implicit structural conformance is the default. Ordinary assignments, parameter passing, and method calls trigger structural compatibility checks against the relevant interface or capability role without requiring author-visible opt-in (see [structural-interfaces-and-object-shapes.md](structural-interfaces-and-object-shapes.md)).

In addition, an explicit conformance directive lets a class declare that it satisfies a structural interface as part of its public contract:

```rbs
%a{rigor:v1:conforms-to _RewindableStream}
class MyBuffer
end
```

The directive instructs Rigor to verify the conformance regardless of whether any current call site exercises that requirement, which is useful for libraries that want their structural contract to be a checked design assertion rather than an emergent property of usage. Multiple `conforms-to` directives on the same class are allowed and combine like an intersection of interfaces. Rigor MUST report a diagnostic when a declared `conforms-to` interface is not satisfied; satisfied directives are silent. Rigor MUST also report one when the named interface is not in the environment at all — `dynamic.rbs-extended.unresolved`, at `:warning` ([diagnostic-policy.md](diagnostic-policy.md)), because a directive that resolves to nothing asserts nothing. The capability roles the directive is most often written against ship with Rigor and need no configuration ([structural-interfaces-and-object-shapes.md](structural-interfaces-and-object-shapes.md)).

The directive is purely additive. Implicit structural compatibility continues to apply, and a class that already satisfies the interface continues to type-check without the annotation.

## Effect envelopes

An **effect envelope** bounds what a method may *do*, as opposed to what it returns. Two spellings carry it, and unlike every other directive above, one of them is not Rigor's:

```rbs
class UserRepository
  %a{rigor:v1:effect io.db}
  def find: (Integer) -> User

  %a{pure}
  def slug: (String) -> String
end
```

`%a{pure}` is the ecosystem's existing purity annotation — rbs core carries it and Steep reads it — so Rigor reads it rather than inventing a synonym; it means the empty envelope, tolerating `writes-this.memo` ([effect-labels.md](effect-labels.md) § Effect envelopes). `rigor:v1:pure` was specified once and never implemented; it is not part of the language ([ADR-103](../adr/103-effect-labels.md) WD14). The two spellings on one declaration are contradictory: `pure` wins, and the contradiction is reported through the `RBS::Extended` conflict channel.

The payload follows the `assert` / `conforms-to` shape — a space-separated head, then a comma-separated list of bare label tokens. There is no parenthesised comment form, because RBS has real comments, and an empty list is malformed. A malformed payload, or one naming a label the effect registry does not recognise, makes the whole tag read as *unbounded* rather than as the part that parsed: the fail-open direction, so a typo suppresses findings instead of manufacturing them.

Written on a `class` or `module` declaration the envelope distributes to that Ruby class's own methods — reopenings, definitions in other files, and synthesized `attr_*` members included — never to subclasses, and a method-level envelope wins over a distributed one.

The label grammar, the subsumption relation, what the bound is checked against, and the `effect.envelope-exceeded` diagnostic are normative in [effect-labels.md](effect-labels.md). Nothing here has any effect on a project whose `.rigor.yml` carries no `effects:` block.

## Higher-kinded type directives (ADR-20)

Two declaration-level directives register and define defunctionalised type constructors for the lightweight HKT mechanism ([ADR-20](../adr/20-lightweight-hkt.md)); the resulting `App[<uri>, <args...>]` carrier is documented in [rigor-extensions.md](rigor-extensions.md). Unlike the per-method directives above, these attach to a `class` / `module` declaration and take **space-separated `key=value` pairs** (RBS's `%a{...}` grammar does not accept nested punctuation, so values are bare tokens):

| Directive | Effect |
| --- | --- |
| `rigor:v1:hkt_register: uri=<uri> arity=<int> variance=<v1>,<v2>,... bound=<class_or_untyped>` | Registers a type-constructor URI with its arity, per-position variance, and erasure `bound` (`untyped` → `Dynamic[top]`, ADR-20 WD2 default). |
| `rigor:v1:hkt_define: uri=<uri> params=<P1>,<P2>,... body=<body_text>` | Binds the URI to a type-function body; `body=` gobbles the remainder of the payload and is parsed into a union tree. |

```rbs
%a{rigor:v1:hkt_register: uri=json::value arity=1 variance=out bound=untyped}
%a{rigor:v1:hkt_define: uri=json::value params=K
   body=nil | true | false | Integer | Float | String |
        Array[App[json::value, K]] | Hash[K, App[json::value, K]]}
module JsonOverlay
end
```

The bundled `json::value` registration backs `JSON.parse` / `YAML.safe_load`'s return discrimination; see handbook chapter 12 for the worked authoring walkthrough.

**Bundled CSV returns.** `CSV.read`, `CSV.readlines`, `CSV.parse` and `CSV.parse_line`, called on the class `CSV` itself, are answered by the bundled override. It reads the call's `headers:` option as exactly one of three readings.

- **off.** The call's argument list writes no `*` splat and no `...` forward, and either it has exactly one argument, or it has exactly two and the second is typed as a closed hash shape with no optional key, every key a Symbol, that has no `headers` key or whose `headers` value is the literal `false` or `nil`.
- **on.** The call is not off; it is written under the method's own name with exactly two arguments; the second is typed as a closed hash shape with no optional key and every key a Symbol; it is written as the call's keyword list holding only `key: value` pairs, exactly one of them keyed `headers:`; that pair's value is written as `true`, a symbol literal, a string literal without interpolation, or an array literal; and, for `parse`, the call passes no block.
- **unknown.** Every other call.

| Method | off | on | unknown |
| --- | --- | --- | --- |
| `read`, `readlines`, `parse` | `Array[Array[String?]]` | `CSV::Table[CSV::Row]` | `Dynamic[Array[Array[String?]] \| CSV::Table[CSV::Row]]` |
| `parse_line` | `Array[String?]` | `CSV::Row` | `Dynamic[Array[String?] \| CSV::Row]` |

`CSV::Table` takes `CSV::Row` as its type argument when the loaded class declares one type parameter, and none when it declares none. Where the environment has no `CSV::Table` or `CSV::Row`, or `CSV::Table` declares more than one parameter, on and unknown answer `Dynamic[top]`.

A directive the parser declines — an un-namespaced `uri=`, a non-positive `arity=`, a `variance=` list that does not match the arity, a missing `params=` or `body=`, an unparseable body, an unrecognised `bound=` — never aborts the scan and never fails the run. The constructor stays unregistered, every other directive in the file still applies, and an `App[<uri>, ...]` naming the missing constructor reads its bound. Because that degradation is otherwise indistinguishable from a signature that never carried the directive, the decline MUST be reported: exactly one `dynamic.rbs-extended.hkt-directive-invalid` `:info` diagnostic at the annotation's line, normative in [diagnostic-policy.md](diagnostic-policy.md) § `rbs_extended.*`.

## Flow effects and extension contributions

This section is the canonical semantic schema for flow-effect bundles. Extension API documents (ADR-2 and onward) MUST reference this schema when describing how plugins package and return contributions.

The type specification depends on the extension API exposing facts, not direct scope mutation. A plugin or `RBS::Extended` annotation MAY contribute a flow-effect bundle with:

- normal return type;
- truthy-edge facts;
- falsey-edge facts;
- post-return assertion facts;
- exceptional or non-returning effects;
- block call-timing effects;
- escape effects for receivers, arguments, blocks, and captured locals;
- receiver and argument mutation effects;
- fact invalidation effects;
- dynamic reflection members introduced by the call;
- provenance and certainty for the contributed facts and effects.

The analyzer applies these contributions through the same control-flow machinery it uses for built-in guards (see [control-flow-analysis.md](control-flow-analysis.md)). This keeps short-circuiting expressions precise. For example, a plugin-defined predicate used on the left side of `&&` MUST refine the scope used to analyze the right side, and its negative fact MUST flow into the right side of `||`.

### Contribution merging

Contribution merging is deterministic and analyzer-owned:

- Contributions carry **provenance**, including whether they came from core Ruby semantics, an accepted signature or `RBS::Extended` annotation, generated metadata, or a plugin.
- Core Ruby semantics and accepted signature contracts are authoritative. `RBS::Extended`, generated metadata, and plugins MAY refine compatible facts, but they MUST NOT weaken or contradict the ordinary Ruby/RBS contract. A plugin's dynamic return is the exception, below.
- Compatible facts on the same target, flow edge, and effect kind are composed. Positive type facts intersect, negative facts and relational facts accumulate under their normal budgets, and mutation, escape, and invalidation effects are unioned conservatively.
- Contradictory contributions are diagnostics, not first-wins or last-wins behavior. Rigor SHOULD keep the nearest non-conflicting authoritative fact and ignore or weaken the conflicting contribution for that target and edge.
- Truthy-edge and falsey-edge facts remain edge-local. A plugin MAY contribute one-sided facts, but Rigor MUST NOT infer the opposite edge unless the contribution explicitly provides it or the core analyzer can derive it.
- A plugin's dynamic return contribution replaces the selected signature's return type at that call site, whether it narrows the declared return or contradicts it, and Rigor does not report the difference as a conflict. A plugin models the runtime the project loads, which the RBS may not describe; checking that an override is intended belongs in the plugin's own test suite, which is planned ([#1413](https://github.com/rigortype/rigor/issues/1413)) and not yet built ([ADR-2](../adr/2-extension-api.md) § "Amendment 2026-09-26"). The exception covers the return type only: the method's definition is still checked against the selected signature.
- Repeated `maybe` evidence does not become `yes` merely by count. Certainty changes only when a contribution supplies a stronger proof or the core analyzer can derive one from compatible facts.

### Future targets

Future target grammar SHOULD grow only with clear stability rules. Plausible targets include:

- `self`;
- named parameters;
- local variables visible at the call site;
- receiver members, such as `self.name`;
- instance variables, such as `@name`;
- hash or record keys, such as `config[:mode]`;
- tuple or array elements with literal indexes;
- method-result paths on the same receiver, when the method is known to be pure or stable.

Targets that can be mutated behind the analyzer's back SHOULD either be rejected in annotations, treated as `maybe`, or paired with explicit stability metadata.
