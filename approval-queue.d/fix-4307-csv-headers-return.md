# A CSV call that may turn headers on answers `Dynamic[top]`, not a `CSV::Table` or `CSV::Row` type

- **PR:** [#4323](https://github.com/rigortype/rigor/pull/4323)
- **Issue:** [#4307](https://github.com/rigortype/rigor/issues/4307)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

The bundled return override answered `Array[Array[String?]]` for `CSV.read`, `readlines`, `parse` and `parse_line` whatever `headers:` said, so ordinary `CSV::Table` code reported. The issue does not settle what a headers call answers instead. A first version answered `CSV::Table[CSV::Row]`, and its review found five kinds of report on programs Ruby runs: fields and headers that converters change (rbs types them `String`), a block that destructures a row, a table read by column, a project's own `CSV.parse`, and an instance variable that also holds an Array.

## Options and trade-offs

- **The concrete `CSV::Table[CSV::Row]` / `CSV::Row`.** Catches a misspelt method on a table, and adds the reports above.
- **`Dynamic` over that shape.** A method on `Dynamic[CSV::Table[CSV::Row]]` still reads the facet, so fields and destructured rows still report.
- **`Dynamic` over both shapes, `Array | CSV::Table`.** Silent today, because nothing downstream reads a two-class facet. It keeps the reading of which calls name the headers, for a facet that changes no report.
- **`Dynamic[top]`.** No method called on the result is reported, and the override only has to tell whether headers are off. It has two costs. A truthiness, `nil?` or comparison test on the result keeps both arms, so `x = 1 if t; x + 1`, `x = t ? 1 : nil; x + 1` and the same under `if t.size >= 0` or `if t.nil?` report where `master` did not. And true reports are lost: a misspelt method on the result, and a `nil` that comes from the program's own `if` (`t = CSV.read(path, headers: true) if x; t.size`).

## Decision

`Dynamic[top]` for every call that is not read as off. A false positive on a correct program costs more than a missed report, and master reported a misspelt method there only because it read the result as an `Array`. Whether `parse_line` with headers includes `nil` no longer matters, since nothing on the result is reported. The concrete type is [#4341](https://github.com/rigortype/rigor/issues/4341).

## To undo

The answer is one line of `CsvHeaders.answer` in `lib/rigor/builtins/csv_headers.rb`. Replacing its `return off_type if off?(...)` line with `return off_type` restores master's answer and turns ten examples of the new specs red. Replacing the `DynamicOrigin.untyped(...)` line with `Rigor::Type::Combinator.nominal_of("CSV::Table")` is the start of a concrete answer and turns seven red. Change the "Bundled CSV returns" text in `docs/type-specification/rbs-extended.md` with either.
