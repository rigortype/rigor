# The memo audit runs split across one process per vCPU, auditing a few cross-file hits fewer

- **PR:** [#3915](https://github.com/rigortype/rigor/pull/3915)
- **Issue:** none
- **Class:** process
- **Precedent:** [#3886](https://github.com/rigortype/rigor/pull/3886)
- **Decided:** 2026-12-10

## Background

The callee-floor memo audit (ADR-127 WD3) recomputes every memo hit while it checks `lib/`. It took
15-22 minutes on CI, as one `--workers 0` process on a four-vCPU runner, and in one of the last five
full runs it was the longest job. The maintainer approved splitting it after being told the split
audits no fewer hits. A later per-label count showed a few fewer hits on seven labels, so the
narrowing is recorded here.

## Options and trade-offs

- Keep one process. It audits every cross-file hit, and the job stays a CI floor at 15-22 minutes.
- Split `lib/` across one sequential process per vCPU (`tool/memo_audit_split.rb`). The job took
  264 s locally, against 609 s, and 783 s on CI, against 15-22 minutes.
  - Each part still checks its files against the whole project.
  - All 52 audited labels are still hit, and the total of audited hits rises, because each part
    rebuilds the run-level memos.
  - Hits that crossed into another part's files are lost: at most 0.2% of a label's hits, except
    `definers index seed alt` (129 to 121, 6%) and `method definers index alt` (3 to 2, 33%). Each
    lost hit is a miss in the other part. The key audit (ADR-129 WD1) checks a miss's Frame reads
    against its key, but it does not recompute and compare a stored value, so it is a narrower
    check, not a substitute. `definers index seed alt` is a pure function keyed on the seed's
    identity, so little is lost there.
- Run the audit only in the merge queue, or audit a sample of hits. These were left for later, since
  the split alone should take the audit off the CI run's critical path.

## Decision

Split. The narrowing is real but small: every label is still audited, and only two small labels
lose a visible share of their hits. The precedent is #3886, which split the plugin-integration specs
across parallel shards while keeping every spec.

## To undo

Put the step back to
`RIGOR_MEMO_AUDIT=1 bundle exec exe/rigor check --config .rigor.gates.yml --no-cache --workers 0 lib`,
restore the 40-minute timeout, and delete `tool/memo_audit_split.rb` and its spec. Nothing else
depends on the tool.
