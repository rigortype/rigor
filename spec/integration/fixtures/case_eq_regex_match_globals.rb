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

class MatchStruct < Struct.new(:a)
end

class MatchData1 < Data.define(:a)
end

def take(*, **) = nil

def fill(list)
  list[0] = /(z)/
end

# Issue #4085 — past an explicit `===` whose receiver cannot be a Regexp, `$1`, bound by the entry match, reads
# `Dynamic[top]`: neither narrowed nor flagged.
def string_local(s, kind)
  if s =~ /(\d+)/
    lit = "abc"
    lit === kind
    assert_type("Dynamic[top]", $1)
  end
end

def symbol_local(s, kind)
  if s =~ /(\d+)/
    sym = :abc
    sym === kind
    assert_type("Dynamic[top]", $1)
  end
end

def integer_local(s, kind)
  if s =~ /(\d+)/
    int = 1
    int === kind
    assert_type("Dynamic[top]", $1)
  end
end

def range_local(s, kind)
  if s =~ /(\d+)/
    range = (1..3)
    range === kind
    assert_type("Dynamic[top]", $1)
  end
end

def endless_range(s, kind)
  if s =~ /(\d+)/
    (1..) === kind
    assert_type("Dynamic[top]", $1)
  end
end

def class_local(s, kind)
  if s =~ /(\d+)/
    klass = String
    klass === kind
    assert_type("Dynamic[top]", $1)
  end
end

def module_local(s, kind)
  if s =~ /(\d+)/
    mod = Comparable
    mod === kind
    assert_type("Dynamic[top]", $1)
  end
end

def string_constant(s, kind)
  if s =~ /(\d+)/
    STR === kind
    assert_type("Dynamic[top]", $1)
  end
end

def symbol_constant(s, kind)
  if s =~ /(\d+)/
    SYM === kind
    assert_type("Dynamic[top]", $1)
  end
end

def integer_constant(s, kind)
  if s =~ /(\d+)/
    INT === kind
    assert_type("Dynamic[top]", $1)
  end
end

def range_constant(s, kind)
  if s =~ /(\d+)/
    RNG === kind
    assert_type("Dynamic[top]", $1)
  end
end

def module_constant(s, kind)
  if s =~ /(\d+)/
    Comparable === kind
    assert_type("Dynamic[top]", $1)
  end
end

def array_local(s, kind)
  if s =~ /(\d+)/
    list = [1]
    list === kind
    assert_type("Dynamic[top]", $1)
  end
end

def union_without_regexp(s, kind)
  if s =~ /(\d+)/
    either = kind ? "a" : :b
    either === kind
    assert_type("Dynamic[top]", $1)
  end
end

def safe_navigation(s, kind)
  if s =~ /(\d+)/
    maybe = kind ? "a" : nil
    maybe&.===(kind)
    assert_type("Dynamic[top]", $1)
  end
end

def assigned(s, kind)
  if s =~ /(\d+)/
    lit = "abc"
    _ = lit === kind
    assert_type("Dynamic[top]", $1)
  end
end

def condition(s, kind)
  if s =~ /(\d+)/
    lit = "abc"
    nil if lit === kind
    assert_type("Dynamic[top]", $1)
  end
end

def own_case_equality(s, kind)
  if s =~ /(\d+)/
    own = OwnEq.new
    own === kind
    assert_type("Dynamic[top]", $1)
  end
end

def inherited_case_equality(s, kind)
  if s =~ /(\d+)/
    own = InheritedEq.new
    own === kind
    assert_type("Dynamic[top]", $1)
  end
end

# Each of these may rebind `$~`, and Ruby leaves `$1` nil past it: none is reported as a String.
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
    assert_type("Dynamic[top]", $1)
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
    assert_type("Dynamic[top]", $1)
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

def struct_instance(s, kind)
  if s =~ /(\d+)/
    MatchStruct.new(1) === kind
    assert_type("Dynamic[top]", $1)
  end
end

def data_instance(s, kind)
  if s =~ /(\d+)/
    MatchData1.new(1) === kind
    assert_type("Dynamic[top]", $1)
  end
end

def loop_that_does_not_write(s, kind)
  if s =~ /(\d+)/
    pat = "a"
    for _ in [1, 2]
      pat === "q"
    end
    assert_type("Dynamic[top] | String", $1)
  end
