# RBS-Compatible Types

Rigor supports every type form documented by RBS syntax. This document is the authoritative table mapping RBS forms to Rigor's interpretation and to their RBS erasure.

The exhaustive erasure rules, including the hash-shape erasure algorithm, are in [rbs-erasure.md](rbs-erasure.md). Rigor-only forms that exceed RBS are listed in [rigor-extensions.md](rigor-extensions.md). Reserved built-in refinement names are in [imported-built-in-types.md](imported-built-in-types.md).

## Form table

| RBS form | Rigor interpretation | RBS erasure |
| --- | --- | --- |
| `C`, `C[A]` | Nominal instance type | Same |
| `_I`, `_I[A]` | Interface type | Same |
| `alias`, `alias[A]` | Alias reference, expanded on demand | Same or expanded alias |
| `singleton(C)` | Singleton class object type | Same |
| string, symbol, integer, `true`, `false` literal | Literal singleton type | Same |
| `A \| B` | Union type | Same after erased operands |
| `A & B` | Intersection type | Same after erased operands |
| `T?` | `T \| nil` | Optional syntax when valid, otherwise union |
| `{ key: T }` | Hash record with known keys | Same |
| `[A, B]` | Array tuple with fixed arity | Same |
| type variable | Scoped type variable with bounds and variance | Same |
| `self` | Open-recursive receiver type in self-context | Same when the RBS context allows it |
| `instance` | Current class instance type in classish-context | Same when the RBS context allows it |
| `class` | Current class singleton type in classish-context | Same when the RBS context allows it |
| `bool` | Alias for `true \| false` | `bool` |
| `boolish` | Any value used in boolean context (treated as `top`) | `boolish` |
| `nil` | The singleton `nil` value | `nil` |
| `untyped` | Dynamic type | `untyped` |
| `top` | Greatest static value type | `top` |
| `bot` | Empty type | `bot` |
| `void` | Return-position no-use result marker | `void` where valid, otherwise `top` with a diagnostic |
| proc type | Callable object type | Same after erased operands |

## Contextual restrictions

`self`, `instance`, `class`, and `void` have context restrictions in RBS. Rigor MAY carry richer contextual information internally, but exported RBS MUST obey those restrictions.

- `self`, `instance`, `class`: valid only in their respective classish or self contexts. Rigor MUST emit them only where RBS accepts them.
- `void`: valid in method and proc return positions and in generic slots that carry it from imported signatures. See [special-types.md](special-types.md) for the value-context rule and the imported-RBS rule.

If an internal type contains one of these markers in an invalid RBS context, the erasure pass MUST rewrite it to the nearest valid conservative type and report the loss of precision. The diagnostic policy for precision loss during export is in [diagnostic-policy.md](diagnostic-policy.md).

## Notes on individual forms

### Type aliases

An alias MUST be read as `untyped` (`Dynamic[top]`) when expanding it never ends ([#4162](https://github.com/rigortype/rigor/issues/4162)). That is an alias that reaches itself through optionals, unions, intersections and other aliases alone, such as `type spin[T] = spin[T]?`, `type a = a | Integer`, or the pair `type a = b` and `type b = a?`, and an alias that reaches one of those the same way, such as `type c = Integer | a`. Only the alias is lost: the rest of the signature and of the file is read as usual. Rigor reports no diagnostic for the alias.

A class or interface type argument, a tuple, a record and a proc end the expansion, so `type json = nil | String | Array[json]` keeps its type. An argument of a generic alias counts only where the alias's body puts the parameter: with `type id[T] = T`, `type a = id[a]` never ends, and with `type box[T] = Array[T]`, `type a = box[a]` does.

### Optionals

`T?` is normalized to `T | nil` internally (see [normalization.md](normalization.md)). On export, Rigor SHOULD prefer the `T?` syntax when valid; otherwise it falls back to the explicit union.

### Records and tuples

RBS records (`{ key: T }`) and tuples (`[A, B]`) are accepted as exact forms. Rigor's internal hash and array shapes (see [structural-interfaces-and-object-shapes.md](structural-interfaces-and-object-shapes.md)) extend these RBS forms with required/optional/extra-key policies and read-only markers; those extensions erase deterministically (see [rbs-erasure.md](rbs-erasure.md)).

A tuple accepts another tuple of the same arity whose members it accepts position by position. It does not reject an `Array[E]` on length, which the array does not carry: it answers "maybe" unless some tuple member accepts no member of `E` (`[Integer, Integer]` against `Array[String]` is still a mismatch). A declared `[String, String]` therefore accepts an `Array[String]` argument or return value without a diagnostic, even when the array's length differs at runtime.

### Type variables

Type variable bounds and declaration-site variance from RBS are preserved. Generic preservation through method bodies — for example inferring `[S < _RewindableStream] (S stream) -> S` when a method returns the same parameter object it received — is a Rigor inference behavior, not a new surface form. See [structural-interfaces-and-object-shapes.md](structural-interfaces-and-object-shapes.md).

### `bool` versus truthiness

`bool` is the literal alias for `true | false`. Ruby truthiness accepts any value, and Rigor models truthiness as a flow predicate, not by widening to `bool`. See [special-types.md](special-types.md) and [control-flow-analysis.md](control-flow-analysis.md).

### `untyped`

`untyped` is preserved at the RBS boundary in both directions. The internal precise representation is `Dynamic[top]`, with full algebra in [value-lattice.md](value-lattice.md). The round-trip from RBS to Rigor and back is exact.

## Skeleton declarations

RBS may declare a class and leave most of what it answers out: rbs 4.3.0 declares `Gem::Package` and its Tar readers with a constructor each. Rigor keeps a list of such classes (`data/builtins/skeleton_classes.yml`). The list names classes, never methods, and it applies only while the loaded RBS declares the class.

For a listed class, and for a class whose RBS superclass chain holds one:

- a method its RBS declares, or one it inherits publicly, keeps the declared answer;
- every other call, on an instance or on the class object, is unknown and answers `Dynamic[top]`. A private method the class only inherits counts as unknown when the receiver is not `self`, so `Gem::Package.open` is not `Kernel#open`. On an implicit or `self` receiver an inherited `Kernel` signature is unknown too, unless one of its overloads returns `bot` (`raise`, `exit`, `abort`);
- a method the project's own source defines on the class answers from that definition;
- `call.undefined-method` does not fire, also for a union with such a class on one side. A listed class checks `call.wrong-arity` and `call.argument-type-mismatch` only against signatures it declares itself. A subclass checks them against every signature but the ones `Object`, `Kernel`, `BasicObject`, `Module` or `Class` declare.
