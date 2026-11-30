# Keyword and block parameters do not make an included hook withhold by shape, and a mixin call's value counts as read everywhere but a dropped statement value

- **PR:** [#3458](https://github.com/rigortype/rigor/pull/3458)
- **Issue:** [#3451](https://github.com/rigortype/rigor/issues/3451)
- **Class:** open-choice
- **Precedent:** [#3448](https://github.com/rigortype/rigor/pull/3448)
- **Decided:** 2026-11-30

## Background

#3451 asked `SingletonHookDefiners.may_define_singleton?` to withhold whenever the hook's parameters are anything but a single required, optional or named rest includer. It also asked it to withhold when a mixin call's value is used. The brief listed the positional shapes: posts, an anonymous `*`, a destructure, a required after an optional, and `it`/`_1`. It said nothing on keywords, a keyword rest or a block parameter, and it did not define "used".

## Options and trade-offs

- **Count every parameter**, so that `def self.included(base, opt: nil)` or `(base, &blk)` withholds. This is simplest to state. But it withholds for hooks that cannot bind the includer anywhere new: `include` passes the includer as the one positional argument.
- **Count positionals only.** Keywords, a keyword rest and a block parameter are allowed beside the one positional, and their defaults are still walked for opaque calls, as #3448 pinned (`k: base.define_singleton_method(…)` withholds).
- For "used": either list the reading positions (receiver, assigned value, argument), or list the positions known to drop the value and treat everything else as read.

## Decision

Positionals only, because a keyword or block parameter never receives the includer. "Used" is the second reading: only a statement's dropped value counts as unused. That value is passed up through statement lists, parentheses and the `if`/`unless`/`else` branches that end the hook. Any other position counts as read, including `return`/`next`/`break` values, arrays and `and`/`or`. Both choices follow #3448's allowlist direction: whatever is not known safe withholds.

## To undo

To count every parameter, `includer_names` in `lib/rigor/inference/singleton_hook_definers.rb` would answer nil for any keyword, keyword rest or block parameter. Narrowing "used" would mean widening the `used: false` pass-through in `opaque?`. Neither change has dependents.
