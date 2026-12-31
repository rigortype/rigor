# Comparing a local with a class withholds the reports of its `nil`, and changes no type

- **PR:** [#4342](https://github.com/rigortype/rigor/pull/4342)
- **Issue:** [#4360](https://github.com/rigortype/rigor/issues/4360)
- **Class:** scope
- **Precedent:** none — sets one
- **Decided:** 2027-01-01

## Background

#4360 asks that `return unless c == String` narrow a local that holds class objects. Two things follow from such a guard:
the local is not `nil`, and it is not another class. `k = flag ? String : nil; return unless k == String; k.new` was
reported as a possible `nil` receiver, and Ruby runs it.

## Options and trade-offs

- Drop the impossible members from the type. After `c == String`, `Integer | String` becomes `String`, and wrong calls on
  it are reported. That report reads the signature of `String`, so it is wrong where something Rigor does not see bound
  the name to another class, for example `[Object].first.send("const" + "_set", :String, other)`. `master` is silent on
  such a union. No proof that nobody rebinds the name can be complete, as the review of #4238 showed.
- Drop only `nil` from the type. It has the same fault: `k.shout` is silent on `String` or `nil`, and reported on
  `String` alone.
- Keep the type, and withhold the reports that rest on the `nil`. It adds no `call.*` report in any program, and removes the
  false one. A wrong call on the class that is left stays unreported.

## Decision

The third. False reports outrank missed ones here, and `nil` equals no class object, whatever class the name is bound
to. The report stays where the local may have been written since the guard, where the project may assign the constant
`nil`, and where the project may redefine the comparison for `nil`. It stays too in an `ensure` clause that a failed guard
runs, and on a call that a later argument makes wrong anyway.

Two limits come with it. The `ensure` rule is wider than its reason: a guard before the whole `begin`, or around it, does
not count in the `ensure` either, so that false report stays. And an incremental run misses a lone `alias` of the
comparison added to `NilClass` in a file where another class already holds the same pair of names, because the dependency
names no class.

## To undo

Revert the commit. It touches the new file, `narrowing.rb`, `ClassObjectFlow`, both check rules, the `||=` key in
`ProjectSeedTables`, the ratchet row and the spec section, and no other change depends on it.
