# 134-S3 lands the IO-boundary rows and the plugin contract sentence, and leaves `surface(plugin_id)` to the slice that gives the row a validator

- **PR:** [#3663](https://github.com/rigortype/rigor/pull/3663)
- **Issue:** [#3200](https://github.com/rigortype/rigor/issues/3200)
- **Class:** scope
- **Precedent:** [ADR-134](../docs/adr/134-read-ledger.md)
- **Decided:** 2026-12-04

## Background

ADR-134's slice table gives S3 three things: IO-boundary rows filed into the ledger, `surface(plugin_id)`, and the plugin contract sentence of WD6. The v0.5.0 plan (#3547) names the slice "IO-boundary rows in the ledger; plugin contract sentence" with I9 as its gate, and issue #3200 asks only that a return-memo hit replay the plugin reads its miss made. WD6 says that when a plugin's typing hook answers, the ledger gains `surface(plugin_id)`. Nothing reads such a row today: a moved plugin surface is an identity, and ADR-88 WD1 re-checks the whole project when it moves. I9 has no clause for a surface row.

## Options and trade-offs

- **Record `surface(plugin_id)` now**, as a name-keyed row beside the ADR-46 `missing` entries. It would ride the capture and replay this PR already extends, and it would give S10 an inverted index of the files each plugin answered for. It costs a row per answering plugin per file in every snapshot and a filing on the plugin dispatch path under recording. No spec could fail without it, because no reuse decision asks for it, so the PR would claim a row it cannot pin.
- **Leave it to the slice that validates it.** S10 (#1565) brings per-entry plugin fact rows and their validator (ADR-88 WD5). The row's key and its place in the snapshot are then chosen with the consumer in hand, and the slice that adds it can show a stale answer the row prevents. Until then a moved plugin surface stays a whole-project re-check, which is sound.

## Decision

The second. The stale answer #3200 reports is fixed by the boundary rows alone, and the slice's gate is met without the surface row. A row with no reader and no failing spec is a claim the PR could not support, and the ADR's own stop rule keeps WD6 standing whichever way the conversion goes, so nothing is lost by recording it later. ADR-134 is the closest precedent: it places the surface row's validator in S10, and this decision moves the recording to the same slice.

## To undo

Record the row where a plugin's typing hook answers, through `DependencyRecorder.read_name` or a field of its own on the read set. `DependencyRecorder::ReadSet` already carries the plugin boundary rows through capture and replay, so a surface row added there reaches every consumer a hit serves. Nothing depends on the row's absence.
