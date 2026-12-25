# rubocop:disable Style/PerlBackrefs
require "rigor/testing"
include Rigor::Testing

# Issues #4149, #4086 — a value in an `in` / `=>` pattern that may be a Regexp runs `===`, which may rebind `$~`, so
# the match globals bound before it read `Dynamic[top]`. Each method is called with "ab" (or "1x") and `/(\w)/`
# unless its comment says otherwise; "prints" is what Ruby prints.

PRE = /(\w)/
WRE = /(\w+)!/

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

# Prints `pat8`: the globals are untyped past the `case`, not only in its body.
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
  in ^re then puts "pat9" if $1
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
def predicate_pin_guard(s, re)
  s = "#{s}"
  return if s =~ /(\d+)/
  return unless s in ^re

  puts "inpred2" if $1
end

# `n` is 3: prints nothing. Every pin floors, an Integer one too.
def integer_pin(s, n)
  s = "#{s}"
  return if s =~ /(\d+)/

  id = 3
  case n
  in ^id
    assert_type("Dynamic[top]", $1)
    puts "never" if $1
  else nil
  end
end

# `"1x"`, `/(\d)/`: `$2` is nil.
def match_edge(s, re)
  return unless s =~ /(\d+)(x)/

  case s
  in ^re
    assert_type("Dynamic[top]", $2)
  else :no
  end
end

# `"1x"`, `"ab!"`, `/(\w+)!/`: `$2` is nil.
def untyped_pin_after_match(s, t, pat)
  return unless s =~ /(\d+)(x)/

  case t
  in ^pat
    assert_type("Dynamic[top]", $2)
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
      assert_type("Dynamic[top]", $1)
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
      assert_type("Dynamic[top]", $1)
      puts "hit1" if $1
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
