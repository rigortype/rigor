# A moved `pre_eval:` constant re-checks its readers through a second narrowed run, not a full re-analysis

- **PR:** [#3592](https://github.com/rigortype/rigor/pull/3592)
- **Issue:** [#3535](https://github.com/rigortype/rigor/issues/3535)
- **Class:** open-choice
- **Precedent:** [#2286](https://github.com/rigortype/rigor/pull/2286)
- **Decided:** 2026-12-02

## Background

#3535: a `pre_eval:` constant typed through a project method (`LIMIT = Builder.limit`) kept its old type under
`--incremental` after the method's file was edited. [ADR-134](../docs/adr/134-read-ledger.md) slice F2 rules that the
publication is stored in the snapshot and diffed entrywise, and that "a moved entry re-checks its readers, or the
whole project where no reader edge exists". The brief left the lane to find out whether a reader edge exists and to
pick the mechanism.

A reader edge does exist: since #644 every constant reference records `constant:<last segment>`, resolved or not,
under the file being analysed. What the ADR does not settle is when the diff can be made. The publication is typed
inside a run, in its pre-pass, against the discovery index and the RBS environment that run builds, so the session
does not know which constants moved when it decides the closure.

## Options and trade-offs

- Re-analyse the project when any entry moved. This is what #2286 does for the ADR-16 synthetic-method index, which
  is also built by the run's pre-pass and compared afterwards. It needs no reader edge and cannot under-check. It
  costs a narrowed run and then a full one whenever a `pre_eval:` constant's type changes, and `--incremental`
  reports the run as cold.
- Type the publication before the closure is decided, as the session does for the parameter-inference table. One
  run, exact closure. It needs the discovery fold and the environment built ahead of the run and handed to it, on
  every warm run, moved constant or not; that is a larger change to the runner's prologue than this fix, and ADR-134
  S6c reworks the constant table's carried part anyway.
- Compare after the narrowed run and, when a served file holds the edge of a moved name, add those files to the
  closure and make the narrowed run again (taken). Nothing extra on a run where no constant moved. A run where one
  moved pays a second narrowed run over the first closure plus the readers. It depends on the `constant:` edge
  being recorded for every reader, including one that reads the constant only through another file's method.

## Decision

The third option, in `Analysis::PreEvalPublication#settle`. The run repeats until it serves no reader of a moved
name; each round takes at least one file out of the served set. Every doubt falls to re-checking: a name moved when
its keys differ, when either side lacks it, or when either key is nil, and an unknown publication on either side
re-analyses the project.

#2286 fits for the placement (a pre-pass product compared after the run) and differs in the answer: it had no reader
edge to use, so it re-baselines. The repeat itself follows the run-scoped plugin rows of #2020, where a narrowed run
is made again with the other holders of a stale key added.

The dependence on the edge is pinned by the spec: two files that reach `LIMIT` only through `User#go`, the second
answered from the return memo, are both re-analysed, and the result equals a cache-less run.

## To undo

Replace the body of `PreEvalPublication#settle` with a single run that answers nil when `stale_readers` is not
empty; the session then re-baselines, which is the first option. The stored publication, `SCHEMA` 54 and the spec's
warm-equals-cold assertions stay as they are; the examples that assert which files were re-analysed, or that the run
was warm, would change.
