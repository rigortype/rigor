# The interface-argument check of one-overload methods covers parameters written as a project-declared interface, and leaves alias parameters to #3591

- **PR:** [#3844](https://github.com/rigortype/rigor/pull/3844)
- **Issue:** [#3597](https://github.com/rigortype/rigor/issues/3597)
- **Class:** scope
- **Precedent:** [ADR-64](../docs/adr/64-non-nil-argument-type-mismatch.md)
- **Decided:** 2026-12-09

## Background

`call.argument-type-mismatch` checked an argument against an RBS interface only for a method with several overloads. #3597 asked for the check on a one-overload method whose parameter is a project interface (`def shut: (_Closable x) -> void`). The code path that was missing is the same one #3591 reports for the core aliases `string`, `int` and `path`, which expand to a class or an interface. Running the channel for every one-overload parameter would have closed both issues in one change. #3591 is not in the v0.5.0 milestone and is still `needs-triage`.

The coordinator had already ruled, in the lane brief, that an argument is refused only where `call.undefined-method` would report the interface's method called on it. That rule is not this entry's decision.

## Options and trade-offs

- **Every one-overload parameter (not taken).** It also closes #3591. It adds the check to every one-overload core method with a `string`, `int` or `path` parameter, a much larger surface than #3597 asked for, with no corpus pass of its own.
- **Parameters written as an interface, alone, optional or in a union (taken).** It covers what #3597 names. `type quacker = _Quacker` followed by `def m: (quacker q)` stays silent, which is a false negative a reader of the handbook may not expect.

## Decision

The one-overload channel runs only for a parameter whose written type is an interface, an optional one, or a union with an interface member (`ArgumentType.project_interfaces_only`). In fix round 1 of #3844 the coordinator narrowed it further, to interfaces the project's own signatures declare, after the review found `URI.parse(uri)` reported because the bundled RBS omits `URI::Generic#to_str`; that narrowing is the coordinator's ruling, not this entry's decision. ADR-64 gated its channel on a corpus pass with zero new false positives; the 13-target pass for this PR measured the interface shape, and the alias shape keeps its own issue and its own pass. The handbook and the type specification state the limit and name #3591.

## To undo

#3591 is the follow-up: it has to lift both limits in `ArgumentType.project_interfaces_only` (expand aliases, and admit interfaces the project does not declare), with its own corpus pass and an answer for the methods the bundled RBS omits (`URI::Generic#to_str`). The examples "is silent for a parameter written as an alias of an interface (issue #3591)" and "is silent for an interface the project does not declare" then flip.
