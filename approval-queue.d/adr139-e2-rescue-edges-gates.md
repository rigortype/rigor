# Two `Scope` rows cite a known sig-gen gap, one residue pin moves up by one, and a producers row and a certainty-gate row are added

- **PR:** [#3992](https://github.com/rigortype/rigor/pull/3992)
- **Issue:** [#3789](https://github.com/rigortype/rigor/issues/3789)
- **Class:** gate-row
- **Precedent:** [#2841](https://github.com/rigortype/rigor/pull/2841)
- **Decided:** 2026-12-13

## Background

Slice E2 of ADR-139 adds two public methods to `Scope`, `at_raise_edge` and `at_raise_edge_facts`, and makes a
rescue clause read the names its body moved as `Dynamic[top]`. `rigor sig-gen` renders a return for neither method, and
no longer renders one for `PluginFacts#extend_registry`, whose block-level `rescue` follows a rebind of `registry`. The
slice also adds `RaiseSources#header`, which names the class, singleton class and def nodes, and
`lib/rigor/scope/raise_edge.rb`, whose `same_raise_marks?`, `join_raise_marks` and `hiding_raise_marks` read
`optimistic_locals` and `optimistic_ivars`, which the S3 ratchet in `spec/rigor/inference/certainty_gate_spec.rb`
lists by caller.

## Options and trade-offs

- **The two `Scope` rows:** raise the `scope.rbs` pin from 40 to 42, or mark the rows. #2841 rejected raising the pin
  for new `Scope` readers, because a number hides the cause. The cause here is in #160 already: a chain rooted on an
  untyped receiver. A third public method was folded away first.
- **`extend_registry`:** reshape the method so that sig-gen proves its return, or raise the `plugin_facts.rbs` pin from
  10 to 11 and leave the declaration as it was. Reshaping code for a gate hides what the engine does.
- **`producers.yml`:** `RaiseSources#header` finds the expression of a definition that runs where it is written. It
  derives no declaration context, so the gate asks only for a row with a reason.
- **`certainty_gate_spec.rb`:** list the six pairs, or route the marks through a reader the ratchet already allows. The
  three methods compare a raise source's marks by identity, join them and hide a block's silent names; none decides a
  verdict from a mark, as `captured_locals.rb`'s row, which also only carries marks on.

## Decision

- Both `Scope` rows carry `# sig-gen gap: #160` and the `scope.rbs` pin stays at 40, after
  [#2841](https://github.com/rigortype/rigor/pull/2841).
- The `plugin_facts.rbs` pin is 11, with the reason at the pin, after
  [#2918](https://github.com/rigortype/rigor/pull/2918).
- `RaiseSources#header` is listed in `producers.yml`, after [#3253](https://github.com/rigortype/rigor/pull/3253),
  which added a row for a reader of superclass headers.
- `lib/rigor/scope/raise_edge.rb` is a row of the S3 ratchet with its six pairs and the reason that it carries marks
  and judges nothing, after the `captured_locals.rb` row.

## To undo

The `plugin_facts.rbs` pin returns to 10 when ADR-139's cover rule (WD2, #3789) keeps the widest raise source. The two
markers go when sig-gen can type a `reduce` over an untyped receiver, or when `RaiseSources::Collector#moved_names` and
`#fold` carry a declared return. `sig/rigor/inference/raise_sources.rbs` declares the collector's members, and leaves
those two out because sig-gen confirms no return for them; with the members declared, sig-gen still skips both `Scope`
rows. The `raise_edge.rb` ratchet row goes when a raise source's marks move into a reader the ratchet allows, or
when a verdict starts to read them there, which then needs its own gate.
