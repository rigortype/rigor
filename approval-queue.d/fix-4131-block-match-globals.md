# A block judged to run no match is judged past the call only when nothing else about the call forgets

- **PR:** [#4359](https://github.com/rigortype/rigor/pull/4359)
- **Issue:** [#4131](https://github.com/rigortype/rigor/issues/4131)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

The block scan now judges a `===` receiver, a `when` condition or a pin that reads a variable by the variable's type, and leaves the match globals `Dynamic[top]` past the call. The design did not say what the judgement does when the same call forgets them for a reason outside the block: its own name (`s.gsub(re) { lit === 1 }`), its receiver chain or arguments, a closure of the frame that may run a match, or a thread's, fiber's or ractor's root block.

## Options and trade-offs

1. Let the judged answer win, as a judged operator in a statement does. It withholds more reports, including true ones: after a `gsub` that did not match, `$1` is `nil`.
2. Judge past the call only when the block is the sole reason to forget. Those cases read as they did before.

The judgement also has a cost that both options share. A global read as `Dynamic[top]` narrows to whatever class a guard asks for, so `if $1.is_a?(Integer) then $1.upcase end` after a judged block now reports `undefined method 'upcase' for Integer` on a branch Ruby never enters, where `String?` reported nothing. The same program with `lit === v` as a statement outside a block already reported it.

## Decision

Option 2. It keeps reports that may be true and changes only what the block itself decides. The added report on a guard that never holds is accepted: the line is in a branch Ruby never enters, what it says of that line is true, and it follows from reading the globals `Dynamic[top]`.

## To undo

Drop `forgets_otherwise?` and the root-block check in `MatchRebinding::Operators.inert_block?`, and the pinned lines of `spec/integration/fixtures/block_match_globals.rb` that move with them.
