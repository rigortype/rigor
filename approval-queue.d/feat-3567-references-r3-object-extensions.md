# A mixin call off a constant and off self outside a method body marks its module object-extended, and a marked name no module declares reads as any module

- **PR:** [#3697](https://github.com/rigortype/rigor/pull/3697)
- **Issue:** [#3567](https://github.com/rigortype/rigor/issues/3567)
- **Class:** open-choice
- **Precedent:** [#3595](https://github.com/rigortype/rigor/pull/3595)
- **Decided:** 2026-12-05

## Background

The review of #3697 found `Reflection.method_definers("Item", :label)` closed where Ruby calls another module's
`label`: `L = Loud; i.extend(L)` at the top level (g3), `[Item].each { |k| k.prepend(L) }` (g7), `Loud.dup`, and a
constant alias under another namespace. The indexer filed the object-extended mark only for an `extend` in a method
body, under the name as written; a top-level or block mixin call off a constant and off `self` left no fact, and a
mark under an alias named no module. The coordinator ruled: fix it in the shared layer, so the definition lane
benefits as well; a spelling that names no module the tables declare, or a constant the census binds, reads as open
anywhere, and the indexer's mark is read the same way.

## Options and trade-offs

- **Where.** In the references ledger only (its mixin scan already opened these modules), or in the indexer and the
  candidate set, where the definition lane reads them too. The second changes the candidate set's answers and the
  definition witness, and needs a cache schema bump (`Cache::Descriptor::SCHEMA_VERSION` 22, as v15 did for an
  `extend` in a block).
- **How wide.** Mark every mixin call off a constant and off `self` anywhere, or outside method bodies only. Method
  bodies hold the hook parameters (`base.include(InstanceMethods)`), which #2991 already reads as a hook taint;
  marking them too would taint every concern's names in a Rails application. Outside method bodies only.
- **Which names open everything.** Every marked name no module declares (a gem module RBS knows included), or not
  those RBS knows, whose surface the chain already reads. Not those, and not another spelling of a marked declared
  module (`NS::M` beside `M`, the candidates a constant written in a namespace resolves to).

## Decision

Mark outside method bodies; read a marked name the census binds, or that no module declares, no other spelling
names, and RBS does not know, as any module (`Inference::ObjectExtensions`, which `References::ReverseAncestry`
reads for its mixin scan's spellings too). On the definition witness six residuals (`extend_in_a_block`,
`extend_in_a_lambda`, `extend_in_define_method`, `prepend_in_a_lambda`, `prepend_through_const_get`,
`hook_from_an_iterator`; the first five were closed and wrong) now hold Ruby's owner, and three concern fixtures included on a local or through an
iterator or `const_get` now answer `null` (`site_unrecoverable`) instead of a list: a wrong single answer became
right in each of the first, and a right list became a refusal in each of the second, the direction the
false-positive rule allows.

## To undo

Remove `ScopeIndexer::ObjectExtensionMarks` (`scope_indexer/object_extension_marks.rb`) and `ObjectExtensions.undeclared?` from `DefinerCandidates.object_extended`,
restore the witness expectations, and bump the cache schema again.
