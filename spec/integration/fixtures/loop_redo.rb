# rubocop:disable Style/WhileUntilModifier, Lint/Loop, Lint/LiteralAsCondition, Lint/UselessAssignment, Style/For
require "rigor/testing"

# Issue #4089 — `redo` runs the body again without testing the condition, so it is a back edge: the body is entered
# with what each `redo` carries. Each comment gives what Ruby 4.0 answers; FIRES-<rule> marks the one report a line
# earns, and every other line is quiet.

def redo_in_while # Ruby: 5
  x = 0
  done = false
  while x < 1
    if !done
      done = true
      x = 5
      redo
    end
    break
  end
  Rigor::Testing.assert_type("0 | 5", x)
  puts "five" if x == 5
end

def redo_in_endless(c) # Ruby reaches 5 when c is true
  x = 0
  while true
    if c.call
      x = 5
      redo
    end
    break if c.call
    x = 1
  end
  Rigor::Testing.assert_type("0 | 1 | 5", x)
  puts "five" if x == 5
end

def redo_in_until # Ruby: 5
  x = 0
  n = 0
  until n > 0
    if x == 0
      x = 5
      redo
    end
    n += 1
  end
  Rigor::Testing.assert_type("0 | 5", x)
  puts "five" if x == 5
end

def redo_in_post_condition # Ruby: 5
  x = 0
  begin
    if x == 0
      x = 5
      redo
    end
  end while x < 1
  Rigor::Testing.assert_type("5", x)
end

def redo_in_for # Ruby: 5
  x = 0
  for _i in [1]
    if x == 0
      x = 5
      redo
    end
  end
  Rigor::Testing.assert_type("0 | 5", x)
  puts "five" if x == 5
end

def redo_in_case # Ruby: 5
  x = 0
  i = 0
  while i < 1
    case x
    when 0
      x = 5
      redo
    end
    i += 1
  end
  Rigor::Testing.assert_type("0 | 5", x)
  puts "five" if x == 5
end

# The `ensure` runs before the `redo` re-enters, so the body sees what it stored. Ruby: 5.
def redo_through_ensure
  x = 0
  i = 0
  while i < 1
    begin
      if x == 0
        x = 3
        redo
      end
    ensure
      x = 5 if x == 3
    end
    i += 1
  end
  Rigor::Testing.assert_type("0 | 5", x)
  puts "five" if x == 5
end

# A `redo` in the `ensure` clause itself leaves a body that raised part way through. Ruby: puts "five" once.
def redo_in_ensure
  x = 0
  n = 0
  i = 0
  while i < 1
    puts "five" if x == 5
    begin
      x = 5
      raise "a" if n == 0

      x = 0
    rescue RuntimeError
      n += 0
    ensure
      n += 1
      redo if n == 1
    end
    i += 1
  end
end

def redo_from_rescue # Ruby: 5
  x = 0
  i = 0
  while i < 1
    begin
      raise "boom" if x == 0
    rescue RuntimeError
      x = 5
      redo
    end
    i += 1
  end
  puts "five" if x == 5
end

# The inner loop takes the `redo`, and its entry holds what the `redo` carried. Ruby: 5.
def redo_in_nested_loop
  x = 0
  i = 0
  while i < 1
    j = 0
    while j < 1
      if x == 0
        x = 5
        redo
      end
      j += 1
    end
    Rigor::Testing.assert_type("0 | 5", x)
    i += 1
  end
  puts "five" if x == 5
end

def redo_counter # Ruby: 3
  tries = 0
  i = 0
  while i < 1
    tries += 1
    redo if tries < 3
    i += 1
  end
  Rigor::Testing.assert_type("Integer", tries)
  puts "three" if tries == 3
end

# A local the body binds first is nil on the first pass and set on the repeated ones, so it reads untyped. Ruby: 3.
def redo_body_first_counter
  i = 0
  while i < 1
    attempts ||= 0
    attempts += 1
    redo if attempts < 3
    i += 1
  end
  puts "three" if attempts == 3
end

def redo_instance_variable # Ruby: 5
  @n = 0
  i = 0
  while i < 1
    if @n == 0
      @n = 5
      redo
    end
    i += 1
  end
  Rigor::Testing.assert_type("0 | 5", @n)
  puts "five" if @n == 5
