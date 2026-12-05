# #143 go-to-definition: a projection over discovery facts and an ADR-119 amendment

Status: design record. The decisions in § "Decisions ratified 2026-12-02" were ratified by the maintainer; everything
else is a research note with no design commitments. Code was read at `origin/master` `56b1b2e9f` (Rigor v0.4.9) on
2026-12-02, with #3530 (the LSP request scope) treated as landed. Every `file:line` below is at `56b1b2e9f`.

Related notes: [v1.0 horizon and v0.5.0 roadmap](20261202-v050-design-horizon.md),
[incremental read ledger](20261202-v050-design-incremental.md),
[mutable-value floor](20261202-v050-design-mut.md), [references and rename](20261202-v050-design-rename.md),
[RbsDispatch](20261202-v050-design-rbs-dispatch.md),
[context-free return measurements](20261202-v050-design-callee-summary.md).

## How this was produced

Two independent consults (Opus 5.5 at xhigh effort and Fable 5.2) each proposed a design and critiqued the other's.
A Fable synthesis at xhigh effort reconciled them and ran its own probes; a measurement pass settled the
disagreements on two private corpora (Appendix A); an adversarial red team (Opus 5.5) attacked the synthesis with
runnable fixtures (Appendix B); a v2 synthesis folded in the red team. The programme changed nothing in the repository; it
filed issues for the engine defects and slices it found (§ "Slices"). The probe scripts, fixtures and raw runs were scratch and are not preserved; the fixtures
are described well enough to re-create in the witness spec.

Corpora: private copies of mastodon (1,367 files) and redmine (364 files). Ground truth is a Ruby oracle on a booted
redmine copy (`Method#owner`, `Method#source_location`); mastodon has none, because its gems are not installed.
Fixture truth comes from a child Ruby 4.0.5. Tags: **[V]** verified by the synthesis; **[M]** the measurement pass;
**[R]** the red team's run; **[P]** a consult's own claim; **[I]** inferred.

## Decisions ratified 2026-12-02

#143 carries `ready-for-human`, so three calls were the maintainer's. All three were ratified:

1. **Definition is a projection over the request's discovery fold and def handles, not the standing symbol index
   the issue text asks for.** Nothing is persisted.
2. **Definition answers on a candidate set that is not closed**, as a list or a single location under the list
   rules below. Closed-only would answer 79% of project-defined self calls on mastodon and 26% on redmine.
3. **Namespace lists are not capped.** A namespace declared in 123 files (`Redmine`) answers 123 locations.

They are to be recorded in the internal-spec section and the ADR-119 amendment when those land. The roadmap that
places #143 in v0.5.0 is in the [horizon note](20261202-v050-design-horizon.md).

## Summary

- Build `textDocument/definition` from a **candidate-set read** on [ADR-119](../adr/119-discovery-fact-certainty.md)'s
  resolution chain, **`Reflection::DefinitionSites`** (a key to byte ranges in its declaring files), and a
  **`DefinitionProvider`** with a local, a syntactic and a typed lane.
- No new ADR. The provider is a section of `docs/internal-spec/language-server.md`; the read is a dated amendment to
  ADR-119. "No persisted position index" is a rejected alternative bound as a MUST NOT: an index could save 2–8 ms
  a request on a 1,367-file project, where the fold is 95–98% of the request and no index can skip it, because the
  fold supplies the buffer's own declarations.
- **`known` and `closed` are different facts.** `known` is ADR-119's verdict, unchanged. `closed?` is `known` with no
  taint and no block or unattributed definition of the name. The red team showed `Known` can be wrong on
  constructed programs; on redmine it held on every closed key Ruby could check (391 of 391, 0 wrong).
- Three of the red team's four attack families are closed by facts the discovery tables already hold (hook
  definition entries, the object-extended mark, the removal entry, deferred def rows); the fourth needs one
  syntactic test over a module body. On a model of the rules, 18 of the 21 modelled red-team rows become a list
  containing Ruby's site or a refusal; 3 remain wrong singles and are stated limits.
- The fixes are nearly free on real code: 47 redmine and 16 mastodon self calls turn from a single into a list, 26
  refuse until member sites land, and 37 lose `closed`.

## What is known

Both consults agreed on: no persisted position-keyed index; the fold hands back its per-file bundles
(`DiscoverySeed.tables_for_buffer` computes them and returns only the tables,
`lib/rigor/protection/discovery_seed.rb:83-91` [V]); the owner read is ADR-119's `DefinerResolution`, not RBS by
class name and not the dispatcher's fallback; reopenings and multi-file methods answer lists; a `Dynamic` receiver
answers `null`; locals answer their Prism-scoped declaration; a range is converted against the bytes it was measured
in; a `def` with a signature answers the `def`; RBS positions by re-parse; a contributing file with no recoverable
site refuses the whole answer (the contributor rule); a logged reason for every `null`; `LocalBinding` shared with
#2730.

### Settled by evidence

