# The cursor reader's four tree reads and the place collector are recorded in the declaration-producers gate

- **PR:** [#0000](https://github.com/rigortype/rigor/pull/0000)
- **Issue:** [#3563](https://github.com/rigortype/rigor/issues/3563)
- **Class:** gate-row
- **Precedent:** [#3608](https://github.com/rigortype/rigor/pull/3608)
- **Decided:** 2026-12-04

## Background

`spec/rigor/declaration_facts/producers.yml` lists every method or body under `lib/` whose code names a
declaration node kind, and fails on one it does not list (ADR-119 WD6). Two new files do:

- `lib/rigor/language_server/definition_provider/target.rb` reads what a cursor is on. It names `Prism::ClassNode`,
  `Prism::ModuleNode` and `Prism::SingletonClassNode` in four places: to tell the name a header declares from a
  reference, to find whether a class body stands between a self call and its `def`, and to see a read below
  `class << expr`.
- `Reflection::DefinitionSites::FileRead::PlaceCollector` is a `DeclarationWalk` collector.

Two other pins move with the change: the source-shape example of `spec/rigor/reflection/definition_sites_spec.rb`
counts the files of the site reader (two, now three with `buffer_keys.rb`) before it scans them, and
`spec/rigor/public_api_drift_spec.rb` lists `resolve_constant_binding` among `Reflection`'s functions.

## Options and trade-offs

- **Record the rows**, each with its reason. Five producer entries.
- **Derive `Module.nesting` in the cursor reader** from the tree. A first version did, and agreed with the typed
  ladder on the fixtures; it was a second owner of the declaration context, which is what the gate exists to
  stop. It was moved onto the walk (`DefinitionSites#lexical_place`), and the walk's chain turned out right where
  the typer's own is wrong (#1520's fixture).
- **Avoid naming the node kinds** in the cursor reader. Telling a header's name from a reference needs the node
  kind; no walk event carries a cursor.

## Decision

Record the rows. The four reads name no class and derive no declaration context, which is the reason
`Reflection::LocalBinding`'s rows carry in the same file (#3608) for the same kind of read: a cursor-side walk
that needs to know where a class body starts. The collector's row carries the reason `HeaderCollector`'s does: it
reads `DeclarationWalk::Context` and computes no context itself. The file count in the source-shape example
rises with the files it scans, so it checks more text, not less.

## To undo

Remove the five entries with the code they describe; the gate fails on an entry that is no longer a producer.
