# A guarded `in` clause changes no type and withholds reports on what it may rebind

- **PR:** [#4327](https://github.com/rigortype/rigor/pull/4327)
- **Issue:** [#4291](https://github.com/rigortype/rigor/issues/4291)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-26

## Background

The engine types a `case/in` guard before the pattern binds, and the code after it reads the earlier values of what the pattern bound, of what the guard wrote and of narrowings a call in the guard undid. It reported on correct programs. The issues ask for correct types; a patch release must not add a report.

## Options and trade-offs

- Bind the pattern's own type and evaluate the guard. It added errors on correct programs, since a capture over a Range, lambda or literal takes the pattern's type ([#4344](https://github.com/rigortype/rigor/issues/4344)).
- Read the names as `Dynamic[top]`. An unknown value used as a condition keeps both arms, which added reports.
- Leave the names out of the scope. It removed the reports on the names and added others where the clauses meet.
- Keep every type and mark the names, so that only reports decline. It adds no row. The types stay wrong, so [#1501](https://github.com/rigortype/rigor/issues/1501), which asks for the type to be restored, stays open, and some true reports are lost.

## Decision

The mark. Adding no row to a correct program outweighs both the corrected type and the reports lost.

Known limits. A call on an element of a marked variable (`a.first + 1` after `a << n` in the guard, `h[:a] + 1` after a store) is still reported, as is a name a guard only tests. A class variable the guard writes takes no mark, so a report on its earlier value stays. True reports lost include a call on a name that is wrong for only some inputs, such as `a = 1; case h; in [String => a] if h then 1; else 0; end; a.upcase`, and an always-true or always-false condition that holds although the name is marked. Past a guard that calls any method, an operator included, a narrowed global or constant is marked, so a true report on it is withheld. Three false reports of the base stay: a global with no narrowing that a method the guard calls writes; `def.return-type-mismatch` on a method that returns a name the guard wrote; and an instance variable written through another reference to `self` (`o = self` … `if o.wr`). The mark is not carried over a loop's back edge, so a read above the guarded clause in a `while`, `until`, `for` or `loop do` body is still reported. Other rules still report from the earlier type of a marked name: `call.wrong-arity`, `call.raise-non-exception`, `flow.always-raises`, `def.ivar-write-mismatch`, and a call on a block parameter bound from it (`x.then { |q| q.succ }`). A guarded `case/in` in parentheses under a `rescue` modifier is one more spelling of [#2261](https://github.com/rigortype/rigor/issues/2261). A `when` condition takes no mark: none of the programs tried reported anything false through one.

## To undo

Drop the two `GuardDoubt.apply` calls and the `require_relative` in `StatementEvaluator`, `lib/rigor/inference/statement_evaluator/guard_doubt.rb` and its spec, take the `guard:` row out of `ReportDoubt::DECLINING_RULES` and `mutation_reads` out of `CapturedLocals`, remove `GuardDoubt` from the comment on `ReportDoubt` and from the setters in `docs/internal-spec/inference-engine.md` (six rules become five), and remove the paragraph in `docs/type-specification/control-flow-analysis.md`, the bullet in `docs/internal-spec/inference-engine.md` and the changelog fragment.
