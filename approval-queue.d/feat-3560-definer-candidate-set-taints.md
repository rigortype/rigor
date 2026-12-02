# The chain taints are facts reported whether or not a candidate exists, and a fifth taint, `:dynamic_surface`, joins the four the amendment names

- **PR:** [#3595](https://github.com/rigortype/rigor/pull/3595)
- **Issue:** [#3560](https://github.com/rigortype/rigor/issues/3560)
- **Class:** open-choice
- **Precedent:** [ADR-119](../docs/adr/119-discovery-fact-certainty.md)
- **Decided:** 2026-12-02

## Background

ADR-119's amendment (A3, A6) names four taints and says a hook on the chain, or a mark that says the set of mixins
is unknown, opens the unnamed candidates. It does not say whether the taint is the fact itself (a hook is on the
chain) or the fact together with a candidate (a hook is on the chain and some off-chain module records the name).
The two differ only in `closed?`: a `Known` set on a class that includes a module with a `self.included` hook is
closed under the second reading whenever no other project module defines the name.

## Options and trade-offs

- **Taint only when a candidate exists.** More closed sets. Unsound for the reader `closed?` serves: a hook can
  define the name with `define_method`, `attr_accessor` or a helper's `class_eval`, none of which is a module that
  records the name. `h1` is that program.
- **Taint on the fact.** Every name asked on a chain with a hook loses `closed?`. Measured with the real
  function on the private redmine and mastodon copies, over the implicit-self calls written in a `def` that have
  a hit on the chain (3,491 and 6,881 calls): 18 redmine calls (13 keys) and 15 mastodon calls (13 keys) are
  `Known` and not closed for the hook alone, and none of them has an off-chain module that records the name, so
  those 33 calls are the whole difference between the two readings. `closed?` holds for 888 and 5,419 calls.

The reading also had to settle what "a chain entry defines a mixin hook" covers. Taken literally it is a project
entry with a `hook_def` or `hook_extend_open` envelope entry or a singleton method in
`ResolutionChain::Relevance::HOOKS`. Two neighbours are read the same way here: an `:extend_hook` mark on the
chain (a module the class extends may mix into it through its `extended` hook; the module is on the singleton
chain, so no instance-chain entry shows the hook), and an external entry the project declares, read under
`Entry#declared_name` (a concern whose body records nothing but an `included do` block that extends).

Review round 1 on the PR then showed `closed?` true with Ruby's owner outside the set for removals and
definitions the class body spells under no literal name (`send(:remove_method, :greet)`, `C.remove_method(:greet)`
after the class, `%i[greet].each { define_method(it) }`, `attr_reader(*NAMES)`, a string `class_eval`). The tables
already say so: each leaves `ENVELOPE_DYNAMIC_MARK` or an open-names mark on the class and no row for the name.
None of the four taints A6 names fits (it is neither a literal removal nor a hook), so the choice was a fifth
taint or folding the mark into `:removal`:

- **Fold into `:removal`.** Keeps A6's list. Misnames a computed `define_method`, and a reader could not tell a
  literal removal the set asks past from a class that may do anything.
- **A fifth taint, `:dynamic_surface`**, read on the project entries from the chain's head through the last hit.
  Cost with the real function: 24 redmine calls (14 keys) and 82 mastodon calls (47 keys) are `Known` and lose
  `closed?` for it alone; no answer changes from a single to a list or a refusal.

The same round showed the object-extended mark read too narrowly: `x.extend(L)` with `module L; include L0; end`
put `L0#greet` ahead of the class with the set closed. `extended` now walks the marked module's own chain, and
`:object_extension` is also set when that chain is cut or holds an external entry that may answer the name (2
redmine calls lose `closed?` for it).

Review round 2 showed three more families closed and wrong, and the coordinator ruled that each is tainted from
the facts the tables already hold, with "when in doubt, taint" as the rule:

- **A dynamic surface anywhere on the chain**, not only up to the last hit, because such a body can define the
  entry's own mixin hook (`class_eval "def self.inherited(k) = k.prepend(M)"`); and, for an instance-side read,
  anywhere on the class object's chain, where a class macro of a superclass or an extended module leaves it.
- **An object-extended module, or a module it includes or prepends, with a dynamic surface or a mixin hook**
  taints `:object_extension` for every class and every name: the mark says some object is extended and not which.
- **A name a class body files an opaque envelope for and does not record** (`delegate :greet`); **the dynamic mark
  on a constant the project writes that is no class** (`K = C; K.remove_method`), which taints the whole project;
  and **a singleton method on such a constant** (`X.extend(L)`, `class << X; def greet`).

Cost, with the real function over the same calls. `closed?` falls from 862 to **0** of 906 known calls on redmine
and from 5,337 to 3,487 of 5,485 on mastodon. Redmine's zero has one cause: two of its 36 object-extended names
(`Redmine::Acts::Event::ClassMethods`, `Redmine::Acts::Watchable::ClassMethods`, both extended onto a class by a
hook's `base.extend(ClassMethods)`) reach a module with the dynamic mark, which taints every read. Mastodon's
1,932 calls are the dynamic mark elsewhere on the chain or on the class object's chain. No answer changes between
a single, a list and a refusal, and the Ruby oracle on redmine still finds no wrong single among 1,597 keys. The
alternative, a fact that tells a hook's `base.extend(M)` on a class from `x.extend(M)` on an object, is an indexer
change (#3606) and was ruled out of this slice.

## Decision

The fact, with both neighbours. The design record's model counted `closed` the same way (its "no longer closed"
row includes every closed call with a hook on its chain: 17 redmine and 15 mastodon calls at the engine it read),
so the cost the record states is this reading's cost.
`:removal` and `:object_extension` depend on the name by construction. `:dynamic_surface` is the fifth taint, not a wider `:removal`: the mark is the engine's own statement that the class's method table is not what the tables list, and the measured cost is small. A tainted set still lists the owner the tables hold, so for a reader that lists these shapes stay residuals, named with their fixtures in `docs/internal-spec/inference-engine.md`.

## To undo

Drop `:dynamic_surface` from `DefinerCandidates::TAINTS` and `surface_taints`; the thirteen `DYNAMIC_SURFACE` fixtures then turn from listed residuals into closed ones.

In `Inference::DefinerCandidates.build`, make the first two taints conditional on `unnamed` being non-empty, and
drop the `extend_hook_marked?` and `declared_name` arms of `hook_on_chain?`. The witness fixtures `h1`, `h2` and
`hook_on_declared_external` state the taints and would change with it; `h1` would then be closed but for its
unowned `def`.
