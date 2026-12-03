# The site reader's three bundle reads and seven declaration producers are recorded in the two declaration-fact gates

- **PR:** [#3647](https://github.com/rigortype/rigor/pull/3647)
- **Issue:** [#3562](https://github.com/rigortype/rigor/issues/3562)
- **Class:** gate-row
- **Precedent:** [#3542](https://github.com/rigortype/rigor/pull/3542)
- **Decided:** 2026-12-04

## Background

`Reflection::DefinitionSites` reads the per-file seed bundles of a fold and parses the declaring files. Two gates
count that:

- `spec/rigor/declaration_facts/admission_census.yml` lists, per discovery table, the files outside the table
  owners that read the whole table. It counts a keyed read of a slot name on a receiver named `bundle`, so the
  reader's `bundle[:classes]`, `bundle[:methods]` and `bundle[:deferred_ranges]` are three reads.
- `spec/rigor/declaration_facts/producers.yml` lists every method or body under `lib/` whose code names a
  declaration node kind or a mixin call. The reader's header collector, its concern-shape test (ADR-119 A7) and
  its concern-block test name `Prism::ClassNode`, `Prism::ModuleNode`, `Prism::SingletonClassNode` and `extend`
  in seven places.

Both gates fail on a row they do not list.

## Options and trade-offs

- **Record the rows**, each producer with its reason. Three census reads (`discovered_classes`,
  `discovered_methods`, `discovered_deferred_ranges`, none of which carries a `justified` block) and seven
  producer entries under two new files.
- **Read through `Scope`.** `Scope` holds the folded tables; a site needs each file's own rows, which the fold
  merges away (a handle keeps one `def` per file, the folded table one per project). There is no reader to go
  through.
- **Move the shape tests onto `DeclarationWalk::Context`.** The walk names declarations; whether a module body's
  direct statements are a concern's is not a declaration context, and ADR-119 A7 puts that test in the site
  reader because the envelope cannot say it.

Two reads the first draft made were removed instead of recorded: each bundle's `possible_*` and `contested_*`
siblings (now one keyed question of the discovery index, `DiscoveryIndex#uncertain_def_slot?`), and a
whole-index `with(**tables)` (now `Fold#discovery` in `protection/discovery_seed.rb`, which the census already
lists as a whole-index copier).

The rows were written by hand. The gates' own regeneration switch was not used.

## Decision

Record the rows. The precedent is the ADR-119 amendment (#3542), whose A6 table gives `DefinitionSites` "the
fold view's bundles and the declaring files' bytes" as its inputs and whose A7 puts the body test there; #3595
recorded the same kind of row for `Reflection.method_definers`' read of the range rows. The producer reasons
follow the entries of `lib/rigor/reflection/declaration_collectors.rb` (#2763): a `DeclarationWalk` collector
computes no context itself, and the shape tests name no class.

## To undo

Remove `lib/rigor/reflection/definition_sites.rb` from the three `reads:` lists of `admission_census.yml` and
the two file blocks from `producers.yml`, together with the reader.
