# ADR-142 — Navigation commands for agents print the whole ledger, labelled

Status: **Accepted, 2026-12-23.**

Tracked in: #4178, #4179, #4180, #4181, #4182, #4183, #1080, #1084.

Grounding:
- [`docs/notes/20261223-agent-navigation-cost-and-yield.md`](../notes/20261223-agent-navigation-cost-and-yield.md):
  the cold cost and the share of `bound` rows on `faraday` and `redmine`.
- Two agent-facing command sets read as prior art: MoonBit's `moon ide`
  (<https://docs.moonbitlang.com/en/stable/toolchain/moonide/>) and `dotnet ide`
  (<https://github.com/nuskey8/DotnetAgentIde>), which is modelled on it.
- Three adversarial review rounds on [#4184](https://github.com/rigortype/rigor/pull/4184), which drove the
  providers and the ledger on fixtures and on both targets.
- Accepted by the maintainer on 2026-12-23.
- ADR-49 archetype: deliberative. Stakes: mid. The commands are additive, read-only and experimental, and add no
  analysis. What they could get wrong is presentation: a list an agent reads as complete when it is not.

## Context

A coding agent changing a Ruby method needs its definition and its callers. Today it greps. Rigor already computes
better answers, but only an editor can ask for them: `textDocument/definition` and `textDocument/references` are
reachable through `rigor lsp` alone, and only by a cursor position. As of 2026-12-23 no `rigor mcp` tool
navigates, and `rigor lens` maps files and takes no symbol ([ADR-113](113-rigor-lens.md) WD3, #1080).

`moon ide` and `dotnet ide` show the shape an agent uses well: a one-shot command, a target named by symbol or by
`file:line:column`, a terse answer with source excerpts, and JSON on request. Both sit on a compiler that resolves
every reference, so both print one list and call it the references.

Rigor cannot copy that last part. Its analysis is tuned against false positives, not for soundness, and
[ADR-136](136-references-and-rename.md) made the consequence a rule: a row is `bound` only when the method's family
is closed, and everything else is unresolved with a reason. Measured on 40 `def`s each, `bound` rows were 16 of 490
undecided-or-bound call rows on `faraday` (2% to 16% across draws) and none of 4361 on `redmine`. The editor shows
only `bound` rows and counts the unresolved ones in a message. A command that printed the editor's list would print
almost nothing on a Rails application.

## Decision

> **A navigation command is a second rendering of the answer the language server computes, and it prints all of
> it.** Every row the ledger holds is shown or counted under its verdict and reason. The command adds no analysis
> and no weaker tier, and never presents a list as complete: the agent decides what an unresolved row means, and
> Rigor says why it could not.

Three rules follow, and they are the test for any later command of this kind:

1. **Same bytes, same question, same answer.** For the same files on disk and the same position, the command and
   the editor read one computation. A difference between them is a bug, as a lens that disagrees with `check` is
   (ADR-113). A symbol asks a different question from a call position (WD2), and its answer is the one that
   computation gives for the class it names.
2. **Nothing an agent could mistake for proof.** A count of `bound` rows is never printed without the count of
   unresolved ones beside it. A feature whose useful form is "zero means unused" is not built on this ledger.
3. **Every answer says what the ledger cannot see**, in the text and in the JSON document, and above all when it is
   empty: a name built at run time (`public_send("export_#{kind}")` leaves no row), a caller outside the corpus (a
   gem, the framework), and a git-ignored file. "Empty" means no `bound` or unresolved row besides the target's own
   `def`. It is the most convincing wrong answer the command can give: of five sampled `redmine` methods in that
   state, the review found four live through a computed name.

## Working decisions

### WD1 — The command surface

Three top-level commands, experimental as `rigor lens` is:

| Command | Answers | Reads |
| --- | --- | --- |
| `rigor references TARGET` | every spelling of a method's name, by verdict | `References::Ledger`, through the references provider |
| `rigor definition TARGET` | the sites that define the target | the definition provider for a position; `Reflection::DefinitionAnswer.for_method` for a symbol |
| `rigor symbols QUERY` | declarations whose qualified name contains `QUERY` | the discovery fold; no typing |

`rigor lens` keeps the per-file and per-symbol map (ADR-113), and `rigor type-of` the type at a position. There is
no `rigor ide` namespace: `lens` and `type-of` are already top-level, and a namespace would either leave them
outside it or alias them.

### WD2 — Targets: a symbol first, a position second

- **Symbol.** `Foo`, `Foo#bar`, `Foo.baz`, resolved as ADR-113 WD3 resolves them: an exact qualified match wins,
  otherwise the candidates are listed and the command exits `2`. One resolver serves `lens`, `definition` and
  `references`.
- **Position.** `FILE:LINE:COL`, 1-based, columns counted as `rigor type-of` counts them.
- **Why the symbol comes first.** A definition asked by position needs the receiver's type, and one probe in the
  note was refused for it (`opaque_receiver`). A symbol names the class, so that step is gone. An agent usually
  holds a name, not a column.
- **A symbol is an exact class and a name, not a table key.** It is answered by
  `Reflection::DefinitionAnswer.for_method`, the lookup the editor runs once it knows a receiver's class, so
  `Sub#inherited` answers the ancestor's definition. `Reflection::DefinitionSites` alone is keyed by the declaring
  owner and would answer "absent" for an inherited or mixed-in method.
- **The two forms differ where the question does.** A call position does not name an exact class: the editor
  widens it to the overrides in project descendants, and refuses when `self` is unknown or the includer set is
  open. A symbol does neither unless asked (WD4). The two forms are required to agree only for a call on an exact
  receiver.
- **Names no `def` defines** (`attr_*`, `define_method`, `alias`). `definition` refuses them with
  `site_unrecoverable`, as the editor does at a call to one, and prints no partial site. `references` does not
  refuse them as a class: for such a name the command answers wherever the ledger would for a call at that class
  (calls to an `attr_reader` bind today), and refuses with the ledger's reason where it would.
- **A `references` symbol with a `def` is the cursor on that `def`.** Where the lookup finds a project `def`, the
  ledger is seeded from that definer's owner and side, so `Sub#inherited` seeds from `Base`. It is not seeded as a
  call would be: a call needs one closed definer first, and on `redmine` that refused all 400 methods the review
  sampled, where the cursor on each `def` answers.

A position is still needed for a local variable and for "which method does this call reach".

### WD3 — What `references` prints

- **Groups cover the ledger.** Every row has one of ADR-136 WD1's five verdicts, and every verdict has a place:
  `bound` rows first, definitions counted apart from calls; then `unresolved` rows grouped by reason code, whatever
  its prefix (`site.*`, `surface.*`, `definer.*`, `mention.*`, `pattern.*`, `world.*`); then one counted line each
  for `foreign`, `inert` and `other_name`. Each header carries its total, and the totals sum to the ledger's rows.
  Reason codes are ADR-136's, unchanged.
- **Files are listed beside the rows, not summed with them.** The files the scan could not classify, read or
  decode, and the binary files it skipped, are listed by path as the editor's log lists them. An unclassified text
  file also has `mention.unclassified-file` rows, so it appears in both places.
- **Budget.** `bound` rows and unresolved rows that are not mentions print one per line with the source line and a
  caret. A printed source line is cut at a fixed width, set in the specification: some matched lines in `redmine`
  are hundreds of kilobytes long. A `mention.*` group prints a fixed number of its first rows, set in the specification, and its total;
  `--mentions` lists the rest. On `redmine` a
  method averaged 109 call rows and 62 mentions, so listing every mention would cost more than the answer it
  accompanies.
- **A mention is never hidden when it is the evidence.** A `before_action :find_report` target has one
  `mention.symbol` row and a helper called only from a view has one `mention.template` row; in the review's
  `redmine` draw, 8 of 40 methods had a single mention and no call row. So a mention group is listed in full when
  the answer holds no `bound` or unresolved call or `super` row (the target's own `def` does not count), and no
  group is ever a bare count.
- **Paging.** `--limit` and `--offset`, with the total in every header. Nothing is cut without saying so
  (ADR-113 WD4).
- **`foreign`, `inert` and `other_name` rows** are the ones the ledger decided are not this method: another method
  of the same name, a keyword or prose word, a variable sharing the stem. `--verdict NAME` lists any of them, so
  an agent can check a decision it doubts. They are decided, not proven: ADR-136 WD3 reads `Known` as evidence.
- **No typing deadline by default.** The editor stops typing other files after 2 s. A command types every file that
  spells the name, and `--deadline SECONDS` restores the cut. Rows a deadline skipped are `world.incomplete`, as in
  the editor.
- **Disk only.** There are no open buffers, so `world.unsaved` cannot occur.

### WD4 — What `definition` prints

Every site of every candidate, as the specification requires of the editor
([`language-server.md`](../internal-spec/language-server.md) § "Definition"), each with its source line. A refusal
prints its reason from the closed list and exits `1`. For a symbol, `--overrides` adds the definitions in project
descendants, and says so when the includer set is open (`References::ReverseAncestry#open?`); a call position
already carries them where the editor's answer does, so the flag changes nothing there. This replaces a separate
`implementations` command: in Ruby "what implements this" is "what overrides this", and one command with one flag
keeps the open-set label next to the answer it qualifies.

### WD5 — Documents, exit codes, MCP

- **Text** is the default and its layout is not contract. **`--format json`** emits a document with
  `schema: "navigation/v0"`, outside the v1.0 contract until a consumer reads it, as `lens/v0` is
  ([ADR-126](126-cli-grammar-and-catalogue.md) WD2).
- **Exit codes:** `0` answered, including an answer with no `bound` row; `1` refused, with the reason on stderr and
  in the JSON document; `2` an ambiguous symbol; `64` a usage error; `70` a crash, as `rigor lens` defines them
  ([`lens.md`](../internal-spec/lens.md)).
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

- **Accepted for the first slices.** A cold `rigor lens` costs a full `check`, 31 s on `redmine` (ADR-113
  § "Amendment 2026-10-15" and § "Amendment 2026-11-04").
- **The warm path is `rigor mcp`.** A server process may hold a `LanguageServer::ProjectContext` for its
  navigation tools. [`mcp.md`](../internal-spec/mcp.md) requires any cross-call cache to invalidate on file
  changes, and the editor's per-request check (#3634) is not enough for that: it covers the file listing, the
  signature files and what plugins read, while the configuration, the lockfiles, `pre_eval:` contents and bundled
  signatures are compared only by a save round, which `rigor mcp` does not have. So on every call the held world
  does what a save round does: it reloads the configuration and compares the world key
  (`WorldWatch.world_key`). It is keyed by the resolved configuration path. That changes ADR-33's
  stateless dispatch for these three tools only, and is its own slice with its own measurement.
- **No daemon and no persistent index.** ADR-136 WD1 keeps the ledger without a name index, and the specification
  forbids persisting positions. Neither is reopened here.

## Rejected and deferred alternatives

| Candidate | Reason |
| --- | --- |
| Print only `bound` rows, as the editor does | Empty on `redmine`. The editor can afford it because a human sees the count message; an agent reads an empty list as "no callers". |
| Answer a symbol from `Reflection::DefinitionSites` directly | WD2: it is keyed by the declaring owner, so an inherited method reads as absent. |
| A "probable" tier between `bound` and unresolved | A second, weaker verdict is new analysis with no red team behind it, and ADR-136 WD9 makes a verdict's completeness something gates establish, not review. |
| `rigor rename` | Local rename exists in the editor, but an agent already edits a local inside one `def` reliably. Method rename is gated on ADR-136 decision 3; a command would be a second path around that gate. Revisit when #3568 decides it. |
| `analyze --unused`, or reference counts in `rigor lens` | "Zero references" is the useful output. Zero `bound` rows is the answer for nearly every method of a Rails application, and zero rows of any kind is rare but still wrong (rule 3). `rigor unused` keeps the class-level question; #3568 R4 owns the references lens. |
| `rigor doc` | ADR-113 WD4 leaves API prose to ZARD. `rigor lens SYMBOL` gives the contract. |
| A `rigor ide` namespace | WD1. |
| A separate `implementations` command | WD4. |
| Wait for a persistent index before shipping any command | `symbols` needs no typing, and the cost of the rest is known. |

## Consequences

Positive:

- An agent gets every spelling of a name sorted by what it syntactically is, the calls Rigor can bind, and a
  reason for each one it cannot. That is more than grep gives and it claims no more than the engine knows.
- The unresolved reasons reach a reader who can act on them. `site.untyped-receiver` on 1753 rows is also a
  measure of where a project's types would pay.
- No new analysis, cache format or dependency.

Negative and carry-over:

- On a project like `redmine` the answer is long and mostly unresolved. The format has to earn its tokens, and
  whether it does is #4179's acceptance question, with a stated pass condition against grep on the same task.
- Each invocation pays the cold world until the MCP slice lands.
- A third reader of the providers (after the editor and the MCP server) makes their LSP-shaped inputs (`uri`,
  UTF-16 positions, `notify`) a cost. An adapter in front of them is not enough for `references`: the provider
  returns only `bound` locations and sends the rest as log lines. It gains a way to return its `Ledger::Result`, a
  deadline argument and an entry by definer, and stays in `LanguageServer`.

## Relationship to other ADRs

- [ADR-113](113-rigor-lens.md): shares the symbol grammar and its resolver (WD2), and the unfrozen-document rule.
- [ADR-136](136-references-and-rename.md): this ADR renders its ledger and reason codes and changes neither. Its
  rename gate stands.
- [ADR-33](33-mcp-server.md): three more read-only tools; WD6's held world amends its stateless dispatch when that
  slice is taken.
- [ADR-108](108-type-provenance-for-agents.md): the act-shaped skill boundary.

## Amendment 2026-12-24 — `references` rows carry no caret, and rule 3 names implicit calls

Grounding: the measurements and review on [#4203](https://github.com/rigortype/rigor/pull/4203).

**A1 — A `references` row is its position and its source line, with no caret.** WD3 gave each listed row a
caret under the name. #4179 set a test for that line: for a method with over 100 call rows, the output must be
no larger than `git grep -nw` cut at the same width. On `redmine`, `Issue#visible?` printed 23,138 bytes against
grep's 17,178; the 187 caret lines were 6,646 of them. Without them, and with A2's item added, it prints 16,583.
The row already prints `LINE:COL`, the name's byte column in the file, so an agent that needs the place has it.
`rigor definition` keeps the caret [`navigation.md`](../internal-spec/navigation.md) § "Output" gives it: it
prints a handful of sites, not hundreds.

**A2 — Rule 3's statement has a fourth item: a call that does not spell the name.** The ledger reads spellings,
so `Foo.new` leaves no row for `initialize`, nor `x.()` for `call`, interpolation for `to_s`, `for` for `each`,
`&x` for `to_proc`, or pattern matching for `deconstruct` and `deconstruct_keys` (ADR-136 WD6's name-implicit
closure). Review found `rigor references 'Order#initialize'` answering no calls and nothing unresolved with
`Order.new(1)` in the same file. Every answer now names this beside the other three.
