# A total `case` over a lookup that can miss keeps its verdict until #3773 S8

- **PR:** [#3988](https://github.com/rigortype/rigor/pull/3988)
- **Issue:** [#3773](https://github.com/rigortype/rigor/issues/3773)
- **Class:** open-choice
- **Precedent:** [#3817](https://github.com/rigortype/rigor/pull/3817)
- **Decided:** 2026-12-13

## Background

Slice S3 routes every certainty verdict through one gate, which declines where the value judged may be a lookup's
missing `nil`. One reader was on no list: `Narrowing.exhausted_when_case?`, which drops the `nil` of a `case` with no
`else` once its clauses cover the subject's type. The gate reads a mark, and the mark is also on values that cannot
miss:

```ruby
v = h[k] || raise(KeyError)
r = case v when Integer then 1 when String then 2 end
r + 1 # gated: call.possible-nil-receiver, although r is never nil
```

## Options and trade-offs

- **Decline for every total `case`.** It finds the `nil` of a missing key, and reports on the program above, on a read
  behind `h.key?(k)` and on `[1, "a"].sample`.
- **Decline when a class test completes the `case`, keep the verdict when a literal does.** This was built, reviewed
  and withdrawn. It followed the `if` / `elsif` twin, which keeps its `nil` for a class test. That comparison proves
  nothing: an `is_a?` chain keeps the `nil` over a subject with no mark as well. The programs above use class tests
  and reported.
- **Keep the verdict for every total `case`.** It adds no report. It costs the `nil` of a lookup that does miss, as
  before: `v = h[k]; r = case v when 1 then 5 end` over a `Hash[Symbol, 1]` types `r` as `5`.

## Decision

Keep the verdict for every total `case`, in statement and value position, and leave the reader outside the gate as
the one named exception. #3817 decided the same way for `if` (its finding 1 and D10): a reader that types the program
does not decline where declining types an arm no run takes. The missed `nil` is pinned as "flip this when #3773 S8".

Two related readings follow:

- A value-position `case` does ask the gate, and types beside the arms of the subject's type the one arm a missing
  key surely takes. That is S8's miss agreement, brought forward for this reader alone. It is decided for literals and
  core classes and modules only, a core module only where it surely matches. A test of a project or gem class ends it, and the `case` keeps the verdict of its type: a miss
  carried past such a test, or read as refused by it, reported on correct programs.
- Row L2 lets a `case` drop its subject's doubt only past an `else`, since a total `case` may have dropped its `nil`.

The cost is accepted. A value-position `case` with an `else` now reports over the same three subjects, through the arm a miss takes:

```ruby
v = h[k] || raise(KeyError) # or h[k] behind h.key?(k), or %w[a b].sample
upcase_it(case v when String then v else nil end) # call.argument-type-mismatch, although v is always a String
```

[#1177](https://github.com/rigortype/rigor/issues/1177) asks for this report where the key is missing, and
`upcase_it(v.is_a?(String) ? v : nil)` gives it over all three before this change. Revisit with the marks:
[#1299](https://github.com/rigortype/rigor/issues/1299) for `|| raise`,
[#3830](https://github.com/rigortype/rigor/issues/3830) for `key?`, and
[#3991](https://github.com/rigortype/rigor/issues/3991) for `sample`.

A core class's `===` is read from its signature, as the type side and a declared `String?` already read it; this
change applies that premise to a missed lookup. A program that redefines it to match `nil` outside a class body
(`def Integer.===(o) = o.nil? || super`, a `define_singleton_method` in another file, a singleton `===` on a core
superclass) gets a false report from `case v when String then 5 when Integer then nil else 5 end`. That program is
pinned to flip when the program's `===` is read as well.

## To undo

Ask the gate in `Narrowing.exhausted_when_case?`, and let `ExpressionTyper#unmatched_arm?` answer the missing `else`
for a miss too. That becomes right when the marks are exact ([#1299](https://github.com/rigortype/rigor/issues/1299),
[#3830](https://github.com/rigortype/rigor/issues/3830)) and #3773 S8 lands.
