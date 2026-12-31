# rubocop:disable Style/PerlBackrefs
require "rigor/testing"
include Rigor::Testing

# Issue #4149 — a value in an `in` / `=>` pattern that may be a Regexp runs `===`, which may rebind `$~`. The match
# globals bound before it keep their types and take a mark, so no report rests on them. Each method is called with
# "ab" (or "1x") and `/(\w)/` unless its comment says otherwise; "prints" is what Ruby prints. A mark changes no
# type, so only a report shows it: a row tagged STILL-DECIDED is reported because no mark reaches it, and a test of `$1`
# without that tag is not reported because one does.

PRE = /(\w)/
WRE = /(\w+)!/
WIDE = Object.new

# Prints `pat2`.
def pinned_variable(s, re)
  s = "#{s}"
  return if s =~ /(\d+)/

  case s
  in ^re then puts "pat2" if $1
  end
end

# Prints `pat4`.
def pinned_in_array(s, re)
  s = "#{s}"
  return if s =~ /(\d+)/

  case [s]
  in [^re] then puts "pat4" if $1
  end
end

# Prints `pat5`.
def rightward_pin(s, re)
  s = "#{s}"
  return if s =~ /(\d+)/

  s => ^re
  puts "pat5" if $1
end

# Prints `pat8`: the mark holds past the `case`, not only in its body.
def past_the_case(s, re)
  s = "#{s}"
  return if s =~ /(\d+)/

  case s
  in ^re then 1
  else 2
  end
  puts "pat8" if $1
end

# Prints `pat8-else`: the pin matched and the pattern failed after it, so the `else` reads what it bound.
def failed_pattern(s, re)
  s = "#{s}"
  unless s =~ /(\d+)/
    case [s, 3]
    in [^re, 2] then 1
    else
      puts "pat8-else" if $1
    end
  end
end

# `Elsewhere::DIGIT` is `/(\w)/` in a file this one does not see: prints `rightward-elsewhere`.
def rightward_unresolved_constant(s)
  s = "#{s}"
  unless s =~ /(\d+)/
    [s] => [Elsewhere::DIGIT]
    puts "rightward-elsewhere" if $1
  end
end

# Prints `pat9`.
def pinned_expression(s, re)
  s = "#{s}"
  return if s =~ /(\d+)/

  case s
  in ^(re) then puts "pat9" if $1
  end
end

# Prints `pat10` and `pat10b`.
def pinned_in_hash_and_alternative(s, re)
  s = "#{s}"
  return if s =~ /(\d+)/

  case { k: s }
  in { k: ^re } then puts "pat10" if $1
  end
  case s
  in Integer | ^re then puts "pat10b" if $1
  end
end

# Prints `inpred`.
def predicate_pin(s, re)
  s = "#{s}"
  return if s =~ /(\d+)/
  return unless s in ^re

  puts "inpred" if $1
end

# Prints `inpred2`.
def predicate_pin_if(s, re)
  s = "#{s}"
  return if s =~ /(\d+)/

  if s in ^re
    puts "inpred2" if $1
  end
end

# A pin whose type is proven not to be a Regexp runs no match, so `$1` stays `nil`. `n` is 3: prints nothing.
def integer_pin(s, n)
  s = "#{s}"
  return if s =~ /(\d+)/

  id = 3
  case n
  in ^id
    assert_type("nil", $1)
    puts "never" if $1 # STILL-DECIDED
  else nil
  end
end

# Every kind such a pin may hold, value-pinned or nominal, and a union of them. Called with ("ab", 0, "1").
def kept_pins(s, n, t)
  s = "#{s}"
  return if s =~ /(\d+)/

  null = nil
  yes = true
  no = false
  int = 3
  float = 1.5
  sym = :a
  str = "a"
  n in ^null
  n in ^yes
  n in ^no
  n in ^int
  n in ^float
  n in ^sym
  n in ^str
  assert_type("nil", $1)
  puts "never" if $1 # STILL-DECIDED
  integer = "#{t}".to_i
  number = "#{t}".to_f
  name = "#{t}".to_sym
  word = String(t)
  n in ^integer
  n in ^number
  n in ^name
  n in ^word
  assert_type("nil", $1)
  puts "never" if $1 # STILL-DECIDED
  either = t ? 1 : "a"
  n in ^either
  assert_type("nil", $1)
  puts "never" if $1 # STILL-DECIDED