end

def literal_in_arguments(s, kind)
  if s =~ /(\d+)/
    lit = "abc"
    take(other = /(z)/, lit === kind, other)
    assert_type("Dynamic[top]", $1)
  end
end

# Each of these reads a flow type that need not be the one the `===` runs with: a loop writes the receiver for its next
# pass, or the arguments the call stands in write it. A wrong judgement leaves `Dynamic[top]`, which reports nothing.
def for_loop(s, kind)
  if s =~ /(\d+)/
    pat = "a"
    count = 0
    for _ in [1, 2]
      pat === "q"
      pat = /(z)/
      count += 1
    end
    assert_type("Dynamic[top] | String", $1)
  end
end

# A `while` / `until` leaves through its predicate, which runs from the head every pass returns to, so the narrowing
# from before the loop is not among the scopes that leave it (#1375). A `for` may run no pass, so there it is.
def while_loop(s, kind)
  if s =~ /(\d+)/
    pat = "a"
    count = 0
    while count < 2
      pat === "q"
      pat = /(z)/
      count += 1
    end
    assert_type("Dynamic[top]", $1)
  end
end

def until_loop(s, kind)
  if s =~ /(\d+)/
    pat = "a"
    count = 0
    until count > 1
      pat === "q"
      pat = /(z)/
      count += 1
    end
    assert_type("Dynamic[top]", $1)
  end
end

def loop_condition(s, kind)
  if s =~ /(\d+)/
    pat = "a"
    count = 0
    while pat === "q" || (count += 1) < 3
      pat = /(z)/
    end
    assert_type("Dynamic[top]", $1)
  end
end

def loop_next(s, kind)
  if s =~ /(\d+)/
    pat = "a"
    count = 0
    while count < 3
      count += 1
      pat === "q"
      if count == 1
        pat = /(z)/
        next
      end
    end
    assert_type("Dynamic[top]", $1)
  end
end

def loop_nil_first(s, kind)
  if s =~ /(\d+)/
    pat = nil
    for _ in [1, 2]
      pat === "q"
      pat = /(z)/
    end
    assert_type("Dynamic[top] | String", $1)
  end
end

def loop_modifier(s, kind)
  if s =~ /(\d+)/
    pat = "a"
    count = 0
    begin
      pat === "q"
      pat = /(z)/
      count += 1
    end while count < 2
    assert_type("Dynamic[top]", $1)
  end
end

def loop_block_write(s, kind)
  if s =~ /(\d+)/
    pat = "a"
    for _ in [1, 2]
      pat === "q"
      [1].each { pat = /(z)/ }
    end
    assert_type("Dynamic[top] | String", $1)
  end
end

def loop_instance_variable(s, kind)
  if s =~ /(\d+)/
    @pat = "a"
    count = 0
    for _ in [1, 2]
      @pat === "q"
      @pat = /(z)/
      count += 1
    end
    assert_type("Dynamic[top] | String", $1)
  end
end

def written_in_arguments(s, kind)
  if s =~ /(\d+)/
    lit = "a"
    take(lit = /(z)/, lit === "q")
    assert_type("Dynamic[top]", $1)
  end
end

def written_in_nested_arguments(s, kind)
  if s =~ /(\d+)/
    lit = "a"
    take(lit = /(z)/, [Integer(lit === "q" ? "1" : "2")])
    assert_type("Dynamic[top]", $1)
  end
end

def written_in_keywords(s, kind)
  if s =~ /(\d+)/
    lit = "a"
    take(x: (lit = /(z)/), y: lit === "q")
    assert_type("Dynamic[top]", $1)
  end
end

def written_in_interpolation(s, kind)
  if s =~ /(\d+)/
    lit = "a"
    take(lit = /(z)/, "#{lit === 'q'}")
    assert_type("Dynamic[top]", $1)
  end
end

def element_written_in_arguments(s, kind)
  if s =~ /(\d+)/
    list = ["a"]
    take(list[0] = /(z)/, list[0] === "q")
    assert_type("Dynamic[top]", $1)
  end
end

def element_filled_in_arguments(s, kind)
  if s =~ /(\d+)/
    list = ["a"]
    take(fill(list), list[0] === "q")
    assert_type("Dynamic[top]", $1)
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
