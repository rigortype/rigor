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
- **A union in place of `Dynamic[top]`.** A call is undefined only where every arm lacks it, and a union is never `nil`. Measured against `master` as rows added / rows removed; "specs" are this change's 25 programs, "review" the review programs, "matrix" 224 generated uses, "GitLab" the 49 files that make one of the four calls. "Table" is a bare `CSV::Table` (`CSV::Row` for `parse_line`).

  | `headers:` true / unknown | specs | review | matrix | GitLab |
  | --- | --- | --- | --- | --- |
  | `Dynamic` / `Dynamic` (taken) | 0 / 13 | 5 / 576 | 17 / 159 | 0 / 57 |
  | `Dynamic` / Table or Array | 0 / 13 | 6 / 574 | 14 / 154 | 0 / 57 |
  | Table or `Dynamic` / Table or Array | 0 / 13 | 10 / 569 | 14 / 154 | not run |
  | Table / Table or Array | 7 / 13 | 16 / 528 | 10 / 147 | 0 / 57 |
  | Table / Table or `Array[untyped]` | 7 / 13 | 16 / 528 | 8 / 147 | 0 / 57 |
  | `CSV::Table[CSV::Row]` / that or Array | 14 / 13 | 103 / 505 | 16 / 147 | not run |

  Why each stays above 0 on programs Ruby runs:
  - Every one: `x = 1 if rows.size >= 0; x + 1` is reported, since `CSV::Table#size` is `Integer` where `Array#size` folds the test.
  - A union for unknown calls only: calls with a true `headers:` stay `Dynamic`, so `n = 1 if rows; n.succ` stays reported there. With the unknown union, `row = rows.first; row["a"].strip` is reported too (only the `Array[untyped]` form avoids that).
  - Any choice that reads a Table: `@rows = []` and then the result is `def.ivar-write-mismatch`; ActiveSupport methods (`pluck`, `index_by`) are missing on a Table or Row; a project's own `CSV` class is overridden ([#4340](https://github.com/rigortype/rigor/issues/4340)); converted fields read as `String`.
  - `CSV::Table` or `Dynamic[top]` as the unknown answer counted the same as `Dynamic[top]` in the specs and the matrix.
- **What the taken answer still reports.** The condition shapes, as `call.possible-nil-receiver` and, under a declared return, as `def.return-type-mismatch` (`t ? t.size : nil` under `-> Integer`). And a slice from 0 sized by a headers result once it is copied, joined with another arm, rewritten, tested first, returned by a method or returned under a declared type. The mechanism of the second is on `master` for any length of unknown type: the mark stays on the local ([#4392](https://github.com/rigortype/rigor/issues/4392), [#4388](https://github.com/rigortype/rigor/issues/4388)).
- **`Dynamic[top]`.** No method called on the result is reported, and the override only has to tell whether headers are off. It has two costs. A truthiness, `nil?` or comparison test on the result keeps both arms, so `x = 1 if t; x + 1`, `x = t ? 1 : nil; x + 1` and the same under `if t.size >= 0` or `if t.nil?` report where `master` did not. And true reports are lost: a misspelt method on the result, and a `nil` that comes from the program's own `if` (`t = CSV.read(path, headers: true) if x; t.size`).

## Decision

`Dynamic[top]` for every call that is not read as off. A call whose options are an open Hash is one of them, so it loses its reports with or without `headers:`. A false positive on a correct program costs more than a missed report, and master reported a misspelt method there only because it read the result as an `Array`. Whether `parse_line` with headers includes `nil` no longer matters, since nothing on the result is reported. The concrete type is [#4341](https://github.com/rigortype/rigor/issues/4341).

## To undo

The answer is one line of `CsvHeaders.answer` in `lib/rigor/builtins/csv_headers.rb`. Replacing its `return off_type if off?(...)` line with `return off_type` restores master's answer and turns ten examples of the new specs red. Replacing the `DynamicOrigin.untyped(...)` line with `Rigor::Type::Combinator.nominal_of("CSV::Table")` is the start of a concrete answer and turns seven red. Change the "Bundled CSV returns" text in `docs/type-specification/rbs-extended.md` with either.