end

# A container, a class object or a refinement runs no match in this frame either. Called with ("ab", "1,2"): prints
# nothing.
def kept_containers(s, t)
  s = "#{s}"
  return if s =~ /(\d+)/

  size = "#{t}".length
  digits = "#{t}".to_i.to_s
  parts = "#{t}".split(",")
  return if parts.empty?

  tuple = [1]
  shape = { a: 1 }
  tally = "#{t}".chars.tally
  literal_range = (1..2)
  built_range = (1.."#{t}".length)
  klass = String
  assert_type("non-negative-int", size)
  assert_type("decimal-int-string", digits)
  assert_type("non-empty-array[String]", parts)
  s in ^size
  s in ^digits
  s in ^parts
  s in ^tuple
  s in ^shape
  s in ^tally
  s in ^literal_range
  s in ^built_range
  s in ^klass
  assert_type("nil", $1)
  puts "never" if $1 # STILL-DECIDED
end

# A union with any other member proves nothing. Called with ("ab", 0, true): prints nothing.
def mixed_pin(s, n, t)
  s = "#{s}"
  return if s =~ /(\d+)/

  either = t ? 1 : Object.new
  n in ^either
  assert_type("nil", $1)
  puts "never" if $1
end

# `Object`, `Proc` and `Method` prove nothing: a lambda or a bound method can match in this frame. Each prints nothing.
def object_pin(s)
  s = "#{s}"
  return if s =~ /(\d+)/

  any = Object.new
  s in ^any
  assert_type("nil", $1)
  puts "never" if $1
end

def proc_pin(s)
  s = "#{s}"
  return if s =~ /(\d+)/

  test = ->(value) { value.empty? }
  s in ^test
  assert_type("nil", $1)
  puts "never" if $1
end

def method_pin(s)
  s = "#{s}"
  return if s =~ /(\d+)/

  test = s.method(:==)
  s in ^test
  assert_type("nil", $1)
  puts "never" if $1
end

# A union with a Regexp member is a value known to be one, so it forgets as a Regexp does. Called with ("ab", false):
# prints nothing.
def array_or_regexp_pin(s, t)
  s = "#{s}"
  return if s =~ /(\d+)/

  either = t ? [1] : /x/
  s in ^either
  assert_type("String?", $1)
end

# A constant that is no String, Array or class may still be a Regexp. Called with "ab": prints nothing.
def wide_constant(s)
  s = "#{s}"
  return if s =~ /(\d+)/

  s in [WIDE]
  assert_type("nil", $1)
  puts "never" if $1
end

# A guard is not a pattern value. `Elsewhere::MAX` is 3: prints nothing.
def guard_constant(s, n)
  s = "#{s}"
  return if s =~ /(\d+)/

  case n
  in Integer if Elsewhere::MAX
    assert_type("nil", $1)
    puts "never" if $1 # STILL-DECIDED
  else nil
  end

  case n
  in Integer unless Elsewhere::MAX
    1
  else
    assert_type("nil", $1)
    puts "never" if $1 # STILL-DECIDED
  end
end

# A pin expression that runs a match rebinds `$~` whatever its value's type. Called with ("ab", "a.rb") and ("zz", "ab"):
# prints `pe-lookup` and `pe-sub`.
def matching_pin_expression(s, path)
  s = "#{s}"
  path = "#{path}"
  return if s =~ /(\d+)/

  case "rb"
  in ^(path[/\.(\w+)\z/, 1]) then puts "pe-lookup" if $1
  end
end

def substituting_pin_expression(s, path)
  s = "#{s}"
  path = "#{path}"
  return if s =~ /(\d+)/

  case "xb"
  in ^(path.sub(/(a)/, "x")) then puts "pe-sub" if $1
  end
end

# Called with ("width=80", 3): prints 3.
def assigned_under_integer_pin(line, n)
  id = 3
  return unless line =~ /^(\w+)=(\d+)$/

  pad = nil
  case n
  in ^id
    pad = 2 if $1
    puts pad + 1
  else nil
  end
end

