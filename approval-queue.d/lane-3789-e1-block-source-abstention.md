# A block's raise source abstains on an ivar fact when the block's self may be another object, and on an indexed or chain fact unless the block writes that chain

- **PR:** [#3806](https://github.com/rigortype/rigor/pull/3806)
- **Issue:** [#3789](https://github.com/rigortype/rigor/issues/3789)
- **Class:** open-choice
- **Precedent:** [#2691](https://github.com/rigortype/rigor/issues/2691)
- **Decided:** 2026-12-07

## Background

ADR-139 slice E1 made the scopes inside a call's block raise sources for the #2691 fact filter at a rescue clause's
entry, so a write inside `each do … raise … end` drops the `o.r` narrowing (#2923). Review round 1 of #3806 found two
false positives on correct programs. A block that only reads or re-tests `o.r` loses the chain fact inside its own
body, because any call on the root invalidates it (#3807), so the rescue clause reported
`call.possible-nil-receiver`. A write to `@o` inside `Holder.new.instance_exec { … }` belongs to another object, but
its block kept the caller's `self_type` and dropped the caller's `@o.r` narrowing.

## Options and trade-offs

- Compare facts by structural equality instead of identity. This changes nothing here: the read-only block's sources
  lack the fact; they do not hold an equal copy.
- Stop a read of the narrowed method from invalidating its own chain (#3807's rule). That changes the straight line
  and every chain fact, which is outside E1.
- Abstain in a block source unless the block syntactically writes the chain, and abstain on ivar facts when the engine
  entered the block with an opaque `self`. Abstaining only restores the pre-E1 answer for that source, so it can never
  add a diagnostic over the base. What it gives up is the drop for a block that invalidates the chain through a call
  that is not a write (`o.reset!`), and for an `@o` write in a block handed to a method Rigor cannot prove keeps `self`
  (`q.each { @o.r = nil; raise }`). Both keep master's stale answer.

## Decision

The coordinator ruled the third option: false positives outrank the precision a read-invalidated drop would buy.
The write set is read from the block's AST once per installed collector (attribute and index writes on the root,
compound and multi-write targets, reassignment of the root, shape mutators on it). An or-write (`o.r ||= v`, `h[k] ||= v`) counts only when the fact's type admits `nil` or `false`, since it cannot fire otherwise (review round 2). The opaque test reuses the mark
`Scope#entering_opaque_block` sets.

## To undo

Remove the `writes` check and the `opaque_block_self?` term in `RaiseSources::Collector#abstains?`, together with
the W1–W4 and G9b rows in `spec/rigor/inference/raise_sources_spec.rb`. #3807 may make the write gate unnecessary if
a read stops invalidating its own chain.
