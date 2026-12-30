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

The narrowing is also given up wherever it could outlive the value it speaks of: from the first clause of a `case` that holds a guard, a lambda, an interpolation, a `^name`, a `^(…)` around anything but a literal or an untrusted constant on, and in an `&&` / `||` chain or a conditional condition that writes the variable. A trusted constant is a class or module of core, stdlib or gem RBS that the project neither declares, reopens nor assigns, so a `case` that tests the project's own classes before its literals reads as it did before this change. Looking for the ways a project's class gets a `===` of its own missed some at every round, as looking for the rebinding did.

Three cases are left open as known limits. The maintainer accepted them on 2026-12-31.

**A hidden `===`.** It is a `===` put on a library class where the engine cannot see it: through another name, a loop, a helper method, `send`, a refinement, a string, or `const_set` putting another object under its name.

```ruby
module Fill
  def ===(_) = ($job.fill; false)
end
Float.send(:extend, Fill)

class Job
  def initialize = (@v = nil)
  def fill = (@v = 3)
  def run
    case @v
    in Float then puts "never"
    in nil then puts @v + 1   # call.undefined-method; Ruby prints 4
    end
  end
end
$job = Job.new
$job.run
```

All known programs for this redefine a core protocol, and a wrong report needs the redefinition to change the variable too.

**A redefined conversion.** It is a conversion or test a pattern calls on the value or the literal, redefined on a core class: `deconstruct`, `deconstruct_keys`, `coerce`, `to_str`, `respond_to?`, `==`.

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
    in nil then puts @v + 1   # call.undefined-method; Ruby prints 4
    end
  end
end
$job = Job.new
$job.run
```

All known programs for this redefine a core protocol, and a wrong report needs the redefinition to change the variable too.

**A parenthesised write in an earlier condition.** It needs several conditions in one `when` (or an `elsif` chain) where an earlier one writes the variable inside parentheses, as in `when (v.nil? && (v = :add)), (v in :sub)`. The engine already types `v` as `bot` in `if (v.nil? && (v = :add))` without this change ([#4445](https://github.com/rigortype/rigor/issues/4445)); the narrowing only uncovers it.

```ruby
def c(k)
  v = k == 0 ? nil : (k == 1 ? :sub : "s")
  case
  when (v.nil? && (v = :add)), (v in :sub)
    puts "add" if v == :add   # reported always falsey; Ruby prints add
  end
end
c(0)
```

All known programs for this need such a write.

## To undo

Delete `lib/rigor/analysis/check_rules/literal_clause_trail.rb` with its `require_relative`, the `trail` local, argument and `silences_else?` in `UnreachableClauseCollector`, the two literal-pattern lines of `collect_in` (`trail.step` and the `:disjoint` one), `InPatterns.literal_removes?`, the specification's sentences on `flow.unreachable-clause` and the changelog child item about it. In `spec/rigor/inference/literal_pattern_narrowing_spec.rb` delete the examples under `describe "flow.unreachable-clause"` and the one named "does not report a class pattern that only a literal's narrowing leaves dead"; in `spec/rigor/analysis/runner_check_rules_spec.rb` take the `in 0` clause out of "WD3a: does NOT fire on non-class patterns". That is a minor-release change.
