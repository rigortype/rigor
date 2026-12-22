# Narrowing

A carrier describes a value at one program point. **Narrowing** describes how the carrier changes when control flow passes through a predicate. This chapter walks through every form of narrowing Rigor recognises today.

The mental model: each predicate produces two scopes — one for the truthy edge and one for the falsey edge. Inside each edge, the variable's carrier is sharpened to whatever the predicate proved. If the predicate is unrecognised, both edges share the entry scope unchanged.

## Truthiness narrowing

The simplest form. `if x` separates "x is truthy" from "x is `false` or `nil`":

```ruby
def shout(name)
  if name
    # name: String — `false | nil` removed by truthy edge
    name.upcase
  else
    # name: Constant<false> | Constant<nil>
    "(no name)"
  end
end
```

This is what makes the ubiquitous `if value` idiom useful at lint time: inside the `if` body, Rigor knows `value` is non-nil.

## `nil?` and the inverse

```ruby
def length(s)
  return 0 if s.nil?
  # s: Nominal[String] (the nil component of String? is gone)
  s.length
end
```

`s.nil?` narrows the truthy edge to `Constant<nil>` and the falsey edge to "everything else" — typically the original type with `nil` removed.

## `is_a?`, `kind_of?`, `instance_of?`

These three all narrow on the class hierarchy:

```ruby
def kind(x)
  if x.is_a?(Integer)
    # x: Integer
    x + 1
  elsif x.is_a?(String)
    # x: String
    x.length
  end
end
```

Subclass relationships are honoured: `is_a?(Numeric)` accepts `Integer` and `Float` and narrows accordingly. `instance_of?` is stricter — only the exact class — and Rigor narrows correspondingly.

The falsey edge subtracts the matched class:

```ruby
x = some_call_that_returns_integer_or_string
unless x.is_a?(Integer)
  # x: String — Integer subtracted
  x.upcase
end
```

A guard can also name a class the variable's inferred or declared type says it cannot be. Inside such a branch, the variable reads `bot` so calls on it stay quiet: for example, `$stdout` is typed `IO`, yet tests often substitute a `StringIO` (which is not an `IO` subclass). A guard on `$stdout`, `STDOUT`, or another global or constant narrows the same way:

```ruby
require "stringio"

def captured_output
  out = STDOUT
  if out.is_a?(StringIO)
    assert_type("bot", out)
    out.string
  end
end
```

The rest of the branch is still checked, and its `bot` variable never reaches code after the branch. A `case` drops such a branch from its result type (see below).

## Equality with literal values

Rigor narrows `==` and `!=` against trusted literal values:

```ruby
state = some_call_returning_a_symbol
if state == :ready
  # state: Constant<:ready>
  send_request
elsif state == :pending
  # state: Constant<:pending>
  retry_in(5)
end
```

This is most useful when `state` is a union of constants (`Constant<:ready> | Constant<:pending> | Constant<:failed>`). Each branch peels one member off, so Rigor can prove the final `else` is the remaining constant rather than "any Symbol."

## `case` / `when`

`case x; when …` narrows each `when` branch to the matched member and unions the per-branch results:

```ruby
case n
when 0      then :zero        # Constant<0>
when 1..9   then :small       # Integer[1..9]
when 10     then :ten         # Constant<10>
else             :large       # everything else
end
```

When the input is a finite literal union, Rigor proves the `else` branch is unreachable once every member is matched.

In reverse, when an earlier clause already covered the subject — or a `when <Class>` clause is disjoint from a literal subject's type — the clause is dead and Rigor emits [`flow.unreachable-clause`](08-understanding-errors.md) at `:info` under the default profile.

Disjoint `when <Class>` reporting depends on where the subject's type came from:

- **Literal subjects** (`1`, `"s"`, `:a`, array/hash literals, class objects, `nil`/`true`/`false`): disjoint `when` clauses are reported.
- **Inferred or signature-typed subjects**: the `when` is treated as evidence that the value can hold that class at runtime, so it stays silent; the branch still reads `bot` and is dropped from the `case` result.

