# References and rename for v0.5.0 (#2730): one name ledger, and a rename that refuses

Status: design record. The decisions in § "Decisions ratified 2026-12-02" were ratified by the maintainer; everything
else is a research note with no design commitments. Written 2026-12-02 against `origin/master` `56b1b2e9f` (Rigor
v0.4.9). The ADR draft below became ADR-136, accepted by the maintainer on 2026-12-02; its file is proposed in PR #3544.

Related notes: [horizon and v0.5.0 roadmap](20261202-v050-design-horizon.md),
[read ledger](20261202-v050-design-incremental.md), [mutable-value floor](20261202-v050-design-mut.md),
[definition](20261202-v050-design-definition.md), [RbsDispatch](20261202-v050-design-rbs-dispatch.md),
[context-free returns](20261202-v050-design-callee-summary.md).

## How this was produced

Two independent consults (Opus 5.5 at xhigh effort and Fable 5.2) each proposed a design for #2730, then critiqued
the other (cross-critique). A Fable synthesis at xhigh effort reconciled them; an adversarial red team attacked the
synthesis with runnable fixtures; a v2 synthesis folded the red team in. This note condenses v2, with the red team's
attack table as the appendix. The programme changed nothing in the repository; the slices were filed as issues
afterwards (R1–R3 as #3565–#3567, R4–R5b and the method-rename gate as #3568). The probe
scripts, survey runs and red-team fixtures were scratch and are not preserved; slice R0 is where the fixtures enter
the repository.

Tags: **[V]** verified by reading the cited line at `56b1b2e9f`, a survey checkout, or by running Ruby; **[P]** from
a consult, critique or the red team; **[I]** inferred.

## Decisions ratified 2026-12-02

Ratified by the maintainer in chat, as recommended. Each is serious under `docs/agents/contribution-flow.md`
§ "Decisions and the approval queue". The wave cut they sit in is in the
[horizon note](20261202-v050-design-horizon.md).

1. **Unnarrowable names and code refuse.** A name or code the analysis cannot narrow (`send(x)`, `define_method(x)`,
   `eval(x)` on an untyped receiver) makes method rename refuse. No confirm tier, no configuration key.
2. **Method rename is deferred past v0.5.0.** v0.5.0 ships R0–R3: the ADR with its must-not-break corpus,
   local-variable rename, the occurrence scan, and `references` with unresolved reasons.
3. **Method rename is built in v0.6 only if all three hold:** the census shows at least 5% of `def`-defined families
   renamable on most targets; every must-not-break fixture is handled; a second red-team round on the implemented
   predicate finds no High break. Otherwise #2730's rename half closes at "references plus a refusal report".
4. **#2730 is split.** Its v0.5.0 part (R0–R3) closes on its own; the lens and refusal-spec criteria (R4, R5b) move to
   a follow-up issue.

## What the red team changed

The first synthesis offered a rename that changes behaviour in 20 shapes (appendix). None held a listed computed
sink, so the computed-dispatch default protected against none of them; every one is a method-rename shape. Two
proposals, two critiques and a synthesis had passed over all 20, so the predicate's completeness cannot be
established by review. v2 treats it as an empirical property with its own gates (WD9).

v2 folds fixes F1–F9 (F2 made stronger, F7 as an annotation, F8 as a closure check), keeps F10 as a stated limit
only, and leaves three folded rules unbound until measured (A6, A10, A12: M16, M15, M14). Each fold adds refusals,
so the probes' availability figures (0% strict on five of six projects, 2–20% under a confirm tier) are upper bounds.

The v0.5.0 scope survives: no break is an edit R0–R3 makes. `references` only displays, and local rename shares no
rule with the method table. Four fixes concern `references`, whose contract is "partial, and says so", and move into
R2 and R3: the corpus reads every Ruby file and counts other text files (A4, A12); the identifier boundary is pinned
(P4); `super` is a row (A11); open includer sets are part of reverse ancestry from the start (A5).

## What both consults found

**Agreed independently.** One name ledger under references, the lens and rename: every occurrence of a method's name
is a row with one verdict; references are the bound rows, unresolved rows are reported apart, and rename edits
exactly the bound byte ranges. The default arm refuses. The unit is a method family closed over the hierarchy. The
corpus is wider than `paths:` ([ADR-102](../adr/102-unused-code-reachability-report.md) WD7): tests and auxiliary
Ruby are typed on demand, templates word-scanned and refused until #2731. No persistent name index: the prefilter
costs 2–6 ms per name on Mastodon [P]. One "untyped" reading, `ProtectionScanner#concrete_receiver?`
(`lib/rigor/inference/protection_scanner.rb:79` [V]), with a lower-bound receiver (`InferredParamGuard.rooted?`,
`lib/rigor/analysis/check_rules/inferred_param_guard.rb:55` [V]) counted as open. `prepareRename` answers
`RequestFailed` with reasons; `rename` recomputes; edits are `documentChanges` with versions; a partial `references`
says so through `window/showMessage`. A gem's public API gets a confirmation annotation, not a refusal. Local rename
ships first, on Prism alone. #143 must expose every definition site across reopenings
([definition note](20261202-v050-design-definition.md)). Gates run Ruby. Read strictly, computed dispatch on an
untyped receiver makes method rename unavailable in most projects.

**Settled by evidence**

| Question | Settled as | Evidence |
| --- | --- | --- |
| Why availability estimates differed (34–84% vs 2–19%) | A metric difference. Re-sliced to the same blockers the consults agree within 4 points (e.g. 71.6 vs 73.6%); with Opus's own rules, 2.6–30%. | [P] |
| Strict refusal on untyped computed dispatch | 0% renamable on 5 of 6 projects in either design; only conference-app keeps 8–20% | [P] both probes; alba 5 and liquid 8 sites agree |
| A key on `ProjectContext#generation` | Unsound: a round noticing changed inputs re-baselines without bumping it; the VS Code extension watches no `.rb` file | [V] `lib/rigor/language_server/project_context.rb:208-209`, `:259-262`; `editors/vscode/src/extension.ts:517-523` |
| Strings and labels naming the method | Whole-value strings, code-shaped segments, labels and keys are openings; 1–7 sole-blocker families | [P]; liquid `COMMAND_METHODS` feeds `object.send(key)` (`lib/liquid/variable_lookup.rb:5`, `:71`) [V] |
| `__method__` in a definer; rewriting a shadowed bare call to `m()` | Both refuse (behaviour change; breaks n→m→n) | [P] witnesses |
| Totality counted by the walker itself | Not totality; needs an independent byte count | Opus conceded |
| Implicit `self` in a block on an untyped receiver | Not typed; kramdown and faraday have three and six global blockers, not zero or two | [V] kramdown `parser/kramdown.rb:149`, `:234`; `lib/rigor/scope.rb:748` |
| A `foreign` verdict from a chain read | Also needs: no object-extended family module, no unnamed mixin ahead of the definer | [V] `lib/rigor/scope/discovery_index.rb:250`, `:398` |
| A sink fed by `method_missing`'s name parameter | Not free computed dispatch, if the parameter is unmodified | [P] mail `field.rb:262-267`; counter-case `message.rb:1388` |
| Harvesting rows from the save round | Fine for display (`on_file_indexed` reaches every file of a `workers: 0` session); rename must not trust them | [V] `lib/rigor/analysis/runner.rb:331-335` |
| Plugin narrowing | Two facts on the existing fact channel, not new hooks | [P] |

**Corrections found during synthesis.**

1. `GenuineSend` does not lift net-ssh's `socket.send(data, 0)` blocker: it answers "reflective" for `Dynamic`, `top`
   and every opaque carrier (`lib/rigor/inference/genuine_send.rb:34` [V]).
2. The consults' family definitions differed. Fable's included every project class under any project ancestor, so
   renaming `Post#title` would rename every model's `title` through `ApplicationRecord` [I]. WD2 takes the narrow one.
3. The confirm tier's residue is not always outside the source [V]. kramdown's
   `def self.define_parser(name, ..., meth_name = "parse_#{name}")` (`lib/kramdown/parser/kramdown.rb:329`) feeds
   `send(@parsers[name].method)` on implicit `self` in a block (`:149`, `:234`); `parse_blank_line` is spelled once, at
   its `def`. A fixture prints `[:blank]` before and raises after. WD5's lexical-self rule closes it, so this refutes
   the argument for a confirm tier, not the tier.
4. A break can be silent [V]. redmine checks `private_instance_methods.collect(&:to_s).include?(method_name)` for a
   built `"receive_#{klass}_reply"` and otherwise ignores the email (`app/models/mail_handler.rb:157-162`). Both
   designs refuse it.

## Open measurements

All are columns of one tool, `tool/rename_census.rb` (slice R5b), on private copies of ten survey targets (alba, slim,
rgl, kramdown, faraday, liquid, net-ssh, mail, redmine, conference-app).

| # | Measurement | Decides |
| --- | --- | --- |
| M1 | For the ~64 computed sinks left after the ladder: name provenance; whether an annotation narrows the receiver; a `TracePoint` run of each suite recording `send`-family hits on confirm-renamable callees; closed % strict vs confirm; what clients show for `needsConfirmation` | Whether decision 1 is ever revisited |
| M2 | Share of sinks each WD5 rung settles; strict closed % after all rungs | Whether strict rename exists outside conference-app |
| M3 | 50 zero-bound, otherwise-closed methods adjudicated (dead, API, convention, computed) | `external.no-visible-caller` |
| M4 | Families under a core/stdlib ancestor that calls by name | Form of `external.framework-facing` |
| M5 | Implicit-`self` calls in opaque blocks; does the yielder rebind `self`? | A self-preserving-block rung |
| M6 | Does a sibling `didSave`, or `db/schema.rb` under rigor-rails, move the token? | Plugin inputs in the token |
| M7, M8 | Foreign rows unsafe today; typed verdicts rooted at a loop- or block-written local | Size of the closed hole; cost of `site.fragile-flow` |
| M9 | Mastodon save round with and without the harvester; p95 of demand-only `references` | R4b, the lens default |
| M10, M11 | Sole-blocker counts of four refuse-leaning rules; family-size distribution | What to narrow first; a duck-family arm |
| M12–M18 | Costs of the v2 folds: computed surface writers, code consumers, unclassified files (and tier-0 scan time), comment code by segment kind, the generated protocol table, `super` rows, open includer sets | Whether each fold binds as drafted |

Partial M1 (30 of ~64 sites, read, not run [V]): one in-source construction the rule misses (kramdown, implicit
`self`), none on an explicit untyped receiver. No annotation narrows alba's `target.__send__(@name)` sites
(`lib/alba/association.rb:80`, `resource.rb:155`, `:273`), faraday's JSON middleware, liquid's `condition.rb:131`,
`:192`, or several redmine sites. Four of five projects keep such a site.

## Proposed ADR-136: references and rename read one name ledger; rename refuses unless it is closed

The ADR-136 draft as the v2 synthesis wrote it; ADR-136 was accepted on 2026-12-02 and its file is proposed in
PR #3544. Stakes: high, since a wrong rename breaks a correct program without a diagnostic.

**Context.** `rigor lsp` has no `references`, lens or `rename` (#2730). A rename that skips unresolved sites breaks the
program there, the false positive AGENTS.md weighs most. Discovery has known gaps (80 open DECL-cluster issues [P]),
and types are tuned against false positives, not for soundness (#1220, #2925, #3343;
`docs/internal-spec/language-server.md:146-166` [V]). A refusal table written by review is expected to be incomplete.

**Decision.** A rename is offered only when every place the project's files spell the name has a positive
classification, every definition of the family is in hand, and no listed taker of a name or of code can reach the
family with something the source does not fix. Anything else refuses, naming its reason and sites. The refusal list
and `references` are the product. **Method rename is not offered until WD9's gates pass on an implemented
predicate**: the ADR decides the ledger, its invariants, references and local rename; WD4's method table enters the
binding spec only with the slice that implements it. A new break class adds a fixture and a row, not an amendment.

### WD1: the ledger

`Rigor::References` (`lib/rigor/references/`, no LSP types) builds a row per occurrence of one method name:

```ruby
Row = Data.define(:path, :digest, :range, :shape, :verdict, :targets, :reason)
# shape   — :def | :call | :super | :attr_write | :compound_write | :call_target | :operand | :symbol | :to_proc
#           | :string | :comment | :local | :ivar | :heredoc_tag | :rbs_member | :template_word | :text_word
# verdict — :bound | :foreign | :inert | :other_name | :unresolved
# targets — [SymbolId], "Owner#name" as ADR-46 and #143 spell it; reason — a WD4 code
```

Three tiers, on demand: 0, `bytes.include?(stem)` then WD6's boundary scan (recomputed); 1, one Prism walk per
candidate Ruby file (keyed by content digest); 2, typed verdicts for call-shaped, `super` and reflective rows (WD7).

**The corpus** is every text file under the root, dotfiles included, outside `VENDOR_DIRS`
(`lib/rigor/analysis/reachability/project_files.rb:13`) and git-ignored paths. Master's globs are `**/*.{rb,rake}`
and `**/*.{erb,haml,slim,yml,yaml,json}` (`lib/rigor/cli/unused_command.rb:40`, `:46` [V]), which miss `exe/` scripts
and `Rakefile` (A4). Ruby is recognised by extension (`.rb`, `.rake`, `.ru`, `.gemspec`, `.thor`, `.jbuilder`,
`.builder`, `.rabl`), basename (`Rakefile`, `Gemfile`, the other `*file` DSLs, `.irbrc`, `.pryrc`) or a `ruby`
shebang, and is parsed. `.rbs` under signature paths gives member rows. Templates (`.erb`, `.haml`, `.slim`, `.liquid`)
are word-scanned as `mention.template`; any other non-binary file as `mention.unclassified-file`. Stated limits: a
git-ignored file the program reads, and a file outside the root. Reflective spellings come from
[ADR-132](../adr/132-reflective-call-view.md)'s seam, lexical owners from `DeclarationWalk`, definers from #143.

### WD2: the family

`F(n)` is the override-connected component of the definer under the cursor, to a fixpoint: H is the ancestors and
project descendants of every member of F; F is the classes in H defining `n` on that side. An ancestor that does not
define `n` does not pull its other descendants in. A call reaching two components is `site.split-receiver`. A
module-function or `extend self` method has both sides in one family (`discovery_index.rb:194` [V]).

### WD3: verdicts

**Reverse ancestry** (`descendants`, `includers`, `extenders`) is a fold over #143's bundles, built in R3. A module's
includer set is **open** when it carries `ENVELOPE_OBJECT_EXTENDED_MARK` (`discovery_index.rb:250`), or a mixin call
names it on a receiver that is neither a constant nor lexical `self` (A5b), or a mixin call has a non-constant
argument that could be it. A `def n` with a known owner is **proven outside H** only when the owner is an unrelated
class, or a module with a closed includer set holding no class related to H; otherwise it is `definer.unowned`.

For a call-shaped row, RT is each receiver class plus its project descendants; for implicit `self` in a module body,
the includers and extenders when closed, else `site.open-mixin-self` (A5c).

- **bound** iff every lookup from RT lands in F, at least one does, and `Reflection.method_definers(...).closed?` holds for it (ADR-119 A6).
- **foreign** iff the first definer on the chain lies outside F, no descendant defines `n` in F, the chain is
  untruncated, no unnamed mixin sits ahead (`DiscoveryIndex.unnamed_mixin_on_chain?`, `:398`), and no module in F has
  an open includer set.
- **unresolved** otherwise.

**`super` rows.** Every `super` inside a `def n` is a call of `n` past the definer. Prism's `SuperNode` and
`ForwardingSuperNode` have no name field [V], so the walk emits the row from the enclosing `def`. It is bound or
foreign by where it lands, and `site.forwarding-super` when it reaches a `method_missing` or nothing (A11, A11b).

**Downgrades to unresolved:** a `Dynamic`, `top` or lower-bound receiver; unknown `self` (`Scope#entering_opaque_block`
or top level); a plugin-answered call; a receiver rooted at a local written in a loop, block or lambda of the same
`def` (`site.fragile-flow`; `language-server.md:164-166` [V]). The ledger reads `ResolutionChain` and
`candidate_set`; it does not re-run the call ladder (#3358).

### WD4: the refusal table

**(R)** marks codes added or changed after the red team.

| Group | Code | Refuses when |
| --- | --- | --- |
| Definitions | `definer.kind` | A definer in F is not a plain lexically owned `def` (`attr_*`, alias, literal `define_method`, `Struct`/`Data` member, delegator, plugin-synthetic, RBS-only, `@rbs!`) |
| | `definer.unowned` (R) | A `def n` or definer literal not in F and not proven outside H (unknown `self`, `Class.new do`, `included do`, eval block, nil owner, open-includer module, contested ADR-119 entry) |
| | `definer.outside-analysis` | The same, outside `paths:`; `test_paths:` lifts it |
| | `definer.computed-on-family` (R) | A definer, aliaser, remover or visibility setter takes a computed name and its receiver or lexical class meets H |
| | `definer.computed-untyped` (R) | The same on an untyped or non-lexical receiver. Global. |
| | `definer.reads-own-name` | The body uses `__method__` or `__callee__`. Stated limit: a callee reading `caller` sees the new name (A13). |
| | `definer.top-level`, `definer.library-owned` | F is a top-level `def`; the owner is not project-owned or a dependency reopens it |
| | `surface.open` | A class in H carries an open-names, dynamic or refined mark, a rewritten surface, a removal of `n`, an unnamed mixin, or a `possible_*`/`contested_*` entry for `n` (`discovery_index.rb:95`, `:242-263`, `:380`, `:415`) |
| | `surface.incomplete-hierarchy` (R) | An expression superclass, a truncated chain, `candidate_set` declines, or a module in F has an open includer set |
| | `name.protocol` (R) | `n` is called by Ruby or a library without being spelled. Generated from the pinned CRuby tree (ids passed to `rb_funcall*`, `rb_check_funcall*`, `rb_respond_to` under `references/ruby`), plus a convention list (`update`, fiber-scheduler hooks, `json_create`), with a drift spec |
| | `name.interface-member` | Any RBS interface declares `n` |
| External | `external.declares`, `external.unknown-ancestor` | A chain in H reaches a non-project declaration of `n`, or an external entry RBS does not know (`lib/rigor/scope/resolution_chain.rb:97` [V]) |
| | `external.framework-facing` | A public or protected definer under a non-project ancestor outside `Enumerable`, `Comparable`, `Kernel` |
| | `external.no-visible-caller` | No row is bound (M3) |
| | `external.packaged-api` (R, annotation) | In a gemspec project, any visibility: offered with `needsConfirmation`, "callers and subclasses outside this workspace are not renamed" |
| Spellings | `site.untyped-receiver`, `site.unknown-self`, `site.lower-bound-receiver`, `site.unresolved-class` | WD3 could not type the row, or the class does not answer `n` |
| | `site.split-receiver`, `site.forwarding-receiver` | Lookups land inside and outside F; or find nothing where `method_missing` may forward |
| | `site.forwarding-super` (R), `site.open-mixin-self` (R) | WD3's `super` and module-`self` rules |
| | `site.plugin-answered`, `site.fragile-flow`, `site.paired-accessor` | A plugin answered; WD3's flow downgrade; a compound write with only one of `n`/`n=` in F |
| | `mention.reflective`, `mention.to-proc`, `mention.symbol` | A literal name argument of a WD5 name-taker; `&:n`; any other `:n`, `%i[]` element, hash key or label |
| | `mention.string` | A string whose whole value is `n`, or holding it after `.`, `#`, `:` or `&:` |
| | `mention.string-eval` (R) | A whole word in a code consumer's literal or constant-set argument |
| | `mention.comment-code` (R) | `.n`, `#n`, `n(` or `{Owner#n}` in a comment. Draft, pending M15. |
| | `mention.template`, `mention.unclassified-file` (R), `mention.unparsed` | A word in a template; in an unclassified text file (named); in an unparsable or untyped file, `@rbs!` block or after `__END__` |
| | `mention.rigor-config` | `Owner#n` as a `.rigor-effects.yml` or `effects.attribution:` key (`lib/rigor/effects/method_key.rb:5-13` [V]) |
| | `mention.unclassified` | A lexical match no row covers (WD6) |
| | `pattern.constructs-name` (R) | An interpolated symbol, or a string with `to_sym`/`intern`/`to_proc`, whose skeleton can spell `n` |
| Computed | `dispatch.computed-on-family` | A dispatcher or name consumer with a computed name whose receiver meets H |
| | `dispatch.computed-untyped` | The same on an untyped receiver or unknown `self`. Global. |
| | `eval.computed-code` (R) | A code argument that is neither a plain literal nor a constant-string set. Global. |
| New name | `new-name.invalid`, `new-name.protocol` (R) | Not a method identifier, a keyword, a kind change; or a protocol, interface or convention name |
| | `new-name.taken`, `new-name.in-use`, `new-name.shadowed` | H or its external chain defines `m`; `m`'s ledger has a row bound to H or any unresolved row; `m` is a local at an implicit-receiver site |
| | `edit.not-isomorphic` | The re-parse at the target Ruby version differs beyond the substituted names |
| World | `world.unsaved`, `world.moved`, `world.incomplete`, `world.cold` | A dirty buffer (`buffer_table.rb:97` [V]); the token moved twice; a file unclassified or a budget stop; #143's fold view not ready |
| | `client.cannot-apply` | No `documentChanges`, or no `changeAnnotationSupport` when an annotation is due |

Inert, not refused: a comment with no code-shaped segment, a prose word in a string or regexp, a heredoc tag, and an
ivar, cvar or gvar of the same spelling. Stated limit: a code consumer no list names
(`Mustache.render("{{label}}", obj)`). Edited without typing: the old-name operand of `alias`/`alias_method` and
literal visibility operands on implicit `self` in a class body of H.

**Local variables** (separate provider, no ledger; not probed by the red team) refuse on: `local.reflective`
(`binding`, `local_variables`, `local_variable_get`/`_set`, string `eval`); `local.keyword-parameter`;
`local.named-capture`; `local.implicit` (`it`, numbered parameters); `local.new-name-taken`,
`local.would-shadow-call`, `local.new-name-invalid`; `local.rebinds` (the re-parse resolves a local differently).
Shorthands (`f(x:)`, `{x:}`, `in {x:}`) expand to `x: y`; `# @rbs x:` is rewritten. Stated limit [I]: a callee
reading a block's `Proc#binding`.

### WD5: computed names and computed code

| Role | Members | Declared in |
| --- | --- | --- |
| Invokers | the `send` family, `method`/`instance_method` chains, `bind_call`, `&expr` | ADR-132's seam |
| Name consumers | `respond_to?`, `*method_defined?`, bare handles incl. `singleton_method`, `enum_for`, `to_enum`, `inject`, `reduce`, `try`, `to_proc` on a non-literal Symbol | new `NAME_CONSUMERS` role |
| Surface writers | `DEFINERS`, `SINGLETON_DEFINERS`, `ALIASERS`, `VISIBILITY_SETTERS`, `remove_method`, `undef_method`, `attr_*`, delegator macros, non-literal `Struct.new`/`Data.define` | ADR-132 WD4 |
| Code consumers | `STRING_EVALUATORS`, `Binding#eval`, `ERB.new` + `#result`/`#run`, `ISeq.compile*`; gem engines via a plugin fact | ADR-132 WD4; new `CODE_CONSUMERS` |

Every role is a may-consumer. **Role closure check:** a spec derives every core-RBS method with an `interned`
parameter (`references/rbs/core/builtin.rbs:271` [V]; at least 45 in three files) and fails on one in neither a role
nor a not-a-method-name table (`instance_variable_get`, `const_get`, `autoload`, …). Derivation cannot be the list:
RBS types `private`/`public`/`protected`/`module_function` operands as `Symbol | _ToStr`
(`references/rbs/core/module.rbs:1226-1228`) and `inject`'s as `Symbol`.

**Name ladder.** The first rung that settles a taker as unrelated wins:

| Rung | Settles when | Applies to |
| --- | --- | --- |
| 0 | Typed receiver whose class defines its own `send` (`GenuineSend`) | `send` family |
| 1 | Typed receiver class set, with descendants, disjoint from H | all |
| 2 | Public-only taker and F all private | invokers, consumers |
| 3 | Argument a finite constant set without `n` | all |
| 4 | Interpolation whose literal skeleton cannot spell `n` | all |
| 5 | Unmodified name parameter of the enclosing `method_missing`/`respond_to_missing?` | invokers |

Rung 5 holds only because every call site is a row, `super` included (A11b). What remains is `…computed-on-family` or
`…computed-untyped`. **Lexical self:** an implicit-`self` taker in an opaque block, or a surface writer in a class
body, inside class C counts as on-family for C's cone as well as untyped (kramdown, A2). **Code ladder:** a plain
literal's words are `mention.string-eval` rows; a constant-string set's values likewise [I: needs the literal type to
survive]; anything else, interpolated heredocs included, is `eval.computed-code`. No receiver rung exists for code.

### WD6: three closure invariants

- **Byte coverage.** Every boundary match of the stem, and every literal whose value is the name, lies in exactly one
  row, counted by a regexp scan sharing no code with the walk. Identifier bytes are `[A-Za-z0-9_]` and 0x80 and above;
  a match after `@`, `@@` or `$` is another name. Specs: row count equals match count; a walker with one arm removed
  yields `unclassified`; a require-hygiene spec.
- **Node-kind closure.** Every `Prism::Node` subclass with a name-bearing field is classified or declared irrelevant
  (Prism 1.9.0: 151 classes, 46 with `name` [V]); a twin covers `depth`/`locals` for locals.
- **Name-implicit closure.** `super` nodes imply the enclosing `def`'s name. Other nodes imply fixed names (`.()` →
  `call`, index write → `[]=`, interpolation → `to_s`, splat → `to_a`, `**` → `to_hash`, `for` → `each`, `when` →
  `===`, patterns → `deconstruct*`, masgn → `to_ary`), each of which must be in the protocol table.

### WD7: freshness

No key is assembled here; `generation` is never one. Tier-1 rows are a pure function of a file's bytes, target Ruby
and schema version. Typed rows for `references` and the lens are valid under the world token the #3493 slice exposes
(per-file input digests with buffers overlaid, plus fingerprint and effects identity,
`project_context.rb:212-214` [V]); see the [read ledger note](20261202-v050-design-incremental.md). Rename reads no
stored verdict: it requires clean buffers, reads the token, recomputes, rereads, retries once, then `world.moved`. A
location is sent only against the bytes it came from. A `didChange` queued behind `references` or `rename` answers
`ContentModified` (`lib/rigor/language_server/loop.rb:41-44` [V]). Limit, for M6: a plugin-read input outside the
fingerprint may not move the token [I].

### WD8: dependencies

- **ADR-132** (accepted 2026-11-12, not landed): S0 (seam, `Spellings`, matrix, ratchet), two new roles and
  removers, and the closure spec. Its handle readers omit `singleton_method` (`132-reflective-call-view.md:78` [V]).
  `references` and the lens do not depend on it.
- **`references/ruby`** for the protocol generator (R5a), read-only as AGENTS.md reserves it for catalog extraction.
- **#143:** `LocalBinding` (R1); `candidate_set` with `:site` (rename proceeds only on `closed`);
  `Reflection.method_definers` returning `SymbolId`; `DefinitionSites` and the contributor rule; the fold view for
  reverse ancestry; RBS positions for `sig/` edits.

### WD9: gates

| # | Gate | Slice |
| --- | --- | --- |
| 1 | **Must-not-break corpus** at `spec/fixtures/rename/must_not_break/<name>/`: a program and the edit an incomplete predicate would emit. (a) Ruby shows they differ; (b) the predicate refuses or emits an output-preserving edit. Seeded with the 24 red-team fixtures (21 refusals; A4 a complete edit; A8 the annotation; A13 a pinned limit) and eight earlier witnesses. Only grows. | (a) R0, (b) R5b |
| 2 | Execute-both per code: each reason has a refused fixture, and stubbing the reason off shows the break | R5b |
| 3–5 | Accepted renames preserve Ruby output; parse isomorphism; n→m→n returns the original bytes | R1, R6 |
| 6 | `rigor check --no-baseline` is the same before and after, with `m` read as `n` | R6 |
| 7 | **An independent red-team round on the implemented predicate finds no High break**; its breaks join gate 1 | Entry to R6 |
| 8 | Survey suites unchanged under sampled renames, attached to the PR | R6 |

### WD10: surface

`references` returns bound rows (a bound `super` at its keyword), plus definers on `includeDeclaration`; unresolved
rows and unclassified files are counted in one `window/showMessage` and listed in `window/logMessage`. The lens shows
"N references" and "M unresolved", default off until M9. `prepareRename` answers `{range, placeholder}` or
`RequestFailed` (-32803) with the first reason in the message and the full `{code, sites}` list in `data`. `rename`
edits name tokens only, one `TextDocumentEdit` per file. Never edited: templates, other text, `.rigor-baseline.yml`.
Later arms: `sig/`, effects keys, `attr_*` pairs, plugin facts `:method_references` and `:convention_callers`. A
`rigor references` command follows the census under [ADR-126](../adr/126-cli-grammar-and-catalogue.md).

### Rejected alternatives

Renaming resolved sites only (the silent miss); renaming every same-named token; a resolved-call index from the
typing path (the ladder returns a type, not a callee, #3358); a stored index keyed on `generation`; trusting
discovery tables for completeness; confirm by default (decision 1); the wide family; a method table accepted by
review (20 breaks); a hand-kept protocol table (five misses, A6); roles derived from RBS alone; refusing on callees
that read the caller's frame (A13); refusing gem private methods called from public ones (A8).

### Consequences

A missing classifier arm is a refusal, never a miss, and one reason table serves spec, message and census. Method
rename is refused for most methods of most projects and may never ship. The walk is one more traversal, `foreign` a
third reader of the resolution chain, and the protocol table one more generated catalog to keep in step with CRuby.

## Computed names: why refusal

Behind decision 1. Opus argued strict: names come from method tables and `+`, so a confirmation is the only barrier,
and it would show on nearly every rename. Fable argued confirm: literals and fragments are caught, so the residue is
external, and no annotation narrows it. The evidence: Fable's "residue is external" is refuted by kramdown; Opus's
method-table and concatenated names are real shapes, one silent; Opus's "typing a few sites unblocks rename" is false
in 4 of 5 projects; Fable's "strict refusal is permanent there" holds for alba, liquid, redmine and faraday's public
methods.

The red team settled the weight: all 20 breaks sit in the part of the predicate both policies share, and a confirm
tier rests on the rest being closed. A refusal's cost is bounded; a wrong edit's is not and need not raise. A dialog
on every rename is not read. Loosening strict later is additive; tightening confirm takes a rename away. An opt-in is
not considered before gate 7 passes; if it is, its shape is a reviewed list of sites in `.rigor.yml`, not a switch.

## Slices and the v0.5.0 scope

The first three rows are not #2730's; their placement is in the [horizon note](20261202-v050-design-horizon.md).

| # | Slice | Depends on | v0.5.0 |
| --- | --- | --- | --- |
| — | ADR-132 S0; #143 S0–S2; the #3493 token slice | — | Yes |
| R0 | ADR-136 (PR #3544) and the must-not-break corpus with gate 1(a) (25 differing runs [V]) | ADR acceptance | Yes |
| R1 | Local-variable and block-parameter rename; a method target answers "not available yet". Gates 3–5, one fixture per `local.*` code, a red-team pass in review. | `LocalBinding` | Yes |
| R2 | `References::OccurrenceScan`: WD1 corpus, tiers 0–1, WD6 invariants; A4's files read as Ruby | — | Yes |
| R3 | Family, reverse ancestry, WD3 verdicts with `super` rows, partial `references`; a fixture per verdict and `site.*` reason; a latency table | R2; #143 S0, S2 | Yes if #143 lands; else v0.6 |
| R4, R4b | The lens (default off); harvesting through `on_file_indexed` (M9) | R3; the token slice | No (follow-up issue) |
| R5a | Generated protocol table, convention list, role closure spec | ADR-132 S0 | No |
| R5b | The full predicate, `tool/rename_census.rb`, the method table in `language-server.md`; `prepareRename` on a method returns the refusal report only. Gates 1(b), 2; M1, M12–M18. | R3; R5a | No (follow-up issue; v0.6) |
| — | Decision gate: the maintainer applies decision 3 to the census | R5b | — |
| R6–R8+ | Method rename for `def`-only families; `sig/` and effects-key edits; one arm per PR by sole-blocker count | gate 7 | No |

The rename half closes at "references plus a refusal report" if strict closes under 5% on most targets, gate 7 keeps
finding High breaks after two rounds, or a gate-1 fixture needs a rule whose cost the maintainer rejects. #2730's
criteria allow this. It is the likely outcome: strict was 0% on five of six projects before v2's folds [P].

**Horizon fit.** The ledger is a fold of the declaration stream and ADR-132's view; no walk under `language_server/`
recognises a spelling; entries carry ADR-119 certainty; freshness is #3493's token; the protocol table is generated
data under `data/`. It deviates on purpose by re-typing candidate files on demand. The Fable horizon placed rename at
v0.6.0, the Opus horizon at v0.9; after the red team the Opus placement looks closer for R6.

## Risks

- The table is still incomplete; gates 1 and 7 bound the risk without removing it.
- A gem's name-taker or code consumer no role lists is invisible; the closure spec covers core RBS only.
- Engine types are not proofs: a wrong class over-edits (bound) or under-edits (foreign). Cross-check [I]: an ADR-46
  edge to `Owner#n` from a file whose `n` rows are all foreign should make them unresolved.
- M12–M18 are unmeasured. A protocol table emitting `size` or `name`, `mention.comment-code` in a documented project,
  or `mention.unclassified-file` over locale files could each refuse most methods. `eval.computed-code` is global.
- The protocol generator is a regexp over C sources [I], checked only by A6's four names.
- Partial M1 is thin (30 of ~64 sites, one reader, no trace). Rename types every candidate file at 34–266 ms each [P].
- Local rename has not been red-teamed.

This is wrong if the maintainer wants rename to work most of the time (then a preview grouped by the refusal table is
the product), if the census shows the folds cost little, if a second red-team round finds as many breaks (then method
rename should be closed, not deferred), or if M9 rules out the lens.

## Appendix: red team

The red team read the first synthesis's ADR draft as written. Each fixture held a `before/` program and an `after/`
tree with the edit the draft emits (family `def` names and bound rows renamed; inert, foreign and out-of-corpus rows
left). Flake Ruby 4.0.5 ran each pair: all 25 pairs over 24 fixtures differ, reproduced by the v2 synthesis. No
fixture holds a listed computed sink. A `rigor check` at `56b1b2e9f` confirmed the typed verdicts the attacks rely on
(A1, A5).

| # | Shape | Break when run | Why the draft missed it | Sev. | Disposition |
| --- | --- | --- | --- | --- | --- |
| A1 | A helper runs `klass.define_method("#{part}_name") { "Dr. #{super()}" }` on `Employee`; rename `Person#full_name` | Silent: the `Dr.` override is orphaned | Computed definers were no sink; discovery marks the enclosing module (`scope_indexer.rb:2700-2709` [V]) | High | Fold F1: `definer.computed-*`; M12 |
| A1b | `klass.alias_method(old, cur)`, `cur` built by `join` | `NameError` at load | As A1 | Med | Fold F1 |
| A2 | `private HIDDEN`, `HIDDEN` built by `join` | `NameError` at load | Only literal operands were rows (`scope_indexer.rb:5375-5377` [V]) | Med | Fold F1 |
| A2b | `private(*instance_methods(false).grep(/\Astep_/))` | Silent: method turns public | Regexp words inert; enumeration fed a visibility call | Low | Fold F1; A2's rule covers it |
| A3 | `instance_eval(TOTAL_FORMULA)`, constant `"subtotal + tax"` | `NameError` | Prose words inert; ADR-132 keeps `eval` out of the view (`:84` [V]) | High | Fold F2, stronger: `eval.computed-code`; softer word rule priced by M13 |
| A3b | `ERB.new(<<~T)` with `<%= heading %>`, `.result(binding)` | `NameError` in `(erb)` | Not code-shaped; ERB not a consumer | High | Fold F2 |
| A4 | `exe/report` and `Rakefile` call `Report.new.headline` | `NoMethodError` from both | Outside the globs (`unused_command.rb:40`, `:46` [V]) | High | Fold F3: complete edit |
| A5 | Object-extended `module Shouting; def label = super.upcase; end` | Silent: `ITEM` becomes `item` | Marked module outside F counted as proven outside H | High | Fold F4 (and F9) |
| A5b | `[Item].each { \|k\| k.prepend(Shouting) }` | Silent | Block-variable prepend marks no class | High | Fold F4 |
| A5c | A mixin's `"<#{label}>"` included by `Item`, extended onto `Tag` | `NameError` on `Tag` | RT for module `self` undefined | Med | Fold F4 |
| A6 | `succ`, `size`, `to_open`, `instance_variables_to_inspect`, `Observable#update`, each with one explicit call | `Range#each`, `each_slice.size`, `Kernel#open`, `inspect`, `add_observer` break | Not in the hand table or rbs 4.2.0's 82 interface names [V] | Med | Fold F5; M16 |
| A7 | Rename `Pair#parts` to `to_ary` | `puts` and destructuring change | No implicit-name check on `m` | Med | Fold F6 |
| A8 | A gem's private hook overridden outside the workspace | Silent | `packaged-api` was public only | Med | Annotation for every visibility (F7); refusal rejected |
| A9 | `singleton_method("build_#{kind}").call` | Abort (a separate CRuby segfault) | `singleton_method` in no role | Med | Fold F8 as a closure check |
| A9b | `:"total_#{part}".to_proc.call(self)` | `NoMethodError` | `to_proc` without `&` was no sink | Med | Fold F8 |
| A10 | A YARD `@example` run by a vendored doctest gem | `NoMethodError` in the doctest | Comments inert; evaluator vendored | Med | `mention.comment-code`, pending M15 |
| A11 | `LoudItem < SimpleDelegator` with `def label = super.upcase` | `NoMethodError` via `method_missing` | Foreign verdict; `super` has no name bytes [V] | High | Fold F9 |
| A11b | `LoudProxy < Proxy` whose `method_missing` forwards with `public_send(name)` | `NoMethodError` | Rung 5 assumed every call site was a row | High | Fold F9 |
| A12 | `config/app.ini` read by a vendored gem with `public_send("#{k}=")` | `NoMethodError` for `host=` | Data file outside every glob | Med | Fold F3; M14 |
| A13 | A callee records `caller_locations(1,1).first.label` | The label text changes | Only `__method__` was covered | Low | Stated limit; extension rejected |

**Probed and correctly refused:** `&:n`, `method(:n)`, `respond_to?(:n)`, literal `alias_method`; renaming
`method_missing` or protocol names (`<=>`, `each`, `to_s`, `coerce`); computed `def_delegators` (open-names mark,
#2793); `SimpleDelegator` without override; `json_create`, `marshal_*`, `to_json`, `pretty_print`; `Struct`/`Data`
members and refinements; `%w[n]`, `__END__`, `when :n`, `in {n:}`, `.erb`; a rename to `Label` or `it`
(`edit.not-isomorphic`, if the re-parse uses the target version [I]).

**Precision costs:** P1 labels and unrelated symbols (partly fixed: a foreign definer literal is not a mention);
P2 locale keys (M14); P3 interface member names (accepted; M10, M16); P4 `@label` as a match (fixed by WD6); P5 error
text equal to the name (accepted); P6 uncalled methods (M3); P7 mixin template methods (fixed by F4); P8 heredoc tags
(fixed) and `__END__` text (still refuses); P9 the cost of F2, F9 and the comment rule (M13, M17, M15).

The red team's closing remark, that nothing proved each break class has a refusal, became WD9 gates 1 and 7.
