# An element that lists values stays beside an untyped arm after an uncovered store, and a nil only that arm reaches is untyped

- **PR:** [#4224](https://github.com/rigortype/rigor/pull/4224)
- **Issue:** [#4218](https://github.com/rigortype/rigor/issues/4218)
- **Class:** open-choice
- **Precedent:** [#2677](https://github.com/rigortype/rigor/pull/2677)
- **Decided:** 2026-12-24

## Background

#4197 makes the element of `@a` untyped once another method stores something its type does not cover, but left an element
that lists values (`:add | :sub`) alone. `@ops << 1` in one method and `@ops.last.abs` in another was still reported on
correct code. The issue asked for the lookup's `nil` to be withheld first and left the way open.

## Options and trade-offs

- **Make the element untyped.** `label = LABELS[op]; label.upcase` then reports a `nil`, because an untyped key may miss.
- **Join the stored literal** (`:add | :sub | 1`). Reports behind value tests such as `grep(Symbol)` or `reject { _1 == 1 }`,
  and says nothing about a store Rigor cannot type.
- **Withhold the lookup's `nil` with a mark on the local**, as #4214 does for a `case`. A helper's return value, a block's
  value and a container element carry no mark, so each reports.
- **Keep the listed values beside an untyped arm** (`:add | :sub | untyped`), and read a `nil` that only the untyped arm can
  reach as untyped. The type itself carries the proof through helpers, blocks and containers. It costs a second dispatch
  where such an argument meets a `nil`-bearing answer, and rules in the conditional, narrowing and destructuring code.

## Decision

The last one. #2677 took the same trade for locals: a mutation the type cannot describe adds an untyped arm. The rules read
every union of that shape, not only a floored element, because a type carries no record of where it came from. So
`0 + (1 | untyped)` is `1 | untyped` where it was untyped, and `level = { warn: 1 }[x || :warn]` no longer reports its `nil`
when `x` is untyped.

Such a value is no longer an argument or return type mismatch either. `list = [0]; list << x; take_string(list.last)` was
reported on correct code before this PR, and the rules above would have reported more of the same. The cost is a real
mistake such as `take_string(x || 0)`, which is quiet now. Over 19 survey targets this rule removes one report, and that one
is on correct code (yard's `MethodObject.new(namespace, method_name, scope)`); the others remove two in `parser`. None is added.
Limiting it to values taken out of a mutated collection was not possible, since a type carries no record of that.

The rules hide other real mistakes too, wherever `x` is untyped:

- every `nil` on a path only the untyped arm reaches, not only a written one: with `mode = x || :auto`,
  `v = mode == :auto ? "auto" : ENV["LABEL"]; v.upcase` is quiet;
- a method the class of an answer lacks, when an argument is such a union: `s = "abc" * (x || 2); s.foo`, and the same for
  `"a,b".split(x || ",")`;
- a wrong call past a class test a listed value passes: `w = x || 1; w.upcase if w.is_a?(Integer)`;
- a wrong call on what a pattern captures by its class: `v = x || :a; case v; in String => s then s.lenght; end`. The same
  through `when String` still reports;
- the `nil` of a lookup by a value a loop builds up from a listed one: `s = x || "a"; 2.times { s += "b" }; { "a" => 1 }[s]`.

A test Rigor does not narrow by keeps its `nil`, so over a floored element these report now: `(0..1).cover?(bit) ? 1 : nil`,
`bit < 2 ? 1 : nil`, `SET.include?(op) ? 1 : nil`, `op == :mul ? nil : 1`. Over 19 survey targets none does. Folding every
such test over the listed values would quiet them, and would hide the `nil` of `n = x || 10; n > 100 ? nil : 1` as well.

A test for truth alone (`return nil unless op`) keeps its `nil`: an untyped value may well be the `nil` it expects, so
`l = (LABELS[op] if op); l.upcase` now reports over a floored element. So does such a test of a local inside a passed Integer
range: `n = x || 0; case n when 0..3 then v = (1 if n); v.abs end`.

`l = { ":add" => 1, ":sub" => 2 }[op.inspect]; l.abs` reports too: the untyped arm of `inspect` answers a `String`, which may miss.

The PR was held twice, after review 3 and after the check of the first fix, each time for a severe finding. The maintainer
decided both times (2026-12-24). First, a passed Integer `when` (`case bit when 0`) keeps only the listed Integers it admits.
That narrows a type; over an element it reads what master read, beside the untyped arm. Second, the rules cover only elements
that list plain values. One that holds a part of a class (`@sizes = ARGV.map(&:size)`, `0 | positive-int`) is left as on
master, so its report on correct code stays ([#4234](https://github.com/rigortype/rigor/issues/4234)).

## To undo

Revert the PR: `ElementStoreFloor` then keeps an element that lists values as it was seeded.
