# Complete a post-required parameter with untyped, and degrade a destructuring or (...) method to (?), on the gem reader

- **PR:** [#3840](https://github.com/rigortype/rigor/pull/3840)
- **Issue:** [#3796](https://github.com/rigortype/rigor/issues/3796)
- **Class:** open-choice
- **Precedent:** [ADR-141](../docs/adr/141-builtin-inline-rbs-reader-default.md)
- **Decided:** 2026-12-08

## Background

The `rbs-inline` gem's synthesized signature drops parameters Ruby still takes. A correct call to `def post(x, y = 1, z)` reported `call.wrong-arity`. The issue allowed either completing the parameter list or degrading the method's parameters to untyped, and the choice between those was left to the lane.

## Options and trade-offs

- Complete a post-required parameter as a trailing positional. Its `# @rbs` type is kept when written, and `untyped` otherwise. This keeps the author's types. The cost is that the engine's arity check skips any method with trailing positionals.
- Degrade the whole parameter list to `(?) -> R` for every affected method. This is simpler, but it loses the parameter types that the gem did supply.
- For a destructuring or `(...)` method, which upstream cannot express at all, degrade to `(?) -> R`. The built-in reader already does this for the same constructs.

## Decision

Complete post-required parameters, and degrade only destructuring and `(...)` methods, which is what the built-in reader does for the same shapes. The completion keeps the author's `@rbs` types on those parameters. The destructuring and `(...)` degrade follows ADR-141 WD3 guard 3, and it drops the method's block, since RBS rejects a block on an untyped parameter list (#3842). Both choices fail open: no arity narrower than Ruby's is produced, and nothing is reported on a method with a post-required parameter, so its arity and argument types go unchecked.

## To undo

Revert `SynthesizedParameters` and its call in `GemReader#call`. The differential row `parameter_shapes.rb` would then return to `gem_defect`, and the issue's correct call would report `call.wrong-arity` again. Anything that relies on the completed trailing positionals (the engine's arity silence on these methods) changes with it.
