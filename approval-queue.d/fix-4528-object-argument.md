# An `Object` argument is judged against several overloads as against one, so class parameters still report it

- **PR:** [#4564](https://github.com/rigortype/rigor/pull/4564)
- **Issue:** [#4528](https://github.com/rigortype/rigor/issues/4528)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2027-01-02

## Background

The maintainer decided that an `Object` argument is not reported against several overloads, and that both checks
stay silent. The issue assumes the one-overload check already is silent. It is silent for a parameter
that holds an RBS interface or a type variable, aliases expanded: `path` and `string` hold `_ToPath` and `_ToStr`,
which translate to a gradual type. It reports `Object` against a class parameter (`(String) -> Integer`), an alias of
a class or a project interface, and against `singleton(X)`, which the `class_object_singleton_argument` fixture pins
deliberately (#2855).

## Options and trade-offs

- Judge each overload's parameter as the one-overload check does. Several overloads then never report an `Object` that
  one overload accepts, and the issue's cases and the named library methods go quiet. Overloads written with class names
  keep reporting `Object` (`Integer#pow`, `Integer#fdiv`, `Process.clock_gettime`). The checks still differ the other
  way: against `singleton(X)`, a tuple, a record, a proc, `bool` or a union of literals, one overload reports `Object`
  and several do not, as before.
- Make `Object` silent everywhere. No `Object` argument reports, but one-overload methods lose reports they make
  today, and #2855's pinned rows, which are one-overload calls, are reversed. Silencing it on the several-overload path
  alone costs no pin, but the overload count would then decide the answer for a class parameter.

## Decision

The first: it changes nothing the one-overload check reports, and covers every report the maintainer named.

## To undo

Replace `object_argument_admitted?` with a test of the argument type alone, ask it in `first_argument_mismatch` too,
and re-pin the `Object` rows of `class_object_singleton_argument`.
