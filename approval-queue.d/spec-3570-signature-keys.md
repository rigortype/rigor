# Mutant signatures are keyed by the fixture's row labels, and the control is R0 in whichever order the engine has it

- **PR:** [#3590](https://github.com/rigortype/rigor/pull/3590)
- **Issue:** [#3570](https://github.com/rigortype/rigor/issues/3570)
- **Class:** process
- **Precedent:** none — sets one
- **Decided:** 2026-12-02

## Background

The design record (`docs/notes/20261202-v050-design-rbs-dispatch.md` § "G-C") states each mutant's signature "as
fixture line numbers", says a slice may edit a mutant's anchor text and never its signature, and names R0 (the
`selector` Hash moved below `distributed_argument_return`'s early return) as the table's neutral control. R0 is PR
#3584 and lands first, so an anchor on its lines stops matching, and every fixture row the gate gains later (one per
`RULES` row, per the design) would shift the line numbers of every signature below it.

## Options and trade-offs

- Line numbers, as the record says: any added fixture row rewrites signatures, which is exactly the edit a slice may
  not make; the control's anchor breaks when #3584 lands.
- Labels: each fixture call carries `# row: <label>`; a signature row is `configuration:label:rule:ordinal` with its
  value before and after. Adding a row changes no existing key. The signature also carries the number of census
  rows the mutant moved and its `NameError` count, so a slip that changes no dump (a swallowed `NameError`) still has
  a signature.
- For the control: drop R0 and pick another neutral edit, or anchor R0 by expression in both orders.

## Decision

Labels, plus census and `NameError` counts, each held to what a neutral slice keeps still (review round 1): a dump
row by its type, any other diagnostic by its rule alone (present or absent, not its message), a census key by the set
of answers it logged (not how many times), and `NameError`s by distinct raise site. The control's anchor matches the `selector` Hash and the early return in
either order and swaps them, so it is R0 before #3584 and R0's inverse after it, neutral either way. Anchors search
every file under `lib/rigor/inference/`, so a pure move keeps them matching; a mutant must match in exactly one file,
the stated number of times, or the self-test fails until its anchor is updated.

Signatures were recorded on `master`'s engine in this PR, and re-recorded once when its review added rows and four
slips; the never-edit rule starts when it lands. After that, a change that is not a WD14 slice and moves a signature
(a fix that changes a fixture row's answer, say) re-records with `--record-signatures` on that change's base, in its
own PR, with the self-test's mismatch output and the reason for each moved row in the PR body; the coordinator
reviews it. A WD14 slice never re-records.

## To undo

Re-record `tool/dispatch_answer_census/signatures.yml` in another key format; M1–P1 run the self-test against this
file, so a change after M1 starts must re-record on that slice's base.
