# A mixin hook's mixin on its own parameter lists its module only when something the tables cannot name may run the hook

- **PR:** [#3771](https://github.com/rigortype/rigor/pull/3771)
- **Issue:** [#3761](https://github.com/rigortype/rigor/issues/3761)
- **Class:** open-choice
- **Precedent:** [#3732](https://github.com/rigortype/rigor/pull/3732)
- **Decided:** 2026-12-06

## Background

#3732 exempted a hook parameter's `include` / `prepend` from the class-mixed mark whatever the hook's module was mixed
into, and listed every other spelling. `extend_object` was not a hook to it, so pycall's
`PyTypeObjectWrapper.extend_object(cls)` listed `PyObjectWrapper` on every chain and pycall lost all 102 typed
user-method calls. The exemption read the parameter by name only, so a rebound, shadowed, multi-assigned or optional
parameter reported on correct programs, and `k = Page; k.extend(T)` (with `T.extended` prepending) reported too. #3761
fixed three of the four pieces (the table, the binding, conditional listing) and left these choices open:

1. What reaches a hook's module, beyond the issue's "mixed onto an unknown receiver that is not fresh".
2. What counts as another write of the hook parameter.
3. Whether reach is per verb.
4. What `inherited` does.
5. What to do with a value of the hook's module the walk cannot follow, and with a mixin onto a constant a write binds.
6. Whether a `Class.new` / `Module.new` block's parameter is fresh (the fourth piece).

## Options and trade-offs

1. **Reach.** The issue named mixins on unknown receivers only. A hook called by name (`Hooked.included(Page)`,
   `T.send(:append_features, Page)`) runs it on the class it is handed just the same. Before this change the three new
   hook names were not hooks, so such a call was quiet through the unconditional mark; leaving it out would have made
   `T.append_features(Page)` report where it did not. Reading the call is cheap and spells no body.
2. **Binding.** Counting only spelled writes leaves `eval("base = Page")`, `binding.local_variable_set(:base, …)` and
   `send(:eval, …)`, each of which rebinds the local unseen (checked on Ruby 4.0.10). Reading what the eval does would
   be the per-body reading #3732 abandoned; detecting that such a call is present is not.
3. **Per verb.** `extended` runs only on `extend`, `included` only on `include`. Tracking the verb would list less,
   but adds a mark kind per verb for a shape with no corpus incidence.
4. **`inherited`.** Its target is a subclass; no `include` or `extend` reaches a class. Reading `Class.new(K)` as
   reaching `K` is a separate question (`k = Class.new(Page)` is answered by `Page`'s chain today).
5. **Values of the module.** The first review found correct programs that reported where #3732 was quiet:
   `m = T; Page.extend(m)`, `U = T`, `Page.send(v, T)`, `T.method(:extend_object).call(Page)`, `bind_call`, an
   `alias_method` in `class << T`, a concern's `included do extend T end`. Recognising each spelling grows a closed
   list that the next spelling escapes. Asking instead whether the constant is inert (every occurrence a definition, a
   `::` prefix, or a literal mixin argument in a body) inverts the default: an unrecognised spelling costs precision.
6. **Freshness.** The block parameter is fresh only if no later read can name the class as a project class. A
   returned class can be named by `X = wrap` in any file, by a computed `const_set`, or by `k.new.class`; proving none
   happens needs whole-program value flow. pycall names its wrapper classes exactly so (`Dict = builtins.dict`,
   `const_set(name, pyobj)`), so the gain freshness bought there was the unsound case, and under item 5 its
   `cls.extend PyTypeObjectWrapper` escapes the module anyway.

## Decision

1. A call under a hook's name with an argument, or a reflective call (`Source::ReflectiveCall`: the `send` family, a
   called handle such as `T.method(:extend_object).call(Page)`) whose literal name is one, reaches the constant receiver's candidates, or the lexical module for an implicit or `self` receiver; any other
   receiver (`mod.included(Page)`) reaches every module.
2. The hook parameter is the first required parameter when the `def` has exactly one write of it (the parameter) and
   no `binding`, `eval`, string `*_eval` or `local_variable_set` call, and no reflective call (`Source::ReflectiveCall`,
   a block-pass too) whose name is computed or names one of those. Anything else is the unconditional mark.
3. Reach is not per verb: a reached module's every hook counts. It is the conservative direction.
4. `inherited` keeps #3732's behaviour: its parameter's mixin is conditional on its class, which only a call of the
   hook by name reaches, so it lists nothing otherwise, unless the binding is not strict.
5. A hook module is reached whenever its constant escapes (`ScopeIndexer::HookEscapes`): any occurrence other than
   its definition or reopening, a constant write's target, a `::` prefix, or a constant argument of a literal
   `include` / `prepend` / `extend` with no, `self` or a constant receiver written directly in a class, module or
   program body. An escape is keyed on the constant's last segment, so a same-named module elsewhere is read as
   escaped too (precision only; it keeps the walk from spelling candidate names). `const_get` with a literal name
   (`const_get(:T)`, `const_get("A::T")`, through `send` too) escapes that name; with a computed one it reaches every
   module. These escape the lexical module:
   - `self` as any mixin argument, and `self` anywhere outside an instance `def`: in the body, a block, a
     `class << self` body or a singleton `def` (`def self.reg = REG << self`);
   - in a `module`'s own code (the same places), a call on the implicit or `self` receiver that is not on #3769's
     closed list: argument-less visibility toggles and `module_function`, `attr_*` and `private_constant` of literal
     names (a mixin call with constant arguments is read on its own path). This covers `itself`, `tap { |m| … }`,
     `method(...)`, a `send` or `public_send` with a computed name, and `alias_method` / `singleton_class.alias_method`.
     The block of `x.class_eval` and its kin with another receiver runs with `x` as `self`, so it is read as an
     instance `def` is;
   - `alias` of a hook name, outside a `class << x` body whose `x` the walk already reads;
   - `Module.nesting`, which escapes every enclosing module;
   - a hook `def` in a block or another `def`.

   A mixin argument that is no constant, `self` or literal (`extend(m)`, `include(*mods)`) reaches every module.
6. An inert mixin counts as inert only onto a constant the project defines through `class` / `module` headers alone.
   A constant any write binds to a value that may be a class (plain, `||=`, a multiple assignment, a path write, or a
   literal `const_set`, through `send` too) makes every inert mixin onto it reach its module; a `const_set` with a
   computed name does so for every inert mixin. A module an inert mixin puts into a reached or listed module is
   reached too, transitively (`module Z; extend T; end` with `k.prepend(Z)`). The spread starts only from a module
   (or a constant receiver, which may be one): an inert mixin in a class body (`class K; extend T; end`) reaches `T`
   only when a write binds `K`, since a class cannot be mixed in and its escape (`Outer::K.new`) carries no hook's
   effect elsewhere.
7. One route stays a known limit, following [#3769](https://github.com/rigortype/rigor/issues/3769): a module obtained
   from `ancestors` (or another reflective listing) and mixed in through a computed verb (`Page.send(v, m)` with `m`
   from `Holder.ancestors`). The module's constant appears only in an inert mixin, and the verb names no mixin.

   The escape test is enumerative: it lists the spellings that may hand a module out, and three review rounds each
   found more (a written constant, a reached module's body, `self` and method objects, then a hook alias, a singleton
   `def`'s `self`, `itself` / `tap` / `Module.nesting`, and `const_get`). It did not converge. Round 4 makes the
   module-body half structural (#3769's closed allow-list of receiverless calls) and leaves the rest enumerated.
   [ADR-137](https://github.com/rigortype/rigor/issues/3774) (#3774) is the structural replacement: an inertness
   test closed over what a module's code may do, instead of a list of what hands it out.
8. The block-parameter freshness is withdrawn: a `Class.new` / `Module.new` block's parameter is any class, as before
   #3761. The local freshness #3732 kept is unchanged.

Also, `Class.new(Page)` (with any argument) is no longer fresh as a local (`k = Class.new(Page); k.prepend(Loud)`
reported on a correct program).

Two false positives remain, as on master: a hook `def` in a block whose `self` the indexer cannot place
(`[Other].each { |o| o.instance_eval { def self.extend_object(b) … } }`) records no mark, and a reached hook that mixes
in through `base.class_eval { prepend Loud }` is not read.

Measured with `tool/typing_census.rb` (base `05eb80c7a`): pycall 0 to 0 typed calls, yard 25,803 unchanged,
tdiary-core 494 unchanged. `tool/engine_diag_diff.rb` adds no row on Rigor's `lib`, pycall, tdiary-core and alba
(private copies whose `.rigor.dist.yml` had its `baseline:` line removed).

## To undo

Drop `ScopeIndexer::HookParameters`, `ResolutionChain::ClassMixedHooks`, the `<hook-mixes:…>`, `<hook-extends:…>`,
`<class-reached>`, `<class-reached-via:…>` and `<class-reached-any>` marks and their incremental keys, and restore
`ClassMixinMarks`'s name-only hook-parameter exemption and `KINDS = %i[include prepend]`. Without the conditional
listing, the three added hook names must leave `MixinEffects::HOOK_DEFS` too, or `k = Page; k.extend(T)` with
`T.extend_object` prepending reports.
