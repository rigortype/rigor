Watch CI on the draft PR for this task.

- After `gh pr ready`, poll `bin/ci-required <head-sha>` at most once per minute. On a Draft, read the
  light run's own jobs with one `gh pr checks <n>` per minute. Never read the `statusCheckRollup`: it
  counts a Draft's SKIPPED `CI required` as passing.
- Do not use `gh pr checks` in a tight loop.
- When all required checks are success: "CI green".
- When any required check failed: "CI red" and summarize failing jobs.
- If still pending after a long stall: "CI stalled".
