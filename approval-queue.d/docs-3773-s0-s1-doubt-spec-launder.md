# The launder table reads "definitions" as `def` and lambda literals only, counts every ancestor of `NilClass` among the definers, and lets `a || b` drop the left doubt on a `false` miss answer too

- **PR:** [#3780](https://github.com/rigortype/rigor/pull/3780)
- **Issue:** [#3773](https://github.com/rigortype/rigor/issues/3773)
- **Class:** open-choice
- **Precedent:** [ADR-101](../docs/adr/101-optimistic-carrier-branch-elision.md)
- **Decided:** 2026-12-06

## Background

Slice S0 of #3773 writes the launder table into `docs/internal-spec/inference-engine.md`: the forms that drop a
doubt, each with a proof. The issue lists them in one parenthesis ("element read whose miss raises, reading source
definers of `NilClass`/`Object`/`Kernel`; conditional; sequence; definitions and lambda literals; `a || b` where `a`
misses to `nil`"). A binding table needs each row exact, and three rows were not. The maintainer adopted the
issue's recommendations as written, so anything the spec says beyond them is this lane's reading.

## Options and trade-offs

- **"Definitions" (row L4).** (a) Every definition, `class`, `module` and `class << self` included, as the
  consult's prototype did with its scope barriers. But a class body is evaluated where it stands and its value is
  its last statement's, so `v = class << self; h[k]; end` yields the lookup: the matrix row `singleton_class_body`
  leaks on master. (b) Only the forms that evaluate none of their body: `def` and a lambda literal. A class body
  is then a sequence (row L3), and a block attached to a call is the call's business, since the call may run it
  and answer its value (`1.then { h[k] }`; the matrix row `block_then` leaks on master). Taken: the proof the row
  states holds for (b) and not for (a). What a later `f.call` answers is left without a rule, stated as a limit.
- **The definers of row L1.** The issue names `NilClass`, `Object` and `Kernel`. `nil` also answers what
  `BasicObject` defines, what a module included into any of them defines, and whatever a `method_missing` on one
  of them accepts. (a) The three named. (b) Every ancestor of `NilClass`, and a source `method_missing` on one.
  Taken: the premise is "`nil` does not answer the method", and leaving an ancestor out makes the row unsound
  for its methods. The row is also limited to a plain call, so `h[k]&.succ` is never laundered.
- **The miss answer in row L5.** The issue says "where `a` misses to `nil`". A derived left operand can miss to
  `false` (`h[k].nil?` inverted, `v&.m?`). (a) `nil` only. (b) `nil` or `false`. Taken: `||` yields its right
  operand for either, and the proof is the same sentence.

## Decision

The options marked "Taken". Each makes the row say exactly what its proof proves, which is ADR-101 WD1's standard
for when a certainty judgment may rest on a value. None changes behaviour in this PR: rows L2 to L5, and the
tightening of L1, are marked as the targets of slices S2 and S8.

## To undo

Edit the three rows in `inference-engine.md` § "The launder table" before S2 implements them. Widening L4 to class
bodies would also need the `singleton_class_body` row of `spec/integration/optimistic_doubt_matrix_spec.rb` to be
accepted as a leak with no fix.
