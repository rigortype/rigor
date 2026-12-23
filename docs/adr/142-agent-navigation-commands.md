# ADR-142 — Navigation commands for agents print the whole ledger, labelled

Status: **Proposed, 2026-12-23.**

Tracked in: #4178, #4179, #4180, #4181, #4182, #4183, #1080, #1084.

Grounding:
- [`docs/notes/20261223-agent-navigation-cost-and-yield.md`](../notes/20261223-agent-navigation-cost-and-yield.md):
  the cold cost and the share of `bound` rows on `faraday` and `redmine`.
- Two agent-facing command sets read as prior art: MoonBit's `moon ide`
  (<https://docs.moonbitlang.com/en/stable/toolchain/moonide/>) and `dotnet ide`
  (<https://github.com/nuskey8/DotnetAgentIde>), which is modelled on it.
- ADR-49 archetype: deliberative. Stakes: mid. The commands are additive, read-only and experimental, and add no
  analysis. What they could get wrong is presentation: a list an agent reads as complete when it is not.

## Context

A coding agent changing a Ruby method needs its definition and its callers. Today it greps. Rigor already computes
better answers, but only an editor can ask for them: `textDocument/definition` and `textDocument/references` are
reachable through `rigor lsp` alone, and only by a cursor position. `rigor mcp` has eight tools and none of them
navigates. `rigor lens` maps one file and takes no symbol yet
([ADR-113](113-rigor-lens.md) WD3, #1080).

`moon ide` and `dotnet ide` show the shape an agent uses well: a one-shot command, a target named by symbol or by
`file:line:column`, a terse answer with source excerpts, and JSON on request. Both sit on a compiler that resolves
every reference, so both print one list and call it the references.

Rigor cannot copy that last part. Its analysis is tuned against false positives, not for soundness, and
[ADR-136](136-references-and-rename.md) made the consequence a rule: a row is `bound` only when the method's family
is closed, and everything else is unresolved with a reason. Measured on 40 `def`s each, `bound` rows were 16 of 490
call-shaped rows on `faraday` and none of 4361 on `redmine`. The editor shows only `bound` rows and counts the rest
in a message. A command that printed the editor's list would print almost nothing on a Rails application.

## Decision

> **A navigation command is a second rendering of the answer the language server computes, and it prints all of
> it.** Every row the ledger holds is shown or counted under its verdict and reason. The command adds no analysis
> and no weaker tier, and never presents a list as complete: the agent decides what an unresolved row means, and
> Rigor says why it could not.

Two rules follow, and they are the test for any later command of this kind:

1. **Same bytes, same answer.** For the same files on disk, the command and the editor read one provider. A
   difference between them is a bug, as a lens that disagrees with `check` is (ADR-113).
2. **Nothing an agent could mistake for proof.** A count of `bound` rows is never printed without the count of
   unresolved ones beside it. A feature whose useful form is "zero means unused" is not built on this ledger.

## Working decisions

### WD1 — The command surface

Three top-level commands, experimental as `rigor lens` is:

| Command | Answers | Reads |
| --- | --- | --- |
| `rigor references TARGET` | every spelling of a method's name, by verdict | `References::Ledger`, through the references provider |
| `rigor definition TARGET` | the sites that define the target | the definition provider; for a symbol, `Reflection::DefinitionSites` |
| `rigor symbols QUERY` | declarations whose qualified name contains `QUERY` | the discovery fold; no typing |

`rigor lens` keeps the per-file and per-symbol map (ADR-113), and `rigor type-of` the type at a position. There is
no `rigor ide` namespace: `lens` and `type-of` are already top-level, and a namespace would either leave them
outside it or alias them.

### WD2 — Targets: a symbol first, a position second

- **Symbol.** `Foo`, `Foo#bar`, `Foo.baz`, resolved as ADR-113 WD3 resolves them: an exact qualified match wins,
  otherwise the candidates are listed and the command exits `2`. One resolver serves `lens`, `definition` and
  `references`.
- **Position.** `FILE:LINE:COL`, 1-based, columns counted as `rigor type-of` counts them.
- **Why the symbol comes first.** A definition asked by position needs the receiver's type, and both probes in the
  note were refused for it (`opaque_receiver`, `site_unrecoverable`). A definition asked as `Issue#closed?` is a
  read of the discovery tables. An agent usually holds a name, not a column.

A position is still needed for a local variable and for "which method does this call reach".

### WD3 — What `references` prints

- **Groups.** `bound` rows first, then unresolved rows grouped by reason code, then mentions. Each group header
  carries its total. Reason codes are ADR-136's, unchanged.
- **Budget.** `bound` rows and unresolved call-shaped rows (`site.*`, `surface.*`, `definer.*`) print one per
  line with the source line and a caret. Mention groups (`mention.*`) print their header and total only;
  `--mentions` lists them. On `redmine` a method averaged 109 call-shaped rows and 62 mentions, so listing mentions
  by default would cost more than the answer it accompanies.
- **Paging.** `--limit` and `--offset`, with the total in every header. Nothing is cut without saying so
  (ADR-113 WD4).
- **`foreign` rows** are counted in one line. They are the rows Rigor proved to be another method of the same name,
  which is the one thing grep cannot tell an agent.
- **No typing deadline by default.** The editor stops typing other files after 2 s. A command types every file that
  spells the name, and `--deadline SECONDS` restores the cut. Rows a deadline skipped are `world.incomplete`, as in
  the editor.
- **Disk only.** There are no open buffers, so `world.unsaved` cannot occur.

### WD4 — What `definition` prints

Every site of every candidate, as the specification requires of the editor
([`language-server.md`](../internal-spec/language-server.md) § "Definition"), each with its source line. A refusal
prints its reason from the closed list and exits `1`. `--overrides` adds the definitions in project descendants,
and says so when the includer set is open (`References::ReverseAncestry#open?`). This replaces a separate
`implementations` command: in Ruby "what implements this" is "what overrides this", and one command with one flag
keeps the open-set label next to the answer it qualifies.

### WD5 — Documents, exit codes, MCP

- **Text** is the default and its layout is not contract. **`--format json`** emits a document with
  `schema: "navigation/v0"`, outside the v1.0 contract until a consumer reads it, as `lens/v0` is
  ([ADR-126](126-cli-grammar-and-catalogue.md) WD2).
- **Exit codes:** `0` answered, including an answer with no `bound` row; `1` refused, with the reason on stderr and
  in the JSON document; `2` an ambiguous symbol; `64` a usage error.
- **MCP** gains `rigor_references`, `rigor_definition` and `rigor_symbols`, read-only, returning the JSON document
  ([ADR-33](33-mcp-server.md)).
- **Skill.** A user-facing `rigor-navigate` skill, triggered by an act ("about to rename, remove or change the
  signature of a method or class"), not by a question. That is the boundary
  [ADR-108](108-type-provenance-for-agents.md) WD1 drew for `rigor-type-oracle`. Its body says what an unresolved
  row is and that no count here licenses a deletion.
- **Slices.** #4178 (`definition`, the adapter and the symbol resolver), #4179 (`references`), #4180 (`symbols`),
  #4181 (MCP), #4182 (skill and manual), #4183 (WD6's held world).
- **Specification.** The binding text is a new `docs/internal-spec/navigation.md`, written with the first slice.
  This ADR records why.

### WD6 — Cost: cold per process, and where the warm path goes

One command builds the world and discards it. On `redmine` that is about 5.5 s for a definition and 12 s for
references; on `faraday`, under 3 s for both. A repeated definition request in one process costs about 1% of the
first.

- **Accepted for the first slices.** The same order as a cold `rigor lens` (ADR-113 § Consequences).
- **The warm path is `rigor mcp`.** A server process may hold one `LanguageServer::ProjectContext` for its
  navigation tools, revalidated against the disk on every request as the editor's is (#3634). That changes
  ADR-33's stateless dispatch for these three tools only, and is its own slice with its own measurement.
- **No daemon and no persistent index.** ADR-136 WD1 keeps the ledger without a name index, and the specification
  forbids persisting positions. Neither is reopened here.

## Rejected and deferred alternatives

| Candidate | Reason |
| --- | --- |
| Print only `bound` rows, as the editor does | Empty on `redmine`. The editor can afford it because a human sees the count message; an agent reads an empty list as "no callers". |
| A "probable" tier between `bound` and unresolved | A second, weaker verdict is new analysis with no red team behind it. ADR-136 rejected a confirm tier for rename for the same reason. |
| `rigor rename` | Local rename exists in the editor, but an agent already edits a local inside one `def` reliably. Method rename is gated on ADR-136 decision 3; a command would be a second path around that gate. Revisit when #3568 decides it. |
| `analyze --unused`, or reference counts in `rigor lens` | "Zero references" is the useful output, and with no `bound` rows on a Rails application it would be the output for every method. `rigor unused` keeps the class-level question; #3568 R4 owns the references lens. |
| `rigor doc` | ADR-113 WD4 leaves API prose to ZARD. `rigor lens SYMBOL` gives the contract. |
| A `rigor ide` namespace | WD1. |
| A separate `implementations` command | WD4. |
| Wait for a persistent index before shipping any command | The symbol forms of `definition` and `symbols` need no typing, and the cost of the rest is known. |

## Consequences

Positive:

- An agent gets every spelling of a name sorted by what it syntactically is, the calls Rigor can prove, and a
  reason for each one it cannot. That is more than grep gives and it claims no more than the engine knows.
- The unresolved reasons reach a reader who can act on them. `site.untyped-receiver` on 1753 rows is also a
  measure of where a project's types would pay.
- No new analysis, cache format or dependency.

Negative and carry-over:

- On a project like `redmine` the answer is long and mostly unresolved. The format has to earn its tokens, and
  whether it does is the first slice's acceptance question, checked against grep on the same task.
- Each invocation pays the cold world until the MCP slice lands.
- A third reader of the providers (after the editor and the MCP server) makes their LSP-shaped inputs (`uri`,
  UTF-16 positions, `notify`) a cost. The first slice puts a disk-backed adapter in front of them; it does not move
  the providers out of `LanguageServer`.

## Relationship to other ADRs

- [ADR-113](113-rigor-lens.md): shares the symbol grammar and its resolver (WD2), and the unfrozen-document rule.
- [ADR-136](136-references-and-rename.md): this ADR renders its ledger and reason codes and changes neither. Its
  rename gate stands.
- [ADR-33](33-mcp-server.md): three more read-only tools; WD6's held world amends its stateless dispatch when that
  slice is taken.
- [ADR-108](108-type-provenance-for-agents.md): the act-shaped skill boundary.
