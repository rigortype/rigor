# TypeVarBinding and EnumerableSum's boundary: the binding constants move, EnumerableSum reads TypeVarBinding

- **PR:** [#3624](https://github.com/rigortype/rigor/pull/3624)
- **Issue:** [#3573](https://github.com/rigortype/rigor/issues/3573)
- **Class:** open-choice
- **Precedent:** [#3617](https://github.com/rigortype/rigor/pull/3617)
- **Decided:** 2026-12-03

## Background

Slice M2 of ADR-116 WD14 moves the RBS tier's method-level type-variable cluster into `RbsDispatch::TypeVarBinding`
and its `sum` reading into `RbsDispatch::EnumerableSum`, as a pure move. The design record's module map names both
public lists (`compose_type_vars`, `compose_singleton_arg_type_vars`, `value_classes`; `combining_overload?`,
`class_level_sum`) and says `TypeVarBinding` takes its own `RETURN_TYPE_UNWRAP_DEPTH`. Three details were left to the
slice: where the six module-level constants the cluster reads live (`EMPTY_TYPE_VARS`, `EMPTY_TYPE_PARAM_NAMES`,
`NO_BINDING`, `EMPTY_ARGUMENT_NODES`, `CLOSED_VALUE_CLASSES`, `RANGE_TYPE_NAMES`); how `EnumerableSum` reaches
`value_classes`, which both modules read; and where the two files are required.

## Options and trade-offs

- The six constants: leave them on `RbsDispatch`, where the nested module still finds them lexically (and names the
  tier, against I1); or move them with their only readers. `git grep` over `lib`, `spec`, `plugins`, `examples` and
  `tool` finds no other reader; each was a `private_constant`.
- `value_classes`: copy it into `EnumerableSum` (two bodies of one rule, against I12's spirit); or let `EnumerableSum`
  call `TypeVarBinding.value_classes`, which adds a sibling edge `EnumerableSum -> TypeVarBinding` to the I1 edge table
  M3 writes. Neither module names `RbsDispatch`.
- The requires: the files declare no `TypingState` slot, so their place among `rbs_dispatch.rb`'s requires cannot
  reorder `TypingState.slots`; after `rbs_dispatch/method_lookup`, with `enumerable_sum.rb` requiring
  `type_var_binding.rb` itself.

## Decision

Move the six constants into `TypeVarBinding` (still private), let `EnumerableSum` call `TypeVarBinding.value_classes`,
and require both files after `rbs_dispatch/method_lookup`. The public `def`s sit before `private` in each module; the
private ones keep their order from `rbs_dispatch.rb`. Gate C's `--load-paths` reports the same slot names in the same
order per load path at base and head.

## To undo

Move the six constants back onto `RbsDispatch`, give `EnumerableSum` its own `value_classes` (with `value_class` and
`closed_value_class`) or fold the two modules back into one, and drop the two requires.
