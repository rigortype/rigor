# The object-effects table keys rows by CRuby's owner, holds each legacy list as an exact or a curated projection, and records the lists' disagreements for 135-S2

- **PR:** [#3717](https://github.com/rigortype/rigor/pull/3717)
- **Issue:** [#3559](https://github.com/rigortype/rigor/issues/3559)
- **Class:** open-choice
- **Precedent:** [ADR-135](../docs/adr/135-mutable-value-floor.md)
- **Decided:** 2026-12-05

## Background

ADR-135 WD3 decides that one object-effects table holds what a core method does to its receiver, its result, its
arguments and its block, and that every legacy mutator, reader and self-returner list becomes a projection of it.
Slice 135-S1 (#3559) is neutral, so every projection must answer exactly what its constant held. The ADR leaves
open how a row is keyed, what a projection is when a legacy list and the truth about a method disagree, how much
of each class the table rows, and a few facet values the legacy lists need and WD3's table does not name.

## Options and trade-offs

- **Keying.** By the receiver class (`Array#tap` its own row), or by the module that defines the method in CRuby
  with a declared ancestry to look rows up through (`Array#tap` is `Kernel`'s row). The first repeats every
  inherited row per class; the second rows each method once and joins a module's row over its includers, which
  over-approximates a may-set where the includers differ.
- **Disagreements.** A projection whose query reproduces a legacy list only by hand (`names:` for every list); or
  a query over facets wherever one reproduces the list, with each place the list and the rows disagree written
  down. The first is a relabelled literal; the second shows the disagreements S2 has to settle.
- **Coverage.** A row for every public method of the four classes, its facets inferred from an oracle; or a row
  for every selector a legacy list names, plus every method that refuses a frozen receiver, with the rest printed
  by the oracle spec. An oracle refutes and never proves, so the first would put unproven "reads" claims on
  hundreds of rows nothing reads yet.
- **Facet values.** WD3 names `kept`; the census's `OBJECT_KEEPERS` counts an argument an Enumerator result holds
  (`to_enum`), and `UnmodelledUse::KEEPERS` one the receiver holds. The legacy lists also distinguish what a
  remover removes, which parts a write touches, whether a write can empty its receiver, whether a block's value is
  read, and the argument counts under which a read is one part.

## Decision

- Rows are keyed by CRuby's owner, looked up through `ancestry:`; a module's row is sampled only on classes that
  do not override it.
- A projection is **exact** where a query reproduces the list (mutator sets, removers, adders, keepers, receiver
  and argument results, Kernel's self-yielders), with `except:` and `plus:` rows for the disagreements, each with a
  reason: `NIL_REMOVERS` lacks `delete_at`, `VALUE_REWRITING_MUTATORS` lacks `flatten!`, `RefinementMutation`'s
  `EMPTY_PRESERVING` lacks `fill`, `KEEPERS` lacks `default_proc=`, `SelfSubstitute::TYPE_PRESERVING` lacks
  `delete?`, and `RECEIVER_RESULTS` adds `extend` and `scrub!`. A projection is **curated** (`names:`) where the
  list is a whitelist whose miss costs only precision; each name must hold the list's query, and `violations:`
  records where it does not: `ConstructionEscape::READERS`' blockless Enumerator forms, and
  `ENUMERABLE_NON_ESCAPING`'s `tally` and `chunk` family (#1311). 135-S2 settles each.
- Rows cover the selectors the projections name and every method that refuses a frozen receiver: 360 instance
  and 9 singleton rows, beyond the four classes only for the block and opaque-sink lists (Integer, Range, IO,
  Module, Proc, Thread, Fiber). The oracle spec prints the rest of each class's public methods.
- Facet values beyond WD3's table: `kept_by_result`, `removes:` qualifiers, `parts:`, `empties:`,
  `block_value: discarded`, `yields: arguments`, `part_arity`, and `self_block` beside `self`. Each is in the data
  file's header, and each but `removes`, `parts`, `yields` and `part_arity` is refuted by an oracle.
- `TYPED_COUNTERPARTS` (a map from a rewriter to the call that types it) is no projection: it types results, it
  states no effect.
- **The coverage ratchet's shaped tier: owner-ratified on 2026-12-05.** Moving the literal lists into the table takes
  about 230 shaped expressions out of `lib/`: the Tuple and HashShape types of Rigor's own literal lists, which I3
  removes by design. Inference over user code is unchanged, so user-facing precision does not move. On the head
  before its rebase this put `shaped_share` 55 expressions past its slack, and the owner ruled, through the
  coordinator, to lower the pin to the head's measured value and accept the loss. On the head rebased onto
  `6af66a9a1` the figure reads 5.40% (24179 / 447757) against the pin's 5.39% ± 0.02, inside the band, so no pin
  moves. The ruling stands for this loss if a later rebase pushes the figure out of the band again. Precision
  (60.28%) and `dynamic_call_share` (48.98%) pass without a move: the reader reads each projection's spec into a
  typed `Query` once, and `sig/rigor/effects/object_effects.rbs` types the parameters sig-gen needs to render each
  return.

## To undo

The constants are defined through `Rigor::Effects::ObjectEffects`'s shape readers; reverting the PR restores the
literals, and `spec/fixtures/object_effects/legacy_constants.yml` holds their values. A different keying or facet
spelling is a data-file change the projection pins and the oracle spec hold to the same values.
