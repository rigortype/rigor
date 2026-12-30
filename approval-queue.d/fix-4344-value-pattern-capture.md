# A capture over a value pattern keeps the pattern's type and withholds reports on the name

- **PR:** [#4382](https://github.com/rigortype/rigor/pull/4382)
- **Issue:** [#4344](https://github.com/rigortype/rigor/issues/4344)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-26

## Background

`1.. => n` binds `n` to the type of `1..`, which is not the type of anything the range covers, so correct programs were reported. The issue asks for a correct type; a patch release must not add a report.

## Options and trade-offs

- `Dynamic[top]` for the capture. An unknown value used as a condition keeps both arms, so a later `m = 1 if n; m.succ` was newly reported. It opened the arm Ruby never takes in 28 of 105 reviewer programs.
- The type the subject has. Not tried as the answer: an untyped subject has none.
- `Numeric` for a number Range and `String` for a Regexp or String Range, with reports withheld. It gave 720 new rows over three program sets, all from the changed type.
- Keep the pattern's type and mark the name. No new row over the measured programs. The type stays wrong, and reports on the name that were right are withheld too.

## Decision

The mark. Adding no row to a correct program outweighs the corrected type and the reports lost.

Known limits. The inferred type is still the pattern's, so what is folded from it stays: `s = n.is_a?(Numeric) ? n.to_s : nil; s.upcase` is reported as before, and a method whose last expression is the name or the `case` itself is judged by the pattern's type in `def.return-type-mismatch`. `call.wrong-arity`, `call.raise-non-exception`, `flow.always-raises`, `def.ivar-write-mismatch` and a call on a block parameter bound from the name read the pattern's type too, and the mark is not carried over a loop's back edge. True reports lost are every report on a marked name, among them `case v in 1.. => n then n.upcase` and a condition such as `if n` that the capture settles.

## To undo

Drop the `ValueCaptureDoubt.mark` call in `ReportDoubt.rebind` and `lib/rigor/inference/value_capture_doubt.rb`, take the `pattern_value:` row out of `ReportDoubt::DECLINING_RULES`, delete its spec, remove `ValueCaptureDoubt` from the comment on `ReportDoubt`, its `require_relative` and the setters in the internal spec (eight rules become seven), and remove the paragraph in `docs/type-specification/control-flow-analysis.md`, the bullet in `docs/internal-spec/inference-engine.md` and the changelog fragment.
