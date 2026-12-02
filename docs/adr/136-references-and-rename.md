# ADR-136 — References and rename read one name ledger, and rename refuses unless the ledger is closed

Status: **Accepted, 2026-12-02.**

Tracked in: #2730, #3565, #3566, #3567, #3568, #3549, #3550, #3560, #3561, #3562, #3493.

Grounding:
- The v0.5.0 design record for #2730, `docs/notes/20261202-v050-design-rename.md`: two independent proposals,
  a cross-critique, a synthesis, an adversarial red team (24 fixtures, 20 attack rows, each break shown by
  running Ruby before and after) and the revised synthesis this ADR is written from.
- The definition record for #143, `docs/notes/20261202-v050-design-definition.md`, section
  "Consequences for #2730 (proposed ADR-136)", which states what this ADR must absorb from the definition red team.
- The maintainer ratified the four #2730 decisions on 2026-12-02, as recommended. They are quoted in § Decision.
- ADR-49 archetype: deliberative. Stakes: high. A wrong rename breaks a correct program without a diagnostic,
  and the refusal rules decide the false-positive envelope of every editor feature built on the ledger.

## Context

`rigor lsp` has no `textDocument/references`, no references lens and no `textDocument/rename` (#2730). A rename
that edits the call sites it resolved and skips the rest breaks the program at every skipped site. In the editor
that is the false positive AGENTS.md weighs most heavily, and it need not raise: the red team's
`method_table_enumeration` fixture changes its output silently.

Two facts shape the decision:

- **The analysis is tuned against false positives, not for soundness.** Definition discovery has known gaps, and
  a type the engine infers is not a proof of the receiver's class (#1220, #2925, #3343).
- **A refusal table written by review is incomplete.** Two proposals, two critiques and a synthesis reviewed the
  first draft of the refusal rules. A red-team round then found 20 shapes it would have renamed wrongly. None of
  them held a computed name, so the computed-name default protected against none. Completeness is therefore an
  empirical property with its own gates (WD9), not something a further review establishes.

## Decision

**Criterion.** A rename is offered only when every place the project's files spell the name has a positive
classification, every definition of the family is in hand, and no listed taker of a name or of code can reach
the family with something the source does not fix. Anything else is a refusal that names its reason and its
sites. A missing classifier arm is a refusal, never a miss.

Three things follow:

1. **The refusal list and `references` are the product.** The edit is a thin policy over them.
2. **The refusal table is expected to grow.** A new break class adds a fixture to the must-not-break corpus and a
   row to the table; it does not amend this ADR.
3. **The method-rename table of WD4 is this ADR's draft.** It enters the binding internal spec only with the
   slice that implements it (R5b).

The maintainer's four decisions on #2730, quoted from the ratification record:

> 1. Names or code the analysis cannot narrow (`send(x)`, `define_method(x)`, `eval(x)` on an untyped receiver)
>    make the rename refuse. There is no confirm tier and no config key.
> 2. Method rename is deferred past v0.5.0. v0.5.0 ships R0–R3: the ADR with its must-not-break corpus,
>    local-variable rename, the occurrence scan, and references with unresolved reasons.
> 3. Method rename is built in v0.6 only if all three hold: the census shows at least 5% of `def`-defined
>    families renamable on most targets; every corpus fixture is handled; and a second red-team round on the
>    implemented predicate finds no High break. Otherwise the rename half of #2730 closes at "references plus a
>    refusal report".
> 4. Split #2730 so that its v0.5.0 part (R0–R3) can close on its own. The lens and the refusal-spec criteria
>    (R4, R5b) move to a follow-up issue.

Decision 3's third condition is read with two residuals named in advance (WD3, "Stated residuals"): a break that
reduces to `r3b` or to the `mp` residual is a known limit of this ADR, not a new High break. Any other High break
fails the condition. The maintainer ratified this reading on 2026-12-02, together with this ADR's acceptance.

### WD1 — The ledger

`Rigor::References` (`lib/rigor/references/`, no LSP types) builds, for one name, a row for every occurrence:
path, content digest, the byte range of the name token, a syntactic shape, a verdict (`bound`, `foreign`,
`inert`, `other_name`, `unresolved`), the target `SymbolId`s spelled as ADR-46 spells them, and for an
unresolved row a reason code of WD4.

Three tiers, each computed on demand and in cost order:

| Tier | What | Keyed by |
| --- | --- | --- |
| 0, candidates | A byte search for the stem over the corpus, then WD6's identifier-boundary scan | nothing; recomputed |
| 1, shape | One Prism walk per candidate Ruby file; syntax decides the verdict where it can | the file's content digest |
| 2, typed verdict | Call-shaped rows, `super` rows and reflective mentions on a receiver only | WD7 |

There is no persistent name index. Only files that spell the name are read.

**The corpus** is every text file under the project root, dotfiles included, outside `VENDOR_DIRS`
(`lib/rigor/analysis/reachability/project_files.rb`) and outside git-ignored paths. It is wider than `paths:`
(ADR-102 WD7), because the master globs miss an extension-less executable and a `Rakefile` (red-team A4). Each
file has one kind: Ruby (by extension, basename or a `ruby` shebang), RBS, template (word-scanned:
`mention.template`), or other text (word-scanned: `mention.unclassified-file`). Stated limits: a git-ignored file
the program reads, and a file outside the root.

The walk knows where names are, not what a spelling means. Reflective spellings come from ADR-132's seam, lexical
owners from `DeclarationWalk`, and definers from #143 (WD8).

### WD2 — The family

`F(n)` is the override-connected component of the definer under the cursor: H is the ancestors and project
descendants of every class or module in F, and F is the classes in H that define or declare `n` on that side,
taken to a fixpoint. An ancestor that does not define `n` does not pull its other descendants in; the wider
reading renames every model's `title` through a shared `ApplicationRecord`. A call that could reach two
components is `site.split-receiver`. A `module_function` or `extend self` method has both sides in one family.

**Owners come from `Reflection.method_definers`, after #143 S0's fold-copy fix.** On the singleton side, a hit
can name the extender of a `module_function` module as owner, where Ruby's owner is the module
(`Redmine::Thumbnail.shell_quote` against `Redmine::Utils::Shell`). A family computed from that owner is the
wrong family. The must-not-break corpus holds the shape.

### WD3 — Verdicts

**Reverse ancestry, and when it is open.** #2730 builds `descendants`, `includers` and `extenders` as a fold over
the bundles #143 exposes. A module's includer set is **open** when the module carries
`ENVELOPE_OBJECT_EXTENDED_MARK`, when some `include`, `prepend` or `extend` names it as a constant argument on a
receiver that is neither a constant nor lexical `self`, or when such a call has a non-constant argument that
could be it. An argument typed as a finite set of module singletons narrows this to those modules.

**One fact, one reader.** "The set of mixins is unknown" (definition, from the hook entries and the `"?"` mark)
and "the includer set is open" (this ADR, from the mixin calls) are one fact about the same programs. R3's
open-includer-set computation is its single reader. Once R3 lands, #143's off-chain candidates read it and the
hook approximation goes. Until then a spec pins that both readers agree on the definition fixtures `h5`, `h6`,
`h7`, `h7b` and `ty2`.

**A definition outside the family** is proven outside H only when its owner is a class unrelated to H, or a
module whose includer set is closed and holds no class related to H. It is then a foreign definer. Otherwise it
is `definer.unowned`.

**A call-shaped row** (a call, a safe-navigation call, an attribute or compound write, a multiple-assignment
target) has the receiver class set RT: each receiver class with its project descendants. For implicit `self` in
a module body, RT is the module's includers and extenders with their descendants when the includer set is
closed, and the row is `site.open-mixin-self` when it is open.

- **bound** iff every lookup from RT lands in F, at least one does,
  `Reflection.method_definers(...).closed?` holds, and no WD4 refusal applies to the row;
- **foreign** iff the first definer on the receiver's chain exists outside F, no descendant defines `n` in F, the
  chain is untruncated, no unnamed mixin sits ahead of that definer, and no module in F has an open includer set;
- **unresolved**, with a reason, otherwise.

**`Known` is evidence, never proof.** ADR-119's `Known` says the tables hold one definer and nothing they record
contradicts it; it does not say no other definer exists (A4 of the amendment #143 makes to ADR-119).
`closed?` is `Known` with no taint and no block or unattributed definition of the name. This ADR reads
`closed?` as one refusal condition among its own, never as "the read is closed, therefore the family is whole".
Each counterexample the definition red team built on a `Known` set is refused here by a named reason of WD4,
read from the corpus and not from `closed?`, and its fixture joins the must-not-break corpus (WD9). R3's bound
verdict reads `closed?` too, so a reference list does not present a tainted site as resolved.

**Stated residuals.** Two counterexamples cannot be refused from the tables:

- **`r3b`**: a project entry of H is a reopened library module. `definer.library-owned` reads every entry of H,
  not only the owner; without a dependency scan the reopening is invisible.
- **The `mp` residual**: a library patches a core module and ships no signature. With the plugin or RBS present,
  `external.declares` refuses it; without them it is invisible.

**A `super` row.** Every `super` inside a `def n` is a call of `n` whose lookup starts past the definer. Prism
gives it no name field, so the walk emits it from the enclosing `def`. It is bound when it lands in F, foreign
when it lands outside, and `site.forwarding-super` when it reaches a `method_missing` or nothing.

**Downgrades.** A typed verdict in either direction becomes unresolved when the receiver has a `Dynamic` or `top`
member or is lower-bound typed, when `self` is unknown, when a plugin tier answered the call, or when the receiver
is rooted at a local written inside a loop, block or lambda of the same `def` (`site.fragile-flow`). The ledger
asks `ResolutionChain` and the candidate set; it does not re-run the call ladder (#3358).

### WD4 — The refusal table (draft; binding with R5b)

Every code has a runnable witness (WD9 gate 2). The full table, with each code's source and fixture, is in the
research note.

| Group | Codes | Refuses when |
| --- | --- | --- |
| D, definitions in hand | `definer.kind`, `definer.unowned`, `definer.outside-analysis`, `definer.computed-on-family`, `definer.computed-untyped` (global), `definer.reads-own-name`, `definer.top-level`, `definer.library-owned`, `surface.open`, `surface.incomplete-hierarchy`, `name.protocol`, `name.interface-member` | A definer is not a plain lexically-owned `def`; a `def n` is not proven outside H; a surface writer takes a computed name; a body reads `__method__`; an entry of H is not project-owned; a class in H carries an open-world mark; the hierarchy is truncated or a module in F has an open includer set; `n` is a name Ruby or a library calls unspelled, or an interface member |
| E, nothing outside calls it | `external.declares`, `external.unknown-ancestor`, `external.framework-facing`, `external.no-visible-caller` | A non-project declaration or an unknown external entry is on a chain in H; a public definer sits under a non-project ancestor outside the exempt set; no row is bound |
| T, every spelling accounted for | `site.*` (untyped, unknown self, lower bound, unresolved class, split receiver, forwarding receiver, forwarding super, open mixin self, plugin-answered, fragile flow, paired accessor); `mention.*` (reflective, to-proc, symbol, string, string-eval, comment-code, template, unclassified-file, unparsed, rigor-config, unclassified); `pattern.constructs-name` | A call-shaped row WD3 could not type, or a spelling of `n` that is not a bound call: a literal name given to a name-taker, a symbol, label or key, a code-shaped string or comment segment, a word in a template or unclassified file, an interpolated symbol whose skeleton can spell `n` |
| B, computed names and code | `dispatch.computed-on-family`, `dispatch.computed-untyped` (global), `eval.computed-code` (global) | WD5 |
| N, the new name is free | `new-name.invalid`, `new-name.protocol`, `new-name.taken`, `new-name.in-use`, `new-name.shadowed`, `edit.not-isomorphic` | `m` is not a method identifier or is a protocol name; H already defines `m`; `m` has a bound or unresolved row; a local shadows it at a bare call; the re-parse differs beyond the names |
| W, the world and the client | `world.unsaved`, `world.moved`, `world.incomplete`, `world.cold`, `client.cannot-apply` | A buffer is unsaved; the token moved twice; a candidate file is unclassified or a budget stopped; the context is cold; the client lacks `documentChanges` or annotation support |

A gemspec project gets the `external.packaged-api` annotation (`needsConfirmation`) on a method of any
visibility: callers and overriders outside the workspace are not renamed. It is a disclosure, not a barrier.

Inert, and not refused: a comment with no code-shaped segment, a prose word inside a string or a regexp, a
heredoc tag, and an ivar, cvar or gvar of the same spelling. Stated limits: a code consumer no list names, and a
callee that reads the caller's frame label.

**Local variables and block parameters** have their own provider and table (`local.reflective`,
`local.keyword-parameter`, `local.named-capture`, `local.implicit`, `local.new-name-*`, `local.would-shadow-call`,
`local.rebinds`), on Prism and `LocalBinding` alone. Stated limit: a callee that reads a block's `Proc#binding`.

### WD5 — Computed names and computed code

A **name-taker** takes a method name; a **code consumer** takes Ruby source. Four roles, each read as a
*may*-consumer, so a wrong classification only refuses more:

| Role | Members | Declared in |
| --- | --- | --- |
| Invokers and handle chains | the `send` family, `method` / `instance_method` chains, `bind_call`, `&expr` | ADR-132's seam |
| Name consumers | `respond_to?`, the `*method_defined?` family, bare handles including `singleton_method`, `enum_for`, `to_enum`, `inject`, `reduce`, `try`, `to_proc` on a non-literal Symbol | a new `NAME_CONSUMERS` role in ADR-132 WD4 |
| Surface writers | ADR-132's definers, aliasers and visibility setters, plus removers, `attr_*`, the delegator macros, and `Struct.new` / `Data.define` with a non-literal member | ADR-132 WD4 |
| Code consumers | the string evaluators, `Binding#eval`, `ERB.new`, `RubyVM::InstructionSequence.compile*`; gem engines through a plugin fact | ADR-132 WD4 and a new `CODE_CONSUMERS` role |

**The role closure check.** A spec derives from the pinned core RBS every method with a parameter typed
`interned` and fails on one in neither a role nor a declared not-a-method-name table. Derivation checks the list
and cannot be the list: RBS types the operands of `private`, `public`, `protected`, `module_function` and
`inject` without `interned`.

**The name ladder.** A taker whose name no literal fixes is settled as unrelated only by the first rung that
proves it cannot reach F: a typed receiver whose class defines its own `send`; a typed receiver disjoint from H;
a public-only taker against an all-private F; an argument typed as a finite constant set without `n`; an
interpolation whose skeleton cannot spell `n`; the unmodified name parameter of the enclosing `method_missing`.
What is left refuses: `…computed-on-family` when the receiver meets H, `…computed-untyped` otherwise. An
implicit-`self` taker in an opaque block, or a surface writer in a class body, lexically inside class C counts as
on-family for C's cone as well as untyped.

**The code ladder.** A plain literal's whole words are `mention.string-eval` rows; so are the words of a finite
set of constant strings. Anything else, an interpolated heredoc included, is `eval.computed-code`. No receiver
rung exists for code.

**The three global codes refuse** (decision 1). An opt-in is not considered before gate 7 has passed; if it is
considered then, its shape is a reviewed list of sites in `.rigor.yml`, not a switch.

### WD6 — Three closure invariants

- **Byte coverage.** Every identifier-boundary match of the stem in a corpus file, and every symbol or string
  literal whose value is the name, lies in exactly one row. The matches come from a regexp scan that shares no
  code with the Prism walk. Identifier characters are `[A-Za-z0-9_]` and every byte of 0x80 or above; a match
  after `@`, `@@` or `$` is a row of another name.
- **Node-kind closure.** A spec fails on a `Prism::Node` class with a name-bearing field that is in neither the
  classified nor the declared-irrelevant table. A twin covers the `depth` and `locals` kinds for locals.
- **Name-implicit closure.** A third table lists each node kind that calls a method without spelling it.
  `SuperNode` and `ForwardingSuperNode` imply the enclosing `def`'s name; every other entry implies fixed names
  (`.()`, index writes, interpolation, splats, `for`, `when`, patterns, operator writes), each of which must be in
  the protocol table.

Byte coverage cannot see a name the source never spells. That is WD5's job.

### WD7 — Freshness

`ProjectContext#generation` is never a key: a round that notices changed inputs re-baselines without bumping it.

- Tier 1 rows are a pure function of one file's bytes, the target Ruby version and the scan's schema version.
- Typed rows for `references` and the lens are valid under the one world token #3493 exposes.
- **Rename reads no stored typed verdict.** It requires clean buffers, reads the token, recomputes every
  candidate file's typed verdict, and reads the token again; if it moved, it retries once, then answers
  `world.moved`.
- A `didChange` for any document queued behind a `references` or `rename` request answers `ContentModified`.

Known limit, closed or stated by M6: an input a plugin reads outside the fingerprint may not move the token.

### WD8 — Dependencies

- **ADR-132 (accepted; #3549, S0 #3550).** Only R5a and R5b need it: its seam and `Spellings` table
  (S0), the additive `NAME_CONSUMERS` and `CODE_CONSUMERS` roles, removers beside the aliasers, and the role
  closure spec. `references`, the lens and local rename recognise no reflective spelling and do not depend on it.
- **#143 S0 and S2 (#3560, #3562), for R3.** The candidate set with the existence-based `:site` answer and the
  fold-copy fix; `Reflection.method_definers` with `SymbolId` targets and `closed?`; `DefinitionSites` with the
  contributor rule; and the fold view of per-file bundles, which R3 folds into reverse ancestry.
- **R1 does not wait on #143.** Local rename reads Prism alone. It shares `LocalBinding` with #143 S1 (#3561),
  and whichever lands first introduces it.
- **The pinned CRuby tree.** R5a generates the protocol table from `references/ruby`, read-only, as the builtin
  catalog extraction does, with a hand-kept convention list beside it and a drift spec.

### WD9 — Gates

Review cannot establish completeness, so two gates bound the risk without removing it: the must-not-break corpus
(gate 1) and a red-team round on the implemented predicate (gate 7).

| # | Gate | Checks | Slice |
| --- | --- | --- | --- |
| 1 | **Must-not-break corpus** | Each fixture is a program and the edit an incomplete predicate would emit. (a) Ruby alone: the two differ. (b) The predicate refuses, or emits an edit under which Ruby's output is unchanged. The corpus only grows. | (a) R0, (b) R5b |
| 2 | Witness per code | Each reason code has a fixture refused with it; with the reason stubbed off, the rename is offered and Ruby shows the break | R5b |
| 3 | Execute-both, accepted | Every offered rename on a runnable fixture leaves Ruby's output unchanged, frame labels aside | R1, R6 |
| 4 | Parse isomorphism | The re-parse of an edited file equals the original with names substituted at the edit sites | R1, R6 |
| 5 | n→m→n | Returns the original bytes; a shorthand a local rename expanded stays expanded | R1, R6 |
| 6 | Check-before equals check-after | `rigor check --no-baseline` reports the same diagnostics, with `m` read back as `n` | R6 |
| 7 | **Second red-team round** | An independent adversarial round on the implemented predicate finds no High break outside the stated residuals; every break joins gate 1 | Entry criterion of R6 |
| 8 | Suite differential | Sampled closed families on survey projects leave the suite's result unchanged; attached to the PR | R6 |

**The corpus at R0** is the red team's 24 fixtures and v1's eight witnesses:

- 21 fixtures must refuse.
- Three are exceptions: A4 (Ruby outside the globs) is a complete edit, because WD1 reads those files as Ruby; A8
  (a private hook overridden downstream) carries the `external.packaged-api` annotation; A13 (a callee reading
  the caller's frame label) is a pinned known limit.
- v1's eight (`keyword_label_reader`, `own_name_read`, `string_outside_sink`, `string_to_inject`,
  `vcall_parens_involution`, `concat_built_name`, `method_table_enumeration`, `registry_default_name`) must
  refuse.

The definition red team's closed-set counterexamples (`h1`, `h3`, `h5`, `h6`, `ty2`, `D8`, `es`, `g1`) and the
singleton-extender shape of WD2 join it as must-refuse; `r3b` and `mp` join it as pinned residuals.

### WD10 — Surface

- **`references`** returns the bound rows, plus the definers on `includeDeclaration`; a bound `super` row is a
  reference at the keyword. Unresolved rows are never in `Location[]`. They are counted in one
  `window/showMessage` per symbol and token, with the unclassified files that mention the name, and listed in
  `window/logMessage`.
- **The lens** shows "N references" and "M unresolved", default off until M9.
- **`prepareRename`** answers `{range, placeholder}` or `RequestFailed` (-32803) whose message is the first reason
  and its first sites, global blockers first, with the full `{code, sites}` list in `data`. Until R6, a method
  target answers its refusal report and never an edit.
- **`rename`** recomputes and does not trust `prepareRename`. It edits name tokens only, as one
  `TextDocumentEdit` per file with the buffer's version. Templates, other text files and `.rigor-baseline.yml` are
  never edited.

## Slices

Each slice is one PR. #2730 closes at R3 (decision 4); #3568 carries R4 onward and the method-rename gate.

| # | Slice | Depends on | In v0.5.0 | Issue |
| --- | --- | --- | --- | --- |
| — | ADR-132 S0: the seam, `Spellings`, the matrix and the ratchet | — | Yes | #3550 |
| — | #143 S0–S2: the candidate set and `:site`, the provider with locals, the fold view | — | Yes | #3560, #3561, #3562 |
| — | The world token | — | Yes | #3493 |
| R0 | This ADR, and the must-not-break corpus with gate 1(a) | — | Yes | this PR |
| R1 | Local-variable and block-parameter rename, with the local table in `language-server.md`; a red-team pass in its review | none (Prism alone) | Yes | #3565 |
| R2 | `References::OccurrenceScan`: WD1's corpus and tiers 0–1, and WD6's invariants | R0's fixtures | Yes | #3566 |
| R3 | The family, reverse ancestry with open includer sets, WD3's verdicts with `super` rows, and partial, labelled `textDocument/references` | R2; #143 S0, S2; the world token | Yes, if #143 S0–S2 land in v0.5.0; else v0.6 | #3567 |
| R4 | The references lens with the extension middleware, default off | R3; #3493 | No | #3568 |
| R4b | Harvest through `on_file_indexed` | R4; M9 | No | #3568 |
| R5a | The generated protocol table, the convention list and the role closure spec | ADR-132 S0 | No | #3568 |
| R5b | The full predicate, `tool/rename_census.rb`, and the method table in `language-server.md`; gates 1(b) and 2 | R3; R5a | No, v0.6 | #3568 |
| — | **Decision gate**: the maintainer reads the census and M1 against decision 3 | R5b | — | #3568 |
| R6 | Method rename for `def`-only families; gates 3–6 and 8 | the decision gate; gate 7 | No | #3568 |
| R7, R8+ | `sig/` and effects-key edits; then one arm per PR in sole-blocker order | R6 | No | issue to be filed |

If decision 3 fails, R6 and later are not built, and #3568 records method rename as deferred with
the census numbers. Under the ratified default that is the likely outcome: strict refusal left 0% of families
renamable on five of six projects before the red-team folds.

## Open measurements

All are columns of `tool/rename_census.rb` (R5b) on private copies of ten survey targets; the research note gives
each exact procedure.

| # | Measures | Decides |
| --- | --- | --- |
| M1 | Provenance, narrowability, runtime hits and census of the residual computed sinks | Whether an opt-in is ever considered |
| M2 | The yield of each name-ladder rung | Whether strict rename exists outside one project |
| M3 | A sample of zero-bound-row methods, adjudicated | `external.no-visible-caller`: keep, narrow, drop |
| M4 | Families with a core or stdlib ancestor that calls by name | The form of `external.framework-facing` |
| M5 | Implicit `self` in opaque blocks | Whether a self-preserving-block rung is worth building |
| M6 | Whether a sibling save and a plugin-read input move the token | WD7's known limit |
| M7, M8 | Foreign verdicts the WD3 conditions now block; typed verdicts on fragile flow | The cost of those conditions |
| M9 | Save-round cost of harvesting, and demand-typing latency | R4b, and the lens default |
| M10, M11 | Sole-blocker counts of four refuse-leaning rules; family sizes | Which rule to narrow first; a "duck family" arm |
| M12–M18 | Computed surface writers; code consumers; non-Ruby text; code in comments; the generated protocol table; `super` rows; open includer sets | The cost of each red-team fold, and whether `mention.comment-code` stays a refusal |

## Rejected alternatives

| Alternative | Why not |
| --- | --- |
| Rename the resolved sites and skip the rest | The silent miss this ADR exists to prevent |
| Rename every same-named token | Renames unrelated classes' methods |
| Confirm by default on computed names, or a config key | Decision 1. A dialog on every rename is not read; loosening a strict default later is additive, tightening a confirm default takes a rename away |
| Treat `closed?` (or `Known`) as proof the family is whole | The definition red team built `Known` sets Ruby contradicts (WD3) |
| A resolved-call index recorded by the typing path | The ladder returns a type, not a callee (#3358), and a call nothing typed is lost |
| A stored index keyed on `generation` or `(uri, version)` | `generation` does not move on a re-baseline (WD7) |
| Trust the discovery tables for completeness | Turns the discovery gaps into silent misses |
| The wide family (every descendant of a shared project ancestor) | WD2 |
| Offer method rename on a table accepted by review | 20 breaks in a table five documents had reviewed |
| A hand-kept protocol table; roles derived from RBS alone | Five misses in one round (A6); RBS misses the visibility setters and `inject` |
| Refuse on a callee that reads the caller's frame | Global, for a difference in diagnostic text a rename is meant to make |
| Refuse a gem's private method that a public one calls | Refuses nearly every private method of every gem; the annotation discloses it instead |

## Consequences

- **Positive.** A missing classifier arm is a refusal, never a miss. One table of reasons serves the spec, the
  refusal message and the census. Break classes are pinned by fixtures Ruby checks. `references`
  ships in v0.5.0 if #143 S0–S2 land in it, with its incompleteness stated rather than hidden.
- **Negative.** Method rename is refused for most methods of most projects, and may never be offered. The red-team
  folds are unmeasured (M12–M18); three of them could each refuse most methods.
- **Negative.** The occurrence scan is one more traversal, the `foreign` verdict is a third reader of the
  resolution chain, and the protocol table is one more generated catalog to keep in step with CRuby.
- **Carry-over.** The two stated residuals (`r3b`, `mp`) stay limits until a dependency scan or a signature
  supplies the fact. Local rename has not been red-teamed; R1's review carries one pass.

**Binding text.** This ADR changes no spec text now. `docs/internal-spec/language-server.md` gains the local
table with R1, the `references` contract with R3, and the method table with R5b, each in the slice that
implements it, so the spec never states behaviour the server lacks.

## Relationship to other ADRs

- [ADR-119](119-discovery-fact-certainty.md): `Known` and the candidate set. The amendment #143 makes to it
  states that `Known` is necessary and never sufficient for an editing reader.
- [ADR-132](132-reflective-call-view.md): the seam every name-taker and code consumer is read through; this ADR
  adds two roles and removers to its WD4.
- [ADR-46](46-incremental-dependency-graph.md): the `SymbolId` spelling of row targets.
- [ADR-102](102-unused-code-reachability-report.md): WD7's reference corpus, wider than the analysis corpus,
  which this ADR widens again to every text file.
- [ADR-126](126-cli-grammar-and-catalogue.md): a later `rigor references` command.
- [ADR-5](5-robustness-principle.md): a refusal is the conservative answer when the facts are not in hand.
