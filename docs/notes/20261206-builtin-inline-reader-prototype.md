# Built-in inline-RBS reader: prototype measurements

Date: 2026-12-06. rbs 4.2.0, rbs-inline 0.14.0. Grounding for [ADR-141](../adr/141-builtin-inline-rbs-reader-default.md).

Status: **measurement note.** The prototype (a converter from `RBS::InlineParser` declarations to `RBS::AST::*`, rendered by `RBS::Writer`, run through the unmodified engine) was written in a scratch directory and is not committed. Numbers below are from private copies of the survey projects under `rigor-survey/`, `--no-cache`, gem reader against prototype. They are a one-time record, not a gate. The gate is ADR-141 WD6.

## Verified on rbs 4.2.0

- `RBS::InlineParser.parse(buffer, prism)` returns declarations that `RBS::Source::Ruby` can carry into `Environment#add_source`; the declarations have no `to_rbs`, and `DefMember#annotations` is a constant `[]`.
- An annotated `def` inside `class << self` is declared `kind: :instance` with no diagnostic. The upstream visitor has no singleton-class visitor.
- A `def` with a post-required parameter keeps it (`(Integer x, ?untyped y, untyped z)`); a bare `def` renders `(?)`. [#3796](https://github.com/rigortype/rigor/issues/3796) does not reproduce.
- `def m((a, b), c)` renders `(Integer c)` and `def m(...)` renders `()`: a wrong arity, only accepted `RequiredParameterNode`s.
- `#:nodoc:` is rejected and leaves the method untyped; a trailing `#: T` on an endless `def` is silently unread.
- An un-annotated `X = Data.define(...)` becomes `X: untyped`.
- `private` sections and `private def` are dropped silently; a bare `module_function` leaks into every later class in the file (gem side).
- Nested and compact class output is text-identical on both readers, so type-name resolution in the declaring namespace does not depend on the reader ([#3795](https://github.com/rigortype/rigor/issues/3795) is the payload resolver's).

## Survey runs

| Project | Non-notice diagnostics (gem → built-in) | Notices | Failed class builds |
| --- | --- | --- | --- |
| herb, with `sig/` | 10 → 10, identical | 9 → 15 | not compared |
| herb, `sig/` removed | 13 → 13 | 9 → not recounted | 31 → 44 (before the stand-down guard) |
| sponsor-app | 728 → 724 (0 new, 4 lost) | 6 → 31 before the constant rule | 16 → 18 with it (16 → 83 without) |
| conference-app | 786 → 786, identical | 0 → 52 | not compared |

The prototype implemented no `@rbs!`, no Data/Struct synthesis and no file-level stand-down, and measured only rbs 4.2.0. It has no `@extrbs` path.

## One claim ADR-32 WD11 made that did not reproduce

WD11 says the `class << self` misattribution produces `call.undefined-method` false positives. Same-file and cross-file, the source-discovered `def` rescues the call, so it did not reproduce. What reproduces is a false negative (a call to the real singleton method is not flagged on the instance) and the loss of the declared type. The guard is justified on the wrong fact and the lost type, not on a false positive.
