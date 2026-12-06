# ADR-137 — A definition channel is a surface write, read by one positional rule

Status: **Accepted, 2026-12-06.**

Tracked in: #3774; #3764, #3765, #3766, #3606, #3756, #3757, #3758, #3747, #3748, #3733, #3295; #3761, #3762,
#3763; #1650.

Grounding: the design consult of 2026-12-06 recorded in #3774. It ran 85 single-file programs against Ruby and
against master, a prototype of the read rule in four variants over seven corpora, and a census of write sites
over 34 corpora. The programs are in the repository as witness fixtures
(`spec/integration/fixtures/surface_write_witness/`) and the census as `tool/surface_write_census.rb`, which
reproduces the consult's counts over the 34 checkouts
[`docs/agents/measurement.md`](../agents/measurement.md) § "Surface-write census" names. The figures below are
the consult's single runs unless a spec is named beside them. ADR-49 archetype: deliberative. Stakes: high. Every figure this ADR weighs is a diagnostic on a correct
program or a typed call turned `Dynamic`.

## Context

A program changes what `C#n` dispatches to in more ways than `def`: `define_method`, a string `class_eval`, a
mixin on a receiver no constant names, a hook that writes its includer, a macro, a singleton method on one
object. Rigor reads a recorded `def` as the answer unless a mark says the answer may have moved. Each mark was
added for one spelling: `<dynamic>`, the three open-names marks, `<class-mixed>` with its `-via` and `-on`
forms, `<object-extended>`, and the singleton-hook decline (`discovery_index.rb:244–294`,
`inference/singleton_hook_decline.rb`). Eleven issues each name one more spelling (#3764, #3765, #3766, #3606,
#3756, #3757, #3758, #3747, #3748, #3733 and #3295).

The consult found three things that change how that family should be read.

1. **The family is wider than its issues, and most of it is in code the indexer does attribute.** Of the 85
   programs, master folds a condition wrongly on 58. The 58 include a computed `define_method` in the class's
   own body, a string `class_eval` in the class's own body, `inherited`, and class macros. ADR-119 concedes
   this in its marked-entry bullet: "Marked entries keep exactly master's declines and add none". Channels the
   indexer cannot attribute were reviewed against a standard the attributed ones never met, which is why #3732
   and #3744 did not converge.
2. **The wrong answer is not only `flow.always-truthy-condition`.** Master reports `call.undefined-method`,
   `call.wrong-arity` and `def.method-visibility-mismatch` on correct programs in the family (`probes/q13_*`,
   `probes/q14_*`, `probes/x06_*`; the last is #3785).
3. **No corpus diagnostic depends on the family today, in either direction.** The diagnostic rows of
   pre-#3732, master and every prototype variant are equal on eight corpora. What a model buys is convergence
   and typing precision, not a row count.

## Decision

**Every way a program changes what `C#n` dispatches to is one fact, a surface write, filed at the primitive
verb that performs it. Every read consults the writes by one rule over chain position. What the rule cannot
bound is a named assumption with a witness, never a list of spellings.**

The criterion, for any channel found later: a channel earns no mark of its own. It is a row the classifier
files with a target in the lattice below, or it is one of the named assumptions and has a fixture that
witnesses it. A read declines because of where a row lands and what it may carry, and never because of how the
write was spelled.

### WD1 — The surface write

A surface write is `(target, side, kind, payload, site)`.

- **Target**, a closed lattice:
  - `Exact{C…}`: the named classes or modules;
  - `Sub(X)`: `X` or a subclass (`self` in a singleton method of `X`, the parameter of `X.inherited`);
  - `Inst(X)`: one instance of `X`, for a write on an object;
  - `Fresh(S)`: a class or module made at the site, with superclass `S`, that no earlier read can name;
  - `Ext(name)`: a constant the project does not declare;
  - `Mixers(M, verb)`: whatever mixes `M` in by `verb` (the parameter of `M.included`);
  - `Top`: no bound.
- **Side**: instance or singleton.
- **Kind**, which fixes where the write lands on the target's chain: `table` (at the entry), `prepend` (ahead of
  it), `include` (just behind it), `object-singleton` (ahead of the whole chain of one object).
  A removal (`remove_method`, `undef_method`) and a visibility verb (`private`, `public`, `protected`,
  `private_class_method`, `public_class_method`, `module_function` with names) are `table` writes: each files
  or drops an entry on the receiver's own table, and `class S < B; private :foo; end` makes `S` the owner of
  `foo`. A visibility row with a literal name contests that name for `:visibility` only (WD4); one with a
  computed name is `Every`, and one on a receiver the classifier cannot bound has target `Top`.
- **Payload**: `Names{…}`, `Closure(M)` (the names a module's closure defines), or `Every`.
- **Site**: the file and position, for reporting.

A row is filed at the primitive verb, not at its callers. A macro `def self.make(n) = define_method(n) { … }`
is one row at the `define_method`, with target `Sub` of the macro's class and payload `Every`; a call of
`make` files nothing.

### WD2 — The classifier is total and fails closed

A receiver the classifier does not recognise is `Top`. A name or a module it does not recognise is `Every`. A
receiverless verb in a block passed to a method it does not know is `Top`.

Bounds come only from facts the index holds before typing: the lexical `self`, the write sets of locals and
constants, freshness, the hook protocol, guards, the syntactic kind of an argument, and RBS parameter types.
An inferred type never bounds a target. Typing reads the rows, so a row that read a type would make each a
premise of the other.

The verb set is a table that classifies every method of `Module`, `Class`, `Kernel`, `BasicObject` and
`Binding`, and the main object's own methods. `spec/tool/surface_write_verbs_spec.rb` holds the table to an
interpreter with RubyGems off, at the pinned Ruby: a method the table does not classify fails it, a row for a
method Ruby does not have fails it, and so does a Ruby whose minor version the table was not reviewed at.

### WD3 — One positional read rule

For a read `(C, n)` that the tables answer at chain index `i`, a row that lands on entry `j` of `C`'s chain
matters when:

| Kind | Matters when |
| --- | --- |
| `prepend` | `h(j) ≤ i`, where `h(j)` is the first entry of `j`'s prepend block, and `j` itself where `j` prepends nothing |
| `table` | `j < i`, or `j = i` with a literal name |
| `include` | `j < i` |
| `object-singleton` | always |

Each line is where Ruby would find the written method before the recorded one. A new prepend lands at the head
of the target's prepend block, ahead of the modules the target already prepends, so it matters to an answer
found in one of them: with `class C; prepend P1; end` and `P1#foo` the recorded answer, `C.prepend(P2)` gives
`[P2, P1, C]` and `P2#foo` answers (`probes/x03_*`). A `table` write with payload `Every` on the answering
entry itself is the one case left out, and it is assumption NR (WD5).

The rule generalises `DefinerResolution.external_ahead?` (`inference/definer_resolution.rb:205`) from "an
external entry ahead of the answer" to "an open project entry ahead of the answer", and it gives
`ResolutionChain::Relevance.discharged?` (`scope/resolution_chain/relevance.rb:44`) the position it lacks
(#3748).

### WD4 — Two tiers

- **Contested**: the payload names `n`. Every question declines. The storage is ADR-119 WD1's `possible_*` and
  `contested_*` members; no new decline path is added. The one exception by question is a visibility row with a
  literal name, which contests `n` for `:visibility` and for nothing else: on an inherited name the verb files
  an entry on the receiver, but the body that entry dispatches to is the one already recorded, so `:definer`,
  `:arity` and `:site` keep their answers.
- **Open**: the payload is `Every`. The questions `:visibility`, `:arity`, `:override` and `:site` decline.
  `:definer` answers `Known`, flagged open, and its three consumers (`call_ladder/user_method.rb:147`,
  `statement_evaluator/pattern_bindings.rb:222`, `refined_dispatch/own_method.rb:503`) drop a result that is
  value-pinned and keep any other. This is ADR-57 N5's gate (`ExpressionTyper#degrade_if_overridable`,
  `expression_typer.rb:2102–2123`) with "a discovered override" widened to "an open entry ahead".

The open tier unpins and does not decline, on N5's own argument: only a value-pinned result can fold a
condition, so only that result is unsound to adopt, and a nominal result from a method that may have been
replaced is the same bet as a nominal result from a method that may be overridden.

### WD5 — Named assumptions

What the model does not bound is one of six assumptions. Each has a fixture tagged with it, and a residual is
re-keyed to the assumption it falls under.

| Name | Assumes | Witness |
| --- | --- | --- |
| NR | No `table` write with payload `Every` lands on the answering entry: no definition, removal, undef or visibility change of a computed name over a recorded `def`. Ruby's `-w` reports "method redefined" where such a write plainly overwrites a `def` that has no alias; it reports nothing for an aliased one, for a removal or for a visibility change. | `attributed/n02`, `n03`, `n14`, `n29`, `n30`; unwarned: `probes/x04`, `x05` |
| NV | A verb is the method its name says, and no verb is reached through a computed `send`, a method object or an alias of the verb. | `attributed/n17`, `n18`, `probes/x07` |
| NE | A string eval writes only its lexical cref: the string opens no other class and calls no verb on another receiver. `eval(string, binding)` and `Binding#eval` move the cref, and a `load` or `require` of generated code is the same string run from a file. | `attributed/n19` |
| NX | Code outside the analysed paths writes no project surface. | `probes/x01` |
| NT | Under the open tier, a replacement installed over a recorded method returns a type the recorded one's callers can use. | `probes/q08`, `q13` |
| D | A `Top × Every` row is handled by policy (WD6), not by the read rule. | `probes/x02` |

`spec/integration/surface_write_witness_spec.rb` runs each fixture under Ruby and under `ruby -w`, and pins what
Rigor answers on it today.

### WD6 — Unbounded rows

A row with target `Top` and payload `Every` would, read literally, open every class. By default such a row
unpins typing only: a value-pinned result of any `:definer` read is dropped, the definer-keyed rules
(`:visibility`, `:arity`, `:override`, `:site`) keep their answers, and `rigor doctor` lists every such row
with its site. A configuration key that changes the default belongs to slice S6.

The census counts 26 such sites in 8 of 34 corpora, after dropping `include` / `prepend` / `extend` calls whose
argument cannot be a module by its syntax.

### WD7 — Rows are file-local and keyed finer than today's marks

A row is syntactic and belongs to one file. Its target is stored symbolically and resolved at read time, so an
edit elsewhere never rewrites a row. The seed bundle gains one member and `Cache::Descriptor::SCHEMA_VERSION`
goes from 22 to 23 in slice S1.

Dependency keys: a row on a class rides `mark:<segment>`; an ancestry row on an external owner rides
`mixin:<name>`; a `Top × Names` row has a key per name; `Top × Every` rows share one project-wide key compared
as a set. Each is finer than `mark:<class-mixed>`.

### Decision record

The maintainer adopted the consult's recommendations on 2026-12-06 ("推奨どおり採用", relayed in
[#3774's comment](https://github.com/rigortype/rigor/issues/3774#issuecomment-7452533915)): adopt them as
written in the issue's decision list, and proceed with the slices in order from S0.

| # | Question | Ratified |
| --- | --- | --- |
| 1 | Where the model is recorded | This ADR, with ADR-119's marked-entry bullet amended |
| 2 | What the open tier does | Unpin (WD4), accepting NT |
| 3 | NR | A residual for now; the at-entry tier is slice S8, if wanted |
| 4 | `Top × Every` rows by default | Unpin typing only, the definer-keyed rules standing, every row listed by `rigor doctor` (WD6) |
| 5 | The cache schema bump in S1 | Approved |

### Slices

Each row is one or more pull requests on #3774.

| Slice | Content | Acceptance |
| --- | --- | --- |
| S0 | This ADR, the census tool, the witness fixtures, the verb-table gate | No diagnostic added or removed on Rigor's `lib` |
| S1 | The discovery member, the classifier, the seed bundle, the schema bump, the doctor listing; no reader | No census or diagnostic change |
| S2 | Named `table` rows become contested | yard within one typed call, tdiary-core unchanged, no diagnostic added |
| S3 | Named ancestry rows and kind-aware position, replacing the class-mixed listing (after #3763) | Typed calls: tdiary-core 546, pycall 102, kaminari at least 247 |
| S4 | Hook and macro bodies as rows; explicit hook calls; the "any hook means every name" rule retired (`class_mixed.rb:150–163`) | |
| S5 | The open tier, the N5 gate, the definer-keyed positional decline, macro name templates | The tiered row of the table under "Rejected" |
| S6 | The unbounded-row policy and its configuration key; macro contracts (#1650) | |
| S7 | The existing marks migrated to rows and deleted; ADR-119 A9's residuals re-keyed by assumption | Behaviour-preserving |
| S8 (optional) | The at-entry tier, closing NR | The at-entry row of the same table |

#3761 (target bounding), #3762 (closure-payload discharge) and #3763 (the join for a listable contested read)
are this model's axes under other names and land as written. S0 to S2 do not touch `class_mixed.rb`. S3 first
migrates `ClassMixed` without changing behaviour, pinned by those three lanes' fixtures.

## Rejected / deferred alternatives

Pinned results lost and diagnostic rows changed, per corpus, for the adopted tiers and for the at-entry tier:

| Corpus | Tiered (adopted) | Tiered and at-entry (S8) |
| --- | --- | --- |
| pycall | 0 / 0 | 1 / 0 |
| kaminari | 0 / 0 | 0 / 0 |
| tdiary-core | 5 / 0 | 8 / −3 |
| swapmyvote | 94 / 0 | 99 / 0 |
| pages | 22 / 0 | 42 / −1 |
| yard | 21 / 0 | 34 / −1 |
| redmine | 0 / 0 | 0 / 0 |

The tiered rule restores the typed calls to the pre-#3732 figures on every corpus. On the 85 programs master
folds wrongly on 58 and the tiered prototype on 11; the 11 are the singleton side (not prototyped), a
`class << X` on an object bound to a constant, and the NR, NV and NE witnesses.

| Alternative | Why not |
| --- | --- |
| Keep adding a mark per spelling | 58 of 85 wrong folds with every mark in place; two attempts (#3732, #3744) did not converge, and the attributed channels were never held to the standard the marks set. |
| An unclassified write declines every class | yard falls from 25,803 typed user-method calls to 298 and changes 31 diagnostics, from one string `instance_eval` (`lib/yard/cli/graph.rb:109`). |
| The open tier declines instead of unpinning | It turns every nominal result behind an open entry `Dynamic`; the unsoundness the tier exists to remove is a folded condition, which only a value-pinned result produces (WD4). |
| The at-entry tier now | It costs the second column above for a class of program Ruby itself warns on. Deferred to S8, which the maintainer may decline. |
| `Top × Every` rows as a plain residual | A row the engine knows about and does nothing with is the marked-entry bullet again. |
| `Top × Every` rows under the full open tier | The definer-keyed rules would decline project-wide for a write the census finds in 8 of 34 corpora. |
| Bound a target by an inferred type | Typing reads the rows (WD2). |

## Consequences

- A new channel is classified or named; it does not get a mark, an issue-sized review of one spelling, or an
  entry in a spelling list.
- The 47 folds the tiered prototype corrects on the 85 programs come at the pinned-result cost of the first
  column above. That cost is the price of NT's bet not being taken on value-pinned results.
- NR, NV, NE and NX stay wrong answers on programs that break them. They are stated, witnessed and counted.
  Ruby warns on the NR witnesses that plainly overwrite and not on the aliased or removing ones.
- The singleton side has rows in the model and no prototype. Its fixtures (`channels/b3765_5`,
  `channels/h3747_c05`, `probes/q11`) are pinned at today's answers.
- Until S7 the marks and the rows coexist. A slice that adds a reader must leave the mark it will replace in
  force until the fixtures of that mark pass on rows.

## Relationship to other ADRs

- [ADR-119](119-discovery-fact-certainty.md): this ADR partially supersedes ADR-119's marked-entry bullet
  (§ "The chain this ADR builds on"); a marked entry is an open entry and is read by WD3 and WD4. It reuses
  ADR-119 WD1's `possible_*` and `contested_*` storage unchanged. ADR-119 A9's residual lists stand until slice
  S7 re-keys them by the assumptions of WD5; until then A9 is the binding list for the definition readers.
- [ADR-57](57-self-call-return-adoption.md): N5's adoption gate is the open tier's action.
- [ADR-24](24-self-method-call-resolution.md): the resolution chain whose indices WD3 reads.
- [ADR-46](46-incremental-dependency-graph.md) and [ADR-134](134-read-ledger.md): WD7's keys are dependency
  keys of the existing kinds.
- [ADR-121](121-ruby-refinement-typing.md): Ruby refinements are outside this model; the verb table classifies
  `refine` and `using` and files nothing for them.
