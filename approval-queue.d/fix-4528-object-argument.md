# An `Object` argument is judged against several overloads as against one, so class parameters still report it

- **PR:** [#4564](https://github.com/rigortype/rigor/pull/4564)
- **Issue:** [#4528](https://github.com/rigortype/rigor/issues/4528)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2027-01-02

## Background

The maintainer decided that an `Object` argument is not reported against several overloads, and that both checks
stay silent. The issue assumes the one-overload check already is silent. It is silent for a parameter written as an
alias (`path`), which translates to a gradual type, but it reports `Object` against a class parameter
(`(String) -> Integer`) or a project interface, and against `singleton(X)`, which the
`class_object_singleton_argument` fixture pins deliberately (#2855).

## Options and trade-offs

- Judge each overload's parameter as the one-overload check does. The two checks agree, the issue's cases and the
  named library methods go quiet, and #2855's pin holds. Overloads written with class names keep reporting `Object`.
- Make `Object` silent everywhere. No `Object` argument reports, but one-overload methods lose reports they make
  today, and #2855's pinned rows are reversed.

## Decision

The first: it changes nothing the one-overload check reports, and covers every report the maintainer named.

## To undo

Replace `object_argument_admitted?` with a test of the argument type alone, ask it in `first_argument_mismatch` too,
and re-pin the `Object` rows of `class_object_singleton_argument`.
