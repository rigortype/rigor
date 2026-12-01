# ADR-133 — Present tense belongs to the state's owner: an ADR's status is its decision and its pointers

Status: **Proposed, 2026-12-02.**

Grounding: the corpus audits of 2026-06-05, 2026-07-11 and 2026-09-09
([`docs/notes/20260909-adr-corpus-audit.md`](../notes/20260909-adr-corpus-audit.md) § "Headline" and § 4),
the audit of 2026-12-01 summarized in [#3500](https://github.com/rigortype/rigor/pull/3500)'s description
(9 ADRs materially wrong, about 75 more drifting), and a dual blind design consult (Claude Opus 5.5 and GPT-6)
followed by an adversarial review of the first draft (review report 1 on
[#3503](https://github.com/rigortype/rigor/pull/3503)). ADR-49 archetype: deliberative. Stakes: mid. This
is docs and gates only, and WD5 keeps every removed paragraph verbatim, so it can be undone. It does bind
every future ADR.

## Context

The ADR corpus has been audited four times in six months, and the drift does not converge.

- The 2026-09-09 audit found 237 findings over 111 ADRs. Its follow-ups were closed the same day: #939 gated
  the `Status:` header against the README row, #940 swept reverse drift, and #943 named partial supersession.
- By 2026-12-01, about 84 of 132 ADRs had drifted again.

The same classes keep recurring:

- **F1.** The status line is updated and the body is not: "Deferred" tables, open questions, carry-overs.
- **F2.** Issue numbers cited as open weeks after they closed (ADR-24, 45, 56, 103, 116, 117, 119, 122, 126,
  127), in headers and bodies alike.
- **F3.** A partial supersession marked on one side or none. `flow_contribution_for`, deleted by ADR-52, was
  still live in ADR-2, 9, 10, 11 and 26; ADR-47 was overruled by ADR-117.
- **F4.** "Implemented" over decision tables naming things never built (ADR-11, 13, 17, 18).
- **F5.** Re-evaluation triggers that fired with nothing recorded in the ADR. ADR-19's is tracked only in
  #935, which the ADR does not point at.
- **F6.** `Proposed` doing three jobs: "undecided", "deferred by decision" (ADR-42, 66, 68, 71, 95, 120), and
  "built, header never revisited" (ADR-50, 115, 122).
- **F7.** Present-tense code facts that rot: paths, identifiers, counts.

Every instance has the same shape: **a present-tense sentence that a merge elsewhere can make false, in a file
that merge never touches.** Work lands through issue PRs that do not edit the ADR, and no discipline or audit
cadence keeps a hundred files in step with a tracker that moves daily.

The worst concentration is the `Status:` header.

- ADR-97 capped the README's status cell at 200 characters, but the progress essay still lives in the uncapped
  header.
- Over the 132 headers on 2026-12-02, measured as `spec/docs/agent_index_spec.rb` parses them (prefix
  stripped), the median is 520 characters, the 90th percentile 1,266, and the maximum 5,666. The maximum
  (ADR-52) is longer than the 5,195-character README cell ADR-97 was written against.
- 39 headers cite 150 distinct issue numbers.
- The gate compares two copies of that prose with vocabulary regexes. It cannot check either copy against
  reality, and says so.

## Decision

**A document states in the present tense only what its own merges control. A claim that another merge can
falsify is written either as dated history or as a pointer to the surface whose state machine that merge
updates.**

This is [ADR-98](98-development-flow-document-roles.md)'s "a work item is issue-shaped, not document-shaped"
applied to the ADRs. It is the mirror of [ADR-92](92-normative-status-fidelity.md): present tense about the
analyzer belongs to the spec, about work to issues, about names to code. Under it, a stale ADR is
**incomplete, never false**, and the missing part is one hop away on the surface that owns it.

### WD1 — `Status:` is the decision and nothing else

`Status: **<Accepted|Proposed|Superseded>, <YYYY-MM-DD>.**`, optionally followed by `Superseded by ADR-N.`

- **No progress in the header.** It carries no issue numbers and no "what remains".
- **`Accepted` means the decision is made.** That includes a decision to defer behind a stated trigger
  (ADR-95's "deferred behind the single binary" is an accepted decision) or to decline.
- **`Proposed` means only "awaiting the maintainer's decision".** A proposal the maintainer rejects is
  either deleted, as the draft ADR-118 was, or superseded with the reason, as ADR-111 was.

The date is the date the status word was set.

### WD2 — `Tracked in:` points, and carries no state

`Tracked in: WD1 #1366, #1362; WD3 #1426, #1427.` These are issue or milestone numbers keyed by working
decision, with no state words. A pointer stays true after its issue closes, so the line never needs a sync to
stay correct. Removing closed numbers is tidying, not correction. Whether an issue is open is GitHub's to say,
and it costs one `gh issue view`.

### WD3 — The body is the decision as of its dates

The body changes by dated `## Amendment YYYY-MM-DD` sections, a form eight ADRs already use. ADR-49's in-place
`> **Partially superseded by …**` blockquote marks a section a later decision overtook. A "Deferred" table
written at acceptance is history once the work lands. What landed when is owned by the issue, the PR, the
changelog and `git log`, and an ADR records it only as dated history.

### WD4 — The gate, offline, in `make docs-check`

These checks replace `spec/docs/agent_index_spec.rb`'s regex parity axes (status word, WD/slice landed-vs-open).

1. **Header shape.** The `Status:` paragraph matches WD1 exactly.
2. **README cell is generated.** It is built from the status word, the date, any `Superseded by`, the ADRs
   named in the file's partial-supersession blockquotes, and the `Tracked in` count, at most 200 characters:
   `Accepted, 2026-09-26; partially superseded by ADR-117; tracked: 5 issues`. The spec compares it
   byte-for-byte with a regeneration. The cell changes only when one of those inputs does, which is rare,
   and that keeps README conflicts at today's rate.
3. **Supersession symmetry.** A `> **Partially superseded by [ADR-N]…**` blockquote in ADR-X requires ADR-N's
   file to link ADR-X. This holds for every ADR, since both sides are in the repository.
4. **Body state lint.** A sentence that pairs an issue number with an open-state phrase (`#N … stays open`,
   `remains open`, `is next`, `not yet`) fails. The phrase list is narrow on purpose: decision text such as
   "an open question" or "deferred behind X" does not match. A dated `## Amendment` section is exempt, since
   it is history by construction.
5. **Premises are decided.** `AGENTS.md`'s premise list names only `Accepted` ADRs.

### WD5 — Mechanical migration, legacy list shrink-only

1. Land the gate with a **legacy list** naming every ADR not yet converted. The list may only shrink. Items 1,
   4 and 5 skip legacy ADRs, and item 2 renders a legacy row from today's hand-written cell. That keeps ADR-50
   from turning `make docs-check` red on landing.
2. Convert by script, with no judgment:
   - The old `Status:` paragraph moves **verbatim** into a dated `## Status as of <date>` section.
   - The header becomes WD1's.
   - The header's issue numbers become `Tracked in`.
   - The README row is regenerated.
   No information is lost, and the conversion is revertible per file. The old paragraph is now labelled as a
   dated record and stops speaking in the present tense.
3. Bring the `Proposed` ADRs whose work shipped (ADR-41, 50, 115, 122, possibly 21) to the maintainer through
   the approval queue. The deferred-by-decision ones (ADR-42, 66, 68, 71, 95, 120) go to the same queue,
   proposed as `Accepted`.
4. Target: an empty legacy list by v0.5.0.

## Rejected / deferred alternatives

| Alternative | Why not |
| --- | --- |
| A fifth audit, or audits on a cadence | Four audits, no convergence; ADR-97 criterion 2 — an economy rule with no gate is a temporary state. |
| Progress in an append-only, evidenced `## Ledger` per ADR, a gate resolving the ledger's code anchors, and a release-time issue sync (this ADR's first draft) | Most of the cost for a guarantee it does not deliver. Anchors can only be paths and constants, so it would not have stopped `517722484`, which deleted the *method* `flow_contribution_for`. An in-file ledger plus a cell generated from its last event is a conflict hotspot, against the `changelog.d/` / `approval-queue.d/` fragment precedent. Issues closed with no linked PR (#940, #943) leave the sync no evidence to write. Revisit if the trigger below fires. |
| Keep progress in the header as the single source, and gate the body's open items against it with vocabulary regexes | Keeps a falsifiable present tense in the file merges do not touch, and the regex misreads deferred-as-decision rows (ADR-86, ADR-95). This ADR takes the symmetry check from that proposal. |
| Require issue PRs to update every ADR that cites the issue | Instruction without a gate (`db8d01bf` regressed 8.7× in seven weeks), and finding the ADRs that cite a closing issue needs the network. |
| A blocking `gh` check in `make docs-check` | Flaky, rate-limited, breaks offline and fork runs. It is also unnecessary once no ADR states issue state. |
| Anchor checking over whole ADR bodies | About 60 of 710 backticked repository paths in ADR bodies do not resolve today, mostly legitimately: other projects' files (`lib/devise/…`), illustrative paths (`plugins/rigor-foo/`), and designs not built. The 2026-09-09 audit § 2c reached the same verdict. |
| A YAML or front-matter status registry | A third copy to drift; ADR-92 rejected the same idea for the spec. |
| **Deferred:** trigger pins (a measurable re-evaluation trigger as a spec that fails when it fires) | ADR-19's "~2,000 lines" trigger is the motivating case: `lib/rigor/language_server*` is 4,765 lines today. Stage it after the legacy list is empty. |

## Consequences

Effect on each failure mode, honestly:

| | Header | Body |
| --- | --- | --- |
| F1 status vs body | removed (the header says nothing to disagree with) | reframed as dated history; a reader can still misread an old "Deferred" row |
| F2 closed issues as open | removed (pointers carry no state) | reduced: item 4 catches the common phrasing, not paraphrase |
| F3 one-sided supersession | — | removed for marked supersessions; an unmarked one (a deletion no ADR records) is untouched |
| F4 over-claimed "implemented" | removed | untouched: a design table names what was planned, as of its date |
| F5 fired triggers | — | untouched until trigger pins (deferred) |
| F6 `Proposed` overloaded | removed for new ADRs by definition; the backlog is cleared once by WD5 step 3 | a `Proposed` ADR whose issues all close is not detected offline |
| F7 code facts | removed | reframed as dated history |

- **Lost.** The narrative "where things stand" paragraph as a live resume bookmark. Between edits, "what is
  still open" costs one `gh` call per pointer. The old paragraphs survive verbatim as dated sections.
- **Rules that change on acceptance.**
  - ADR-49 axis 6's scoring text ("Does the Status line tell the truth at slice granularity"; score 2 = "what
    landed in which version, what remains"), which becomes "Status is the decision; progress is pointers and
    dated history".
  - ADR-49's hazard-table row "Plan or backlog in the decision".
  - ADR-97 WD2: the cell becomes generated.
  - The README's "How to Read".
  - The `rigor-adr-author` skill's "dense landed-status opening paragraph".
  - `agent_index_spec.rb`'s parity axes.

## Re-evaluation trigger

Either of these:

- The first corpus audit after the legacy list empties (v0.5.0, or 2027-03 at the latest) finds a high- or
  medium-severity **false** present-tense claim in more than 10% of converted ADRs. The response is to revisit
  the ledger alternative.
- WD4 item 4 flags decision text that is not a state claim more than twice per release.

## Relationship to other ADRs

- **[ADR-97](97-adr-index-budgets.md)** — applies its criterion 2. On acceptance it partially supersedes WD2,
  because the cell becomes generated.
- **[ADR-98](98-development-flow-document-roles.md)** — extends "a work item is issue-shaped" from the flow
  documents to the ADRs.
- **[ADR-92](92-normative-status-fidelity.md)** — the mirror on the spec side, where "as of this writing" is
  gated in both directions.
- **[ADR-49](49-adr-authoring-guidelines.md)** — its in-place blockquote stays and gains a gate (WD4 item 3).
  On acceptance this partially supersedes axis 6's scoring text and the hazard-table row.
- **[ADR-123](123-merge-queue-and-post-hoc-approval.md)** — a new ADR decision is serious, so this stays Draft
  for the maintainer. WD5 step 3 routes the `Proposed` backlog through its approval queue.
- **[ADR-50](50-release-engineering-and-stability-strategy.md)** — WD4 item 5 asks for its acceptance or its
  removal from `AGENTS.md`'s premise list, once ADR-50 leaves the legacy list.
