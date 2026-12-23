# An `| ...` overlay loads where the core's own file declares the method, not by `rbs` version

- **PR:** [#4194](https://github.com/rigortype/rigor/pull/4194)
- **Issue:** [#4189](https://github.com/rigortype/rigor/issues/4189)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-24

## Background

An `| ...` overlay with no base method degrades its whole class to `Dynamic[top]`. A gate on
`RBS::VERSION` cannot see `core_root:`, which replaces the `rbs` gem's core.

## Options and trade-offs

- Read the one core file that declares the method upstream (`CORE_CONTINUATION_OVERLAYS`): parses
  three files per environment build. A core that declares the method in another file does not get the
  overlay, which loses the widening but breaks no class.
- Scan every core file: finds such a core too, at the cost of parsing the whole tree again.
- Build the environment and drop the overlays whose class fails: costs a second build.

## Decision

Read the one file. `rbs` and rbs-shifter both keep the upstream layout, and the miss is the safe
direction. `range_percent.rbs` had the same failure and moves to the same gate.

## To undo

Restore the version gates in `RBS_LINE_CORE_OVERLAYS` and delete `CORE_CONTINUATION_OVERLAYS`.
