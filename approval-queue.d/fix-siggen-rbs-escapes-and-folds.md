# `rigor sig-gen` writes a return through another signed method from that method's signature

- **PR:** [#4286](https://github.com/rigortype/rigor/pull/4286)
- **Issue:** [#4247](https://github.com/rigortype/rigor/issues/4247)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

`def a = uni(true)` was written as `-> :a`, from a fold of the call's own arguments. `uni` itself was
written as `-> :a?`, and `rigor check` reads that declaration at the call, so it reported
`def.return-type-mismatch` on sig-gen's own output.

## Options and trade-offs

- Type the call by the callee's return with every parameter unknown, where the fold rejects it: the
  output passes the check, and some returns are written wider than what the method really returns, or not at all where the
  wider value leaves the caller's own result untyped.
- Keep the fold and make `rigor check` accept it: the written return stays narrow, but the check
  would have to look past a declared signature.
- Write the wider return for every such call: simpler, and it loses returns the check accepts today.

## Decision

The first. A generated signature that the check rejects is a false positive on a correct program, and
the output changes only where that happened: four survey projects showed no difference.

## To undo

Remove the `signed_returns` line in `SigGen::Generator#file_base_scope`; nothing else sets the flag.
