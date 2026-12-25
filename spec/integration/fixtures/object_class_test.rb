require "rigor/testing"
include Rigor::Testing

# Issue #4373 — every object is an `Object` and a `BasicObject`, so a test against either leaves an untyped value
# untyped. Each method is called with "x" and prints `X` unless its comment says otherwise.

def by_is_a(p) = p.is_a?(Object) ? p.upcase : "a"
def by_kind_of(p) = p.kind_of?(Object) ? p.upcase : "a"

def by_guard(p)
  return "a" unless p.is_a?(BasicObject)

  assert_type("Dynamic[top]", p)
  p.upcase
end

def by_case_equality(p) = Object === p ? p.upcase : "a"

def by_case_when(p)
  case p
  when Object
    assert_type("Dynamic[top]", p)
    p.upcase
  end
end

def by_case_in(p)
  case p
  in Object
    assert_type("Dynamic[top]", p)
    p.upcase
  end
end

def by_rightward_capture(p)
  p => Object => q
  assert_type("Dynamic[top]", q)
  q.upcase
end

def by_case_capture(p)
  case p
  in BasicObject => q
    assert_type("Dynamic[top]", q)
    assert_type("Dynamic[top]", p)
    q.upcase
  end
end

# Called with ["x"]: prints `X`.
def by_nested_capture(p)
  case p
  in [Object => q]
    assert_type("Dynamic[top]", q)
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

def by_rooted(p) = p.is_a?(::Object) ? p.upcase : "a"

# A method chain keeps its untyped value too. Called with an object whose `name` is "x".
def by_chain(p)
  return unless p.name.is_a?(Object)

  assert_type("Dynamic[top]", p.name)
  p.name.upcase
end

# A union with a `Dynamic` member keeps that member. Called with nil and prints `STR`.
def by_union(x)
  s = x ? x.foo : "str"
  return unless s.is_a?(Object)

  assert_type("\"str\" | Dynamic[top]", s)
  s.upcase
end

# Concrete types read as before: `nil` is an `Object` too.
def concrete(x)
  t = x ? "a" : nil
  if t.is_a?(Object)
    assert_type("\"a\"?", t)
  end
end

# A name a class captures from a concrete subject binds the class, as before.
def concrete_capture
  s = "x"
  s => Object => q
  assert_type("Object", q)
end

# A test against any other class still narrows, and `instance_of?` is exact. Both raise `NoMethodError` when the value
# passes them and has no `upcase`.
def control_integer(p) = p.is_a?(Integer) ? p.upcase : "a" # GENUINE
def control_exact(p) = p.instance_of?(Object) ? p.upcase : "a" # GENUINE

def control_capture(p)
  p => Integer => q
  q.upcase # GENUINE
end
