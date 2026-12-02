# The admission census records two table-wide reads for the candidate set

- **PR:** [#3595](https://github.com/rigortype/rigor/pull/3595)
- **Issue:** [#3560](https://github.com/rigortype/rigor/issues/3560)
- **Class:** gate-row
- **Precedent:** [#3542](https://github.com/rigortype/rigor/pull/3542)
- **Decided:** 2026-12-02

## Background

`spec/rigor/declaration_facts/admission_census.yml` lists, per discovery table, the files outside the table
owners that read the whole table. The candidate set needs two such reads: every envelope bucket, to find the
modules that carry the module mark or the object-extended mark, and every file's range rows, to find a `def` of
a name written in a block. The census gate fails on a read it does not list.

## Options and trade-offs

- **New `Scope` readers** that enumerate the marked modules and the block rows. `Scope`'s surface is pinned, and
  each reader would exist for one caller; the census would then list `scope.rb`, which it exempts, so the read
  would leave the inventory rather than be recorded in it.
- **Record the two reads.** `lib/rigor/inference/definer_candidates.rb` under `discovered_parameter_envelopes`,
  justified as `existence` (it reads class marks, which are presence facts and never a contested path), and
  `lib/rigor/reflection/method_definers.rb` under `discovered_deferred_ranges`. Both tables already list a reader
  of the same kind: `check_rules/source_arity.rb` scans the buckets for the object-extended mark, and
  `definer_resolution.rb` scans every file's range rows for a `module_function` row.

The other two table reads the first draft made (`discovered_methods` and `discovered_def_nodes`, by module) now
go through `Scope#user_def_for` and `Scope#discovered_method?`, so they add no row.

Review round 1 moved the answer functions of `resolve` into `lib/rigor/inference/definer_answers.rb`, so that
`DefinerResolution` needs no length exemption. Three reads moved with them, unchanged: `discovered_extends` and
`discovered_deferred_ranges` now list that file in place of `definer_resolution.rb`, and
`discovered_method_visibilities` lists it beside `definer_resolution.rb`, justified `consults_contested` as the
read was. `spec/rigor/declaration_facts/producers.yml` follows the same move: the one entry of
`definer_resolution.rb` (`visibility_answer`, "a consumer, not a declaration producer") is now
`DefinerAnswers#visibility` under `definer_answers.rb`, with its reason unchanged.

Review round 3 added one more row: `definer_candidates.rb` under `discovered_classes`, for the test that a
constant carrying the dynamic mark is no class or module the project declares. `Scope#discovered_classes` is
the reader; the census counts the whole-table read all the same.

## Decision

Record the two reads, regenerated with `RIGOR_REGENERATE_GATES=1`. The census is an inventory that a new reader
is meant to enter with a justification; the precedent rows are the two same-shaped reads named above, and the
amendment (#3542) is what calls for the facts they read (A3, A6).

## To undo

Remove the two rows and the `justified` entry from `admission_census.yml` together with the reads:
`DefinerCandidates.recording_modules` and `Reflection.unowned_def?`.
