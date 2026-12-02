# The CRuby-oracle row states share one spec helper and a pinned issue registry, and their count is printed by a tool and published in the release PR

- **PR:** [#3586](https://github.com/rigortype/rigor/pull/3586)
- **Issue:** [#3554](https://github.com/rigortype/rigor/issues/3554)
- **Class:** open-choice
- **Precedent:** [#3356](https://github.com/rigortype/rigor/pull/3356)
- **Decided:** 2026-12-02

## Background

H-F0 (#3554) asks every harness that runs a program under CRuby and under the engine to report its rows in three
states, `sound`, `stale(#issue)` and `withheld(rule)`, with a spec helper failing a `stale` row whose issue is not
open, and one published count per release by state and harness. The issue is `ready-for-human` because the helper's
shape and where the count is published were not designed. The coordinator's brief for 135-M0 (#3555), its first
adopter, delegated both choices to this PR, to be made minimally and by precedent. One constraint shaped all of
them: the spec must not need the network, yet "the issue is open" is a fact only GitHub holds.

## Options and trade-offs

- **Helper shape.** (a) A base class each harness subclasses, owning the CRuby run and the engine run. It would merge
  the harnesses, which the issue rules out, and the observables differ (types, `source_location`, diagnostics).
  (b) One module that only parses and validates states and counts pinned files, each harness keeping its rows in
  `spec/fixtures/oracle_rows/<harness>.yml`. Taken: it shares the convention and nothing else.
- **Knowing an issue is open without the network.** (a) Query `gh` from the spec: CI and offline runs would answer
  differently, the failure `measurement.md` warns about. (b) A registry file of pinned open issues the helper checks,
  kept current by a spec that fails on a pinned issue no `stale` row cites (so flipping a row drops its issue) and
  by `tool/oracle_rows.rb --check-issues`, which asks `gh` and fails on one that has closed. Taken. The cost is a
  window: an issue closed as a duplicate stays pinned until the next check, which release prep runs.
- **The count.** (a) Run every harness to count: minutes of engine time per print. (b) Count the pinned states in the
  data files: true because CI holds every pin. Taken, as `make coverage`'s ratchet reads pins it checks elsewhere.
- **Where it is published.** (a) The `CHANGELOG.md` release section: the six Keep a Changelog section types are
  gated (`spec/docs/changelog_conformance_spec.rb`) and the summary paragraph excludes measured numbers. (b) A new
  doc page appended each release: one more page to keep linked. (c) The release PR body, which `rigor-release-prep`
  already writes, with the table from `--check-issues`. Taken; it adds one step and one checklist line to the skill.
- **The `withheld` rules.** Listed in the same registry with one line each, so a row cannot invent a rule name; a
  spec fails on a listed rule no row names.

## Decision

The options marked "Taken". The precedent is #3356's coverage ratchet: a `tool/` script reads pins a gate holds,
`measurement.md` documents it, and release prep runs it. It fits for the tool and the documentation; publishing in
the release PR body has no precedent and sets one.

## To undo

Each harness reads only `OracleRows.load_harness`; another publication place changes the two lines in
`.claude/skills/rigor-release-prep/SKILL.md` and the paragraph in `docs/agents/measurement.md` § "CRuby-oracle row
states". Dropping the registry for a network check would make the matrix spec answer differently offline.
