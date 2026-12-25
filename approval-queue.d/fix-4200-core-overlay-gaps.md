# The wider `to_binary`, `runtime_stats` and `getaddrinfo` calls are accepted, and four calls that raise `TypeError` go unreported

- **PR:** [#4326](https://github.com/rigortype/rigor/pull/4326)
- **Issue:** [#4200](https://github.com/rigortype/rigor/issues/4200)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

#4200 asks for the arguments CRuby takes and rbs omits to be accepted: the `extra_data` of `InstructionSequence#to_binary`, the key of `RubyVM::YJIT.runtime_stats` and the fifth and sixth of `Addrinfo.getaddrinfo`. Each is added as a `| ...` arm beside rbs's own, and the argument check over several arms skips a position that any one arm lacks. Four calls that raise `TypeError` reported `call.wrong-arity` before and are silent now: `iseq.to_binary(1)`, `RubyVM::YJIT.runtime_stats("x")`, and `Addrinfo.getaddrinfo("127.0.0.1", 80, 2, 1, "tcp")` and `(…, 1, 6, "x")`. The same choice for `IO::Buffer#hexdump` is recorded for [#4302](https://github.com/rigortype/rigor/pull/4302), which is not ratified yet.

## Options and trade-offs

- **Accept the call.** Correct code is silent. The four calls above are not reported.
- **Leave rbs's signatures.** The four calls stay reported, as a wrong number of arguments, and so does every correct call that passes these arguments.

## Decision

Accept the call: an error on a call Ruby runs costs more than a missed `TypeError`. [#4319](https://github.com/rigortype/rigor/issues/4319) is where the argument check over several arms would report them again.

## To undo

Delete `data/core_overlay/ruby_vm_to_binary.rbs`, `ruby_vm_runtime_stats.rbs` and `addrinfo.rbs`, their two entries in `CoreContinuationOverlays::BASES` and the `addrinfo.rbs` row of `RbsLoader::LIBRARY_SUPPLEMENT_CORE_OVERLAYS`. In `spec/rigor/environment/core_overlay_gaps_spec.rb`, drop the three overlays' rows, the `load_from_binary_extra_data` row, the `Addrinfo.getaddrinfo` row of `REPORTED` and the two examples that name `to_binary` in their titles. In `core_continuation_overlay_spec.rb`, drop the two rows, the `runtime_stats` singleton example and the `definition_of` helper it needs. Take the two names out of the overlay list in `docs/internal-spec/inference-engine.md`.
