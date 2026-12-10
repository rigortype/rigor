# Outsourced implementer models on one plan (2026-11-13)

Status: research note, no design commitments. Measured on the Rigor `master` of 2026-11-13.

Four non-Claude implementer models each ran the takt `develop` step on one easy and one hard issue
from the same plan, one run each. Each result got a blind review by Claude Opus from a shared brief.
Local branches were `eval/<model>-<issue>`; nothing was pushed.

| Implementer | #2586 (easy) | #3056 (hard) |
|---|---|---|
| Devin `swe-2-flash-high` | 16 min, Nit 1 | 38 min, Severe 1 |
| Grok `grok-4.7-build-fast` (prototype takt provider) | 9 min, Minor 1 | 15 min, Severe 2, Moderate 1 |
| GLM `opencode-go/glm-5.3-flash` via the takt `pi` provider | 12 min, Minor 1 | 26 min, Severe 2, Moderate 1 (half the acceptance unmet) |
| DeepSeek `opencode-go/deepseek-v4.1-flash` via `pi` | 24 min, Nit 1 (and 1 pre-existing) | 33 min, Severe 2 |

On the easy issue all four were landable with light fixes. On the hard one all four shipped false
positives, and the three non-Devin models made the same two mistakes.

The hard issue was rerun with the same plan plus an addendum that named those two false-positive
classes and required both fixes to fail open:

| Implementer | Rerun of #3056 |
|---|---|
| Grok | Severe 0, 29 min |
| DeepSeek | Severe 1, 49 min |
| GLM | Severe 0, Moderate 3, 90 min |
| Devin | Severe 1, 153 min |

Every model met all 17 addendum bullets, and no two shipped the same remaining defect. The plan, not
the implementer, caused the first round's severe false positives. Each rerun took two to four times
as long as its first attempt and touched 10 to 14 files instead of 6 to 8.

Devin ran six concurrent sessions without refusing. Per-lane quota for the other providers was not
measured. The rule this led to is in [`parallel-lanes.md`](../agents/parallel-lanes.md) step 2.
