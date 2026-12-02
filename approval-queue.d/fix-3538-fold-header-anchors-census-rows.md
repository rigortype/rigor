# The admission census lists the reads and copies of the new `header_anchors` member

- **PR:** [#3621](https://github.com/rigortype/rigor/pull/3621)
- **Issue:** [#3538](https://github.com/rigortype/rigor/issues/3538)
- **Class:** gate-row
- **Precedent:** [#3462](https://github.com/rigortype/rigor/pull/3462)
- **Decided:** 2026-12-03

## Background

#3538 adds a `Scope::DiscoveryIndex` member, `header_anchors`, for the compact headers the cross-file fold
re-anchored. `spec/rigor/declaration_facts/admission_census_spec.rb` requires one entry per member in
`spec/rigor/declaration_facts/admission_census.yml`, listing every file that reads or copies the table, and fails
until the file is regenerated. The lane's brief authorised no gate row.

## Options and trade-offs

- **Regenerate the census (taken).** `RIGOR_REGENERATE_GATES=1` wrote one entry: five files under `reads:` and
  four under `copies:`. The scan matches the member's name, so it lists the session, the snapshot payload and
  `Analysis::HeaderAnchors`, which read the runner's and the payload's field of the same name, beside the two that
  read the discovery table (`statement_evaluator.rb` through `Scope#header_anchors`, and `runner.rb`, which seeds
  it).
- **Name the session's copy differently** so the scan lists fewer files. The code would take a name it has only
  because of the gate.
- **Stop and ask.** #3462 added a member with its census entry in the same way, so the row is not on the serious
  list.

## Decision

The regenerated entry is committed as written. The member has no contested sibling, so the census asks for no
`justified:` classification of its files. Two fixtures gained a re-anchored header so the member is not empty
where a gate requires every table filled: `spec/support/declaration_fact_fixture.rb` (`module Shelf; class
Base::Slot`) and the project of `spec/rigor/inference/project_seed_tables_spec.rb` (`module Shelf; class
Svc::Part`), and `DeclarationMemberShapes::SLOT_KINDS` gained the member's slot kind, a String.

## To undo

Delete the member with its entry; the census spec's regeneration check fails if only one of the two goes.
