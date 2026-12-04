# The syntactic lane names six cases the closed list of refusal reasons does not spell out

- **PR:** [#3662](https://github.com/rigortype/rigor/pull/3662)
- **Issue:** [#3563](https://github.com/rigortype/rigor/issues/3563)
- **Class:** open-choice
- **Precedent:** [#3608](https://github.com/rigortype/rigor/pull/3608)
- **Decided:** 2026-12-04

## Background

Every `null` of `textDocument/definition` is logged with one reason from a closed list
(`docs/internal-spec/language-server.md` § "Definition"). The list was written for the finished provider. The
syntactic lane (#3563) meets cases the list has no row for, because a later slice answers them or because the
lane adds a refusal of its own.

## Options and trade-offs

Adding a reason for each case changes a list the specification calls closed, and one that editors' users read in
the server log. Reusing the nearest existing reason keeps the list, at the cost of a reason that says less than
it could. The cases and the reason taken:

| Case | Reason | Why this one |
| --- | --- | --- |
| A target of the typed lane: a call with a receiver, a call in a block, a self call in a `def` discovery files under no owner | `no_target` | #3608 answers `no_target` for every target a later slice builds |
| A buffer that is no configured file, so the fold did not read it | `no_target` (a `def`'s name still answers itself) | the lane has no project view of the file; `buffer_unsynced` would say the editor and the server disagree, which they do not |
| A value constant, and a constant the project writes that no source types | `site_unrecoverable` | its sites are its writes, which the member reader of a later slice reads |
| A constant binding no one name stands behind, or found through an ancestor under an order mark | `site_unrecoverable` | every ancestor that owns the name is a candidate and the lane cannot yield their sites |
| A constant read below `class << expr` or `def expr.name` | `unknown_self` | the list's own wording is "a block whose `self` is unknown"; here it is a body |
| A literal `define_method` or `alias_method` of the name where no owner places it | `site_unrecoverable` | it may define the name on any class, and its site is the member reader's |

## Decision

Reuse the nearest reason, as #3608 did for the targets it does not answer, and state each mapping in the
specification's § "The syntactic lane". No reason is added, so the closed list and the example that holds the
provider's reasons to it stay as they are.

## To undo

Each mapping is one line in `Reflection::DefinitionAnswer` or `SyntacticLane` with an example under "a refusal" in
`spec/rigor/language_server/definition_provider/syntactic_lane_spec.rb`. A new reason would be added to the
specification's list first, which that spec's last example reads.
