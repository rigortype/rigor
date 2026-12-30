# An `else` that only a literal `in` pattern leaves dead is not reported, though `when` reports it

- **PR:** [#4383](https://github.com/rigortype/rigor/pull/4383)
- **Issue:** [#4255](https://github.com/rigortype/rigor/issues/4255)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

A literal value pattern (`in :add`) now narrows a union of literals as `when :add` does, so after `in :add` and `in :sub` on `:add | :sub` the `else` is typed under `bot`. The issue's brief asks for that `else` to be treated as `when` treats it today, and `case … when` reports it with `flow.unreachable-clause`. The fix ships in a patch release, where the batch's rule is that the new engine reports no row the old one did not on a program Ruby runs. An `else puts "other"` that is silent today would start to report. The two instructions cannot both be met.

## Options and trade-offs

- **Report it, as the brief asks.** `in` and `when` answer alike, and a user learns of an `else` that cannot run under the inferred type. A patch release then adds rows to programs that run.
- **Do not report it.** The `case` that narrowed gains no row of this kind, though the rows the Decision lists stay. `in` and `when` differ, and a dead `else` or a repeated literal clause goes unreported.

## Decision

Do not report it, nor a literal clause that the narrowing empties. The rule the release is under is the later and narrower instruction. What class patterns alone leave dead is reported as before, and the type specification states the difference.

The quiet covers only the `case` whose literal patterns did the narrowing. A narrowing made outside it still reaches it, and those rows are kept, since they are true and `==` gives them:

```ruby
o = ARGV.empty? ? :add : :sub
raise "no" if o in :sub
case o
when :add then 1
else puts "other"   # flow.unreachable-clause: unreachable `else'
end
```

One false row is kept too, by the precedent of [#4300](https://github.com/rigortype/rigor/pull/4300): a local copied from an instance variable narrows on both edges, though a subclass may write a value the class never does. `==`, `===` and `when` report it already.

```ruby
class Mode
  def initialize = (@m = ARGV.empty? ? :a : :b)
  def show
    m = @m
    unless m in :a
      puts "is b" if m == :b   # flow.always-truthy-condition
    end
  end
end

class Turbo < Mode
  def initialize = (@m = :turbo)
end
Turbo.new.show   # prints nothing: m is :turbo, so the reported test is false
```

The narrowing is also given up wherever it could outlive the value it speaks of: from the first clause of a `case` that holds a guard, a lambda, an interpolation, a constant that is not a class or module with core's `===`, or a pin of a value not known as a literal on, and in an `&&` / `||` chain that writes the variable. A `case` with a guard early on therefore reads as it did before this change from there on. Looking for the rebinding instead missed stored closures and other objects.

One case is left open as a known limit. An array, hash or find pattern calls `deconstruct` or `deconstruct_keys` on the subject, and no class of a literal has either unless the program adds it. One that does, and that gives the variable another value, leaves a later literal clause reporting a false row:

```ruby
class NilClass
  def deconstruct = ($job.fill; [1])
end

class Job
  def initialize = (@v = nil)
  def fill = (@v = 3)
  def run
    case @v
    in [9] then puts "never"
    in nil then puts @v + 1   # call.undefined-method: `+' for nil
    end
  end
end

$job = Job.new
$job.run   # prints 4
```

## To undo

Delete `lib/rigor/analysis/check_rules/literal_clause_trail.rb` and its two uses in `UnreachableClauseCollector`, the literal-pattern line in `collect_in`, the specification's sentence on `flow.unreachable-clause`, the changelog child item, and the examples under `describe "flow.unreachable-clause"` in `spec/rigor/inference/literal_pattern_narrowing_spec.rb`. That is a minor-release change.
