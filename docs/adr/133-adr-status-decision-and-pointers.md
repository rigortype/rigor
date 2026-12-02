# ADR-133 — Present tense belongs to the state's owner: an ADR's status is its decision and its pointers

Status: **Accepted, 2026-12-02.**

Tracked in: #3505, #3506, #3504.

Grounding:
- The corpus audits of 2026-06-05, 2026-07-11 and 2026-09-09
  ([`docs/notes/20260909-adr-corpus-audit.md`](../notes/20260909-adr-corpus-audit.md) § "Headline" and § 4).
- The audit of 2026-12-01, summarized in [#3500](https://github.com/rigortype/rigor/pull/3500)'s
  description: 9 ADRs materially wrong, about 75 more drifting.
- A dual blind design consult (Claude Opus 5.5 and GPT-6).
- Two adversarial review rounds on [#3503](https://github.com/rigortype/rigor/pull/3503).
- Accepted by the maintainer on 2026-12-02, with full conversion (WD5) chosen over the new-ADRs-only fallback.
- ADR-49 archetype: deliberative. Stakes: mid. The change is docs and gates only. WD5 keeps every removed
  paragraph verbatim, so it can be undone, but it binds every future ADR. (Under A1 of § Amendment 2026-12-02,
  git is what keeps the removed paragraphs.)

## Context

The ADR corpus has been audited four times in six months, and the drift does not converge. The 2026-09-09 audit
found 237 findings over 111 ADRs. Its follow-ups were closed the same day: #939 gated the `Status:` header against
the README row, #940 swept reverse drift, and #943 named partial supersession. By 2026-12-01, about 84 of 132 ADRs
had drifted again. The same classes keep recurring:

- **F1.** The status line is updated and the body is not: "Deferred" tables, open questions, carry-overs.
- **F2.** Issue numbers cited as open weeks after they closed (ADR-24, 45, 56, 103, 116, 117, 119, 122, 126,
  127), in headers and bodies alike.
- **F3.** A partial supersession marked on one side or none. `flow_contribution_for`, deleted by ADR-52, was
  still live in ADR-2, 9, 10, 11 and 26. ADR-47 was overruled by ADR-117 without a mark.
- **F4.** "Implemented" over decision tables naming things never built (ADR-11, 13, 17, 18).
- **F5.** Re-evaluation triggers that fired with nothing recorded in the ADR. ADR-19's is tracked only in
  #935, which the ADR does not point at.
- **F6.** `Proposed` doing three jobs:
  - "undecided";
  - "deferred by decision" (ADR-42, 66, 68, 71, 95);
  - "built, header never revisited" (ADR-41, 50, 115, 122, possibly 21).
- **F7.** Present-tense code facts that rot: paths, identifiers, counts.

Every instance is the same shape: **a present-tense sentence that a merge elsewhere can make false, in a file
that merge never touches.** Work lands through issue PRs that do not edit the ADR. No discipline or audit
cadence keeps a hundred files in step with a tracker that moves daily.

The status block is the densest concentration of these sentences, and the first thing a reader opens. ADR-97
capped the README's status cell at 200 characters, but the progress essay still lives in the uncapped header.
Over the 132 headers on 2026-12-02, measured as `spec/docs/agent_index_spec.rb` parses them (prefix stripped):

- The median is 520 characters and the 90th percentile 1,266.
- The maximum is 5,666 (ADR-52). That is longer than the 5,195-character README cell ADR-97 was written
  against.
- 39 headers cite about 150 distinct issue numbers.

In about 41 ADRs the status block continues past the header paragraph, up to the first `##`. The gate compares
two copies of that prose with vocabulary regexes. It cannot check either copy against reality, and it says so.
Much of the drift also sits in bodies. This ADR's by-construction gain is in the status block; for the body it
offers a label and a narrow lint, and says so in Consequences.

## Decision

**A document states in the present tense only what its own merges control. A claim that another merge can
falsify is written either as dated history or as a pointer to the surface whose state machine that merge
updates.**

> **Amended 2026-12-02 (A1, § Amendment 2026-12-02).** For progress, only the pointer remains: what landed when is not
> written into the ADR at all. Dated history stays the form for a changed decision (`## Amendment`).

This is [ADR-98](98-development-flow-document-roles.md)'s "a work item is issue-shaped, not document-shaped"
applied to the ADRs. It is the mirror of [ADR-92](92-normative-status-fidelity.md): present tense about the
analyzer belongs to the spec, about work to issues, about names to code. Under it, a stale status is
**incomplete or visibly dated, never presented as current**, and the missing part is one hop away on the surface
that owns it.

### WD1 — `Status:` is the decision and nothing else

> **Amended 2026-12-02 (A2, [§ Amendment 2026-12-02](#amendment-2026-12-02--history-stays-in-git-proposals-stay-in-draft-prs)).** Master holds only decided ADRs: the status word is
> `Accepted` or `Superseded`. A proposal stays in its Draft PR until the maintainer decides, and is never
> merged as `Proposed`.

`Status: **<Accepted|Proposed|Superseded>, <YYYY-MM-DD>.**`, optionally followed by `Superseded by ADR-N.`

The status block carries no progress, no issue numbers and no "what remains":
- The `Grounding:` paragraph keeps its role, and also holds ADR-49's archetype and stakes tags and any
  ratification note.
- The date is the date the status word was set.

The three status words mean:
- `Accepted`: the decision is made, including a decision to defer behind a stated trigger or to decline.
  ADR-95's "deferred behind the single binary" is an accepted decision.
- `Proposed`: only "awaiting the maintainer's decision". A rejected proposal is deleted, as the draft ADR-118
  was, or superseded with the reason, as ADR-111 was.
- `Superseded`: unchanged.

### WD2 — `Tracked in:` points, and carries no state

A paragraph of its own, after a blank line below `Status:`:

```
Tracked in: #1366, #1362, #1426, #1427, #1423.
```

It may be keyed by working decision (`WD1 #1366; WD3 #1426`), but need not be. It holds issue or milestone
numbers only, never PR numbers, and no state words.
- A pointer stays true after its issue closes, so the line never needs a sync to stay correct. Removing a closed
  number is tidying, not correction.
- Whether an issue is open is GitHub's to say, and it costs one `gh issue view`.

### WD3 — The body is the decision as of its dates

> **Amended 2026-12-02 (A1, [§ Amendment 2026-12-02](#amendment-2026-12-02--history-stays-in-git-proposals-stay-in-draft-prs)).** An ADR keeps no progress history of its own: no
> `## Status as of` section. What landed when is in `git log`, the issues, the PRs and the changelog.

The body changes by dated `## Amendment YYYY-MM-DD` sections, a form eight ADRs already use. ADR-49's in-place
`> **Partially superseded by …**` blockquote marks a section that a later decision overtook. A "Deferred" table
written at acceptance is history once the work lands. What landed when is owned by the issue, the PR, the
changelog and `git log`, and an ADR records it only as dated history. (Under A1 of § Amendment 2026-12-02, an ADR does
not record it at all; an `## Amendment` records a changed decision, never progress.)

### WD4 — The gate, offline, in `make docs-check`

For converted ADRs (WD5), these checks replace `spec/docs/agent_index_spec.rb`'s status parity axes. Legacy
ADRs keep today's axes, so nothing is checked less during the migration.

1. **Status block shape.** The text between the title and the first `##` holds only:
   - a WD1 `Status:` line;
   - an optional `Tracked in:` paragraph;
   - grounding, in the corpus's spellings, with ADR-49's tags. A loose list is allowed only directly after a
     grounding paragraph ending in a colon.

   The gate cannot tell a grounding sentence that cites another ADR's history ("shipped v0.1.13 per ADR-22
   WD8") from this ADR's own progress, so the reviewer checks that.
2. **README cell is generated.** It is built from the status word, the date, `Superseded by`, and each canonical
   partial-supersession blockquote's target, in either direction, in ascending order and joined as in prose:
   `Accepted, 2026-09-26; partially supersedes ADR-47`, `… partially supersedes ADR-49 and ADR-97`. It is capped at 200 characters and compared byte-for-byte with a regeneration. It carries
   no issue count, so it changes only when a status or a supersession does.
3. **Supersession symmetry, both directions.**
   - A `> **Partially superseded by ADR-N …**` blockquote in ADR-X requires ADR-N to name ADR-X.
   - An ADR-N sentence "partially supersedes ADR-X" requires ADR-X to carry the blockquote.
   - A non-ADR target (ADR-49 allows a named contract document) is exempt from the reverse check.
4. **Body state lint.** *(Amended by A1 of § Amendment 2026-12-02: a `Status as of` section no longer exists and fails
   item 1, so only `Amendment` sections are exempt.)* A sentence outside `Amendment` and `Status as of` sections
   (at any heading level, and including the status block's grounding) fails when it pairs a
   Rigor issue reference with an open-state phrase. A Rigor issue reference is a `#N` not preceded by another
   tracker's word, such as `Bug #`, or a `rigortype/rigor/issues/` link. The open-state phrases are
   `stays open`, `remains open`, `is next` and `not yet`. Its recall is low. Today it would catch the phrasing
   in 2 of the 10 F2 ADRs above and miss "other open follow-ups include #N" and "leaves #N open". It is a
   backstop, not the mechanism.
5. **Premises are decided.** `AGENTS.md`'s premise list names only `Accepted` ADRs.

### WD5 — Conversion behind a shrink-only legacy list

> **Amended 2026-12-02 (A1, A2, [§ Amendment 2026-12-02](#amendment-2026-12-02--history-stays-in-git-proposals-stay-in-draft-prs)).** Step 2 no longer writes a `## Status as of` section:
> the old status block is removed, and its decision text goes into a `## Summary` after the status block (step
> 3). A `Proposed` legacy ADR converts only once the maintainer accepts it. One withdrawn, or left undecided,
> moves off master instead (step 4).

1. **Land the gate with a legacy list** naming every unconverted ADR. The list may only shrink. Legacy ADRs keep
   today's checks and hand-written README cells. From acceptance on, every new ADR uses the WD1 shape. That
   holds even before the gate lands, and the `rigor-adr-author` skill is rewritten with the gate (#3505).
2. **The script does the lossless half.**
   - The whole status block (everything between the title and the first `##` except `Grounding:`) moves
     **verbatim** into a `## Status as of <conversion date>` section.
   - A WD1 header and a `Tracked in` paragraph replace it.
   - The script proposes the status date from the commit that last set the status word (`git log -S`). About 56
     headers have no date or several, and their dates need a person's confirmation.
   - Issue numbers become `Tracked in`. PR numbers stay only in the verbatim section.
3. **A person does the judgment half,** in the same conversion PR:
   - Confirm the date.
   - Add the missing reverse supersession marks (item 3).
   - Rewrite any body sentence item 4 flags. Today that is 12 sentences in 9 ADRs, several of them correct
     decision text that only needs rewording.
   - Move back into the body any decision text the script carried into `## Status as of`. Examples are
     ADR-1's authority split, ADR-92's amendment and ADR-119's "**Scope.**" paragraph, which sit in their
     status blocks today but state the decision, not progress.
4. **Bring the `Proposed` backlog to the maintainer directly.** This means one `ready-for-human` issue listing
   the built ADRs (41, 50, 115, 122, possibly 21) and the deferred-by-decision ones (42, 66, 68, 71, 95),
   with each flip as a Draft PR. A new ADR decision is serious (ADR-123), so the approval queue, which holds
   decisions already landed, is the wrong route. ADR-120 (`--incremental` by default, #120) was genuinely
   undecided when this ADR was accepted. The maintainer accepted it on 2026-12-02 (#3506).
5. **Target:** an empty legacy list by v0.5.0.

## Rejected / deferred alternatives

| Alternative | Why not |
| --- | --- |
| A fifth audit, or audits on a cadence | Four audits, no convergence; ADR-97 criterion 2 — an economy rule with no gate is a temporary state. |
| WD1 for new ADRs only, a header length cap and no `#N` in the header; no conversion | The cheapest option, and the fallback if the maintainer prefers it. It leaves 39 headers with about 150 issue numbers, plus the continuation paragraphs, speaking in the present tense where every reader looks first. The conversion is scripted, lossless and per-file revertible, so the label on that text costs little. (After A1 the label is gone; git keeps the text.) |
| Progress in an append-only, evidenced `## Ledger` per ADR, a gate resolving the ledger's code anchors, and a release-time issue sync (this ADR's first draft) | Most of the cost for a guarantee it does not deliver. Anchors can only be paths and constants, so it would not have stopped `517722484`, which deleted the *method* `flow_contribution_for`. An in-file ledger is a conflict hotspot, against the `changelog.d/` / `approval-queue.d/` fragment precedent. Issues closed with no linked PR (#940, #943) leave a sync no evidence to write. |
| Keep progress in the header as the single source, and gate the body's open items against it with vocabulary regexes | Keeps a falsifiable present tense in the file merges do not touch, and the regexes misread deferred-as-decision rows (ADR-86, ADR-95). This ADR takes that proposal's symmetry check. |
| Require issue PRs to update every ADR that cites the issue | Instruction without a gate (`db8d01bf` regressed 8.7× in seven weeks), and finding the ADRs that cite a closing issue needs the network. |
| A blocking `gh` check in `make docs-check` | Flaky, rate-limited, breaks offline and fork runs. It is also unnecessary once no status block states issue state. |
| Anchor checking over whole ADR bodies | About 8–9% of backticked repository paths in ADR bodies do not resolve today, mostly legitimately: other projects' files (`lib/devise/…`), illustrative paths (`plugins/rigor-foo/`), and designs not built. The 2026-09-09 audit § 2c reached the same verdict. |
| A YAML or front-matter status registry | A third copy to drift; ADR-92 rejected the same idea for the spec. |
| **Deferred:** trigger pins (a measurable re-evaluation trigger as a spec that fails when it fires) | ADR-19's "~2,000 lines" trigger is the motivating case: `lib/rigor/language_server*` is 4,765 lines today. Stage it after the legacy list is empty. |

## Consequences

The effect on each failure mode:

| | Status block | Body |
| --- | --- | --- |
| F1 status vs body | removed: the block says nothing to disagree with | reframed as dated history; a reader can still misread an old "Deferred" row |
| F2 closed issues as open | removed: pointers carry no state | weakly reduced: item 4 is a backstop with low recall |
| F3 one-sided supersession | — | removed for any supersession either side names; an unrecorded deletion is untouched |
| F4 over-claimed "implemented" | removed | untouched: a design table names what was planned, as of its date |
| F5 fired triggers | — | untouched until trigger pins (deferred) |
| F6 `Proposed` overloaded | the backlog is cleared once (WD5 step 4); afterwards it is a definition, not a check | a `Proposed` ADR whose issues all close is not detected offline |
| F7 code facts | removed | reframed as dated history |

*(A1 of § Amendment 2026-12-02: "reframed as dated history" in the Body column means the body's decision text,
written as of its dates. Progress is no longer kept in the body at all. A2 makes F6 a check as well: `Proposed`
fails on every CI run but a draft's, and no `Proposed` ADR stays on master.)*

- **Lost.** The narrative "where things stand" paragraph as a live resume bookmark. "What is still open" costs
  one `gh` call per pointer. The old block survives verbatim, under a heading that dates it. *(Under A1 of
  § Amendment 2026-12-02, it survives in git only.)*
- **Residual risk.** A reader, or an agent, acts on a `## Status as of` section as if it were current. The date
  label is the only defence, and the first trigger below measures whether it works. *(Removed by A1 of
  § Amendment 2026-12-02: there is no such section.)*
- **Rules that change on acceptance:**
  - ADR-49 axis 6's scoring text ("Does the Status line tell the truth at slice granularity"; score 2 = "what
    landed in which version, what remains"). It becomes "Status is the decision; progress is pointers and
    dated history" (since A1 of § Amendment 2026-12-02: "progress is pointers, and git holds what landed").
  - ADR-49's hazard-table row "Plan or backlog in the decision".
  - ADR-97 WD2, since the cell becomes generated.
  - The README's "How to Read".
  - The `rigor-adr-author` skill's "dense landed-status opening paragraph".
  - `agent_index_spec.rb`'s parity axes, for converted ADRs only.

## Re-evaluation trigger

Any of these:

1. The first corpus audit after the legacy list empties (v0.5.0, or 2027-03 at the latest) finds, in more than
   10% of converted ADRs, a high- or medium-severity false claim outside a dated section.
2. That audit finds an issue, PR or session that acted on a `## Status as of` item already closed when it acted.
   This measures whether the date label works. If it does not, revisit the ledger alternative. *(Replaced by
   § Amendment 2026-12-02's trigger: there is no such section.)*
3. After the migration, WD4 item 4 flags decision text that is not a state claim more than twice per release.

## Relationship to other ADRs

- **[ADR-97](97-adr-index-budgets.md)** — applies its criterion 2. This partially supersedes ADR-97 WD2, because
  the cell becomes generated. ADR-97 carries the mark.
- **[ADR-98](98-development-flow-document-roles.md)** — extends "a work item is issue-shaped" from the flow
  documents to the ADRs.
- **[ADR-92](92-normative-status-fidelity.md)** — the mirror on the spec side, where "as of this writing" is
  gated in both directions.
- **[ADR-49](49-adr-authoring-guidelines.md)** — its in-place blockquote stays, and gains a two-way gate
  (WD4 item 3). This partially supersedes ADR-49's axis 6 scoring text and its hazard-table row, and ADR-49
  carries both marks.
- **[ADR-123](123-merge-queue-and-post-hoc-approval.md)** — a new ADR decision is serious. This ADR, and every
  `Proposed` flip in WD5 step 4, goes to the maintainer directly, not through the approval queue.
- **[ADR-50](50-release-engineering-and-stability-strategy.md)** — WD4 item 5 asks for its acceptance, or its
  removal from `AGENTS.md`'s premise list, once ADR-50 leaves the legacy list.

## Amendment 2026-12-02 — history stays in git; proposals stay in Draft PRs

Grounding: [mattpocock/skills#1507](https://github.com/mattpocock/skills/pull/1507), which resolves
[#822](https://github.com/mattpocock/skills/issues/822). That issue reports the failure this ADR addresses, in
another project: of 72 ADRs, 11 were superseded or rejected but still present, 5 of 7 `Proposed` had shipped, and an agent
reasoned from one of them. The PR holds that the code is the source of truth for what the app does and an ADR adds
why. A changed decision gets a new ADR, the old one is deleted ("Git keeps it"), and the Status field goes. The
maintainer adopted two of its ideas on 2026-12-02, after the first conversion batch (#3509) showed their cost.

**A1 — An ADR keeps no progress history; git does.** WD5 as first written moved each old status block verbatim
into a `## Status as of` section. At #3509's first head that came to 1,919 lines in 131 files, 4.3% of the ADR
corpus's 44,512 lines, of dated text every reader of an ADR also reads. Sorting it meant judging 137 paragraphs
from 66 ADRs, and the review still found progress that had leaked into the undated `## Summary`. Under A1:
- conversion removes the old status block;
- the person converting copies its decision text into a `## Summary` after the status block (WD5 step 3);
- progress is left to `git log`, the issues, the PRs and the changelog.

Lossless now means lossless in git, which also keeps the conversion revertible. ADR-133's residual risk, a
reader acting on a dated section as if it were current, goes away with the section.

An `## Amendment` records a changed decision, never progress. The gate cannot tell the two apart under an
Amendment heading, because the lint exempts it so that an amendment may cite the issues it closed. The reviewer
checks this.

**A2 — Master holds only decided ADRs.** A new ADR decision already waits in a Draft PR for the maintainer
(ADR-123). A2 makes that the only place a proposal lives, so `Proposed` never reaches master:
- The status word is `Accepted` (a decision to defer included) or `Superseded`.
- In its Draft PR a proposal reads `Proposed`. The gate passes `Proposed` only where nothing can land from: a
  draft `pull_request` run (`.pull_request.draft` in `$GITHUB_EVENT_PATH`) and a local run outside Actions.
  Every other CI run that executes the gate fails it, the ready PR run included. So the ready run, whose
  attestation the merge queue reuses, is red, and `bin/land-pr` refuses the head; a reused or skipped run
  inherits that. A Markdown-only direct push to
  master skips CI, and is the one way past it.
- A proposal the maintainer rejects is never merged. One already on master is deleted, or superseded with the
  reason when a later ADR rules the other way, as ADR-111 was.
- An ADR already on master that the maintainer leaves undecided moves off master. Its file is deleted, its
  text lives on in git and in its issue or Draft PR, and its number joins § "Withdrawn numbers". This is how
  the legacy list still empties by v0.5.0.
- A deleted or withdrawn number stays listed in the README's § "Withdrawn numbers", so a citation of it
  still resolves. ADR-118 is the first entry.

F6 is then removed by construction, and the gate checks it on every CI run but a draft's. The `Proposed` ADRs still on the
legacy list (#3506) leave it when the maintainer accepts them, withdraws them, or leaves them undecided, in which
case they move off master as above.

**Not adopted from #1507:**
- **Deleting a superseded ADR.** Here supersession is almost always partial: only ADR-111 is whole. ADR numbers are
  cited 5,676 times across 1,398 files under `lib/`, `plugins/`, `spec/`, `sig/`, `tool/` and the skills. Deleting
  would strand those citations, which is what #822's own thread ends up working around with a retired-number list.
- **Dropping the status field entirely.** `Superseded` and the decision date stay, because the generated cell
  and the symmetry check read them.
- **Leaving it to instruction.** ADR-97 criterion 2 holds, and the gate carries A1 and A2.

**Re-evaluation trigger** (replaces trigger 2): the first audit after the legacy list empties finds decision text a
reader needed that a conversion dropped, so it had to be restored from git, in more than 5% of converted ADRs.