```ruby
require "stringio"

io = STDOUT
assert_type(":io", (case io when StringIO then :string_io else :io end))

count = 3
assert_type(":number", (case count when String then :text else :number end))

case io
when StringIO then puts io.string # not reported
end

case count
when String then puts count # flow.unreachable-clause
end
```

Both `case` expressions drop the impossible `when` branch from their value. Of the two `case` statements after them, only the second reports `flow.unreachable-clause` (note: `case` expressions passed directly as method arguments, like the `assert_type` lines, are not checked for unreachable clauses).

`case x; in pattern` (pattern matching) narrows the same way for class checks, literal equality, and array/hash structural patterns. Bare-class `in` patterns (`in String`, `in MyClass => x`) share the same reachability check.

## `respond_to?`

A truthy `respond_to?(:name)` with a literal symbol removes `nil` from the receiver (unless `nil` itself responds to `name`) and drops union members whose class Rigor knows lacks `name`.

When no member could respond, the branch behaviour depends on the receiver's type origin:

- **Inferred or signature-typed**: narrows to `Dynamic[top]`, so the guarded call is not an error.
- **Literals, array/hash literals, `nil`/`true`/`false`**: narrows to `bot` (a literal never gains the method), so the branch goes unchecked.
- **Class objects**: may gain methods from gems without signatures (such as `Time.respond_to?(:zone)` under ActiveSupport), so the branch is not checked either.

```ruby
require "stringio"

value = [1, "one"].sample
assert_type('"one"', value) if value.respond_to?(:upcase)

io = STDOUT
assert_type("Dynamic[top]", io) if io.respond_to?(:string)

count = 3
assert_type("bot", count) if count.respond_to?(:upcase)
```

## Boolean composition

```ruby
def safe_size(s)
  if s && !s.empty?
    # s: non-empty-string
    s.size
  end
end
```

`&&` chains left-to-right narrowing (the right operand sees the truthy edge of the left), `||` chains the falsey edge, and `!` swaps the two edges.

This composes with everything else:

```ruby
if x.is_a?(Integer) && x > 0
  # x: positive-int
end
```

Here `is_a?` narrows `x` to `Integer`, and the comparison narrows it further to `Integer[1..]`.

## Integer comparisons

`<`, `<=`, `>`, `>=`, `Comparable#between?`, and `Integer#zero?` / `#positive?` / `#negative?` / `#nonzero?` all narrow integer ranges:

```ruby
def safe_index(arr, n)
  return :empty if arr.empty?
  return :out_of_range if n < 0 || n >= arr.size
  # n: Integer[0..arr.size - 1]  (in practice: Integer[0..]
  # tightened against `n >= arr.size`)
  arr.fetch(n)
end
```

Range comparisons also compose with literals:

```ruby
n = some_input
if n.between?(1, 9)
  # n: Integer[1..9]
end
```

## Float comparisons

A `Float` narrows on the *true* edge only. Because `x > 0.0` is `false` for `NaN`, the values that pass form `Float[0.0..]`, while the failing values include `NaN` (which no range spells), so the `else` branch keeps `Float`:

```ruby
x = Float(input)
if x > 0.0
  # x: Float[0.0..]
else
  # x: Float
end
if x < 1.0
  # x: Float[...1.0]   (Ruby's exclusive end)
end
if x.between?(0.0, 1.0)
  # x: Float[0.0..1.0]
end
```

`x.nan?` narrows its *false* edge to `non-nan-float`, and `x.finite?` narrows its *true* edge to `finite-float`. Ranges follow Ruby's `Range#cover?` semantics, so `Float[0.0..]` includes `Float::INFINITY` and excludes `Float::NAN`.

Several calls produce bounded floats directly: `rand(0.0...1.0)` and `Random.rand(1.0..2.0)` carry their range, `Math.sqrt` of a `non-negative-int` produces `Float[0.0..]`, and `x.clamp(0.0, 1.0)` or `x.clamp(0.0..1.0)` on a bounded `x` keeps the bracket. A bounded float is known not to be `NaN`, so `u.nan?` folds to `false` and `u.round` yields an integer range.

## Predicate methods on refinements

Rigor recognises several `bool`-returning predicate methods whose truthy and falsey edges narrow the receiver:

