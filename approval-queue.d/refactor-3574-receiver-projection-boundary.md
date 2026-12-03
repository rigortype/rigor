# ReceiverProjection, ArrayConversion and BlockSignature's boundary: public lists, a requalified switch, and the budget row dropped

- **PR:** [#3627](https://github.com/rigortype/rigor/pull/3627)
- **Issue:** [#3574](https://github.com/rigortype/rigor/issues/3574)
- **Class:** open-choice
- **Precedent:** [#3624](https://github.com/rigortype/rigor/pull/3624)
- **Decided:** 2026-12-03

## Background

Slice M3 of ADR-116 WD14 moves the RBS tier's receiver projection into `RbsDispatch::ReceiverProjection`,
`array_conversion_free?` into `Inference::ArrayConversion` and the yield shape into `Inference::BlockSignature`, as a
pure move. The design record names the public lists and the new `DECLINED_CARRIERS`; it leaves open how a nested
module asks whether interface dispatch is on, what the conversion helpers' visibility becomes, how a declined
carrier's row is keyed and what it says where nobody has measured, what happens to the budget row once the file
drops under 1,000 lines, and which files gate C's coverage rule reads by default.

## Options and trade-offs

- `facet_descriptor` called `RbsDispatch.interface_dispatch?` bare. Calling `RbsDispatch.interface_dispatch?` names
  the tier (against I1); `InterfaceShape.dispatch?` is the one line `interface_dispatch?` delegates to. The tier
  keeps `interface_dispatch?`, which `PoolCoordinator` reads.
- `project_defines_array_conversion?` and `rbs_ancestry_array_conversion_free?` were public through
  `module_function`. Keeping them public widens the new module's list past the design's `array_conversion_free?`;
  `git grep` finds no caller outside the module, only comments, which now name the new home.
- `DECLINED_CARRIERS` keyed by carrier class or by class name. A name keeps the spec's Prism read (which yields
  names) and the constant independent of load order. The rows for `Intersection`, `App`, `Result` and `Maybe` have no
  issue and no measurement yet; they say so and point at #3487's Q6, which the I6 spec's first run is the static half
  of.
- The budget row: lowering it to 1,100 (the issue's figure) fails `lib_file_budgets_spec.rb`, which refuses a row
  for a file under 1,000 lines. The file is 994 lines, so the row goes; I10's "under 1,000" is met at M3.
- What `array_conversion.rb` requires. The design record says `multi_target_binder.rb` stops requiring the tier.
  Requiring `rbs_dispatch/method_lookup` alone from `array_conversion.rb` (which `multi_target_binder.rb` now
  requires) declared the lookup memos ahead of `InterfaceShape`'s and `Acceptance`'s slots on the `check` and
  `language_server` load paths, and gate C `--load-paths` failed (I9). Requiring the tier from `array_conversion.rb`
  keeps every order; the binders name and require only `ArrayConversion`, but the tier still loads with it.
- Gate C's default coverage targets: the brief asked for `rbs_dispatch.rb` plus a glob of `rbs_dispatch/`. An
  allow-list entry written for a line `array_conversion_free?`'s helpers held (`if scope\.nil\?`) would match nothing
  on a run that does not cover `array_conversion.rb`, and fail as stale, so the default also globs the two WD14
  `Inference::` files. The globs resolve in the head engine, so a head without a file is not "not loaded".

## Decision

`facet_descriptor` reads `InterfaceShape.dispatch?`; the conversion helpers are private; `array_conversion.rb` requires the tier;
`DECLINED_CARRIERS` is keyed by name, with four rows deferring to Q6; the `rbs_dispatch.rb` budget row is removed; gate C's default coverage is
`rbs_dispatch.rb`, `rbs_dispatch/*.rb`, `array_conversion.rb` and `block_signature.rb`. The I1 edge table (the
layering spec) also lists `ArrayConversion -> MethodLookup` and `BlockSignature` with no edge, and the requires keep
`TypingState.slots` in the same order per load path (gate C `--load-paths`).

## To undo

Call `RbsDispatch.interface_dispatch?` from `facet_descriptor` (and add the edge), make the two helpers public again, require `rbs_dispatch/method_lookup` alone from `array_conversion.rb` once
I9's order check is relaxed or the slots move,
key `DECLINED_CARRIERS` by class, restore a 1,000-line-or-more budget row if the file grows back past 1,000, and set
`DEFAULT_COVERAGE_GLOBS` back to the single file.
