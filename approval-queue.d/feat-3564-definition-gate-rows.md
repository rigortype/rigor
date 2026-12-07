# The typed lane's descendant scan and widened-local walk are recorded in the two declaration-fact gates

- **PR:** [#3701](https://github.com/rigortype/rigor/pull/3701)
- **Issue:** [#3564](https://github.com/rigortype/rigor/issues/3564)
- **Class:** gate-row
- **Precedent:** [#2307](https://github.com/rigortype/rigor/pull/2307)
- **Decided:** 2026-12-05

## Background

Two gates list the code under `lib/` that reads a whole discovery table or names a declaration node kind, and fail on a row they do not list.

- `spec/rigor/declaration_facts/admission_census.yml`: `Reflection::DefinitionAnswer::Overrides` iterates `scope.discovered_classes` to find the project classes and modules whose chain holds a receiver's static class (the subclasses, includers and extenders whose overrides a receiver may run, which F-11 found on Redmine), and reads `discovered_global_write_census` for the instance variables such a class writes itself (`ivar_written_below?`, #3697's shape f2).
- `spec/rigor/declaration_facts/producers.yml`: `LanguageServer::DefinitionProvider::ReceiverSource` (`#widening?`, `#call_widens?`, `#sent_widens?`) names `Prism::SingletonClassNode`, `Prism::DefNode` and the widening calls (`extend`, `include`, `prepend`) to see whether a local or an instance variable is opened as `class << x`, given `def x.name`, or extended (fix round 1 moved the walk there from `TypedLane::Reading#widening?`); `TypedLane` and `TypedLane::Reading#self_known?` name `Prism::SingletonClassNode` among the frames that set `self`, and `#hidden_on?` the private and protected visibilities; `DefinitionProvider::CorpusFacts` (fix round 2) names `Prism::ClassNode`, `Prism::ModuleNode`, `Prism::SingletonClassNode` and the mixin calls to read the declarations and mixins of every project Ruby file, the fold's and the others'; and `Target#self_call` became `Target#call`, which now also classifies the typed lane's calls.

## Options and trade-offs

- **Record the rows**, each with its reason, as #3647 recorded the site reader's.
- **Read through a `Scope` reader.** No reader lists the project's classes; the other reader the census flagged (`Absence.unread_root`'s "is it a project class") now goes through `Reflection.discovered_class?` and adds no row. A reverse-ancestry reader is #3567's (#2730 R3), which this scan should read once it lands.
- **Find the widening on `DeclarationWalk`.** The walk names declarations and carries no local binding; the test is about one local's occurrences, which `Reflection::LocalBinding` holds.

## Decision

Record the rows. Neither `discovered_classes` nor `discovered_global_write_census` has a `contested_*` sibling, so their rows carry no `justified` block; the producer rows carry the reason the cursor reader's rows carry (#3662): they read a tree, file no fact and compute no declaration context.

The ratified precedent is #2307, which recorded a reader in both gates at once: an `admission_census.yml` read of
`discovered_classes` and producers.yml rows for code that names declaration syntax to answer a question. The fit is
close for the `discovered_classes` scan and the producer rows; the `discovered_global_write_census` read has no
ratified row of its own kind, and is recorded on the same terms. #3647 and #3662, cited above for the shape, are
still in the queue and are not precedents.

## To undo

Remove the rows with the code they describe; both gates fail on a row that no longer matches. Moving the descendant scan onto #3567's reverse ancestry drops the census row.
