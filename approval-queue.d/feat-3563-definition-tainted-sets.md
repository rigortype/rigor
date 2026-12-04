# A tainted candidate set is answered as every plausible candidate, never as its first hit alone

- **PR:** [#3662](https://github.com/rigortype/rigor/pull/3662)
- **Issue:** [#3563](https://github.com/rigortype/rigor/issues/3563)
- **Class:** open-choice
- **Precedent:** [ADR-119](../docs/adr/119-discovery-fact-certainty.md)
- **Decided:** 2026-12-04

## Background

The position-level witness of #3662 carried 50 residual fixtures: constructed programs where the answer was one
location and Ruby calls another. Review round 1 took them to the maintainer, who ruled on 2026-12-04, relayed by
the coordinator: keep ADR-119's amendment (a set need not be closed to be answered), and stop asserting a single
location on a tainted set. Where the candidate set carries any taint, answer every plausible candidate site as a
list, which the client shows as a pick list. Untainted sets keep their behaviour.

The ruling is the maintainer's. What this entry records is the reading of "every plausible candidate", which the
ruling left to the implementation.

## Options and trade-offs

- **Every `def` of the name in the project.** Always holds Ruby's `def` when it is a project `def`. A list of
  every `call` or `name` in the project is no answer.
- **The chain and the project's modules.** Beside the set's own candidates: every project entry of the receiver's
  chain that records the name (a removal or a redefinition under no literal name may leave any of them the one
  that runs), and every project module off the chain whose instance side records it (a mixin the tables cannot
  place may have put any of them ahead). It is ADR-119 A3's "unnamed mixins" list, applied under every taint
  instead of two.
- **Refuse a tainted set that still has one candidate.** No single location is asserted on any tainted set. On
  redmine every answered self-call set is tainted (an object extension reaches all of them), so this would
  answer only lists there.

## Decision

The chain and the project's modules. Of the 50 residuals, 31 are tainted: 16 now answer a list that holds Ruby's
location, and 15 still answer one wrong location, because Ruby's definer has no `def` (a `define_method` in an
iterator, an `attr_reader(*NAMES)`, a string `class_eval`, a class macro) or is not the project's. The other 19
are untainted and unchanged. A tainted set whose list has one element is answered as that location: the project
holds no second candidate to show. The third option is the stricter reading of the ruling; its cost is the
tainted one-location count in the PR body's census, and it is one line to take.

## To undo

`Reflection::DefinitionAnswer.tainted_candidates` holds the widening, and `chain_answer` calls it where
`set.tainted` is not empty. To refuse tainted singles, refuse there when the ordered sites number one. The 16
fixtures are `listed_residuals` in `spec/integration/definition_position_witness_spec.rb`.
