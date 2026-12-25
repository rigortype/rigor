# A CSV call whose `headers:` cannot be read from its source answers `Dynamic`, and `parse_line` with headers answers a non-nil `CSV::Row`

- **PR:** [#4323](https://github.com/rigortype/rigor/pull/4323)
- **Issue:** [#4307](https://github.com/rigortype/rigor/issues/4307)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

The bundled return override answered `Array[Array[String?]]` for `CSV.read`, `readlines`, `parse` and `parse_line` whatever `headers:` said, so ordinary `CSV::Table` code reported. Reading the option leaves two choices the issue does not settle: what a call answers when its source does not say what `headers:` holds (a variable, a constant, a `**` hash, a forwarded call), and whether `parse_line` with headers includes `nil`, which Ruby answers for an empty line and for `headers: true` on a single line.

## Options and trade-offs

For an unreadable `headers:`:

- **`Dynamic[off | on]`.** Nothing on the result reports, so a misspelt method on such a result is no longer caught.
- **The plain union.** `.headers` on it reports `call.undefined-method` for the `Array` member, on a program Ruby runs.
- **The `Array` shape, as before.** It keeps the false positive this change removes.

For `parse_line` with headers:

- **`CSV::Row`.** `row["x"]` after `CSV.parse_line(line, headers: true)` on one line raises in Ruby and is not reported.
- **`CSV::Row?`.** Every `row["x"]` without a nil check reports `call.possible-nil-receiver`, including the common `headers: %w[x y]` on a non-empty line. The no-headers answer `Array[String?]` is non-nil already.

## Decision

`Dynamic[off | on]`, and the non-nil `CSV::Row`. A false positive on a correct program costs more than a missed report, and the `parse_line` answer follows the non-nil row the override already gives without headers.

## To undo

Both are in `lib/rigor/builtins/csv_headers.rb`. For the union, replace the `DynamicOrigin.dynamic(...)` line in `CsvHeaders.answer` with the union itself; for the nil, union `constant_of(nil)` into the `parse_line` row in `CsvHeaders.headers_type`. Each was tried: the first turns six examples of `spec/integration/csv_headers_return_spec.rb` red and the second four, all of them assertions of the answer being changed. Change the "Bundled CSV returns" text in `docs/type-specification/rbs-extended.md` with it.
