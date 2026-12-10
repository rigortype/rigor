# bin/land-pr enforces the four-report cap only on review reports that were posted

- **PR:** [#3917](https://github.com/rigortype/rigor/pull/3917)
- **Issue:** [#3912](https://github.com/rigortype/rigor/issues/3912)
- **Class:** process
- **Precedent:** [#3273](https://github.com/rigortype/rigor/pull/3273)
- **Decided:** 2026-12-10

## Background

Decision 2 of the v0.5.0 post-mortem asked whether the four-report cap should be enforced by
something that counts the reports, because one of three PRs past four reports (#3660) landed with no
escalated review. The maintainer adopted it. The ruling recorded on #3912 also said `bin/land-pr`
refuses a PR with no `Review report k` comment, which went further than the decision asked.

The review of #3917 found that refusal would stop every landing by the Pi harness, takt and the
dependency-update flow, since none of them posts report comments, and that its escape variable was a
gate skip a refused agent could reach for.

## Options and trade-offs

- **Refuse a PR with no report comment.** The cap is then checked on every PR. It costs a change to
  every unattended harness's contract so that it posts reports, before this can merge, and it blocks
  their landings until then.
- **Refuse only a PR past four posted reports with no escalated one.** The harnesses land as before.
  A coordinator that posts no comments is not checked, so #3660's case still passes when nothing was
  posted; `contribution-flow.md` step 5 already requires the comments, and they were posted on most
  sampled v0.5.0 PRs (21 of 22 counted correctly in review).

## Decision

The second. It enforces the cap wherever the record exists without stopping landings that have no
review loop of their own. The precedent fits loosely: #3273's correction also narrowed a recorded
ruling to what the decision asked, but toward more maintainer control, while this one checks less
than the ruling as written. That is why it waits here for ratification.

## To undo

Restore the refusal of a PR with no report comment in `bin/land-pr` (its decision-2 block) and its
spec, and add report posting to the Pi harness, takt and `rigor-dependency-update` contracts first.
