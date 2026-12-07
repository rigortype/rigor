# The built-in inline-RBS reader declares the names it used to drop, so naming one no longer fails a class

- **PR:** [#3810](https://github.com/rigortype/rigor/pull/3810)
- **Issue:** [#2542](https://github.com/rigortype/rigor/issues/2542)
- **Class:** open-choice
- **Precedent:** [ADR-141](../docs/adr/141-builtin-inline-rbs-reader-default.md)
- **Decided:** 2026-12-07

## Background

ADR-141's WD3 guard 2 left `X = Data.define(…)` / `X = Struct.new(…)` undeclared (upstream would declare
`X: untyped`), and guard 5 stood down a whole file that uses `@rbs generic`, `@rbs!` or `@rbs inherits`. Neither
states a wrong fact, but an annotation elsewhere that names the dropped name (`#: () -> Array[Item]`) makes
`RBS::DefinitionBuilder` raise `NoTypeFoundError` for the whole class it stands in, and every annotation of that
class is lost. Left undeclared, `Item` inside `Catalog` also resolves to a top-level `::Item` when one exists,
which is a wrong fact. The survey before the WD7 flip (`docs/notes/20261207-inline-reader-flip-survey.md`, PR
#3808) measured 16 extra failed class builds on herb without `sig/` and 2 on sponsor-app, where 4
`call.undefined-method` diagnostics went quiet. The maintainer ruled that this is fixed before the flip, and
delegated the mechanism. The precedent is ADR-141 itself: WD3 (no wrong fact reaches the environment) and
WD6 (the gem reader is the reference the built-in reader is measured against).

## Options and trade-offs

- **(a) Drop each member whose annotation names a dropped name, with a notice.** Keeps the class building and
  never states a fact, but loses those members' declared types, and works only inside one file. Of herb's 17
  failures, `Herb::Dev::Pipeline` (`Classifier::Classification`), `Herb::Engine::InstrumentationVisitor`
  (`Origin::Entry`) and the three that name `Visitor::Stack` (a file stood down for `@rbs inherits`) name a
  constant from another file, which a per-file reader cannot see.
- **(b) Read such a name as `untyped` inside that member's type.** Keeps more of each member, but is per-file
  like (a), misses the same cross-file cases, and needs RBS's lexical name resolution re-implemented in the
  reader to know which spelling denotes the dropped constant.
- **(c) Declare the dropped name.** The declaration is global, so it fixes the cross-file cases, and it stops
  `Item` binding to an unrelated `::Item`. Measured in two forms:
  - *An opaque `class X < Data` / `class X < Struct[untyped]` with no members* (the brief's form). Wrong on
    real code: core RBS declares `Data.new: () -> bot`, so `Entry.new(file, from)` became a false
    `call.wrong-arity`, and a `Struct` setter on a value typed `X` (`client.role = …` on an `Array[Client]`
    element) a false `call.undefined-method`; both showed on herb against the gem reader. The engine's own
    `Data.define` / `Struct.new` synthesis covers readers and keyword `new`, not these.
  - *The class the gem synthesizes* (`DataLike`, after rbs-inline 0.14.0's `Writer#translate_data_assign_decl` /
    `#translate_struct_assign_decl`): a reader (`Data`) or accessor (`Struct`) per literal-symbol member, typed
    by a `#: T` on the member's line, `new` with the gem's overloads (`keyword_init:` read the same
    way), `members` for `Data`, and `Struct[…]`'s argument as the
    gem computes it. Both readers then declare the same facts, which the differential gate checks as an `equal`
    row; no superclass can disagree with an `.rbs` the gem generated. A member type that does not parse is
    `untyped`, as on the gem path, with a notice. The gem's own-line
    `# @rbs %a{rbs-inline:readonly-attributes=true}` / `%a{rbs-inline:new-args=required}` are not read (an
    own-line `%a{…}` is already reported as gem-only grammar), so such a `Struct` keeps its writers and optional
    `new` parameters, which Ruby's `Struct` has either way.
- (d) Let the engine's missing-type stubbing (`RbsLoader#stub_missing_referenced_types`) cover virtual buffers.
  Generic, and it would cover the gem path too, but it is an engine change outside this lane's converter-side
  scope, and a stub reads every call on the name as `Dynamic[top]`. Not evaluated further.

## Decision

(c) in its second form for guard 2, and for guard 5 a member-less skeleton: a stood-down file declares its
modules, the classes it can state exactly, and its `Data.define` / `Struct.new` classes, and nothing its
annotations write. Where the reader cannot state a name exactly it falls back to dropping it, with a notice,
because a half-true declaration conflicts with a signature or misstates a call, where a missing one loses only
the class that names it (review round 1):

- A class whose code writes a superclass is declared only when an `@rbs inherits` tag above it names that class,
  and then with the tag's type arguments, which `class Names < Array` needs to build. Otherwise it is left out
  with what it nests: an unwritten tag may hide type arguments (`< Array`), and the code's superclass may
  disagree with an `.rbs` one (`SuperclassMismatchError`). This reads one piece of gem-only grammar, and only to
  state the superclass the code already names.
- A generic class or module (`@rbs generic`) is left out with what it nests. Declared without type parameters it
  conflicts with an `.rbs` `class Box[T]` (`GenericParameterMismatchError`); reading the tag's parameters would be
  more gem-only grammar. An annotation naming it still fails its class, as before. This holds only when the
  source carries the tag: a stood-down class with no `@rbs generic` tag that `sig/` declares generic is declared
  without type parameters and still conflicts, failing that class and every class naming `Foo[…]` (engine side,
  [#3812](https://github.com/rigortype/rigor/issues/3812); the same conflict already met an ordinary annotated
  non-generic class). The review ruled to keep the skeleton and document it; a `known limit (#3812)` example pins it.
- A `Data.define` / `Struct.new` is declared only when every member argument is a literal symbol (for a
  `Struct`, after an optional class-name `String` and before an optional literal `keyword_init:`). The gem
  declares `Data.define(*FIELDS)` / `Data.define("a")` with a `new` that takes no argument, and
  `Struct.new(*FIELDS)` / `Struct.new("Name")` as a `Struct[]` that drops its whole file; the built-in reader
  declares neither and says so.
- Not handled: a `.rbs` file that declares the name as a constant (`Item: untyped`) conflicts with the declared
  class, and the engine drops the file's whole virtual buffer, every annotation in it lost, with no diagnostic
  (only a line on stderr). The per-file reader cannot see `sig/`; surfacing the dropped buffer is
  [#3811](https://github.com/rigortype/rigor/issues/3811). A `known limit (#3811)` example pins it.

A name declared only inside an `@rbs!` block (herb's `interface _Compiler` in `lib/herb/dev.rb`) is still
undeclared, and a class naming it still fails: reading `@rbs!` is the gem's grammar, which ADR-141 WD5 leaves to
`reader: rbs-inline`.

The shared `source-rbs-annotation-not-honoured` suffix "The file's other annotations are unaffected." became
"Unless that says otherwise, the file's other annotations are unaffected.", true of every notice now: a
stood-down file's notice says what of it was read.

## To undo

Remove `Readers::BuiltinReader::DataLike` and its call in `Converter#constant_declaration`, the `skeleton:` mode
and `BuiltinReader#skeleton`, and restore the aggregator sentence. The differential rows
`dropped_constant_refs.rb` / `stand_down_skeleton.rb` / `inexact_data_like.rb`, the `expected` pin on
`generic_stand_down.rb` and the built-in reader spec's "a name a WD3 guard drops" examples then fail and go with
it. Nothing else depends on it.
