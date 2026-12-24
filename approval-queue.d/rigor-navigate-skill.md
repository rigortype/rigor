# The `rigor-navigate` skill fires on an edit about to be made, and its manual text is a chapter of its own

- **PR:** [#4227](https://github.com/rigortype/rigor/pull/4227)
- **Issue:** [#4182](https://github.com/rigortype/rigor/issues/4182)
- **Class:** open-choice
- **Precedent:** [ADR-142](../docs/adr/142-agent-navigation-commands.md)
- **Decided:** 2026-12-24

## Background

ADR-142 WD5 asks for a user-facing skill that has an agent read `rigor definition` and `rigor references` before it changes a method or class, and #4182 asks for the manual text and four evals. Neither fixed the wording of the trigger, where the manual text goes, where the skill sits in the catalogue, or which evals beyond the four.

## Options and trade-offs

- **The trigger.** The act alone (about to rename, remove or change the signature of a method or class), as WD5 and ADR-108 WD1's boundary for `rigor-type-oracle` have it; or the act and the question "who calls X?". The quality judge suggested the question, and noted that with the act alone no skill owns a lookup with no edit planned. A question trigger overlaps `rigor-ask` and fires on reading as much as on changing.
- **The manual text.** A section of `05-inspecting-types.md`, or a chapter. The issue allows either. A reader who wants to know what calls a method does not look under inferred types; a chapter costs one more entry in the manual's index.
- **The catalogue.** Among the journey steps `rigor skill describe` can recommend, or with `rigor-type-oracle` and `rigor-ask` as a companion it lists and never recommends. No project state says an agent is about to rename something.
- **Where `08-skills.md` lists it.** Under "Improving and reducing", or among the three skills to remember.
- **Evals beyond the four.** The four of #4182 only, or more. The review found two rename shapes where following a plausible text breaks the code: an `attr_accessor`, whose writer calls sit in the ledger of `Foo#bar=`, and an overriding method, whose `bound` rows belong to the whole family. A class rename tests that `references` is not presented as covering classes.
- **`rigor-ask`'s hand-off list.** Add a row for the new skill, or leave that skill unedited. ADR-108 WD1 says the boundary is cross-linked both ways.

## Decision

- The trigger is the act alone. A lookup with no edit planned stays outside it.
- The manual text is chapter `20-navigating-code.md`; `05`'s "Which to reach for" table gains the three commands.
- `rigor-navigate` is in `CATALOG_ORDER` before `rigor-type-oracle`: listed, never recommended.
- `08-skills.md` lists it under "Improving and reducing".
- Seven evals: the four of #4182, a class rename, an accessor rename and an overriding-method rename.
- `rigor-ask`'s hand-off list names it.

## To undo

The trigger is the `description:` of `skills/rigor-navigate/SKILL.md`. The chapter is one file plus its rows in `docs/manual/README.md`, `docs/llms.txt`, `02-cli-reference.md`, `05-inspecting-types.md`, `08-skills.md` and `10-mcp-server.md`, and the skill's row in `skills/README.md`. The catalogue position is one line of `CATALOG_ORDER` in `lib/rigor/cli/skill_describe.rb` and the comment above it. The hand-off is one row of `skills/rigor-ask/SKILL.md`. The evals are entries of `skills/rigor-navigate/evals/evals.json` over the fixtures beside it. Nothing in the analyzer reads any of them.
