# Tier 1 leaves calls and definitions without a verdict, and reads prose words in strings and comments as inert

- **PR:** [#3659](https://github.com/rigortype/rigor/pull/3659)
- **Issue:** [#3566](https://github.com/rigortype/rigor/issues/3566)
- **Class:** open-choice
- **Precedent:** [#3616](https://github.com/rigortype/rigor/pull/3616)
- **Decided:** 2026-12-04

## Background

ADR-136 WD1 says tier 1 decides the verdict "where syntax can", and WD4 lists the reasons, but the slice (R2) stops
before verdicts that need types (R3). Several readings were left to the implementer: what verdict a row carries
before tier 2 runs, how a spelling with a different `?`/`!`/`=` suffix is read, which string and comment words are
"code-shaped", what a `super` inside a block is, and what happens when two walk arms claim the same bytes.

## Options and trade-offs

1. **Calls, definitions, `super` rows and RBS words before tier 2.** Giving them `unresolved` would make every
   call a refusal with a reason no code names; inventing a `pending` verdict adds a sixth verdict to WD1's five.
   Leaving the verdict nil states "tier 2 decides" without either.
2. **Another suffix.** For a ledger of `label`, `label?` and `label=` share the stem and spell other methods. Reading
   them as `other_name` keeps them out of `label`'s references; WD4's `site.paired-accessor` (R5b) is where a
   reader/writer pair is reconsidered. In a text file the scan cannot tell a suffix from punctuation, so every
   word there is a mention.
3. **Strings.** WD4 makes a prose word in a string inert and a code-shaped one (`.n`, `#n`, `:n`) `mention.string`;
   WD5 makes a word of a string-evaluator argument `mention.string-eval`. Syntax alone sees only a literal
   argument of `eval`, `instance_eval`, `class_eval`, `module_eval`, `ERB.new` and `InstructionSequence.compile*`.
   A string reaching an evaluator through a constant reads as prose here; WD5's `eval.computed-code` (R5b) refuses
   that shape globally.
4. **Comments.** `.n`, `#n` and `n(` are code-shaped (`mention.comment-code`, a draft code pending M15); the `#`
   that opens a comment is not. An rbs-inline declaration comment (`#:`, `# @rbs …`, `# @rbs!` and the
   more-indented comment lines under it) is a signature Rigor reads by default (ADR-93, ADR-94), so its words are
   `:rbs_comment` rows with no verdict, like a `.rbs` file's words, rather than prose.
5. **`super` inside a block inside `def n`.** Inside `define_method` it calls another name. Emitting the row
   over-reports one row tier 2 can resolve; omitting it risks a silent miss.
6. **Two arms claiming one token.** A `def` with a `rescue` and its implicit `begin` both hold the `end`. Identical
   claims are one claim; different claims on one match make it `mention.unclassified`, so a conflict refuses.

## Decision

Nil until tier 2 for (1); `other_name` for (2); (3) and (4) as listed; emit the row for (5); collapse identical
claims and refuse conflicting ones for (6). Every choice either refuses or leaves the decision to tier 2, except
the inert prose readings, which are WD4's own wording. An unparsable file makes every match `mention.unparsed`,
and every word after `__END__` is `mention.unparsed` too, since `DATA` reads it.

## To undo

The readings are the arms of `lib/rigor/references/shape_walk.rb` and the tables in
`lib/rigor/references/shape_walk/tables.rb`, pinned by `spec/rigor/references/shape_walk_spec.rb`. R3 (#3567) is
the first reader of the nil verdicts.