| # | Question | Settled as | Evidence |
| --- | --- | --- | --- |
| E1 | `Known`-only owners, or the candidate set? | The candidate set. `Known` under `:definer` answers 71% of project-defined self calls on mastodon (4,913 of 6,881) and 20% on redmine (706 of 3,484). | [M] |
| E2 | Does `:definer` miss definers? | Yes: it reads def nodes only (`definer_resolution.rb:256-270` [V]). Under an existence question `:site`, 549 mastodon and 199 redmine declines settle closed. | [M] |
| E3 | Is the owner right when the set is not closed? | On redmine, for every checkable key: 1,112 single hits right, 0 wrong (owner level, distinct keys). | [M] |
| E4 | Is the position right? | Same keys: 1,076 single `def` sites equal `source_location`, 0 wrong; 102 keys have no `def` site and wait for member sites. | [V] |
| E5 | R3: a project hit behind an RBS-unknown external | `Entry#declared_name` (`resolution_chain.rb:108-119` [V]) is non-nil for all 319 mastodon R3 calls and nil for all 24 redmine ones. Narrowed by E19. | [M], [V] |
| E6 | Discharge an include-only mark over a hit on the receiver class? | Refuted. The mark kind `:include` covers `prepend` too (`scope_indexer/mixin_accumulator.rb:40-42` [V]), and a hook's mixin call is filed on the hook's module (`:21-26`, `:142-150` [V]). Three fixtures (a hook that prepends, one that prepends in `class_eval`, `prepend(*MODS)`) are "closed, one hit" under it and wrong in Ruby. | [V] |
| E7 | What an unsettled mark means here | Redmine: 2,351 of 2,554 calls under order-only marks (no `"?"`, every module recorded). Mastodon: 1,052 of 1,053 under one set-unknown mark, `RoutingHelper["*", "?"]`. | [V] |
| E8 | Order-only mark: is the first hit the only definer on the chain? | For 2,316 of 2,351 redmine calls. | [V] |
| E9 | Set-unknown mark: does an off-chain project module define the name? | Mastodon 17 of 1,052 calls; redmine 21 of 203; never more than one module. | [V] |
| E12 | Def handles or deferred rows for `def` positions? | Both, joined. The handle keeps only a file's last `def` of a name [R]; the deferred rows lose the owner of a block `def` (128 mastodon keys) and still hold a `def` an alias replaced. `DefNodeResolver.resolve` must not be used: it reads disk without a digest check and falls back by name (`def_node_resolver.rb:157-175` [V]). | [V], [R] |
| E14 | RBS positions | Always re-parse the one `.rbs` file. A cached `RBS::Location` is a zero range over an empty buffer (`cache/rbs_environment_marshal_patch.rb:79-87` [V]); a live one goes stale when `sig/` changes. About 2 ms for `core/string.rbs`. | [P] |
| E15 | Does a typed request run scoped? | With #3530: hover on parser's `default.rb` went from 8,887 resolver parses to 42. | [P] |
| E16 | Is a closed set wrong on real code? | Not on redmine. Of 477 closed self-call keys: 391 `def` sites equal `source_location`, 64 have no `def` site, 13 no Ruby location, 9 do not resolve at runtime, 0 wrong. Two keys name the extender of a `module_function` module instead of the module (`Redmine::Thumbnail.shell_quote`). | [V] |
| E17 | Cost of the red team's fixes | Redmine (3,491 self calls with a hit): 47 singles become lists, 14 refuse until S6, 17 of 905 closed calls lose `closed`. Mastodon (6,881): 16, 12, and 20 of 5,462. Neither project has an unattributed `def`, a block `def` behind a first hit, or a removal of a called name. | [V] |
| E18 | Do the v2 answers agree with Ruby? | Redmine's 1,120 not-closed keys: 1,026 singles equal `source_location`, 51 lists contain it, 43 have no `def` site, 0 wrong. | [V] |
| E19 | Can R3 read "the body defines nothing" from the tables? | No: a body-call entry is also filed for calls nested in `included do`. A test over direct body statements passes mastodon's four concerns (319 calls) and refuses redmine's gem module (24). | [V] |
| E20 | Do the tables say what a hook or an `extend` did? | Yes: `[:hook_def, hook, source]` for `def self.included` and `define_singleton_method(:included)`; `<object-extended>` for a module a method body passes to `extend`; `[:removed, name]` for a literal `undef` or `remove_method`. | `discovery_index.rb:226-238`, `:293-297` [V] |
| E21 | Is ActiveSupport on a core module a hole? | Only without its plugin. With `rigor-activesupport-core-ext`, fixture `mp` reads `external_declares`; without it, `Known`. Both survey configurations carry the plugin. | [V] |
| E22 | Mixins on a local outside a hook (`x.include(M)`)? | Mastodon 0, redmine 0, gitlab `app` and `lib` about 5. | [V] |

E10, E11 and E13 (siteless contributors, the two def tables, latency) are in Appendix A.

### Still open