# Called with ("width=80", 3): prints 2.
def ternary_under_integer_pin(line, n)
  id = 3
  return unless line =~ /^(\w+)=(\d+)$/

  case n
  in ^id
    x = $1 ? 1 : nil
    puts x + 1
  else nil
  end
end

# `Foreign::Body` is a class of another file, called with ("width=80", { body: Foreign::Body.new }): prints `WIDTHS`.
def foreign_class_in_structure(line, msg)
  return unless line =~ /^(\w+)=(\d+)$/

  unit = nil
  case msg
  in { body: Foreign::Body }
    assert_type("String", $1)
    unit = "#{$1}s" if $1
    puts unit.upcase
  else nil
  end
end

# An interpolated String or Symbol is not a Regexp, whatever it embeds. `Elsewhere::MAX` is 3, called with
# ("1", ["3"], [:"3"]): `$1` is "1".
def interpolated_values(s, v, w)
  return unless s =~ /(\d+)/

  v => ["#{Elsewhere::MAX}"]
  w => [:"#{Elsewhere::MAX}"]
  assert_type("String", $1)
end

# A foreign class and an interpolated value run no match, so `$1` stays nil. `Elsewhere::MAX` is 3: both print nothing.
def foreign_class_unmarked(s, msg)
  s = "#{s}"
  return if s =~ /(\d+)/

  case msg
  in { body: Foreign::Body }
    puts "never" if $1 # STILL-DECIDED
  else nil
  end
end

def interpolated_unmarked(s, v, w)
  s = "#{s}"
  return if s =~ /(\d+)/

  v in ["#{Elsewhere::MAX}"]
  w in [:"#{Elsewhere::MAX}"]
  puts "never" if $1 # STILL-DECIDED
end

# `"1x"`, `/(\d)/`: `$2` is nil.
def match_edge(s, re)
  return unless s =~ /(\d+)(x)/

  case s
  in ^re
    assert_type("String", $2)
  else :no
  end
end

# `"1x"`, `"ab!"`, `/(\w+)!/`: `$2` is nil.
def untyped_pin_after_match(s, t, pat)
  return unless s =~ /(\d+)(x)/

  case t
  in ^pat
    assert_type("String", $2)
  else :no
  end
end

# `"1x"`, `"ab!"`: `$2` is nil. A pin known to be a Regexp forgets, as before.
def known_pin(s, t)
  pat = Regexp.new("(\\w+)!")
  return unless s =~ /(\d+)(x)/

  case t
  in ^pat
    assert_type("String?", $2)
  else :no
  end
end

# `"1x"`, `"ab!"`: `$1` is "ab". A bare constant is read as `when PRE` is, as before.
def bare_constant(s, t)
  return unless s =~ /(\d+)/

  case t
  in PRE
    assert_type("Dynamic[top]", $1)
  else :no
  end
end

# `"1x"`, `["ab!"]`: `$1` is "a". A constant known to be a Regexp inside a structure forgets, as before.
def known_constant(s, t)
  return unless s =~ /(\d+)/

  case t
  in [PRE]
    assert_type("String?", $1)
  else :no
  end
end

def literal(s, t)
  return unless s =~ /(\d+)/

  case t
  in /(\w)/
    assert_type("String", $1)
  else :no
  end
end

# `"1"`, `[1, 2]`: `$1` is "1". A pattern that holds no value keeps the narrowing.
def array_pattern(s, v)
  return unless s =~ /(\d+)/

  case v
  in [a, b]
    assert_type("String", $1)
  else
    assert_type("String", $1)
  end
  assert_type("String", $1)
end

# `"1"`, `{k: "a"}`: `$1` is "1".
def hash_pattern(s, v)
  return unless s =~ /(\d+)/

  case v
  in { k: String }
    assert_type("String", $1)
  else
    assert_type("String", $1)
  end
  assert_type("String", $1)
end

# `Elsewhere::DIGIT` is `/(\w)/` in a file this one does not see, called with "ab": prints `elsewhere`.
def unresolved_constant(s, v)
  s = "#{s}"
  unless s =~ /(\d+)/
    case [v]
    in [Elsewhere::DIGIT]
      assert_type("nil", $1)
      puts "elsewhere" if $1
    end
  end
end