end

# The condition is dead on the first pass's values and live once the `redo` has carried 1. Ruby: 1.
def redo_opens_the_exit
  x = 0
  while true
    if x == 0
      x = 1
      redo
    end
    break
  end
  Rigor::Testing.assert_type("1", x)
end

# A `redo` leaves no exit edge: the `nil` it carries never reaches the scope after the loop. Ruby: 3.
def redo_value_stays_inside
  x = 1
  i = 0
  while i < 1
    if x == 1
      x = nil
      redo
    end
    x = 2
    i += 1
  end
  Rigor::Testing.assert_type("1 | 2", x)
  x + 1
end

# The `redo` re-enters with `s` as the condition left it, in a body that rebinds nothing. Ruby: s is "a".
def redo_keeps_narrowing(c)
  s = c.call ? "a" : nil
  while s
    s.upcase
    redo if c.call
  end
end

# The body rebinds no local: the `redo` still carries what it wrote to a global. Ruby: 5.
def redo_global
  $redo_seen = 0
  while true
    if $redo_seen == 0
      $redo_seen = 5
      redo
    end
    Rigor::Testing.assert_type("0 | 5", $redo_seen)
    break
  end
end

# A `for` body has no rebind fixpoint of its own, so the `redo` edge alone must cover a counter it repeats. Ruby
# counts as far as `c` asks.
def redo_counts_in_for(c)
  x = 0
  for _i in [1]
    x += 1
    redo if c.call
  end
  Rigor::Testing.assert_type("0 | Integer", x)
  puts "nine" if x == 9
end

# The `redo` in the `ensure` swallows the exception and repeats a body that stopped before `x = 0`. Ruby: puts
# "five" on the repeated pass when the first `c.call` raises.
def redo_after_a_partial_body(c)
  x = 0
  i = 0
  while i < 1
    puts "five" if x == 5
    Rigor::Testing.assert_type("0 | Dynamic[top]", x)
    begin
      x = 5
      c.call
      x = 0
    ensure
      redo if c.call
    end
    i += 1
  end
end

# A `redo` scope drops the guard records it carries, so the later `set!` still ends the global's binding. A record
# kept on the entry would leave `$redo_st` non-`Dynamic` past the call and report the test below. Ruby: puts "five".
def redo_set! = $redo_st = 5
def redo_bump! = $redo_g = 5

def redo_guard_then_call(c)
  $redo_st = c ? 1 : nil
  i = 0
  while i < 3
    i += 1
    if i == 2
      redo_set!
      next
    end
    redo unless $redo_st || i > 2
  end
  Rigor::Testing.assert_type("1 | Dynamic[top] | nil", $redo_st)
  puts "five" if $redo_st == 5
end

def redo_negated_guard_then_call(c)
  $redo_g = c ? 1 : nil
  i = 0
  while i < 3
    i += 1
    if i == 2
      redo_bump!
      next
    end
    redo if !$redo_g && i < 2
  end
  Rigor::Testing.assert_type("1 | Dynamic[top] | nil", $redo_g)
  puts "five" if $redo_g == 5
end

# A `redo` scope is no `break` arm: the `nil` it carries stays in the body. Ruby: 3.
def redo_is_no_break_arm
  x = 1
  for i in [1]
    if x == 1
      x = nil
      redo
    end
    x = 2
    break if i == 7
  end
  Rigor::Testing.assert_type("1 | 2", x)
  x + 1
end

# The `redo` here is dead on the first pass, where `n` is 1; the `for` loop's later pass, which collects what a
# `break` carries from the widened counter, takes the edge. Ruby: "b".
def redo_reached_by_a_later_for_pass(xs)
  n = 0
  s = nil
  value = for _x in xs
            break s if s == "b"

            n += 1
            if n > 1
              s = "b"
              redo
            end
            s = nil
          end
  Rigor::Testing.assert_type("\"b\" | Dynamic[top]", value)
end

# A `redo` loop inside another iterates once over `Dynamic[top]` rather than multiplying passes. Ruby: 2, then 2.
def redo_nested_in_redo
  a = 0
  i = 0
  while i < 1
    j = 0
    b = 0
    while j < 1
      b += 1
      redo if b < 2
      j += 1
    end
    Rigor::Testing.assert_type("0 | Dynamic[top]", b)
    a += 1
    redo if a < 2
    i += 1
  end
  puts "two" if a == 2 && b == 2