| # | Open question | Measurement | Decides |
| --- | --- | --- | --- |
| Q1 | An unnamed module that is not the project's (`g1`; mastodon's route helpers) | The self-call oracle on a second booted Rails project. | Whether a hit behind a set-unknown mark stays a single |
| Q3 | `singleton_hook` with the hook's `extend` target named and on the chain | Of 27 mastodon calls and 1 redmine key, how many have every `hook_extend` target on the chain and no `hook_extend_open`? | A later slice answers them |
| Q4 | An unsettled mark with no project hit (124 mastodon, 449 redmine calls) | Per key, whether the off-chain project modules defining the name are exactly Ruby's owner. | Whether an unnamed candidate alone may answer |
| Q6 | The syntactic lane's `self` on block-heavy Rails code | Ten mastodon controllers and ten models; count deferred self calls. | Whether S3 alone is worth shipping on Rails |
| Q7 | Member-site parity | After S6, does the reader yield a site for every `(file, key)`? Baseline 522 non-`def` keys on mastodon, 391 on redmine [P]. | S6's gate |
| Q8 | A name fallback for `Dynamic` receivers | Tally over five survey projects; one file gave 15.6% [P]. | Whether a later slice exists |
| Q9 | A sound discharge for `closed` (#2730's lever) | Needs a taint for unrecorded calls that place a module ahead of its owner, the mark filed on the class a hook reshapes, and what a hook or `included do` defines. | Rename availability; an ADR-119 change with a cache schema bump |
| Q9′ | A reopened library module that is a project entry (`r3b`); mastodon has `ActiveRecord::Tasks::DatabaseTasks` (`lib/active_record/database_tasks_extensions.rb:6-11` [V]) | Search the gems of `Gemfile.lock` for `module <Name>` of each project module; report shared method names. | Whether #2730 needs a "dependency reopens a chain entry" refusal |
| Q10 | A mixin on a local receiver outside a hook | E22 on five more survey projects, by hand. | Whether the engine gains an include/prepend twin of the object-extended mark |
| Q11 | Explicit receivers | A redmine test subset under `TracePoint.new(:call)`; ask the provider at each explicit-receiver site; report per taint and cause. Wrong singles must be 0. | S4's rows |
| Q12 | The rules as built | Rerun the red-team fixtures and fixtures A–G against the real `candidate_set`. | S0's gate; everything here is a model until then |
| Q13 | Possible slots that are only conditional `def`s | Of the 26 calls refused until S6, how many have no non-`def` definer in the file? | Whether S3 may list a possible slot's `def` rows |

How long namespace lists get is closed by ratified decision 3.

## The design

### Draft: `docs/internal-spec/language-server.md` § "Definition"

> ## Definition
>
> `textDocument/definition` answers every location the server can stand behind for what is under the cursor, or
> `null`. A client cannot tell a guessed location from a resolved one, so a single wrong location is the worst
> answer, a list is better, and `null` is better than a list that leaves a candidate out.
>
> ### The answer
>
> - The answer MUST be `LocationLink[]` when the client declares `textDocument.definition.linkSupport`, else
>   `Location[]`. A refusal MUST be `null`.
> - An answer MUST hold every site of every candidate. The server MUST NOT answer part of a candidate set, MUST NOT
>   choose among candidates, and MUST NOT cap a list. Order is presentation: path, then offset; for a class or
>   module, headers with a superclass clause first.
> - Every `null` MUST be logged as one line on standard error naming its reason. The reasons are a closed list:
>   `no_target`, `syntax_error`, `buffer_unsynced`, `implicit_local`, `opaque_receiver`, `unknown_self`,
>   `chain_truncated`, `stray_copy`, `singleton_hook`, `external_unknown`, `unsettled_no_definer`, `no_definer`,
>   `refined`, `site_unrecoverable`, `target_moved`, `rbs_site_unavailable`, `generated`.
> - `textDocument/definition` is a position request and runs in the request scope.
> - A method answer is for the receiver's static class. For an implicit-self call that class is the owner of the
>   enclosing `def`; a `def` an includer or a subclass overrides is not part of the answer.
>
>   *Superseded 2026-12-05* (the coordinator's ruling on [#3701](https://github.com/rigortype/rigor/pull/3701),
>   after F-11 found 37 wrong single locations among Redmine's self calls): where a subclass, includer or extender
>   may override the method, the answer lists the override, or refuses where the set is open.
>   [`language-server.md`](../internal-spec/language-server.md) § "Overrides" binds.
>
> ### Positions
>
> - A site is byte ranges into one file's bytes, with the SHA-256 of those bytes. It MUST be converted to UTF-16
>   with a line index over those same bytes.
> - The bytes are the open buffer's when the target is open, else the file's on disk. The digest compared with the
>   fold's MUST be computed from the bytes that were parsed, never taken from a digest the request memoised by path.
> - A `def` site is read by the def handle's node id and MUST be dropped unless the node's name, source fingerprint
>   and lexical nesting equal the handle's. There is no fallback by name.
> - A file's `def` sites for a key are the handle's node and every other `def` of that owner, name and side the
>   file's def rows hold. A handle keeps one `def` per file; the rows keep them all.
> - A file's `def` sites are its whole site set for the key only when the handle names a `def` of that name and the
>   key's slot is neither possible nor contested. Otherwise another definer of the key may stand in the file (an
>   `attr_*`, a `define_method`, an alias), and the member reader MUST supply its site or the answer is
>   `site_unrecoverable`.
> - Every file that contributes a candidate MUST yield a site for it. If one does not, the whole answer is `null`
>   (`site_unrecoverable`, or `target_moved` when the bytes moved under the request).
> - The server MUST NOT persist a position, MUST NOT add one to a discovery table, a seed bundle or a cache key,
>   and MUST NOT take one from the first-seen site table or from the project-wide def-node slot.
> - An RBS site MUST come from parsing the `.rbs` file its declaration's buffer names, as that file is now. The
>   server MUST NOT read a position from the loaded environment, and MUST NOT emit a synthetic buffer name, a
>   `virtual:` buffer or a path that does not exist.
>
> ### Targets
>
> | Under the cursor | Answer |
> | --- | --- |
> | A local, a parameter, a block parameter | Its declaration. No fold and no typing. The implicit `it` (by node type, never by name) and a numbered parameter: `implicit_local`. |
> | A constant naming a project class or module; a `class` / `module` header | Every header and every constant write that declares it, in every declaring file. |
> | A constant RBS alone declares | Every RBS declaration of the type name. |
> | A value constant; a literal `const_set` on `self` | Every write. |
> | A method call's name | The sites of its candidate set (below). |
> | A `def`'s name | That `def`, always, and the other sites of its key when the key's set answers. |
> | `Foo.new` | A project `self.new` if one resolves; else `initialize`; else the class's own sites. |
> | Anything else | `no_target`. |
>
> The receiver's class and side come from its type, as hover maps them. A union answers the union of its members'
> answers; a member on which the name is closed-absent contributes its closed `method_missing`, or nothing when it
> has none; a member that refuses refuses the request. `Dynamic`, `top`, `bot`, an intersection, or a union holding
> one: `opaque_receiver`. So is a local that the same scope extends, opens a singleton class on, or defines a
> singleton method on. A block whose `self` is unknown: `unknown_self`.
>
> An implicit-self call in a `def` of a module that extends itself, or that `module_function` covers, answers the
> union of the instance-side and the singleton-side sets.
>
> ### The candidates of a method
>
> For a class, a side and a name, the candidates are:
>
> 1. **The hits**: the first entry of the resolution chain that records the name and, while that entry is possible,
>    the next. Under an undischarged order mark, every entry that records it. An entry that also removes the name
>    (a literal `undef`, `remove_method` or `undef_method`) is asked past, so the next definer joins.
> 2. **Block definitions**: a chain entry behind the first hit whose `def` of the name is written in a block of the
>    module body (`included do`, `prepended do`).
> 3. **Unnamed mixins**: when a mark on the chain says a module no name spells was mixed in, or a chain entry
>    defines a mixin hook, every project module off the chain that records the name.
> 4. **Object extensions**: every project module that some method body passes to `extend`, or prepends to an
>    object's singleton class, and that records the name.
> 5. **Unattributed definitions**: every `def` of the name, in any project file, that discovery files under no
>    owner.
> 6. **Externals**: each external entry that may answer ahead of the last hit, or anywhere among the mixins under
>    an undischarged order mark.
>
> | The set | Answer |
> | --- | --- |
> | The chain was cut, or a singleton copy is stray | `chain_truncated`, `stray_copy` |
> | A singleton-side hook edge may sit ahead of the last hit | `singleton_hook` |
> | A refinement in effect reaches the receiver's class, an entry of its chain, or cannot be read | `refined` |
> | An external that may answer is one RBS does not know and the project does not declare | `external_unknown` |
> | An external that may answer is a module the project declares, and some declaring body of it holds a direct statement other than a constant write, a nested declaration, `extend ActiveSupport::Concern`, or an `included` / `prepended` / `class_methods` block; or no body holds the `extend` | `external_unknown` |
> | No hit, and an undischarged mark that says the set of mixins is unknown | `unsettled_no_definer` |
> | No hit, and only order marks | The RBS declarations of the externals that declare the name; `no_definer` when none does |
> | No hit, no external that may answer, no mark | A closed `method_missing` on the same chain; else `no_definer` |
> | Otherwise | The sites of candidates 1–5 and the RBS declaration of every external that declares the name |
>
> A candidate that is a plugin-generated or synthetic method with no literal the reader can re-find: `generated`.
>
> **Known limits.** The answer can be a wrong single location when a module that is not the project's is mixed in
> by a call the tables cannot name and defines a name the chain also defines; when a project module on the chain
> reopens a library module; and when a library adds a method to a core module without a signature or a plugin.
>
> ### Lanes
>
> - A local target MUST NOT run the discovery fold or type the file.
> - A constant, a header, a `def` name and an implicit-self call written in a `def` and outside every block MUST NOT
>   type the file. The call's owner and side are those discovery recorded for the enclosing `def`; a `def` it
>   recorded no owner for goes to the typed lane.
> - Every other target types the buffer once, through the one entry the position-index cache also serves.
>
> *Implementation:* `Rigor::LanguageServer::DefinitionProvider`, `Rigor::Reflection::DefinitionSites`,
> `Rigor::Reflection::LocalBinding`. *Pinned:* `spec/integration/definition_witness_spec.rb`,
> `spec/rigor/language_server/definition_provider_spec.rb`.


### The mechanism

Some facts are in the tables and some need a parse of a file. They are kept apart so that `inference/` parses
nothing.

| Layer | Reads | Computes |
| --- | --- | --- |
| `Inference::DefinerResolution.candidate_set` | the chain, its marks, the envelope entries | hits, the removal ask-past, unnamed mixins, object extensions, externals, `known`, `declined`, `tainted` |
| `Reflection::DefinitionSites` | the fold view's bundles and the declaring files' bytes | `def` sites, block definitions, unattributed definitions, the concern-shape test, header and member sites |
| `Reflection.method_definers` | both | the candidates as `SymbolId`s and sites, `known?`, `closed?` |

```ruby
# lib/rigor/inference/definer_resolution.rb
Candidates = Data.define(:hits, :unnamed, :extended, :externals, :known, :tainted, :declined)
# hits      — Array<Hit>: project entries on the chain that record the name, in chain order
# unnamed   — Array<String>: project modules off the chain that record the name, under a "?" mark or a hook
# extended  — Array<String>: project modules carrying the object-extended mark that record the name
# externals — Array<[Entry, :declares | :unknown | :project_declared]>
# known     — true iff resolve(..., question: :site) answers Known for the same arguments
# tainted   — Array<Symbol>: :set_unknown_mark | :hook_on_chain | :removal | :object_extension, facts that make
#             `known` insufficient
# declined  — the first cause, in resolve's own order, why the read is not known
def candidate_set(scope, class_name, method_name, side, from: 0)
```

`resolve` already computes the candidates and collapses them (`definer_resolution.rb:115-133`, `:211-217` [V]).
`:site` is a new question whose predicate is existence (a `def` or a `discovered_method?` row; a bare `private :foo`
is not a definer); `:definer` keeps its meaning. A spec holds `known == (resolve(question: :site) in Known)` on every
witness fixture. `closed?` is computed in `Reflection.method_definers`, the only place that has both layers.

| Rule | Source of the fact | Cost on the corpora |
| --- | --- | --- |
| Under an undischarged order mark, every chain entry that records the name is a hit, since the mark withdraws the order | the mark | 35 redmine and 7 mastodon calls answer a list (E8) |
| A hit whose entry removes the name is asked past (the red team proposed refusing; the list keeps the answer) | `[:removed, name]` (`discovery_index.rb:234-238` [V]) | none called |
| Unnamed mixins also open when a chain entry defines a mixin hook | `hook_def`, `hook_extend_open`, or a singleton method in `ResolutionChain::Relevance::HOOKS` (`relevance.rb:37` [V]), ADR-119's own list of hooks that add to an includer unrecorded | 31 redmine calls gain a candidate, 0 mastodon |
| Object-extended modules that record the name join | `ENVELOPE_OBJECT_EXTENDED_MARK`, already read by `SourceArity` and `RefinedDispatch::OwnMethod` (`source_arity.rb:267`, `own_method.rb:196-200` [V]) | 36 redmine and 2 mastodon modules; 4 and 5 calls |
| A `def` in `included do` behind the first hit joins: it lands on the includer at the `include` statement | a handle on the module plus an ownerless deferred row | 0 calls |
| An unattributed `def` (ownerless row no handle names) joins from any file | the deferred rows of every bundle | 0 rows in either project |
| An external mixin under an order mark counts wherever it sits | the chain | 47 redmine calls refuse; 18 calls gain an RBS entry |
| R3 answers past a project-declared external only when every declaring body is concern-shaped; fails closed on any other statement | a parse of the declaring bodies (not in the envelope, E19) | passes mastodon's 319 calls |

- **Strict read.** Name, fingerprint and nesting are compared. The digest is `Digest::SHA256` of the bytes in hand,
  because `Cache::FileDigest.hexdigest` is memoised by path inside the request scope (`file_digest.rb:78-83` [V]).
  The server builds bundles in its own process, so node ids and the parse share one Prism; a spec pins that the
  snapshot fingerprint moves with `Prism::VERSION`, for the day a server is seeded from disk [I].
- **Member-reader condition.** A file's `def` rows are its whole site set only when the handle row is not an alias
  mapping and the slot is neither possible nor contested. Until S6 both triggers refuse.
- **Refinements** use `CheckRules::ReceiverPredicates#refined_method_in_effect?` (`receiver_predicates.rb:40-50` [V]),
  which reads `Inference::InEffectRefinements` without typing.
- **An S0 hazard.** On the singleton side the existence answer can stop at an extender's copy of a `module_function`
  method and name the extender as owner (E16). `resolve` asks past fold copies in the def table
  (`definer_resolution.rb:135-147` [V]); the `:site` answer must do the same in the method table.
- **The concern-shape root cause** is in the chain, which holds a concern-shaped project module as external; fixing
  it there would make the 319 mastodon calls `known`. Filed as an engine issue.

**Fold view, sites, provider.** `DiscoverySeed.fold_for_buffer` returns `Fold = Data.define(:tables, :bundles,
:renames)`; `tables_for_buffer` becomes its `.tables`. The bundles are exposed whole because #2730 folds reverse
ancestry from their `superclasses`, `includes`, `prepends` and `extends` slots (`scope_indexer.rb:6578-6587` [V]).
`DefinitionSites` returns `Site = Data.define(:path, :digest, :range, :selection, :mechanism)`. Contributors of a key
are the files whose bundle's `methods` table holds it, after compact-header renames. A `def` site is the bundle row
`[node_id, name, fingerprint, nesting]` (`scope_indexer.rb:6616-6622` [V]); header sites come from
`ClassDeclarations.collect_class_decls`; member sites from one `DeclarationWalk` collector, the only new recogniser,
held by a parity gate. No cache: a request reads 1 to 54 files at about 1 ms each [P]. The provider classifies the
token under the cursor and reaches the scope index through one method, `scope_index_for(path, entry)`, so the
position-index cache of ADR-134 (see the [incremental note](20261202-v050-design-incremental.md))
replaces that method's body and nothing else. `textDocument/definition` joins `Loop::POSITION_REQUESTS`
(`loop.rb:41-44` [V]). `SymbolId` is spelled as [ADR-46](../adr/46-incremental-dependency-graph.md) spells a symbol.

**The witness.** `spec/integration/definition_witness_spec.rb` runs each fixture in a child Ruby. For a `def`, an
`attr_*` and a `define_method`, the answer MUST contain Ruby's location or be `null`. For an alias, a Forwardable
delegator and a Struct member, Ruby reports another location or none, so the fixture marks the expected line and Ruby
asserts the owner. A module's self call is asked through an anonymous includer that overrides nothing. A fixture is
`contains`, `exact`, `refuse` with its reason, or `residual` with its limit; adding to `residual` is a reviewed
change. Seeds: the existing resolution-chain and definer-resolution witness fixtures, fixtures A–G, the red-team
fixtures, a method defined in two files (the Paperclip shape), and a `module_function` module a class extends. `g1`,
`r3b` and `mp` without its plugin are `residual`.

**Latency.** Wall time is not gated; spies are: a local runs no fold, a syntactic target does not type, a typed target
makes one `scope_index_for` call. Warm targets: local ≤ 10 ms p50; syntactic fold + 15 ms (mastodon p95 142–181 ms);
typed, hover + 15 ms.

### Draft: ADR-119 `## Amendment`

> ## Amendment YYYY-MM-DD — the candidate set is a value, existence is a question, and `Known` is not a proof
>
> WD2 defined the candidate set and returned only its verdict. Editor navigation, references and rename need the
> set itself.
>
> - **A1.** The candidate-set read has a second entry that returns the candidates, the external entries that may
>   answer, the verdict (`known`), and the facts that make the verdict insufficient (`tainted`). Both entries run
>   one computation.
> - **A2.** A question `:site` asks which entry *records* the name. `:definer` keeps its meaning.
> - **A3.** Where a mark is not discharged, the set is every entry on the chain that records the name. Where a mark
>   says the set of mixins is unknown, or an entry of the chain defines a mixin hook, the project modules off the
>   chain that record the name are reported beside the set.
> - **A4.** `Known` says that the tables hold one definer and nothing they record contradicts it. It does not say
>   that no other definer exists: a helper a hook calls, a block the module body runs on its includer, a library
>   module the project reopens and a core module a library patches are outside the tables. A reader that edits
>   treats `Known` as necessary and never as sufficient.
> - **A5.** A consumer that lists may answer on a read that is not known, only by a table its own specification
>   binds, and never by taking the first candidate.
>
> **Rejected.** Discharging an instance-side mark for a definer on the receiver class itself: the mark covers
> prepends, and a hook's mixin call is filed on the hook's module.
>
> **Not changed.** `settle`, the relevance rule, and every existing question's answer.


## Consequences for #2730 (proposed ADR-136)

#2730 is recorded in the [rename note](20261202-v050-design-rename.md). The first synthesis told it to gate an edit on
`closed`; the red team found ten fixtures where the set is `Known` and the single answer is not what Ruby calls.

- **C1. `Known` is evidence, not a proof.** ADR-136 must not word a rule as "the read is closed,
  therefore the family is whole". Its "bound iff the candidate set is closed" (WD3) and "rename proceeds only on
  closed" (WD8) read `Reflection.method_definers(...).closed?`, as one refusal condition among its own.
- **C2. Each counterexample is refused by a named reason, with its fixture in rename's must-not-break corpus.**

| Fixture | Why `Known` is wrong | In the rename design |
| --- | --- | --- |
| `h1`, `ty2` (`def y.greet`) | a `def` in a helper's `class_eval`; a singleton `def` on a local | Covered: `definer.unowned` |
| `h3` | a `def` in `included do`, replacing the includer's | Covered, if the family is built from block definitions |
| `h5`, `h6`, `ty2` (`extend`) | a hook mixes in through a helper or `define_singleton_method`; an object extended in a method | Covered: WD3's open includer set |
| `D8`, `g1` | a removal after the `def`; an unnamed foreign mixin | Covered: `surface.open` |
| `es` | `extend self` puts both sides in one family | Covered: WD2's both-sides family |
| `r3b` | a project entry is a reopened library module | **Not covered.** `definer.library-owned` reads the owner only; Q9′ measures whether a lockfile scan can supply the fact |
| `mp` | a library patches a core module, with no signature | `external.declares` with the plugin or RBS; a stated residual otherwise |

- **C3.** `r3b` without a dependency scan and `mp` without the plugin are not refusable from the tables. The
  maintainer's v0.6 condition for rename, "a second red-team round on the implemented predicate finds no High
  break", has to be read with these two named in advance, or it cannot be met.
- **C4.** A singleton-side hit's owner can be the extender (`Redmine::Thumbnail.shell_quote`; Ruby's owner is
  `Redmine::Utils::Shell`). Rename takes owners from `method_definers` after S0's copy fix.
