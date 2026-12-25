# A multi-overload `T?` parameter is judged by `T` only on the project's own signatures

- **PR:** [#4242](https://github.com/rigortype/rigor/pull/4242)
- **Issue:** [#4209](https://github.com/rigortype/rigor/issues/4209)
- **Class:** open-choice
- **Precedent:** [#3597](https://github.com/rigortype/rigor/issues/3597)
- **Decided:** 2026-12-25

## Background

#3597 checks one-overload interface parameters only for interfaces the project declares. #4209 asks that a
multi-overload `T?` parameter be checked as `T`. Library signatures declare many such parameters more narrowly than
CRuby accepts (`Prime.each`'s `?Integer? ubound` takes a Float).

## Options and trade-offs

- Judge `T?` by `T` only where every overload of the method comes from the project's own signatures. A library method
  keeps the missed report. A third-party signature the project keeps inside its own `signature_paths:` (a collection
  file copied into `sig/`, or `vendor/rbs/` under `signature_paths: [.]`) does change: it is judged like any signature
  of the project's, as its one-overload `T?` already was.
- Judge library signatures too and overlay the stricter ones. The review of #4242 found reports on correct calls no
  overlay can reach, from gem_rbs_collection signatures (`Addressable::URI#query_values=` with a Hash) and the vendored
  `prime`, and two of the overlays were still narrower than CRuby.

## Decision

The first, following #3597 and reusing its provenance test.

## To undo

To judge every signature, remove `|| !project_declared_method?(site)` in `rbs_type_accepts_arg?`, with
`project_declared_method?`, the `method_def` field of `ArgumentSite` and `ProjectAuthoredInterfaces.declares_method?`.
To drop the check altogether, also remove the `RBS::Types::Optional` arm. Either way, update these:

- `spec/rigor/analysis/check_rules/argument_type_spec.rb` (the `an optional parameter (issue #4209)` block and the
  `pick_nilable` expectation)
- `spec/integration/interface_argument_project_set_spec.rb` (its last example)
- `docs/type-specification/structural-interfaces-and-object-shapes.md` (the several-overloads bullets)
- `changelog.d/fixed/fix-4209-optional-param-overload-check.md`
