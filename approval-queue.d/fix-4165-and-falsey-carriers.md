# A redefined `.new` on a `Data` or `Struct` class reads `Dynamic[top]`

- **PR:** [#4257](https://github.com/rigortype/rigor/pull/4257)
- **Issue:** [#4165](https://github.com/rigortype/rigor/issues/4165)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-25

## Background

#4165 stops a `Data` or `Struct` instance from surviving a falsey edge. The `.new` fold answers an instance even
when the project writes its own `self.new`, so `def self.new(v) = v && super` then reports an always-truthy
condition that the old code did not. Declining the fold does not help: the meta-introspection tier then answers the
class's instance type, as it does for any plain class ([#2350](https://github.com/rigortype/rigor/issues/2350)).

## Options and trade-offs

- **(a)** Decline and accept the new report as a known limit under #2350. Declining reads the nominal `Own`, not the
  `Own(v: 1)` the old code folded to, and correct code is reported.
- **(b)** Answer `Dynamic[top]` for `.new` when the project redefines it. The false report goes, and a redefined
  `.new` that does return the instance loses member precision until #2350 lets its `def` answer.

## Decision

(b). Nothing can be said about what a project's own `self.new` returns, so the fold fails open. "Redefines" means
anything the source or a signature shows (`docs/internal-spec/inference-engine.md` lists it). A signature that
declares `self.new` as `-> instance` does not count, because `rigor sig-gen` writes that line for every `Data` and
`Struct` class.

The open risk: a redefinition made from outside the class's bodies through an object the engine does not resolve still folds to an
instance, and can report `flow.always-truthy-condition` on correct code: `K.singleton_class.send(:define_method, …)`,
`K.extend(mod)` with a computed `mod`, and `k = K; k.extend(mod)` or `[K].each { |k| k.extend(mod) }`. So can a
computed name in the class body (`define_singleton_method(name)`). The engine assumes the same of every `Foo.new`
today (#2350).

## To undo

In `MemberShapeProjection#redefined_constructor_answer`
(`lib/rigor/inference/method_dispatcher/member_shape_projection.rb`), answer nil for `.new` too, and change the
`Dynamic[top]` expectations of the redefined-constructor examples in `data_folding_spec.rb` and
`struct_folding_spec.rb`. The anonymous-block case is `DataFolding#fold_define_block`'s untyped return.