| Method | Narrows the receiver to |
| --- | --- |
| `String#empty?` | `Constant<"">` (truthy) / `non-empty-string` (falsey) |
| `Array#empty?` | `Constant<[]>` (truthy) / `non-empty-array[T]` (falsey) |
| `Hash#empty?` | `Constant<{}>` (truthy) / `non-empty-hash[K,V]` (falsey) |
| `Integer#zero?` | `Constant<0>` (truthy) / `non-zero-int` (falsey) |
| `Integer#positive?` | `positive-int` (truthy) / `non-positive-int` (falsey) |
| `Integer#negative?` | `negative-int` (truthy) / `non-negative-int` (falsey) |

```ruby
def first_word(s)
  return "" if s.empty?
  # s: non-empty-string
  s.split.first    # always returns String, never nil
end
```

## Hash key-presence narrowing

When you guard on `h.key?(:foo)` (or `has_key?`) and `h` is a `HashShape` with `:foo` as an *optional* key, the truthy edge promotes that key to *required* so reading it no longer includes `nil`:

```ruby
def port_of(config)
  # config: HashShape{ host: String, ?port: Integer }  (port optional)
  if config.key?(:port)
    # config[:port]: Integer  — the optional key is now required
    config[:port] + 1
  else
    80
  end
end
```

This narrows only concrete `HashShape` carriers (not `Dynamic[T]` hashes) and only the truthy edge.

## Array non-empty narrowing

A bare `arr.empty?`, `arr.any?`, or `arr.none?` guard (no block, no arguments) refines an `Array[T]` to `non-empty-array[T]` on the edge that proves at least one element exists:

```ruby
def first_or_default(arr)
  # arr: Array[String]
  if arr.any?
    # arr: non-empty-array[String]
    arr.size      # positive-int — proven at least 1
    arr.first     # String — never nil
  else
    "(empty)"
  end
end
```

`empty?` narrows the *false* edge; `any?` and `none?` narrow accordingly. This applies only to concrete `Array` carriers, not `Dynamic[T]` or string/range `empty?`/`any?`.

## Named-capture regex narrowing

When a regex with named captures matches in an `if` / `unless` predicate, the captured locals are bound to `String | nil` after the match and narrowed to `String` in the truthy branch:

```ruby
def parse_date(s)
  if /(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})/ =~ s
    # year, month, day: String  (narrowed from String | nil)
    "#{year}/#{month}/#{day}"
  else
    "no match"
  end
end
```

## Negation and `unless`

Both are mechanical mirrors of their non-negated forms: `unless x` is `if !x`, and `x != y` is `!(x == y)`. Rigor swaps the two edges.

## Local rebinding flips the narrowing

Narrowing facts are **scope-local**. Reassigning a variable resets its narrowed type:

```ruby
def example(s)
  return if s.nil?
  # s: String

  s = some_other_call    # s rebound — narrowing dropped
  s.upcase               # s: String? again, depending on the call's return
end
```

Rebinding is tracked; mutation through method calls is not (Rigor does not chase mutation).

## What's not narrowed (yet)

When narrowing is not recognised, both edges share the entry scope unchanged:

- `respond_to?(:method_name)` removes incompatible union members, but does not expose a structural capability fact you can dispatch against.
- `frozen?` and other mutation guards do not track mutability as a narrowing fact.
- Custom `===` (`case_eq`) — only `Class`, `Module`, `Range`, and `Regexp` are recognised.
- Method-chain receivers in `self`-targeted directives (`get_user.admin?`) — there is no scope binding to narrow against (local, ivar, explicit `self`, and implicit `self` receivers are supported).

## Reading a narrowing trace

To inspect what Rigor narrowed at a program point:

```ruby
def foo(x)
  if x.is_a?(Integer)
    dump_type(x)     # emits an info diagnostic at this line
  end
end
```

`dump_type(...)` is a runtime no-op that emits a `dump.type` info diagnostic naming the inferred type. Its stricter sibling `assert_type("expected-string", value)` emits a diagnostic when the inferred type does not match the string.

## What's next

Chapter 4 covers structural carriers — `Tuple` and `HashShape` — which behave like per-element narrowing of `Array` and `Hash`.