- **C5. One fact, one reader.** Definition decides "the set of mixins is unknown" from hook entries and the `"?"`
  mark; rename decides "the includer set is open" from a scan of mixin calls. When #2730 builds reverse ancestry,
  definition's candidates 3 and 4 should read it; until then a spec pins that both agree on `h5`, `h6`, `h7`, `h7b`
  and `ty2`.
- **C6.** 391 of 391 closed redmine keys with a `def` site are right, and the taints remove `closed` from 37 calls, so
  the bit is a useful filter at little cost. Method rename is deferred past v0.5.0 by decision; references edit
  nothing, but their bound verdict should still read `closed?`.

## Slices

Each row is one PR. No slice depends on #3493's cache. "Neutral" means no diagnostic and no LSP answer changes.

| # | Slice | Depends on | Kind | Gate | In v0.5.0 |
| --- | --- | --- | --- | --- | --- |
| **S0** | `candidate_set` with `known`, `tainted`, the removal ask-past, unnamed mixins under a mark or a hook, object extensions; `:site`, asking past fold copies on the singleton side; `Reflection.method_definers`, `SymbolId`; the ADR-119 amendment, `inference-engine.md`, an approval-queue entry | — | Neutral | Owner-level witness: candidate owners contain Ruby's in every world, or the set declines, or the fixture is `residual`. `known` equals `resolve`'s `Known`. `h5`, `h6`, `D8`, `ty2` tainted. The `module_function` extender names the module. The PR body reruns the self-call oracle (Q12). | Yes |
| **S1** | `Reflection::LocalBinding`; the provider for locals; `definitionProvider`; `POSITION_REQUESTS`; `LocationLink` by capability; the reason log; internal spec, manual, changelog | — | Behaviour | Every parameter kind, `\|;x\|`, `rescue => e`, `for`, captures, multiple and op-assign, nested-block writes; `it = 5; [1].each { it }` answers the outer local and the implicit `it` refuses. A spy: no fold. Multibyte, parse-error and desynchronised buffers answer `null` with reasons. | Yes |
| **S2** | The fold view; `DefinitionSites` (strict read with nesting and parsed-bytes digest, every `def` row, the member-reader condition, block and unattributed definitions, the concern-shape test, header sites, the contributor rule); `closed?` | S0 | Neutral | `tables_for_buffer` unchanged on the ADR-124 fixtures; name parity with the bundles. `d6b` waits for the member reader; `D2` has no `def`-only set; `h1`, `h2`, `h4` yield the unattributed `def`; `h3` the block definition; `r3a`, `r3c`, `r3e`, `r3f` fail the shape test and mastodon-shaped concerns pass; a nesting mismatch drops the handle; edited buffers and moved disk bytes. Neither folded def table is named in the file. | Yes |
| **S3** | The syntactic lane: constants, `def` and header names (always including the `def` under the cursor), self calls in a `def` outside blocks, both sides for a self-extending module, the refinement predicate; `tool/definition_census.rb` | S1, S2 | Behaviour | Position-level witness with its `residual` list; `es` answers both sides; refinements of an ancestor and an included module refuse. `ScopeIndexer.index` raising does not stop the lane. One example per refusal reason. No `.first` or `[0]` on candidates under `language_server/`. PR body: census on mastodon, redmine and parser (answer rate, refusals, per-taint counts) and warm p50 / p95. | Yes |
| **S4** | The typed lane: explicit receivers, self calls in blocks and under nil-owner rows, unions with the `method_missing` member, `&.`, `Foo.new`, the widened-local refusal | S3; #3530 | Behaviour | `ty`, `ty2`; a `Dynamic` member refuses; one `scope_index_for` per request; agreement with the syntactic lane where both apply; Q11 in the PR body. | Yes |
| **S5** | RBS sites; externals that declare the name; no hit under order-only marks; out-of-project URIs; `textDocument/declaration` | S3 | Behaviour | Cold equals warm through `Marshal`; a `sig/` edit is seen without restart; no synthetic buffer name; `mp` with its plugin answers a list. | Stretch; else v0.5.x |
| **S6** | Member sites: `attr_*`, aliases, literal `define_method`, `Struct` / `Data` members, Forwardable delegators. Value constants wait for the constant census. | S3 | Behaviour | Parity by mechanism (Q7). `D1`, `D7`, `d6b`, `mail`, `concurrent-ruby` flip to lists containing Ruby's site; `D2` and `r3d` answer their marked line. | Stretch; else v0.5.x |
| S7+ | One refusal turned into an answer per PR: ivars; `super` in a class's `def`; `method_missing`; synthetic methods with a re-found literal; a top-level `def`; an opted-in gem's `.rb`; the block of `_1` and `it`; then, behind Q3, Q4 and Q8, `singleton_hook`, an unnamed candidate alone, a name fallback | S4, S5, S6 | Behaviour | One witness per item; the census's wrong-single count stays 0. | No |