# `"1"`, `[1, nil]`: `$1` is "1". A class, a range and a non-Regexp literal run no match.
def class_and_literal_values(s, v)
  return unless s =~ /(\d+)/

  case v
  in [Integer | 1..9 | "a" | :b, nil]
    assert_type("String", $1)
  else :no
  end
  assert_type("String", $1)
end

# Issue #4149 — a `when` whose test rebinds the subject. Called with "zz" and `/(a)/`: prints `hit1`.
class Resetting
  def reset!
    (@x = "ab"
     nil)
  end

  def read(s, re)
    @x = "ab"
    s = "#{s}"
    return if s =~ /(\d+)/

    case @x
    when reset!, re
      assert_type("nil", $1)
      puts "hit1" if $1
    end
  end
end

# `Regexp.last_match` and `$~[n]` read the match globals, so they take the same mark. Each is called with ("port=80", "x"), and with
# `"x"` for the pinned `wanted`; `Regexp.last_match(1)` is "port".
def last_match_past_pin(line, n, wanted)
  return unless line =~ /^(\w+)=(\d+)$/
  return unless n in ^wanted

  assert_type("String", Regexp.last_match(1))
  name = Regexp.last_match(1)
  puts name.upcase
end

def last_match_past_case(line, kind, wanted)
  return unless line =~ /^(?<key>\w+)=(\d+)$/

  case kind
  in ^wanted
    assert_type("String", Regexp.last_match(:key))
    name = Regexp.last_match(:key)
    puts name.upcase
  else nil
  end
end

def last_match_past_rightward(line, kind, wanted)
  return unless line =~ /^(\w+)=(\d+)$/

  kind => ^wanted
  assert_type("MatchData", Regexp.last_match)
  m = Regexp.last_match
  puts m.pre_match
end

# Called with ("port=80", /x/, "x", false): `$~` may or may not have been rebound.
def last_match_past_maybe(line, re, t, flag)
  return unless line =~ /^(\w+)=(\d+)$/

  t => ^re if flag
  assert_type("String", Regexp.last_match(1))
  name = Regexp.last_match(1)
  puts name.upcase
end

# A test of `$~` itself narrows it back to `MatchData`, and the mark stays.
# Each is called with ("port=80", "x", "x") and prints `PORT`, `PORT=80` for index 0.
def last_match_past_is_a(line, kind, wanted)
  return unless line =~ /^(\w+)=(\d+)$/
  return unless kind in ^wanted

  if $~.is_a?(MatchData)
    assert_type("String", Regexp.last_match(1))
    puts Regexp.last_match(1).upcase
  end
end

def last_match_name_past_is_a(line, kind, wanted)
  return unless line =~ /^(?<key>\w+)=(\d+)$/
  return unless kind in ^wanted

  if $~.is_a?(MatchData)
    assert_type("String", Regexp.last_match(:key))
    puts Regexp.last_match(:key).upcase
  end
end

def last_match_zero_past_is_a(line, kind, wanted)
  return unless line =~ /^(\w+)=(\d+)$/
  return unless kind in ^wanted

  if $~.is_a?(MatchData)
    assert_type("String?", Regexp.last_match(0))
    puts Regexp.last_match(0).upcase
  end
end

def last_match_past_case_when(line, kind, wanted)
  return unless line =~ /^(\w+)=(\d+)$/
  return unless kind in ^wanted

  case $~
  when MatchData then puts Regexp.last_match(1).upcase
  end
end

def last_match_past_case_in(line, kind, wanted)
  return unless line =~ /^(\w+)=(\d+)$/
  return unless kind in ^wanted

  case $~
  in MatchData then puts Regexp.last_match(1).upcase
  end
end

def last_match_past_case_equality(line, kind, wanted)
  return unless line =~ /^(\w+)=(\d+)$/
  return unless kind in ^wanted
  return unless MatchData === $~

  puts Regexp.last_match(1).upcase
end

class LastMatchResetting
  def reset! = (@x = "ab"; nil)

  # Called with ("port=80"): prints `PORT`.
  def read(line)
    @x = "ab"
    return unless line =~ /^(\w+)=(\d+)$/

    case @x
    when nil, reset!, String
      name = Regexp.last_match(1)
      puts name.upcase
    end
  end
