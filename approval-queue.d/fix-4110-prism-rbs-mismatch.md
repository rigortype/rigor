# On a prism or rbs major mismatch, Rigor silences checks on that gem's namespace instead of loading the project's RBS

- **PR:** [#4114](https://github.com/rigortype/rigor/pull/4114)
- **Issue:** [#4110](https://github.com/rigortype/rigor/issues/4110)
- **Class:** open-choice
- **Precedent:** [#2264](https://github.com/rigortype/rigor/pull/2264)
- **Decided:** 2026-12-22

## Background

Rigor loads the `prism` and `rbs` signatures from the copies of those gems it runs on, and skips the project's bundle copy so the two never double-declare. When the project's `Gemfile.lock` locks either gem on another major, correct calls into the project's release line were reported as `call.undefined-method` (`ParseResult#continuable?` on prism 2.x). #4110 allowed two fixes: degrade the receivers to open, or load the project's own RBS, but only if that is sound. Choosing between them was left open.

## Options and trade-offs

- **Drop the libraries** (the PR's first round). This was cheap, but the review found that it took the rbs gem's `Gem` / `Bundler` / `Kernel#gem` shims with it. It also broke signatures that name prism types, both project and bundled ones. Rejected.
- **Load the project's locked RBS in place of Rigor's copy.** This keeps full precision. It needs the bundle installed locally, and it has to avoid collisions with `data/vendored_gem_sigs/prism` and with rbs's `sig/`, which names prism types. It also needs a fallback when the bundle copy is absent. Not done here.
- **Leave the mismatched namespace unchecked** (taken). Every library stays loaded. A receiver in `Prism::*` / `RBS::*` is an unbounded surface. An undefined name on a project class whose RBS ancestors reach into that namespace is not reported, and no signature declared in that namespace decides arity or argument types. The cost is lost true positives: typos on those receivers, and on project subclasses of prism classes, go unreported. Return types still follow the analyzer's line.

## Decision

Leave the namespace unchecked. It is the ADR-5 direction, it changes nothing for a project on the same major, and it follows #2264's precedent: a class whose loaded RBS does not describe the code the project runs is treated as an open surface, rather than as a source of findings. The precision loss is tracked in #4116.

## To undo

Remove `analyzer_gem_line_mismatch?` from `ReceiverPredicates.unbounded_receiver_surface?`, the `defined_in` check in `trustworthy_signature`, and the `analyzer_gem_line_ancestor?` probe in `UndefinedMethod#last_resort_surface_answers?`. `spec/rigor/environment/analyzer_gem_lines_spec.rb`'s mismatch examples would then fail, as #4110's false positives return. Lifting #4116 would replace this with the project's own RBS.