end

# The bounded edge of a nested `redo` loop widens every bound global. Ruby: puts "two".
def redo_nested_global
  $redo_n = 0
  i = 0
  while i < 1
    j = 0
    while j < 1
      $redo_n += 1
      redo if $redo_n < 2
      j += 1
    end
    Rigor::Testing.assert_type("0 | Dynamic[top]", $redo_n)
    i += 1
    redo if i < 0
  end
  puts "two" if $redo_n == 2
end

# Nor does the bounded edge leave a global a called method writes at its entry value. Ruby: puts "five".
def redo_nested_write! = $redo_w = 5

def redo_nested_call
  $redo_w = 0
  i = 0
  while i < 1
    j = 0
    while j < 1
      Rigor::Testing.assert_type("Dynamic[top]", $redo_w)
      puts "five" if $redo_w == 5
      if $redo_w == 0
        redo_nested_write!
        redo
      end
      j += 1
    end
    i += 1
    redo if i < 0
  end
end

# The bounded edge asks nothing about what the body calls: an instance variable a self-call, a block or another object
# writes reads `Dynamic[top]`, and a match global the body may replace is forgotten. Each prints [:set, :nil].
class RedoNestedCalls
  def clear
    @x = nil
  end

  def run
    yield self
  end

  def self_call
    @x = 1
    seen = []
    k = 0
    while k < 1
      k += 1
      while seen.size < 2
        Rigor::Testing.assert_type("Dynamic[top]", @x)
        seen << (@x ? :set : :nil)
        clear
        redo if seen.size < 2
      end
      redo if k > 5
    end
    seen
  end

  def yielded
    @x = 1
    seen = []
    k = 0
    while k < 1
      k += 1
      while seen.size < 2
        Rigor::Testing.assert_type("Dynamic[top]", @x)
        seen << (@x ? :set : :nil)
        run { |o| o.clear }
        redo if seen.size < 2
      end
      redo if k > 5
    end
    seen
  end

  def handed(o)
    @x = 1
    seen = []
    k = 0
    while k < 1
      k += 1
      while seen.size < 2
        Rigor::Testing.assert_type("Dynamic[top]", @x)
        seen << (@x ? :set : :nil)
        o.call(self)
        redo if seen.size < 2
      end
      redo if k > 5
    end
    seen
  end

  def match
    return unless "1" =~ /(1)/

    seen = []
    k = 0
    while k < 1
      k += 1
      while seen.size < 2
        Rigor::Testing.assert_type("String?", $1)
        seen << ($1 ? :set : :nil)
        "a" =~ /a/
        redo if seen.size < 2
      end
      redo if k > 5
    end
    seen
  end
end

# A method's own `redo` loop is bounded only by the loops of its own body, not by a caller's: called from inside a
# `redo` loop and from outside one, it answers the same. Ruby: 5 both times.
def redo_callee
  x = 0
  done = false
  while !done
    if x == 0
      x = 5
      redo
    end
    done = true
  end
  x
end

def redo_callee_inside
  i = 0
  while i < 1
    Rigor::Testing.assert_type("0 | 5", redo_callee)
    i += 1
    redo if i < 0
  end
end

def redo_callee_outside
  Rigor::Testing.assert_type("0 | 5", redo_callee)
end

# Nor a class variable or a local mutated in place. Ruby: puts "all".
class RedoNestedSlots
  def self.slots
    @@n = 1
    list = []
    k = 0
    while k < 1
      while list.size < 2
        Rigor::Testing.assert_type("Dynamic[top]", @@n)
        Rigor::Testing.assert_type("Dynamic[top]", list)
        list << @@n
        redo if list.size < 2
      end
      k += 1
      redo if k < 0
    end
    puts "all" if list.size == 2
  end
end

# A positive control: nothing the `redo` carries makes `x` 5.
def redo_control
  x = 0
  i = 0
  while i < 1
    i += 1
    redo if i < 0
  end
  puts "never" if x == 5 # FIRES-flow.always-truthy-condition
end
