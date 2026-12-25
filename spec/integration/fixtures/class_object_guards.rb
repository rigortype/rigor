require "rigor/testing"
include Rigor::Testing

# #4239 — a local that holds class objects, compared with a class constant, narrows on both edges.
# `singleton(C)` is an upper bound (`C` or a class below it), so the falsey edge of `==` keeps the
# member that is the constant: a value typed `singleton(Integer)` that is not `Integer` is a subclass.

c = ARGV.empty? ? Integer : String

if c == Integer
  assert_type("singleton(Integer)", c)
else
  assert_type("singleton(Integer) | singleton(String)", c)
end

if Integer == c
  assert_type("singleton(Integer)", c)
end

unless c != String
  assert_type("singleton(String)", c)
end

if c.equal?(Integer) || c.eql?(String)
  assert_type("singleton(Integer) | singleton(String)", c)
end

# `Module#<=`: at or below the constant passes; a class proven apart from it does not.
if c <= Numeric
  assert_type("singleton(Integer)", c)
else
  assert_type("singleton(String)", c)
end

if Numeric > c
  assert_type("singleton(Integer)", c)
end

# `Integer < Integer` is false, and the type cannot say whether a subclass of Integer is here.
if c < Integer
  assert_type("singleton(Integer)", c)
else
  assert_type("singleton(Integer) | singleton(String)", c)
end

# A module reads only "is it" and "below it": both classes include Comparable.
if c <= Comparable
  assert_type("singleton(Integer) | singleton(String)", c)
end

# An upper bound above the constant is lowered to it; on the falsey edge it stays.
n = ARGV.empty? ? Numeric : String
if n <= Integer
  assert_type("singleton(Integer)", n)
else
  assert_type("singleton(Numeric) | singleton(String)", n)
end

# `nil` beside a class object leaves on the truthy edge of the equality family only.
k = ARGV.empty? ? nil : Symbol
if k == Symbol
  assert_type("singleton(Symbol)", k)
else
  assert_type("singleton(Symbol)?", k)
end

# Two names Ruby may bind to one class are not proven apart.
e = ARGV.empty? ? Errno::EAGAIN : Errno::ENOENT
if e == Errno::EWOULDBLOCK
  assert_type("singleton(Errno::EWOULDBLOCK)", e)
end
