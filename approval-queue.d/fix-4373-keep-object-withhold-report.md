# A test against `Object` or `BasicObject` keeps that type and withholds the report

- **PR:** [#4379](https://github.com/rigortype/rigor/pull/4379)
- **Issue:** [#4373](https://github.com/rigortype/rigor/issues/4373)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-26

## Background

The issue's brief asked for an untyped value to stay `Dynamic` past such a test. Built that way, it added 19 rows over
166 programs, 12 of them false: replacing the type also took away what earlier tests had proved, so a value known not to
be `nil` read as one that may be.

## Options and trade-offs

- Keep the value `Dynamic`. It matches the brief and reaches every binding, at the cost of false `possible nil receiver`
  rows on correct programs.
- Keep `Object` and withhold the call rules' reports on the mark a class guard already leaves. It added no row. It does
  not reach what carries no mark: instance variables, method chains, captures below the top of a pattern.

## Decision

The second. A false report weighs more than a remaining one, and the remaining ones are what `master` already reports.

## To undo

Remove `DeclarationSourcedGuard.open_guard_narrowed?` and its calls in `undefined_method.rb`, `wrong_arity.rb` and
`argument_type.rb`, `Scope#with_exact_surface` and its use in `narrowing.rb`, and the fixture
`spec/integration/fixtures/object_class_test.rb` with its snapshot and examples.