end

# Past every clause of a rebound `when` too. Called with ("zz", "a", /(a)/): prints `x`.
class Rebinding
  def reset = (@x = "ab"; nil)

  def past(s, t, re)
    s = "#{s}"
    return if s =~ /(\d+)/

    @x = t
    case @x when reset, re, 5 then 1 end
    assert_type("nil", $1)
    puts "x" if $1
  end
end

# Every clause of a rebound `when` marks its `else` too, and a regex literal's clause takes no mark. `ElseRebinding`
# is called as `Rebinding`, and prints nothing; `LiteralRebinding` with ("q", "x"), and raises NoMethodError.
class ElseRebinding
  def reset = (@x = "ab"; nil)

  def past(s, t, re)
    s = "#{s}"
    return if s =~ /(\d+)/

    @x = t
    case @x
    when reset, re, 5 then 1
    else puts "x" if $1
    end
  end
end

class LiteralRebinding
  def reset = (@x = "x"; nil)

  def read(s, t)
    s = "#{s}"
    return unless s =~ /(q)/

    @x = t
    case @x
    when reset, /(x)?/
      $~.nope # GENUINE-UNDEFINED
    end
  end
end

# Positive control: no pattern runs, so `$1` stays nil. Prints nothing.
def control(s)
  s = "#{s}"
  return if s =~ /(\d+)/

  puts "never" if $1 # STILL-DECIDED
end

# Positive control: a regex literal's clause binds its groups, and it has no second one. Raises NoMethodError.
def control_literal_groups(s, t)
  return unless s =~ /(\d+)(x)/

  case t
  when /(\w+)!/ then w = $2
                     w.upcase # GENUINE-NIL
  end
end
# rubocop:enable Style/PerlBackrefs

# The mark travels with a value copied out, and `$~[n]` and `Regexp.last_match` read it. Each is called with
# ("1x", /(\w)/) and runs.
def copied_group(s, re)
  return unless s =~ /(\d+)/

  case s
  in ^re
    pad = $1
    puts "copy" if pad.nil?
  else :no
  end
end

def match_data_index(s, re)
  s = "#{s}"
  return if s =~ /(q)/

  case s
  in ^re
    puts $~[1].upcase
  else :no
  end
end

def last_match_receiver(s, re)
  s = "#{s}"
  return if s =~ /(q)/

  case s
  in ^re
    puts Regexp.last_match(1).upcase
  else :no
  end
end

def last_match_copy(s, re)
  s = "#{s}"
  return if s =~ /(q)/

  case s
  in ^re
    w = Regexp.last_match(1)
    w.upcase
  else :no
  end
end

# A later match binds the globals afresh, so the mark is gone and the report returns. Ruby raises on "ab".
def matched_again(s, re)
  return if s =~ /(q)/

  case s
  in ^re then 1
  else 2
  end
  return if s =~ /(\d)/

  w = Regexp.last_match(1)
  w.upcase # GENUINE-NIL
end

# `$~[n]` and `::Regexp.last_match` take the mark too. Called with ("q", /(\w)/), the first raises NoMethodError and is
# not reported; the second, called with "ab", runs.
def match_data_index_after_match(s, re)
  s = "#{s}"
  return unless s =~ /(q)/

  s => ^re
  $~[1].nope
end

def rooted_last_match_copy(s, re)
  s = "#{s}"
  return if s =~ /(q)/

  s => ^re
  w = ::Regexp.last_match(1)
  w.upcase
end

# Past a join with an arm that forgot the match globals, no mark is read. Called with ("ab", /(\w)/, true), raises
# NoMethodError.
def forgotten_in_one_arm(s, re, flag)
  s = "#{s}"
  return if s =~ /(q)/

  s => ^re
  if flag
    case s
    when /x/ then 1
    end
  end
  w = Regexp.last_match(1)
  w.upcase # GENUINE-NIL
end

# `last_match` of another receiver reads no match global. Called with ("q", /(\w)/), raises NoMethodError.
class LastMatchLog
  def self.last_match = nil
end

def other_last_match(s, re)
  s = "#{s}"
  return unless s =~ /(q)/

  s => ^re
  LastMatchLog.last_match.upcase # GENUINE-UNDEFINED
end