- Until S5, a set with an external that declares the name answers `rbs_site_unavailable` (511 mastodon and 98 redmine
  self calls [M]). Until S6, a non-`def` definer answers `site_unrecoverable` (277 mastodon and 258 redmine keys,
  29% of parser's method keys [P]); if S6 slips, the release notes must say accessors do not resolve yet.
- S1 advertises the capability with locals only; withhold `definitionProvider` at release prep if S3 has not landed.
- Left out: a `site:` member on `declared_members` (a public plugin-API addition for one consumer). A cursor on
  `send(:foo)`'s symbol answers `no_target`; when it answers, it reads [ADR-132](../adr/132-reflective-call-view.md)'s
  seam.
- #2730 takes `LocalBinding` (S1), `candidate_set` and `closed?` (S0, S2), sites with mechanism (S2, S6), the bundles
  for reverse ancestry, and RBS re-parse (S5). Its "a `def` with a nil owner" should read "a `def` no handle
  attributes", or it refuses the 128 block `def`s of E12.

**Engine issues filed, not fixed** (none blocks S0–S4): (1) the chain holds a concern-shaped project module as
external (319 mastodon calls; #3282); (2) `include` / `prepend` on a local outside a hook leaves no mark (Q10; #3581); (3) the mixin
walk does not read a splat of a literal array constant (`g1`; #3582); (4) the chain does not follow a constant bound to a
module (`HELPER = Polite; include HELPER`; #3583); (5) the constant census does not record `X.const_set(:N, …)` or
`remove_const`, and the engine types the constant from the stale write (`co`; #2386).
Slices S0–S4 are #3560–#3564; S4 closes #143.

## Shape-constraint check

Against the two horizon consults' constraints (see the [horizon note](20261202-v050-design-horizon.md)): no Prism walk
under `language_server/` recognises a definer (one parse-side test, the concern shape, lives under `reflection/` and
fails closed; S6 adds the member collector under a parity gate; fixes needing a new recogniser went to engine
issues); positions are file-local, digest-tied, computed per request and stored nowhere; no new freshness key; symbol
identity is ADR-46's spelling; the order is #143, then references, then rename. One deviation is deliberate: a
possible definer is listed, not refused (ratified decision 2), with `known`, `tainted` and `closed?` as three separate
facts. Reads through fact readers holds only in half: owner and envelope reads go through `Scope` and
`DefinerResolution`, while site reads take bundles from the fold view; nothing is cached in v0.5.0, and the `Fold`
accessors are where site reads become positional rows later. ADR-134's WD7 makes the same fold-view change,
so whichever lands second reuses the first.

## Risks

- **Everything about the v2 rules is a model.** Two probes modelled `candidate_set` and agree where they overlap. S0's
  gate is the first real test (Q12).
- **Three wrong singles remain**: `g1`, `r3b`, `mp` without its plugin. If Q1 finds the first on real code, a hit
  behind a set-unknown mark must refuse, at 225 mastodon and 16 redmine calls.
- **One Rails application has the only oracle.** Mastodon's unrecorded module is Rails' generated route helpers
  (`app/helpers/routing_helper.rb:9-10` [V]), which no project table can enumerate. Explicit receivers have no oracle
  (Q11), and a wrong receiver type gives a confident wrong jump.
- **A hook on the chain now opens the set.** 2,584 of 2,586 not-closed redmine calls sit under one; the measured cost
  is 31 calls, more where modules share names widely. S3's census reports it.
- **Conservative refusals.** Conditional `def`s in `mail` and `concurrent-ruby` refuse until S6 (Q13). A plain
  constants-only module included ahead of a hit fails the concern-shape test.
- **The unattributed rule is project-wide by name**: one stray `def initialize` in a `Class.new` block would join
  every `initialize` answer.
- **The macro family is untouched.** `delegate :greet` in a class body defines `greet` without the tables saying so,
  and the set is `Known`. This bounds what `closed?` can mean until the tables record macro-declared methods.
- **On untyped code the typed lane mostly refuses** (75% of explicit-receiver calls in parser's `default.rb` have a
  `Dynamic` receiver [P]); the manual has to say why.
- **Another unsaved buffer is invisible to the fold** ([ADR-124](../adr/124-editor-publish-cross-file-discovery.md)
  WD2).
- **What would make the shape wrong:** Q1 or Q11 finding wrong singles beyond the fixtures (then closed-only is the
  honest default); #2730 needing every file's sites on every request (then sites belong in the bundle); the
  position-index cache landing warm for nearly every request (then the syntactic self-call path is not worth
  keeping).

## Appendix A: measurements

Engine `56b1b2e9f`; heavy jobs ran with the load average gated at 10.

**R3.**

| | mastodon | redmine |
| --- | --- | --- |
| self calls in a `def` | 12,501 | 8,046 |
| R3 rows | 319 calls / 202 keys | 24 calls / 3 keys |
| wrong single answers | 0 by static reading (202/202) | 0, Ruby oracle 3/3 |

Mastodon's "externals" are all the project's own concerns, which the chain mislabels because their bodies record no
method (`Api::ErrorHandling`, `Api::ContentSecurityPolicy`, `Paginable`, `Account::Associations`); redmine's is one
gem, `Roadie::Rails::Automatic`. The one wrong case was a constructed RBS-less gem module defining the name.

**Why `DefinerResolution` declines on project-defined calls.**

| cause | mastodon | redmine |
| --- | ---: | ---: |
| unsettled_marks | 1,053 | 2,554 |
| R3 | 321 | 29 |
| retro_fork | 129 | — |
| singleton_hook | 27 | 1 |
| possible_then_none | 11 | — |
| implicit_object | — | 22 |

The marks come from `include RoutingHelper` (mastodon) and `Redmine::I18n` / `Redmine::Acts::*` hooks (redmine).
All 129 `retro_fork` declines settle as closed under `:site`. Ruby oracle on redmine: 1,112 of 1,112 unsettled-mark
single hits right; two-hit lists contain the owner; the 75 `:site`-only keys right; 72 ActiveRecord column methods
not checkable. A proposed cheap discharge would have covered 827 mastodon and 1,489 redmine calls; E6 refuted it.

**Syntactic-lane latency** (mastodon, warm, 20 runs, no typing).

| file | fold p50/p95 | rest p50/p95 | total p50/p95 |
| --- | --- | --- | --- |
| `statuses_controller.rb` (175 lines) | 148/173 | 1.5/2.9 | 150/181 ms |
| `post_status_service.rb` (309 lines) | 115/153 | 1.9/5.5 | 116/155 ms |
| `feed_manager.rb` (750 lines) | 113/141 | 3.9/7.6 | 117/142 ms |

The fold is 95–98% of the time; it is #3493's lever.

**Siteless contributors** (E10): 0 multi-file keys in either project, so refusing costs nothing.

**`def_sources` versus `def_nodes`** (E11): mastodon has 5 disagreeing keys, all `Paperclip::LazyThumbnail#make` /
`needs_*?` (`def_sources` names a file `config/application.rb` probably never loads); redmine 0. Never pair the two
tables (`scope_indexer.rb:6941-6947` [V]); keep the Paperclip case as a witness.

**Handles and deferred rows.**

| | mastodon | redmine |
| --- | ---: | ---: |
| def-handle keys that are a `def` of that name | 7,512 | 3,983 |
| … with a deferred row under the same owner | 7,384 | 3,979 |
| … without one (a `def` in `class_methods do` / `included do`) | 128 | 4 |
| handle keys mapped to another name's node (an alias) | 21 | 13 |
| deferred def keys without a handle | 0 | 0 |

Of mastodon's 76 named ownerless `def` rows, 75 are attributed by a handle of the same file (redmine 3 of 4), so an
ownerless deferred row is not evidence that a `def` has no owner. 2,055 strict handle reads on the decline keys had
no digest, node-id, name or fingerprint mismatch.

## Appendix B: red team

The red team (Opus 5.5, read-only) attacked the first synthesis. With `candidate_set` unbuilt, it modelled the rules
over the real tables, and took Ruby's truth from a child Ruby that loads a `prelude/` standing in for a gem, then the
fixture. Severity: **S1** a wrong single on a closed set (rename would act on it); **S2** a wrong single otherwise;
**S3** a list that omits Ruby's definition; **S4** extras or a spec defect.

The list rules held on fixtures A–G, `inherited` hooks that prepend (`h7`, `h7b`), a nested concern (`h8`) and
`singleton_class.prepend(*MODS)`. Four families broke them: the unattributed-`def` rule scoped to the wrong files; R3
reading "the project declares it" as "it defines nothing"; the handle read keeping only a file's last `def`; and lanes
trusting a receiver Ruby has widened. Several S1 rows are ADR-119 tables missing a definer, so `closed` itself was
wrong.

| Row | Fixture | Ruby's definer (the first design answered otherwise) | Sev | v2 disposition | v2 model |
| --- | --- | --- | --- | --- | --- |
| 1 | `h1`: `included` calls a helper that `class_eval`s `def greet` in another file | the helper's `def` | S1 | Unattributed `def` from any file | list of 2, contains |
| 2 | `h2`: an `extended` hook `class_eval`s `def greet` | the hook's `def` | S2 | Same | list of 2, contains |
| 3 | `h4`: the hook prepends `Module.new { def greet }` built elsewhere | the anonymous module | S2 | Same | list of 2, contains |
| 4 | `h3`: `included do def greet end` after the includer's own `def` | the concern block | S1 | Block `def` behind the first hit joins | list of 2, contains |
| 5 | `h5`: the hook calls `Installer.install(base)`, which prepends | `Installer::Overrides` | S1 | A chain entry with a mixin hook opens the unnamed set | list of 2, contains |
| 6 | `h6`: `define_singleton_method(:included) { \|base\| base.prepend(Over6) }` | `Over6` | S1 | Same; `hook_def` covers this spelling | list of 2, contains |
| 7 | `g1`: `MODS = [GemLoud]; include(*MODS)` over a superclass `def` | `GemLoud` | S2 | Measure (Q1); engine issue 3 | wrong single (residual) |
| 8 | `r3a`: a gem module reopened to add a constant | the gem's `def` | S2 | Concern-shape test | refuses |
| 9–11 | `r3c` `delegate`, `r3e` computed `define_method`, `r3f` string `module_eval` | the project module | S2 | Concern-shape test | refuse |
| 12 | `r3b`: a gem module reopened with `def extra` | the gem's `def` | S1 | Measure (Q9′); ADR-119's limit | closed and wrong (residual) |
| 13–15 | conditional `def`s: `d6b`, `mail` `chars`, `concurrent-ruby` `full_memory_barrier` | the branch taken (the handle held the last) | S2 | Every `def` row; a possible slot waits for the member reader | refuse until S6, then lists of 2, 2, 4 containing it |
| 16–17 | `D1` `def` then `attr_reader`; `D7` `def` then `define_method` | the later definer | S2 | Contested slot needs the member reader | refuse until S6 |
| 18 | `D8`: `def greet; remove_method :greet` in a subclass | the superclass | S1 | Removed name asked past (red team: refuse) | list of 2, contains |
| 19 | cursor on the first `def` of `d6b` | that `def` | S2 | A `def` name always answers itself | not modelled |
| 20 | fingerprints are body-only, shared by identical `def`s | — [I] | S4 | Nesting compared; parsed-bytes digest; Prism pin | not modelled |
| 21 | `ty2`: `x.extend(Loud); x.greet` | `Loud` | S1 | Object-extended mark; a widened local is opaque | list of 3, contains |
| 22 | `ty2`: `def y.greet; y.greet` | `y`'s singleton | S1 | Unattributed `def`; widened local | list of 3, contains |
| 23 | `ty`: a union with a `method_missing` member | `Ghost#method_missing` | S2 | A closed-absent member adds its `method_missing` | not modelled |
| 24 | `mp`: `Enumerable#index_by` from ActiveSupport over `Repo#index_by` | `Enumerable` | S1 | Not a rule; measured (E16, E21) | with plugin `external_declares`; without, residual |
| 25 | `es`: `extend self` with both `helper` and `self.helper` | the singleton `helper` | S1 | Both sides for a self-extending or `module_function` module | not modelled |
| 26 | `mt`: a module's self call overridden by an includer | the includer's | S2 | Stated: the enclosing owner is the static receiver class | — |
| 27 | `co`: `Cfg.const_set(:LIMIT, 2)` from another file | the `const_set` | S2 | Engine issue 5 (the red team proposed a project-wide refusal) | — |
| 28 | refinements of an ancestor or an included module | the refinements | S2 / S4 | `refined_method_in_effect?` | not modelled |
| 29 | `it = 5; [1].each { it }` | the outer local | S4 | `ItLocalVariableReadNode` by node type | — |
| D2 | `def greet` then `alias_method :greet, :hello` | `def hello` (`a.rb:9`) | — | Corrects the red team's "every deferred row" fix, which would answer the dead `def` as a single: an alias-mapped handle has no `def`-only site set | refuses until S6 |

Of the 29 rows, 21 were modelled: 18 become a list containing Ruby's site or a refusal, 3 stay wrong (`g1`, `r3b`,
`mp` without its plugin). The other 8 are lane or spec rules the model does not cover. The red team also proposed a
new project-wide fact recording every mixin call on a parameter or local; v2 reads the existing hook entries instead,
since the remainder occurs 0, 0 and about 5 times in three corpora (E22).

**Refused although a safe answer existed.** A hook whose `extend` target is on the chain (`KSH.build`): measure, Q3.
`HELPER = Polite; include HELPER`: engine issue 4. `super` in a class's `def` (`candidate_set(from: index + 1)`; a
module's `def` refuses): S7. `_1` and `it` (their declaring block): S7. A `def` name under any refusal: folded. No hit
under an order-only mark with every external RBS-known: folded into S5. `def_delegators`: S6. The witness rule "MUST
contain Ruby's location" also failed correct answers for an alias, a stdlib-generated delegator
(`forwardable.rb:228`) and a Struct member (`nil`); v2 made it per-mechanism.

**How often the per-file-fold shapes occur** (a Prism-only scan, skipping `vendor/`):

| Corpus | Files | Conditional redefinition | `def` then attr, alias or `define_method` | `extend self` with both sides |
| --- | ---: | ---: | ---: | ---: |
| mastodon + redmine | 4,493 | 2 (redmine tests) | 0 | 0 |
| gitlab `app`, `lib`, `ee` | 22,560 | 0 | 0 | 0 |
| faraday, mail, kaminari, liquid, concurrent-ruby, kramdown, haml | 981 | 6 | 1 | 4 (`Mail::Utilities`) |

Rare in applications, present in libraries: an opted-in gem's `.rb` (S7+) without the every-row rule would bring rows
13–15 to users. The realism of rows 1–6 on applications is unmeasured; the cheapest check is Q1's oracle run with
counters for unattributed `def`s and unplaced mixins.
