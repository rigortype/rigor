# A file's parse context is a digest of what Prism reports, and enters the declaration signature as well as every def fingerprint

- **PR:** [#3600](https://github.com/rigortype/rigor/pull/3600)
- **Issue:** [#3537](https://github.com/rigortype/rigor/issues/3537)
- **Class:** open-choice
- **Precedent:** [#3585](https://github.com/rigortype/rigor/pull/3585)
- **Decided:** 2026-12-02

## Background

#3537: changing only `# encoding:` kept every def fingerprint of the file, so a warm `--incremental` run served the
readers of a literal whose encoding had moved. [ADR-134](../docs/adr/134-read-ledger.md) WD3 says a def slot compares
"its parse context (the defining file's parse-affecting magic comments)", and slice F3 that "the def fingerprint gains
the file's parse context". The brief settled that the context is derived from what Prism reports and named the
comments it has to cover. It left three things open: what exactly is digested, which keys count, and whether a
comparable other than the def fingerprint carries it.

Probing Prism showed that neither of the two obvious readings is a function of what the file means:

- `ParseResult#magic_comments` does not list the Vim spelling (`# vim: set fileencoding=binary :`), which Prism
  honours.
- `ParseResult#encoding` stays UTF-8 for a source that starts with a byte-order mark, while the literals take the
  comment's encoding.
- A `[key, value]` pair does not say whether the comment is honoured. `frozen_string_literal` counts only ahead of
  the first token and `shareable_constant_value` only alone on its line, for the constant writes below it; an edit
  can change either and keep the pair, its line and its byte offset.

And the def fingerprint alone does not re-check a reader when the def's return type is unchanged: the ADR-89 WD2 gate
re-evaluates the def and drops the pair. That is right for a body edit and is what a `frozen_string_literal` or
`shareable_constant_value` edit looks like today, since Rigor types neither.

## Options and trade-offs

- **The `[key, value]` pairs of the listed magic comments, plus the encoding.** Smallest context. Misses the three
  cases above, each a stale answer once the comment's effect is typed.
- **The pairs with a position (line, column, "leading" flag).** Closes some of them and needs a rule per key for
  when a comment is honoured, restated from Prism's source and wrong the day Prism changes one.
- **The source prefix up to the last listed magic comment, the encoding, and the first two lines behind a
  byte-order mark (taken).** Everything that decides whether a comment is honoured precedes it, so the prefix holds
  it with no per-key rule. The cost is precision: a listed comment below the leading lines (a mid-file
  `shareable_constant_value`) makes every edit above it move the context, and so does an edit to a header comment
  above the magic comments. Each re-checks the file's dependents and is never a wrong answer.
- **Every comment Prism lists as magic, not an allow-list.** Covers a key Prism starts to honour without a code
  change, and makes `# typed: true`, `# steep:ignore` or `# returns: Integer` part of the prefix, which in a
  documented file is most of the file. The allow-list is `encoding`, `coding`, `frozen_string_literal`,
  `shareable_constant_value` and `rbs_inline`; `warn_indent` is left out because its only effect is a parse warning
  in the file itself.
- **Whether the declaration signature carries it.** Without it the `frozen_string_literal`,
  `shareable_constant_value` and `rbs_inline` rows keep the reader (the WD2 gate drops the pair), and a literal no
  def slice holds is covered only where another diff happens to see it. With it, a file whose context moved is
  declaration-unstable and all its dependents are re-checked, which is the cost: adding
  `# frozen_string_literal: true` to a file re-checks its dependents once.

## Decision

`ScopeIndexer::ParseContext.of` digests the parse's encoding, the first two lines of a source behind a byte-order
mark, and the source up to the end of the last listed magic comment. Review of #3600 changed two details: behind
the mark it is the bytes of the two lines and not the comments' text, which did not say whether a comment was
honoured; and an `encoding` or `coding` comment counts toward the prefix on lines 1 and 2 only, since one further
down is never honoured. Every def fingerprint is taken under
it and the declaration signature ends with it. Snapshot SCHEMA 55.

The precedent is #3585 (slice F1 of the same ADR), which made the neighbouring comparable exact at the price of
re-checking readers `==` would have skipped. It fits in direction (a comparable may be finer than the answer needs,
never coarser) and not in detail: that one chose an encoder, this one chooses what a file-level comparable reads.

Measured over Rigor's `lib` (779 files, 13,040 defs): 7,479 objects for the 779 contexts and one more String per def
fingerprint.

## To undo

`ParseContext.of` is the one place that decides what the context reads; narrowing it (dropping a key, or the prefix
for pairs) is a change there and a SCHEMA bump. Dropping the declaration-signature half is one line in
`DeclarationSignature.declaration_signature`; the three "re-checks the reader of a def after …" examples in
`spec/rigor/analysis/parse_context_incremental_spec.rb` pin it and would go with it. ADR-134 slice S5b retires this
patch when the def-slot family moves to fact rows.
