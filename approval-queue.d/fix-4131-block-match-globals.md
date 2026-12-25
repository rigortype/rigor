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
2. Judge past the call only when nothing about the call itself or its frame forgets: the cases above read as they did before. Another call of the same statement that runs a match is not among them: the judged block's `Dynamic[top]` wins over it, as a judged operator's does.

The judgement also has a cost that both options share. `Dynamic[top]` in place of `String?` adds three forms of report on programs Ruby runs. Master gives every one of them when the operator is a plain statement (`lit === 1`). Each program follows `return unless s =~ /(\d+)/; lit = "abc"; [1].each { |v| lit === v }`:

- a guard that cannot hold, with a method the guarded class lacks: `case $1 when Integer then $1.upcase else :no end` (Ruby: `:no`) reports `undefined method 'upcase' for Integer`; so do `Integer === $1`, `in Integer`, a Range, `instance_of?`, and the guard on a copy, a method's return or `$1.to_i`;
- the same guard under a declared return: `case $1 when Integer then $1 else $1 end` in a method declared `String?` (Ruby: `"1"`) reports `def.return-type-mismatch` on the `def` line;
- an unknown value used as a condition: `id = $1.to_s; label = nil; label = "item #{id}" if id; label.upcase` (Ruby: `"ITEM 1"`) reports a possible nil receiver, as does `id = $1 || "0"`.

## Decision

Option 2. It keeps reports that may be true and changes only what the block itself decides. Whether the three added forms of report are accepted is not decided here: it is put to the maintainer with this entry.

## To undo

Drop `forgets_otherwise?` and the root-block check in `MatchRebinding::Operators.inert_block?`, and the pinned lines of `spec/integration/fixtures/block_match_globals.rb` that move with them.
