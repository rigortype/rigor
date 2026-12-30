require "rigor/testing"
include Rigor::Testing

# Issue #4373 — every object is an `Object` and a `BasicObject`, so a test against either says nothing about an untyped
# value's methods. The value reads as the class the guard names, and no method is reported missing on it. Each method
# is called with "x" and prints `X` unless its comment says otherwise.

def by_is_a(p) = p.is_a?(Object) ? p.upcase : "a"
def by_kind_of(p) = p.kind_of?(Object) ? p.upcase : "a"

def by_guard(p)
  return "a" unless p.is_a?(BasicObject)

  assert_type("BasicObject", p)
  p.upcase
end

def by_case_equality(p) = Object === p ? p.upcase : "a"

def by_case_when(p)
  case p
  when Object
    assert_type("Object", p)
    p.upcase
  end
end

def by_case_in(p)
  case p
  in Object
    p.upcase
  end
end

def by_rightward_capture(p)
  p => Object => q
  assert_type("Object", q)
  q.upcase
end

def by_case_capture(p)
  case p
  in BasicObject => q
    q.upcase
  end
end

def by_alternation_capture(p)
  case p
  in Object | Integer => q
    q.upcase
  end
end

def by_conjunction(p) = p.is_a?(Object) && !p.nil? ? p.upcase : "a"

# A union with a `Dynamic` member: the arm the guard only calls an object may have the method. Called with an object
# whose `foo` is "x".
def by_union(x)
  s = x ? x.foo : 1
  return unless s.is_a?(Object)

  assert_type("1 | Object", s)
  s.upcase
end

# The value may still be `nil` or `false`, as before the test: `v` stays 2 here, and nothing reports.
def condition_after(p)
  return 0 unless p.is_a?(Object)

  v = nil
  v = 2 if p
  v + 1
end

# Nor is the value rejected as an argument. Called with 0: returns 2.
def index_after(p)
  return 0 unless p.is_a?(Object)

  "ab".slice(p)
  [1, 2][p] + 1
end

# The other two call rules leave `Object`'s methods alone too. `by_select` is called with [3] and returns 4.
def by_select(p) = p.is_a?(Object) ? p.select { |x| x > 1 }.first + 1 : 0
def by_arity(p) = p.is_a?(Object) ? p.display(1, 2) : 0
def by_argument(p) = p.is_a?(Object) ? p.open(3) : 0

def by_when_select(p)
  case p
  when Object then p.select { |x| x > 1 }
  end
end

# A guard that is not exact marks a local again, and the edge an exact test fails on keeps the mark.
def marked_again(p, q)
  return unless p.instance_of?(Object)

  p = q
  return unless p.is_a?(Object)
  return if p.nil?

  p.upcase
end

def not_exact(p)
  return unless p.is_a?(Object)
  return if p.instance_of?(Object)

  p.upcase
end

# An exact test that only one path passed leaves the earlier guard standing past the join. Each prints "A".
def exact_on_the_side(p)
  return unless p.is_a?(Object)

  puts "plain" if p.instance_of?(Object)
  p.upcase
end

def exact_both_arms(p)
  return unless p.is_a?(Object)

  if p.instance_of?(Object)
    puts "x"
  else
    puts "y"
  end
  p.select { |x| x }.size rescue p.upcase
end

# A test against any other class still narrows. The rest raise `NoMethodError`: `instance_of?` is exact, a value that
# was an `Object` before the guard stays one, and a write ends the guard's reading.
def control_integer(p) = p.is_a?(Integer) ? p.upcase : "a" # GENUINE
def control_exact(p) = p.instance_of?(Object) ? p.upcase : "a" # GENUINE

def control_exact_guard(p)
  return unless p.instance_of?(Object)

  p.upcase # GENUINE
end

def control_exact_after(p)
  return unless p.is_a?(Object)
  return unless p.instance_of?(Object) && !p.nil?

  p.upcase # GENUINE
end

def control_declared
  value = Object.new
  value.upcase if value.is_a?(Object) # GENUINE
end

def control_new = Object.new.upcase # GENUINE

def control_rewritten(p)
  return unless p.is_a?(Object)

  p = Object.new
  p.upcase # GENUINE
end
