# Which `@extrbs` lines Rigor reads, and which it reports

- **PR:** [#3792](https://github.com/rigortype/rigor/pull/3792)
- **Issue:** [#1073](https://github.com/rigortype/rigor/issues/1073)
- **Class:** open-choice
- **Precedent:** [ADR-32](../docs/adr/32-rbs-inline-comment-ingestion.md)
- **Decided:** 2026-12-06

## Background

ADR-112 WD2 makes placement normative (`# @extrbs` with one space, first in the block) and asks that a
`#  @extrbs` line absorbed into an `@rbs` paragraph be reported. The issue's acceptance also asks that
probe row Y, `#: () -> String` followed by `# @extrbs return: …`, be honoured, though rbs-inline folds
that line into the `#:` annotation as a continuation. Several smaller cases were left open: a method
type the slot mapping cannot read, a name that is not a parameter, an `@extrbs` line above an
`attr_*` or above nothing, a payload neither grammar reads, and files skipped under
`require_magic_comment: true`.

## Options and trade-offs

- Read only lines that are first in the block: honours the placement rule literally, but fails row Y.
- Read every line spelled `# @extrbs` with one space, wherever it stands in the block, and report
  every other spelling: honours row Y and WD2's report, and keeps the one-space spelling as the
  normative one.
- For a payload neither the refinement grammar nor RBS reads: report it at synthesis, which would
  report a name only a plugin resolver knows, or attach it as the annotation and let the engine
  resolve it or report `dynamic.rbs-extended.unresolved`, the family a misspelled `%a{rigor:v1:…}`
  already reaches.

## Decision

Read every one-space `# @extrbs` line in a `def`'s comment block; report (`source-rbs-annotation-not-honoured`,
`:info`) every other spelling, a line not above a `def`, a slot the method lacks, a second line for one
slot, a form other than the four, a parameter `@extrbs` does not type (post-required, rest, block), a
line in an `@rbs skip` block or above a top-level `def`, a line the gem's parser raises on, and a method
type with a splat, a block, a proc type, `(?)`, `(...)`, a type-parameter list or an overload. A payload
neither grammar reads, or a plain-RBS payload with a lowercase alias or `_Interface` that does not resolve
at synthesis, becomes the annotation only, never an RBS type; class names are left to RBS, as in `@rbs`.
Such an annotation-only payload that names a class by a relative name is reported and not applied, because
the annotation would resolve it from the top level (#3795). A file opts in to synthesis through `@extrbs`
only through a line above a `def` that reads as one of the four forms and, for `name: T`, names one of its
parameters, so prose starting with `# @extrbs` does not. Files skipped under
`require_magic_comment: true` stay skipped whole (a known limit).

## To undo

`plugins/rigor-rbs-inline/lib/rigor/plugin/rbs_inline/extrbs_comments/member_rewrite.rb` (`apply`,
`read_item`) and `extrbs_comments/method_type_text.rb`. The notice texts are pinned in
`spec/integration/plugins/rbs_inline_extrbs_plugin_spec.rb`.
