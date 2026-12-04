# The --incremental slot is gated on envelope quietness when it is written, with the effects: block in its key, not checked when it is served

- **PR:** [#3680](https://github.com/rigortype/rigor/pull/3680)
- **Issue:** [#3667](https://github.com/rigortype/rigor/issues/3667)
- **Class:** open-choice
- **Precedent:** [#428](https://github.com/rigortype/rigor/issues/428)
- **Decided:** 2026-12-04

## Background

The maintainer decided on 2026-12-04 to fix #3667: serve the null-run slot under effect collection when no envelope can fire, using `RunCacheProbe#envelope_lane_live?`, and decline whenever one could. That method reads only `.rigor.yml` and the `signature_paths:` tree. It cannot see an rbs-inline `# @rbs %a{pure}`, which the incremental slot (unlike the plain ADR-87 probe, whose key misses for virtual-RBS projects) does serve. The `effects:` block is also absent from the slot key, so a `check:` flip would not move it.

## Options and trade-offs

- Check `envelope_lane_live?` only when serving. This misses rbs-inline annotations and a `check: false` to `true` flip, so a served answer could drop an `effect.envelope-exceeded`.
- Scan every analysed source on every served null run. This is sound but costs a read of every file on the path that exists to be cheap.
- Judge at write time: the session writes the slot under collection only when `effects.check` is off, or `envelope_lane_live?` is false and no configured or analysed source carries an annotation. Add the `effects:` block to the key, and drop the serve-time check, since everything the judgment read is a validated row or in the key.

## Decision

The third option. The cost lands on the write, which already follows a full or partial analysis, and a served null run pays nothing extra. Under `check: false` the slot is written whatever is declared, because the pass says nothing and the key's block makes a flip miss. The key entry is the block as JSON rather than `Effects::Identity.config_digest`, because requiring that file loads `rigor/inference`. With collection off the key is byte-identical to before. #428 set the precedent for declining on declarations alone, with over-declining treated as free.

## To undo

Restore `return nil if configuration.effects_enabled?` at the top of `IncrementalRunSlot.serve` and the `effects_enabled?` gates in `IncrementalSession#start_slot_guard` and `#run_slot_writable?`. `effects_entries` and `envelope_quiet?` then go unused.
