# `ParseErrorFilter#accepted_const_write_spans` is recorded in producers.yml as a walk that derives no declaration context

- **PR:** [#4115](https://github.com/rigortype/rigor/pull/4115)
- **Issue:** [#4113](https://github.com/rigortype/rigor/issues/4113)
- **Class:** gate-row
- **Precedent:** [#2469](https://github.com/rigortype/rigor/pull/2469)
- **Decided:** 2026-12-22

## Background

prism 2.x reports "dynamic constant assignment" for a constant `rescue => X` of a def's own rescue clause, which
CRuby 4.0 runs. CRuby still rejects the same clause in a def nested in another def, unless a `class << self` body
comes between the two. `Analysis::ParseErrorFilter` therefore tracks, while it walks the tree, whether a node sits
inside a def, and it resets that flag at a `Prism::SingletonClassNode`. Because the walk names
`SingletonClassNode`, `producers_spec.rb`'s ADR-119 tripwire lists it as a declaration producer. The gate asks for
either a `producers.yml` row with a reason, or a move onto `DeclarationWalk::Context`.

## Options and trade-offs

- **Record a row in `producers.yml`.** The walk records no declaration fact. The node type is used only to match
  the scope rule CRuby's parser applies.
- **Move it onto `DeclarationWalk::Context`.** That context carries class nesting, visibility and module_function
  state, none of which the filter needs. Threading it through would couple a parse-error check to the declaration
  walk.
- **Drop the `class << self` reset.** CRuby runs `def a; class << self; def b; x; rescue => X; end; end; end`, so
  Rigor would then report it as a syntax error: a false positive.

## Decision

Record the row. #2469 recorded `DirectIvarWrites#collect`, which stops its search at a singleton class body and
derives no declaration context, as such a row. This is the same kind of reason in the same gate file.

## To undo

Delete the `lib/rigor/analysis/parse_error_filter.rb` entry from `spec/rigor/declaration_facts/producers.yml`, and
either drop the `SingletonClassNode` reset from `ParseErrorFilter.accepted_const_write_spans`, which brings back the
false positive above, or move the nesting onto `DeclarationWalk::Context`. Nothing else depends on the row.
