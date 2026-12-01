# ADR-133 — Present tense belongs to the state's owner: an ADR's status is a decision, pointers and a ledger

Status: **Proposed, 2026-12-02.** Awaiting the maintainer's decision; nothing here is implemented.

Grounding: the corpus audits of 2026-06-05, 2026-07-11 and 2026-09-09
([`docs/notes/20260909-adr-corpus-audit.md`](../notes/20260909-adr-corpus-audit.md) § "Headline" and § 4),
the fourth audit of 2026-12-01 and its fix ([#3500](https://github.com/rigortype/rigor/pull/3500)), and a dual
blind design consult on the failure modes below (Claude Opus 5.5 and GPT-6). ADR-49 archetype: deliberative;
stakes: mid (docs and gates only, reversible, but it binds every future ADR).

## Context

The ADR corpus has been audited four times in six months, and the drift does not converge. The 2026-09-09
audit found 237 findings over 111 ADRs. Its follow-ups were all closed the same day: #939 gated the `Status:`
header against the README row, #940 swept reverse drift, and #943 named partial supersession. By 2026-12-01,
85 of 132 ADRs had drifted again, 9 of them materially (fixed in #3500). The same classes keep recurring:

- **F1.** The status line is updated and the body is not: "Deferred" tables, open questions, carry-overs.
- **F2.** Issue numbers cited as open weeks after they closed (ADR-24, 45, 56, 103, 116, 117, 119, 122, 126, 127).
- **F3.** A partial supersession marked on one side or none (`flow_contribution_for`, deleted by ADR-52,
  still live in ADR-2, 9, 10, 11 and 26; ADR-47 overruled by ADR-117).
- **F4.** "Implemented" over decision tables naming things never built (ADR-11, 13, 17, 18).
- **F5.** Re-evaluation triggers that fired with nothing recorded (ADR-19, 66, 68, 71, 77, 102).
- **F6.** `Proposed` meaning both "undecided" and "built, header never revisited" (ADR-50, 115, 122).
- **F7.** Present-tense code facts that rot: paths, identifiers, counts.

Every instance is the same shape: **a present-tense sentence that a merge elsewhere can make false, in a file
that merge never touches.** Work lands through issue PRs that do not edit the ADR. No discipline or audit
cadence keeps a hundred files in step with a tracker that moves daily.

ADR-97 capped the README's status cell at 200 characters, but the progress essay still lives in the uncapped
`Status:` header. Over the 132 headers on 2026-12-02 the median is 532 characters, the 90th percentile 1,274, the
maximum 5,674 (ADR-52, longer than the 5,195-character README cell ADR-97 was written against). 41 headers
cite 158 issue numbers. Today's gate (`spec/docs/agent_index_spec.rb`) compares two copies of that prose
with vocabulary regexes. It cannot check either copy against reality, and says so.

## Decision

**A document states in the present tense only what its own merges control. A claim that another merge can
falsify is written either as dated history with evidence, or as a pointer to the surface whose state machine
that merge updates.**

This is [ADR-98](98-development-flow-document-roles.md)'s "a work item is issue-shaped, not document-shaped"
applied to the ADRs. It is also the mirror of [ADR-92](92-normative-status-fidelity.md): present tense about
the analyzer belongs to the spec, about work to issues, about names to code. Under it, a stale ADR is
**incomplete, never false**, and the missing part is one hop away on the surface that owns it.

### WD1 — The `Status:` line is the decision and nothing else

`Status: **<Accepted|Proposed|Superseded>, <YYYY-MM-DD>.**`, optionally followed by `Superseded by ADR-N.` No
progress, no issue numbers, no "what remains". `Proposed` means only "awaiting the maintainer's decision"; an
ADR whose work shipped before acceptance is accepted or withdrawn, never left `Proposed`.

### WD2 — `Tracked in:` points, and carries no state

`Tracked in: WD1 #1366, #1362; WD3 #1426, #1427.` Issue or milestone numbers keyed by working decision, with
no state words. An issue's open or closed state is GitHub's to say. The line is pruned as issues close (WD6).

### WD3 — `## Ledger`: append-only, dated, evidenced

The last section of each ADR. One event per line, as ADR-117's would read:

```
- 2026-09-26 landed WD2 — PR #1448 (#1367)
- 2026-09-26 landed WD5 — PR #1449 (#1415)
- 2026-09-26 supersedes ADR-47 (§ False-positive envelope) — PR #1453, `lib/rigor/inference/narrowing.rb`
```

The verbs are a closed set: `landed`, `closed`, `declined`, `amended`, `removed`, `renamed`, `supersedes`,
`superseded-by`, `trigger-fired`, `measured`. Each line carries evidence (a PR, commit or release). Lines are
never edited, only appended; a correction is a new line. The "what landed in which version" resume bookmark
survives here as history, which cannot go stale.

### WD4 — The body is the decision as of its dates

The body changes only by a dated amendment section, and each amendment gets a ledger line. A "Deferred" table
written at acceptance is history once the ledger records the landing. Audits stop rewriting bodies to chase
the tracker. The ADR-49 in-place blockquote for partial supersession stays, paired with the ledger lines.

### WD5 — The gate, offline, in `make docs-check`

A new `spec/docs/adr_ledger_spec.rb`:

1. **Header shape.** The `Status:` paragraph matches WD1 exactly.
2. **README cell is generated** from the status, the last ledger event and the `Tracked in` numbers (≤ 200
   characters). The spec compares it byte-for-byte with a regeneration, so the README cannot disagree with
   the ADR. This replaces today's regex parity axes.
3. **Ledger grammar.** Closed verb set, dates non-decreasing, evidence on every line.
4. **Anchors resolve.** A backticked repository path or Ruby constant in a `landed` or `renamed` line must
   exist, unless a later `removed`, `renamed` or `superseded-by` line retires it. A code PR that deletes an
   anchored identifier fails until it appends that line. This would have stopped `517722484` (delete
   `flow_contribution_for`) until ADR-52's removal was recorded. The check is scoped to ledger lines only.
5. **Supersession symmetry.** `supersedes ADR-N` in one ledger ⇔ `superseded-by` in ADR-N's.
6. **`Proposed` is undecided.** A `Proposed` ADR has no `landed` line, and `AGENTS.md`'s premise list names
   only `Accepted` ADRs.

### WD6 — The network part runs at release preparation

`bin/adr-ledger-sync` asks GitHub for each `Tracked in` issue's state. For each closed issue it appends a
`closed` (or `declined`) line with the closing PR, prunes `Tracked in`, and regenerates the README.
`/rigor-release-prep` runs it next to the approval-queue ratification, and the release waits until the sync
leaves nothing to commit. This is enough because an issue closing never makes an ADR false, only
incomplete. The lag is one release cycle. A session that needs current state between syncs makes one
`gh issue view` call on the pointer.

### WD7 — Migration by ratchet, not a big bang

1. Land the gate with a **legacy list**: every ADR not yet in the new shape. The list may only shrink, and a
   legacy `Status:` paragraph may not grow. New ADRs use the new shape from the start.
2. Script the mechanical half. The status word and date come from the header, or from `git log
   --diff-filter=A` for the ADRs that lack a date. Header issue numbers move to `Tracked in`, and the first
   sync classifies them.
3. Convert landed prose into evidenced ledger lines, ADR by ADR, by agent lanes. This needs judgment and is
   not fully mechanical.
4. Bring the `Proposed` ADRs whose work shipped (ADR-41, 50, 115, 122, possibly 21) to the maintainer through
   the approval queue. ADR-50 is in `AGENTS.md`'s premise list, so WD5 item 6 fires on it until it is accepted.
5. Target: an empty legacy list by v0.5.0.

## Rejected / deferred alternatives

| Alternative | Why not |
| --- | --- |
| A fifth audit, or audits on a cadence | Four audits, no convergence; ADR-97 criterion 2 — an economy rule with no gate is a temporary state. |
| Keep progress in the header as the single source, and gate the body's open items against it with vocabulary regexes | Keeps a falsifiable present tense in the file that merges do not touch; the regex check misreads deferred-as-decision rows (ADR-86, ADR-95) and its false-positive exposure is high. The other consult's proposal; this ADR takes its supersession-symmetry check. |
| Require issue PRs to update every ADR that cites the issue | Instruction without a gate (`db8d01bf` regressed 8.7× in seven weeks), and knowing which ADRs cite a closing issue needs the network. |
| A blocking `gh` check in `make docs-check` | Flaky, rate-limited, breaks offline and fork runs — and unnecessary once no ADR states issue state. |
| Anchor checking over whole ADR bodies | 60 of 712 backticked repository paths in ADR bodies do not resolve today, mostly legitimately: other projects' files (`lib/devise/…`, `lib/mastodon/…`), examples (`plugins/rigor-foo/`), and designs not yet built. The 2026-09-09 audit § 2c reached the same verdict. |
| A YAML or front-matter status registry | A third copy to drift; ADR-92 rejected the same idea for the spec. |
| Fully immutable ADRs, a new ADR for every change | Multiplies the corpus and loses the in-place amendment that ADR-49 axis 6 relies on. |
| **Deferred:** trigger pins (a measurable re-evaluation trigger as a spec that fails when it fires) and a pointer on every "Deferred" table row | The highest false-positive exposure; stage after the legacy list is empty. ADR-19's "~2,000 lines" trigger is the motivating case: `lib/rigor/language_server*` is 4,765 lines today. |

## Consequences

- **Positive.** F2, F6 and the header half of F1 and F7 are removed by construction. F3 and F4 are removed
  for anything a ledger line records. F5 is reduced (a fired trigger becomes a `trigger-fired` line or an
  issue). The README index cannot disagree with an ADR, because it is generated.
- **Negative.** The narrative "where things stand" paragraph is gone; between syncs, "what is still open"
  costs one `gh` call. A code PR that removes or renames a ledger-anchored identifier must append a line;
  how often that fires is not yet measured. Old body text stays visible as history, so a reader must read
  the ledger before trusting a body's "Deferred" row.
- **Rules that change on acceptance.** ADR-49's hazard table (the `Status:` block's "what landed … what
  remains" as sanctioned history), ADR-97 WD2 (the cell becomes generated rather than hand-derived), the
  README's "How to Read", and the `rigor-adr-author` skill's "dense landed-status opening paragraph".

## Re-evaluation trigger

The first corpus audit after the legacy list empties (v0.5.0, or 2027-03 at the latest) finds a high- or
medium-severity **false** present-tense claim in more than 10% of converted ADRs. Or WD5 item 4 fires on more
than three PRs per release that change no design.

## Relationship to other ADRs

- **[ADR-97](97-adr-index-budgets.md)** — applies its criterion 2. On acceptance it partially supersedes WD2:
  the README cell is generated, not hand-derived.
- **[ADR-98](98-development-flow-document-roles.md)** — extends "a work item is issue-shaped" from the flow
  documents to the ADRs.
- **[ADR-92](92-normative-status-fidelity.md)** — its mirror on the spec side, where "as of this writing" is
  gated in both directions.
- **[ADR-49](49-adr-authoring-guidelines.md)** — axis 6's in-place blockquote stays. On acceptance this
  partially supersedes the hazard-table row that sanctions progress in the `Status:` block.
- **[ADR-123](123-merge-queue-and-post-hoc-approval.md)** — a new ADR decision is serious, so this stays
  Draft for the maintainer. WD6 adds a step beside the ratification step of `rigor-release-prep`.
- **[ADR-50](50-release-engineering-and-stability-strategy.md)** — WD5 item 6 asks for its acceptance or its
  removal from `AGENTS.md`'s premise list.
