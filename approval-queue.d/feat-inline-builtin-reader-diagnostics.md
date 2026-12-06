# Only annotation diagnostics from `RBS::InlineParser` gate a file in or become notices on the built-in reader

- **PR:** [#3804](https://github.com/rigortype/rigor/pull/3804)
- **Issue:** [#2542](https://github.com/rigortype/rigor/issues/2542)
- **Class:** open-choice
- **Precedent:** [ADR-93](../docs/adr/93-default-rbs-inline-ingestion.md)
- **Decided:** 2026-12-07

## Background

ADR-141 WD4 says the built-in reader's presence gate contributes a file when "any non-RDoc diagnostic
exists". `RBS::InlineParser` also emits diagnostics about code shape that involve no annotation: a
top-level `def`, `include A, B`, a superclass or class name that is not a constant, `attr_reader "x"`.
Read literally, every script with a top-level `def` would be gated in and get a notice.

## Options and trade-offs

1. Every non-RDoc diagnostic gates and becomes a notice. This matches the WD4 text literally. It also
   synthesizes skeletons and adds notices for files with no annotation at all, which is the
   false-positive cost ADR-93 WD1 exists to avoid.
2. Only the annotation diagnostics (`AnnotationSyntaxError`, `UnusedInlineAnnotation`,
   `ClassModuleAliasDeclarationMissingTypeName`) gate and become notices. The structural ones stay silent,
   as the same shapes are on the gem path.

## Decision

Option 2. The gem path drops the same structural shapes without a word. Under option 1 an unannotated
file would read differently depending on the reader. A spec pins it: a file with a top-level `def`,
`include A, B` and a `Struct.new` superclass contributes nothing.

## To undo

Remove the `STRUCTURAL_DIAGNOSTICS` filter in `readers/builtin_reader.rb` and the spec example that pins it.
