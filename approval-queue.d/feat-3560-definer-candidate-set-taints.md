# `:hook_on_chain` and `:set_unknown_mark` are facts of the chain, reported whether or not an off-chain module records the name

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

## Decision

The fact, with both neighbours. The design record's model counted `closed` the same way (its "no longer closed"
row includes every closed call with a hook on its chain: 17 redmine and 15 mastodon calls at the engine it read),
so the cost the record states is this reading's cost.
`:removal` and `:object_extension` depend on the name by construction.

## To undo

In `Inference::DefinerCandidates.build`, make the first two taints conditional on `unnamed` being non-empty, and
drop the `extend_hook_marked?` and `declared_name` arms of `hook_on_chain?`. The witness fixtures `h1`, `h2` and
`hook_on_declared_external` state the taints and would change with it; `h1` would then be closed but for its
unowned `def`.
