# How the built-in inline-RBS reader reads `@rbs use`, and what it does with a tag it cannot read

- **PR:** [#3826](https://github.com/rigortype/rigor/pull/3826)
- **Issue:** [#2542](https://github.com/rigortype/rigor/issues/2542)
- **Class:** open-choice
- **Precedent:** [ADR-141](../docs/adr/141-builtin-inline-rbs-reader-default.md)
- **Decided:** 2026-12-08

## Background

The default-reader flip ([#3813](https://github.com/rigortype/rigor/pull/3813)) stood a file using `# @rbs use` down
whole, because `RBS::InlineParser` reports the tag as a syntax error and a short name it imported would otherwise
resolve to another class. The maintainer approved reading the tag instead: it only changes how names resolve. The
approval left open which spellings to read, what to do with a tag the reader cannot read, and the edges ADR-141 WD3
("never declare a wrong fact") reaches: the stand-down skeleton, a wildcard over nothing, and `rigor sig-gen`.

## Options and trade-offs

- **Grammar.** Port the `rbs-inline` gem's tokenizer, which accepts input RBS then cannot parse (`# @rbs use` with
  no clause writes `use `; `Foo bar` writes `use Foobar`). Or read a strict subset: `Name`, `Name as Alias` of one
  kind, `Namespace::*`, an optional leading `::`, comma-separated, ignoring what follows the last clause from a space
  before a character no clause holds (` -- note`, ` # remark`, where the gem's parser stops too), with RBS's own
  parser confirming the result. The subset reads every tag written in RBS's own `use` syntax. Some it refuses the gem
  reads as a valid `use` (clauses with no comma between them (`Ledger::Entry Ledger::Line`, or a continuation line without one), a trailing `,`, `.` or `?`, `, -- note`, a space inside a name); others the gem turns into a `use` line RBS rejects.
- **Where a tag is.** Every comment matching `@rbs use` is simple, but a line the gem reads as the continuation of an
  annotation above it is no import there. The other choice is the gem's paragraph rule: runs of comments at one
  column, split where an annotation opens, with continuation lines indented past the tag's `@`.
- **A tag the reader cannot read.**
  - Drop only the tag: a name it would have imported then binds elsewhere, a wrong fact.
  - Stand the file down with the skeleton: the skeleton itself writes short names (an `@rbs inherits` type argument,
    a generic bound, a `Data.define` member's `#:` type), which the unread import may have rebound.
  - Declare nothing for the file: no fact at all. A class another file names then fails that class's build, as when
    the gem writes a `use` line RBS cannot parse and the loader drops the file.
- **A file whose only annotation is `@rbs use`.** Treat it as unannotated, or opt it in as the gem's presence test
  does, so both readers declare the same classes.
- **`use Nope::*`.** RBS's `UseMap#build_map` fetches the namespace's children and raises `KeyError` when there are
  none, which took the whole environment down on either reader. Options: drop the clause in the loader (it imports no
  name), drop the file's contribution, or leave it to RBS.
- **`use Nope::Entry`.** It fails the build of the class whose annotation writes `Entry`, exactly as a misspelled
  type does. Dropping the clause would bind `Entry` to `::Entry`, a wrong fact. Stubbing the missing type would change
  how every misspelled inline type is reported.
- **sig-gen.** It copies inline declarations into `sig/`, where the file's imports do not reach. Options: write
  imported names absolute (`::Ledger::Entry`), write the short name (wrong in `sig/`), or skip such members.

## Decision

- The strict subset, located by the gem's paragraph rule. A tag line the gem reads as a continuation is no tag here
  either, and still stands the file down. This matches the gem, which imports nothing from it.
- A tag the reader cannot read declares nothing for its file, with a notice that is not counted in the run's
  gem-only line. Neither alternative can rule out a wrong fact, and the gem's own outcome is usually the same loss.
- A tag opts a file in, as the gem counts it.
- A stood-down file's skeleton is headed by the file's imports.
- The loader drops a wildcard clause over a namespace nothing declares from inline sources only, before resolving
  (`Environment::InlineUseImports`). A project `.rbs` with the same clause still fails the environment, as before ([#3828](https://github.com/rigortype/rigor/issues/3828)).
- A missing single-clause target keeps RBS's behaviour, and the PR lists it as a known limit.
- sig-gen writes each imported name absolute, in types, bounds and `rigor:v1:` payloads; a wildcard resolves against
  the built environment. Where that environment may lack a wildcard's target (a run over part of the project), or a
  payload quotes a literal, the member is skipped as `sig.skipped.inline-import-unresolved`, never written short.
- The differential gate counts a `use` clause as a fact of a file that declares something, so the `@rbs use` row is
  `equal`, and a stood-down row pins the skeleton's import.

## To undo

The reading is `Readers::BuiltinReader::UseDirectives` and its call sites in `BuiltinReader#call`, `#synthesize` and
`#skeleton`. Restoring `use` to the stand-down means deleting those and the `uses.lines` filter in
`#stand_down_notice`. The wildcard drop is `Environment::InlineUseImports`, and the sig-gen rewrite is
`SigGen::InlineImports`, with its skip in `Generator#inline_skip_reason` and the
`sig.skipped.inline-import-unresolved` entry in `Classification` and `SkipReasonCatalog`. Each has examples in `rbs_inline_builtin_reader_spec.rb` and
`generator_inline_declared_spec.rb`.
