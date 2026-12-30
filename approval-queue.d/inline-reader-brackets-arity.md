# `[]` on a Data or Struct class is declared as untyped, so its arguments are not checked

- **PR:** [#4434](https://github.com/rigortype/rigor/pull/4434)
- **Issue:** [#4298](https://github.com/rigortype/rigor/issues/4298)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-31

## Background

The issue asks that argument checks on `[]` match those on `new`. A project may define its own `self.[]` in the class's block, in a reopened class, in another file or in `sig/`. A declaration that states `new`'s types on the class itself checks that method's arguments and result against them, and a second `def` breaks the class's definition build.

## Options and trade-offs

- Alias `[]` to `new` on the class: full checks on the generated `[]`, and false reports on a project's own one.
- The same alias with the inferred-signature marker: only the argument count is left unchecked; argument types, the return type and the reopened class are still reported.
- Untyped `[]` on a module `Data` and `Struct` extend: a project's own `self.[]` overrides it; nothing about the generated `[]` is checked, and `Data[1]` and `Struct[1]`, which raise, are no longer reported.

## Decision

The untyped module. ADR-5 asks for lenient parameters and puts a false report on a correct program above a missed one. It fits closely: the generated `[]` stays as unchecked as it was, apart from the report that it does not exist. The type the engine gives `Q[1]` is its own and does not change.

## To undo

Delete `data/core_overlay/data_struct_brackets.rbs`. Run on this branch: three of the seven examples under "`[]` on a `Data.define` / `Struct.new` class" then fail.
