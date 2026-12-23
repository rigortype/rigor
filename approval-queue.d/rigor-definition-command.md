# `rigor definition` answers five questions ADR-142 and #4178 left open

- **PR:** [#4187](https://github.com/rigortype/rigor/pull/4187)
- **Issue:** [#4178](https://github.com/rigortype/rigor/issues/4178)
- **Class:** open-choice
- **Precedent:** [ADR-113](../docs/adr/113-rigor-lens.md)
- **Decided:** 2026-12-24

## Background

ADR-142 decided the command's surface and #4178 its acceptance. Building it met five points neither settles: what a
position outside the file is, how a constant that holds a value resolves, what `--overrides` says about files it does
not read, what the override labels mean for a class, and how the JSON document is versioned. The command is
experimental and its document is `navigation/v0`, outside the v1.0 contract, so each can still change.

## Options and trade-offs

- **A column past the end of its line, or a line the file lacks.** Exit `64`, or read on as `rigor type-of` does (a
  long column runs into the next line). Reading on answers for a place the caller did not name.
- **A constant holding a value** (`LIMIT = 5`, `Al = Real`). Treat it as unknown, or match its written name and then
  answer what a position on a reference to it answers, which today is the refusal `site_unrecoverable`. Unknown tells
  an agent that a constant the project writes does not exist. A name only RBS or a gem declares stays unknown.
- **`--overrides` and files outside `paths:`.** List sites from them, refuse as a call position does, or answer from
  the configured files and say so. Listing them is the corpus work of #4179. Refusing would make the flag refuse
  wherever a test file subclasses anything.
- **The labels.** `includers_open` as `false` for a class, or `null` where the question does not apply.
- **Versioning.** A bare `schema`, or `schema` plus `revision` as `lens/v0` carries.

## Decision

- Out-of-range positions are usage errors (`64`).
- A written constant matches by its qualified written name, joins the suffix candidates, and answers as the position
  form does.
- `--overrides` reads the configured files only and always says so (`overrides_scope: "configured_files"` and a text
  line). `outside_definers_possible` and `includers_open` report what the editor's own corpus checks see in the
  other Ruby files, and neither `false` is proof. This follows ADR-142 rules 2 and 3.
- `includers_open` is `null` for a class and for a module's singleton method.
- The document carries `revision: 1`, following `lens/v0` in ADR-113, the precedent for an unfrozen agent-facing
  document.

## To undo

Each is a few lines in `lib/rigor/navigation/` with its paragraph in `docs/internal-spec/navigation.md` and its
examples in `spec/rigor/cli/definition_command_spec.rb`: the range check in the target reader, the written-constant
names `Navigation::Project` reads (`DefinitionSites#written_constant_names`), the override labels in
`Navigation::Project#override_limits`, and the `revision` key in the answer document. Nothing outside the command
reads them.
