# F1's `Resolved` builders take the call's `CallContext`, and the RBS tier's entries pass it on instead of unpacking it

- **PR:** [#3642](https://github.com/rigortype/rigor/pull/3642)
- **Issue:** [#3575](https://github.com/rigortype/rigor/issues/3575)
- **Class:** open-choice
- **Precedent:** [ADR-116](../docs/adr/116-hot-file-restructuring.md)
- **Decided:** 2026-12-03

## Background

Slice 3487-F1 builds `RbsDispatch::Resolved` on each path of the RBS tier and removes the `Metrics/ParameterLists`
exemptions in the code it touches. The design record (`docs/notes/20261202-v050-design-rbs-dispatch.md` § "`Resolved`")
gives the value twelve keywords and two builders, but not the builders' parameters or how the entries reach them.
`dispatch_for`, `dispatch_union`, `dispatch_one`, `dispatch_interface` and the probe unpacked the `CallContext` into
seven to nine parameters each, which is where most of the exemptions were. The issue also left open whether
`argument_distribution_matches` keeps its `selector` Hash.

## Options and trade-offs

- Builders with keywords (`for_return(definition:, class_name:, …)`), entries unchanged: every builder and entry keeps
  an exemption, so the count barely drops.
- Builders taking `(definition, descriptor, receiver, type_vars, context, args[, self_type_override])`, and the entries
  passing the `CallContext` with the receiver, argument list and `self` override beside it (the three things a union
  member, a sequence element and a nil `args` replace): no exemption is left in `rbs_dispatch.rb`; one stays on
  `Resolved#initialize`, the value's own field list, as `CallContext#initialize` keeps one. The cost is a builder
  signature that reads two sources (the context for the method name, block, environment, scope and call node; its
  arguments for the rest).
- Keep the `selector` Hash: one more allocation per distributed list and two `**` copies, and a Hash holding
  `Resolved`'s own fields. Dropping it passes `resolved` and `block_required`; the gate C control mutant, which swapped
  the Hash across `distributed_argument_return`'s early return (R0), then swaps the `ArgumentDistribution.lists` line
  across it instead.

## Decision

The second option, and the Hash goes. The precedent is ADR-116 WD12, which introduced `CallContext` to absorb exactly these unpacked keyword lists. `Resolved`'s `initialize` is positional too: its `new` is private (only the two builders construct it), and on Ruby 4.0.5 a private `new` loses the `opt_new` fast path, so a keyword call to it allocates the keyword Hash beside the value (two objects per build; a public keyword `new` allocates one, as ADR-116 WD14 says). The keyword build put F1 at +1.20% allocations against R0, the positional one at +0.58% to +0.60%. `rbs_dispatch.rb` has no `Metrics/ParameterLists` exemption left and
`resolved_spec.rb` pins the count per tier file (`resolved.rb` 1, `type_var_binding.rb` 1, the rest 0). Gate C's
control stays a neutral edit across the same early return, and reproduces its empty signature. Two incidental calls
ride with it: `dispatch_site_spec.rb`'s pin of the fields the tier reads compares them as a set (the walk's order
changed, not the set), and `block_aware_fallback_overload_spec.rb` builds a `Resolved` for
`argument_distribution_matches`, as the issue names.

## To undo

Give the builders keywords and restore the entries' parameter lists, each with its exemption; re-add the `selector`
Hash and the control mutant's `SELECTOR_HASH` anchor. Nothing outside the tier, its specs and the census mutants reads
these signatures.
