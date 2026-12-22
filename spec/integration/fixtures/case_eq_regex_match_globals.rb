# rubocop:disable Style/PerlBackrefs
require "rigor/testing"
include Rigor::Testing

WRE = /(z)/
STR = "a"
SYM = :a
INT = 1
RNG = (1..2)

class SubRegexp < Regexp
end

class OwnEq
  def ===(other) = other =~ /(z)/
end

class BaseEq
  def ===(other) = other =~ /(z)/
end

class InheritedEq < BaseEq
end

# Issue #4085 — an explicit `===` whose receiver cannot be a Regexp leaves the caller's `$~` alone, so `$1`, bound by
# the entry match, stays a String.
def string_local(s, kind)
  if s =~ /(\d+)/
    lit = "abc"
    lit === kind
    assert_type("String", $1)
  end
end

def symbol_local(s, kind)
  if s =~ /(\d+)/
    sym = :abc
    sym === kind
    assert_type("String", $1)
  end
end

def integer_local(s, kind)
  if s =~ /(\d+)/
    int = 1
    int === kind
    assert_type("String", $1)
  end
end

def range_local(s, kind)
  if s =~ /(\d+)/
    range = (1..3)
    range === kind
    assert_type("String", $1)
  end
end

def endless_range(s, kind)
  if s =~ /(\d+)/
    (1..) === kind
    assert_type("String", $1)
  end
end

def class_local(s, kind)
  if s =~ /(\d+)/
    klass = String
    klass === kind
    assert_type("String", $1)
  end
end

def module_local(s, kind)
  if s =~ /(\d+)/
    mod = Comparable
    mod === kind
    assert_type("String", $1)
  end
end

def string_constant(s, kind)
  if s =~ /(\d+)/
    STR === kind
    assert_type("String", $1)
  end
end

def symbol_constant(s, kind)
  if s =~ /(\d+)/
    SYM === kind
    assert_type("String", $1)
  end
end

def integer_constant(s, kind)
  if s =~ /(\d+)/
    INT === kind
    assert_type("String", $1)
  end
end

def range_constant(s, kind)
  if s =~ /(\d+)/
    RNG === kind
    assert_type("String", $1)
  end
end

def module_constant(s, kind)
  if s =~ /(\d+)/
    Comparable === kind
    assert_type("String", $1)
  end
end

def array_local(s, kind)
  if s =~ /(\d+)/
    list = [1]
    list === kind
    assert_type("String", $1)
  end
end

def union_without_regexp(s, kind)
  if s =~ /(\d+)/
    either = kind ? "a" : :b
    either === kind
    assert_type("String", $1)
  end
end

def safe_navigation(s, kind)
  if s =~ /(\d+)/
    maybe = kind ? "a" : nil
    maybe&.===(kind)
    assert_type("String", $1)
  end
end

def assigned(s, kind)
  if s =~ /(\d+)/
    lit = "abc"
    _ = lit === kind
    assert_type("String", $1)
  end
end

def condition(s, kind)
  if s =~ /(\d+)/
    lit = "abc"
    nil if lit === kind
    assert_type("String", $1)
  end
end

def own_case_equality(s, kind)
  if s =~ /(\d+)/
    own = OwnEq.new
    own === kind
    assert_type("String", $1)
  end
end

def inherited_case_equality(s, kind)
  if s =~ /(\d+)/
    own = InheritedEq.new
    own === kind
    assert_type("String", $1)
  end
end

# Controls: each of these may rebind `$~`, and Ruby leaves `$1` nil past it.
def regexp_local(s, kind)
  if s =~ /(\d+)/
    re = /(z)/
    re === "q"
    assert_type("String?", $1)
  end
end

def regexp_constant(s, kind)
  if s =~ /(\d+)/
    WRE === "q"
    assert_type("String?", $1)
  end
end

def regexp_subclass(s, kind)
  if s =~ /(\d+)/
    re = SubRegexp.new("(z)")
    re === "q"
    assert_type("String?", $1)
  end
end

def union_with_regexp(s, kind)
  if s =~ /(\d+)/
    either = kind ? /(z)/ : "b"
    either === "q"
    assert_type("String?", $1)
  end
end

def lambda_receiver(s, kind)
  if s =~ /(\d+)/
    matcher = ->(v) { v =~ /(z)/ }
    matcher === "q"
    assert_type("String?", $1)
  end
end

def method_receiver(s, kind)
  if s =~ /(\d+)/
    matcher = /(z)/.method(:===)
    matcher === "q"
    assert_type("String?", $1)
  end
end

def untyped_receiver(s, kind)
  if s =~ /(\d+)/
    kind === "q"
    assert_type("String?", $1)
  end
end

def rebound_by_argument(s, kind)
  if s =~ /(\d+)/
    re = /(z)/
    re === (re = "q")
    assert_type("String?", $1)
  end
end

def copied_after_neutral(s, kind)
  return unless s =~ /(\d+)/

  lit = "abc"
  lit === kind
  n = $1
  n.upcase # KEEPS-NARROWING
end

def copied_after_regexp(s)
  return unless s =~ /(\d+)/

  re = /(z)/
  re === "q"
  n = $1
  n.upcase # FORGETS-NARROWING
end
# rubocop:enable Style/PerlBackrefs
