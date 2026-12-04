# The receiver-call and frame-access floor reads every definer route and every position in a statement, and a String floors to String

- **PR:** [#3653](https://github.com/rigortype/rigor/pull/3653)
- **Issue:** [#3541](https://github.com/rigortype/rigor/issues/3541)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-04

## Background

ADR-135's gate for this slice names seven rows: four receiver calls (#3541) and three frame accesses (#3578).
The two issues ask for more than those rows: #3541 lists a prepended and a refined reader and a signature-only
core extension, and #3578 lists ERB given `binding`. The matrix held nineteen rows under the two issues. The
slice's brief asked for a PR that closes both issues, so the lane had to decide how far past the seven rows the
floor reaches, and four details the ADR leaves to the slice.

## Options and trade-offs

- **Which definers void a core method.** Only a reopen and an included module flip the gate's rows. Taken: every
  route ADR-135 WD4 lists that the discovery tables can answer by owner: a `def`, an `alias` or `alias_method`,
  an `attr_*` and a literal `define_method` on the class or on a core ancestor of it (`module Kernel`,
  `class Object`); a `def` in a named module prepended or included into the class
  (`Scope#user_def_through_ancestors`); a refinement that reaches the class, wherever a `using` is; and a
  signature outside Ruby's own that declares the method whole: a project, plugin, gem or `rbs collection`
  signature. Such a signature states a return type, not an effect, so it models no mutation; reading it as core
  reopened #3541's `h.stringify_keys!` under the ActiveSupport plugin. Rigor's core overlay
  (`data/core_overlay/`, Ruby 4.1's bit operations) is the exception and is read as core is. Cost: a reader a
  library signature declares floors its receiver though it does not mutate.
- **Four examples repinned for that route.** Each reads one local in several statements, and the local floors
  after the first call a library signature answers; the first dump of each, the reader's own answer, is
  unchanged. `spec/rigor/environment/activesupport_overlay_enumerable_spec.rb` "types the Array and Enumerable
  readers by their element" (five later reads of `xs`);
  `spec/rigor/environment/activesupport_overlay_hash_and_range_spec.rb` "types the Hash aliases like the rows
  they alias" (four later reads of `h`) and "keeps the argument's keys and values in reverse_merge and
  with_defaults" (two later reads of `opts`); and `spec/integration/plugins/activesupport_core_ext_plugin_spec.rb`
  "resolves the new rows to real types" (three later reads of `h`). For the literal
  `define_method`, the discovery walk now records `Other.send(:define_method, :x) { }` as it records
  `Other.define_method(:x) { }`, which also makes `Other#x` known to `call.undefined-method`. A string
  `class_eval` and a `Module.new { def … }` given to `prepend` are not read (#3654).
- **Per-object definitions.** `a.extend(M)`, `a.define_singleton_method`, `a.singleton_class`, `def a.m` and
  `class << a` floor `a` where the definition is made. The floor is sticky for a local that is not rebound, so
  no grant has to be withdrawn. Not doing it leaves five matrix rows stale under an issue this PR closes.
- **How the call is spelled.** A literal `send`, `public_send` or `__send__` is read as the call it makes, and an
  attribute write on the local (`a.zz += 1`, `a.zz ||= 1`, `a.zz, b = 1, 2`) as its reader and writer.
- **Where in a statement the use may sit.** Today's opaque seams (`OpaqueMutation`) run only for a call the
  evaluator runs as a statement or types as a value, so `puts(xs.send(name))` is not floored. Taken for this
  floor: a second pass after each statement reads every call it holds, the bodies of its blocks and lambdas
  included (ADR-135 WD6: "after a statement that holds an escaping use ... the binding is rebound to its
  floor"). It costs one walk of each statement per evaluation and no allocation. Leaving it out would make the
  fix depend on whether the call is written on its own line.
- **A union.** A selector the project or a library signature defines on one carrier member's class floors the
  union member-wise, whether or not core declares that name there. A selector one carrier member does not
  answer, and nothing read defines there, floors it only when no carrier member answers it: the pass reads a
  closure's body on the type the frame holds, so `y.bytesize if y.is_a?(String)` in a block would otherwise floor
  the Array half of `y`. The cost is a `method_missing` on one member's class beside a member that answers.
- **The String floor.** ADR-135 WD6 says the floor is `UnknownStoreWidening.callee_block_floor` for every
  carrier but a closed hash shape, and also that a String floors by WD13, the gradual String. The two disagree:
  the callee floor answers the nominal `String`. The gradual `Dynamic[String]` was built first and moved two
  precision pins: the nine `assert_type("Array[String?]", out)` of
  `spec/integration/fixtures/loop_store_reflective_write.rb` (#3337) read `Array[Dynamic[String]?]`, which is nine
  added rows on `spec/integration/fixtures`, and `bits` in the `ruby41_core_methods` snapshot read
  `Dynamic[String]`. Taken: the nominal `String`, which deviates from the literal text of WD6 and WD13. The
  reason: a mutation cannot change a String's class, so the nominal withdraws only the value, which is the
  content fact, and it moves no pin; it is also what slice M1 measured. WD13's reason for the gradual String is
  that a nominal can fail a literal-typed String parameter on correct code. A probe of that
  (`s = "asc"; s.zz_unknown; sort(s)` against an inline `("asc" | "desc") -> String`) reported nothing for
  `sort(s)`, and no such row appeared on `lib`, the integration fixtures or Redmine, so the gradual String bought
  no false-positive safety that was measured. The coordinator ruled for the nominal on 2026-12-04; ADR-135 is not
  edited by this PR, and is amended only if this entry is rejected.

  **Superseded on 2026-12-04 by [#3660](https://github.com/rigortype/rigor/pull/3660).** The probe above had no
  declared return to refute the nominal. Once the floor is reached from an ordinary argument hand-off (`puts d`,
  `log.debug(xs)`, `out << d`), `d = "asc"; puts d; d` in a method declared `-> ("asc" | "desc")` reports
  `def.return-type-mismatch` on `String`, and `xs = [1, 2]; log.debug(xs); xs` does against
  `non-empty-array[Integer]`: the false positive WD13 predicts. The coordinator ruled, following WD13 as written,
  that the floor is gradual at the top for every carrier whose precise type is a value, a size or an emptiness
  witness: a String literal reads `Dynamic[String]`, a tuple `Dynamic[Array[...]]`. #3660 makes the change in
  `UnknownStoreWidening.mutable_value_floor`, so the receiver-call and frame-access floor of this PR takes it
  too, and moves the pins this entry names (`loop_store_reflective_write.rb`, `ruby41_core_methods`).
- **Four repinned rows.** `spec/integration/set_constant_first_spec.rb` pinned `s = Set["r"]` followed by
  `send(:eval, "s.clear")`, `__send__(:eval, …)`, `send(:instance_eval, …)` or `send("eval", …)` at
  `Dynamic[top]?` for `s.first`. They read `Dynamic[String]?` now: the frame floor makes the Set
  `Set[Dynamic[String]]` where the fold used only to decline. The answer stays gradual and still admits `nil`,
  so it cannot add a diagnostic, and it is what the spec's own `instance_eval` row pins. The coordinator ruled
  for the repin on 2026-12-04, over exempting a Set literal from the frame floor.
- **A literal `local_variable_set`.** `binding.local_variable_set(:a, v)` kept `a`'s literal on master. Taken:
  floor the named local. A literal `local_variable_get` floors nothing, as #3578's acceptance asks.

## Decision

The options marked taken. Measured on the PR's head: no diagnostic row added or removed on `lib`,
`spec/integration/fixtures` and Redmine, and the nineteen matrix rows are the only ones whose state moved. On an
earlier head of the branch, with both engines over one frozen `lib`, no tier of `rigor coverage` moved.

## To undo

Each choice is one predicate in `lib/rigor/inference/unmodelled_use.rb`: `project_definer?` and
`instance_method_declared_outside_core_stdlib?` for the definer routes, `PER_OBJECT_DEFINERS` and
`per_object_definition_floor`, and `after_statement` for the positions. The gradual String is one arm in
`UnknownStoreWidening.mutable_value_floor` (`when Type::Constant`, answering `Dynamic[String]` for a String
value) and the two pins above. ADR-135 S3 (#3558) replaces the module with the use
classifier, and may narrow any of them with a measurement.
