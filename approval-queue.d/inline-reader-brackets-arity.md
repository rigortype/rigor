# `[]` on a Data or Struct subclass is not declared; only its undefined-method report is withheld

- **PR:** [#4434](https://github.com/rigortype/rigor/pull/4434)
- **Issue:** [#4298](https://github.com/rigortype/rigor/issues/4298)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-31

## Background

The issue asks that argument checks on `[]` match those on `new`. A project may define its own `self.[]` in the class's block, a reopened class, another file, a module or `sig/`. Any declaration of `[]` that Rigor adds stands in front of that method for some rule.

## Options and trade-offs

- Alias `[]` to `new` on the class: full checks on the generated `[]`, and false reports on a project's own one, which also breaks the class's definition build when it is reopened.
- Declare it as untyped on a module `Data` and `Struct` extend: no false report, but known types read as `Dynamic[top]`, a wrong argument count on an own `[]` goes unreported and `sig-gen` writes other signatures.
- Declare nothing, and have `call.undefined-method` decline for `[]` on a class object under `Data` or `Struct`: types, arity checks and `sig-gen` output do not change; the arguments of the generated `[]` stay unchecked.

## Decision

The decline. ADR-5 puts a false report on a correct program above a missed one, and this takes away the false report and changes nothing else. It fits closely. It also withholds the report on a bare `class C < Data` or `class C < Struct` that never went through `define` or `new`, where `C[1]` raises.

## To undo

Delete the decline in `lib/rigor/analysis/check_rules/undefined_method.rb` and `factory_built_ancestor?`. Run on this branch with the decline removed: two of the eight examples under "`[]` on a `Data.define` / `Struct.new` class" fail.
