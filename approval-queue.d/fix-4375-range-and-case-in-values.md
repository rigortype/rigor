# A number Range keeps reading an untyped value as `Numeric`, and the call rules decline on it

- **PR:** [#4389](https://github.com/rigortype/rigor/pull/4389)
- **Issue:** [#4375](https://github.com/rigortype/rigor/issues/4375)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

The issue asks that a number Range leave an untyped value untyped on its match edge. Built that way, the branch added reports that master did not make on programs Ruby runs: a `possible nil receiver` after `v = 2 if n`, and a call under a guard that cannot hold (`n.foo if n.is_a?(String)`). Master is silent there because it holds `Numeric`.

## Options and trade-offs

Leaving the value untyped removes the reports against `Numeric`, on copies, instance variables and globals too. It draws the new reports above.

Keeping `Numeric` and marking the local changes no type, so it can only remove reports. It covers the local the Range tested; a copy of it, an instance variable and a global read as before. A `top` value is treated as an untyped one. `call.undefined-method` still reports a method no number class has (`n.upcase`). `call.wrong-arity` and `call.argument-type-mismatch` decline on every call on the local, which also gives up true ones such as `n.round(1, 2, 3)`.

## Decision

Keep `Numeric` and mark the local. A report that is new on correct code costs more than one that stays.

## To undo

- `Scope#with_range_narrowing_mark`, `Scope#range_narrowing_names` and the `:range_narrowing` line in the method that drops a local's marks, with their rows in `sig/rigor/scope.rbs` and their two names in `spec/rigor/public_api_drift_spec.rb`.
- In `narrowing/case_literals.rb`: `mark_range_numeric`, `keep_range_marks`, `within?`, `number_range?` and `unknown_part?`.
- In `narrowing.rb`: the two calls in `case_clause_edges`, the one in `keep_gradual_marks`, and the marked first edge in `analyse_case_equality_receiver`.
- In `check_rules`: `DeclarationSourcedGuard.range_numeric?`; in `undefined_method.rb` its test, `number_may_answer?` and `RANGE_MEMBER_CLASSES`; and `DeclarationSourcedGuard.receiver_class_unproven?`, with `open_guard_narrowed?` put back in its place in `wrong_arity.rb` and in `argument_type.rb`, so that #4379's decline stays.
- `spec/rigor/inference/narrowing/range_match_mark_spec.rb`.
- The documents: the Range paragraph in `control-flow-analysis.md`; in `inference-engine.md` the `:range_narrowing` transition (the count goes back to five) and its three consumer rows; the `call.wrong-arity` and `call.argument-type-mismatch` rows of the gradual-narrowing table name `open_guard_narrowed?` alone again.
- `changelog.d/fixed/fix-4375-range-narrowing.md` and this entry.
