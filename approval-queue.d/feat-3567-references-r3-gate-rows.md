# The references ledger's table reads and its two Prism walks are recorded in the declaration-fact gates

- **PR:** [#3697](https://github.com/rigortype/rigor/pull/3697)
- **Issue:** [#3567](https://github.com/rigortype/rigor/issues/3567)
- **Class:** gate-row
- **Precedent:** [#2307](https://github.com/rigortype/rigor/pull/2307)
- **Decided:** 2026-12-05

## Background

Two gates stopped the first push. The admission census (`spec/rigor/declaration_facts/admission_census.yml`)
lists every file that reads a discovery table outside `Scope`'s readers: `References::ReverseAncestry` reads
`discovered_classes` and `discovered_methods` whole to list the project's classes and modules for the chain
inversion, and `References::Lookups` asks `discovered_classes.key?` whether a receiver class is the project's. The
producer list (`spec/rigor/declaration_facts/producers.yml`) lists every method whose code matches a class, module
or `class <<` body or a mixin call: `References::FileSites` tracks which body holds a `def`, and
`References::MixinScan` finds the mixin calls off a constant and off lexical `self` (ADR-136 WD3's open includer
set). The fix round added `References::ReceiverReads#reachable`, which reads a landing's recorded visibility and
whether that slot is contested: a `discovered_method_visibilities` read, justified as `consults_contested`, and a
producer entry for its `:private` / `:protected` arms.

## Options and trade-offs

- Record the rows, with a reason per producer entry, as `Reflection::DefinitionSites` ([#3562](https://github.com/rigortype/rigor/issues/3562)), `LocalBinding`
  (#3561) and the definition `Target` (#3563) were recorded for the same editor features.
- Route the reads through a `Scope` reader that lists the project's classes (none exists; adding one widens the
  pinned `Scope` surface for one consumer), and move the walks onto `DeclarationWalk` collectors (the mixin scan
  reads every Ruby file of the corpus, most of which the discovery walk never visits, and needs the call shapes the
  walk does not file).
- The first push also had `FileSites` join header paths into a lexical owner, which is a declaration context. That
  was removed instead of recorded: a `def`'s owner is discovery's, and a module of a file the fold did not read is
  matched by its header's written last segment, which names no class.

## Decision

Record the four census rows (with the visibility read's `consults_contested` justification) and the seven producer
entries with their reasons; neither entry computes a
`Module.nesting` or files a fact. The precedent is #2307, which recorded a reader in both gates at once: a census
read of `discovered_classes`, a `discovered_method_visibilities` read justified as `consults_contested`, and
producers.yml rows with reasons. The fit is close for the census rows and the visibility read; the producer
entries here are walks rather than #2307's visibility readers, recorded on the same no-context terms. The
`DefinitionSites` rows, from issue #3562, are still queued and are not a precedent.

## To undo

Delete the rows from the two YAML files once `ReverseAncestry` reads a `Scope` reader for the project's names, or
the walks become `DeclarationWalk` collectors.
