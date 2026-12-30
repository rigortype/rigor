# `CSV.table` is declared untyped instead of joining the bundled headers override

- **PR:** [#4433](https://github.com/rigortype/rigor/pull/4433)
- **Issue:** [#4308](https://github.com/rigortype/rigor/issues/4308)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-30

## Background

#4308 asked for `CSV.table` to join the bundled return override of #4307 with the default reversed: a call with no `headers:` key reads on, and one that turns headers off gets the no-headers shape.

## Options and trade-offs

- **Join the override, as the issue says.** A call with `headers: false` would answer `Array[Array[String?]]`. `CSV.table` defaults to `converters: :numeric`, so its fields hold Integer and Float too. The same shape on `CSV.read(path, converters: :numeric)` reports `x = rows.first.first; x.positive? unless x.nil?` as `undefined method 'positive?' for String`, and Ruby runs it.
- **Declare it untyped.** No report depends on the element type. A call with `headers: false` gets no Array shape.

## Decision

Declare `table` untyped with the other methods. This keeps the type the call had before (`Dynamic`) and withholds only the `call.undefined-method` report. ADR-5 fits in part: it asks for a return only as precise as Rigor can prove, and converters make this row shape unprovable. It does not speak to which calls the headers override should cover.

## To undo

Add a `["CSV", :table, :singleton]` row to `HktBuiltins::METHOD_RETURN_OVERRIDES` with its own element type, and teach `CsvHeaders.off?` the reversed default.
