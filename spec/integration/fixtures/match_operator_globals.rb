# rubocop:disable Style/PerlBackrefs
require "rigor/testing"
include Rigor::Testing

WRE = /(q)/

class OwnMatch
  def =~(other) = other =~ /(z)/
end

class OwnNot
  def !~(other) = other =~ /(z)/
end

class MyStr < String
  def =~(re) = super
end

class PlainStr < String
end

def take(*, **) = nil

def fill(list)
  list[0] = /(q)/
  "zz"
end

# Issue #4130 — a `=~` or `!~` judged to run no match leaves every match global `Dynamic[top]`: `$1`, bound by the
# entry match, is neither narrowed nor flagged.
def own_match(s, kind)
  if s =~ /(\d+)/
    own = OwnMatch.new
    own =~ "q"
    assert_type("Dynamic[top]", $1)
  end
end

def own_match_not(s, kind)
  if s =~ /(\d+)/
    own = OwnMatch.new
    own !~ "q"
    assert_type("Dynamic[top]", $1)
  end
end

def own_not_only(s, kind)
  if s =~ /(\d+)/
    own = OwnNot.new
    own !~ "q"
    assert_type("Dynamic[top]", $1)
  end
end

def own_new_direct(s, kind)
  if s =~ /(\d+)/
    OwnMatch.new =~ "q"
    assert_type("Dynamic[top]", $1)
  end
end

def nil_local(s, kind)
  if s =~ /(\d+)/
    none = nil
    none =~ /z/
    assert_type("Dynamic[top]", $1)
  end
end

def nil_local_not(s, kind)
  if s =~ /(\d+)/
    none = nil
    none !~ /z/
    assert_type("Dynamic[top]", $1)
  end
end

def nil_literal(s, kind)
  if s =~ /(\d+)/
    nil =~ /z/
    assert_type("Dynamic[top]", $1)
  end
end

def nil_literal_not(s, kind)
  if s =~ /(\d+)/
    nil !~ /z/
    assert_type("Dynamic[top]", $1)
  end
end

def string_nil_arg(s, kind)
  if s =~ /(\d+)/
    lit = "abc"
    lit =~ nil
    assert_type("Dynamic[top]", $1)
  end
end

def literal_nil_arg(s, kind)
  if s =~ /(\d+)/
    "abc" =~ nil
    assert_type("Dynamic[top]", $1)
  end
end

def string_subclass_own(s, kind)
  if s =~ /(\d+)/
    str = MyStr.new("abc")
    str =~ /(z)/
    assert_type("Dynamic[top]", $1)
  end
end

def string_subclass_own_not(s, kind)
  if s =~ /(\d+)/
    str = MyStr.new("abc")
    str !~ /(z)/
    assert_type("Dynamic[top]", $1)
  end
end

def nil_or_own(s, kind)
  if s =~ /(\d+)/
    own = kind ? OwnMatch.new : nil
    own =~ "q"
    assert_type("Dynamic[top]", $1)
  end
end

def assigned(s, kind)
  if s =~ /(\d+)/
    own = OwnMatch.new
    _ = own =~ "q"
    assert_type("Dynamic[top]", $1)
  end
end

def condition(s, kind)
  if s =~ /(\d+)/
    own = OwnMatch.new
    nil if own =~ "q"
    assert_type("Dynamic[top]", $1)
  end
end

# Each of these may rebind `$~`: it forgets (`String?`) where the operands show so, and reads `Dynamic[top]` else.
def string_regexp(s, kind)
  if s =~ /(\d+)/
    lit = "zz"
    lit =~ /(q)/
    assert_type("String?", $1)
  end
end

def string_regexp_not(s, kind)
  if s =~ /(\d+)/
    lit = "zz"
    lit !~ /(q)/
    assert_type("String?", $1)
  end
end

def string_literal_regexp(s, kind)
  if s =~ /(\d+)/
    "zz" =~ /(q)/
    assert_type("String?", $1)
  end
end

def string_literal_not(s, kind)
  if s =~ /(\d+)/
    "zz" !~ /(q)/
    assert_type("String?", $1)
  end
end

def symbol_regexp(s, kind)
  if s =~ /(\d+)/
    sym = :zz
    sym =~ /(q)/
    assert_type("String?", $1)
  end
end

def symbol_literal_regexp(s, kind)
  if s =~ /(\d+)/
    :zz =~ /(q)/
    assert_type("String?", $1)
  end
end

def string_untyped_arg(s, kind)
  if s =~ /(\d+)/
    lit = "zz"
    lit =~ kind
    assert_type("String?", $1)
  end
end

def string_literal_untyped_arg(s, kind)
  if s =~ /(\d+)/
    "zz" =~ kind
    assert_type("String?", $1)
  end
end

def string_constant_arg(s, kind)
  if s =~ /(\d+)/
    lit = "zz"
    lit =~ WRE
    assert_type("String?", $1)
  end
end

def string_union_arg(s, kind)
  if s =~ /(\d+)/
    lit = "zz"
    pat = kind ? nil : /(q)/
    lit =~ pat
    assert_type("String?", $1)
  end
end

def union_receiver(s, kind)
  if s =~ /(\d+)/
    lit = kind ? nil : "zz"
    lit =~ /(q)/
    assert_type("String?", $1)
  end
end

def regexp_receiver(s, kind)
  if s =~ /(\d+)/
    re = /(q)/
    re =~ "zz"
    assert_type("String?", $1)
  end
end

def regexp_receiver_not(s, kind)
  if s =~ /(\d+)/
    re = /(q)/
    re !~ "zz"
    assert_type("String?", $1)
  end
end

def untyped_receiver(s, kind)
  if s =~ /(\d+)/
    kind =~ "zz"
    assert_type("String?", $1)
  end
end

def string_subclass_plain(s, kind)
  if s =~ /(\d+)/
    str = PlainStr.new("zz")
    str =~ /(q)/
    assert_type("Dynamic[top]", $1)
  end
end

def string_subclass_plain_not(s, kind)
  if s =~ /(\d+)/
    str = PlainStr.new("zz")
    str !~ /(q)/
    assert_type("Dynamic[top]", $1)
  end
end

def loop_receiver(s, kind)
  if s =~ /(\d+)/
    own = nil
    for _ in [1, 2]
      own =~ "zz"
      own = /(q)/
    end
    nil
    assert_type("Dynamic[top] | String", $1)
  end
end

def loop_argument(s, kind)
  if s =~ /(\d+)/
    lit = "zz"
    pat = nil
    for _ in [1, 2]
      lit =~ pat
      pat = /(q)/
    end
    nil
    assert_type("Dynamic[top] | String", $1)
  end
end

def written_in_arguments(s, kind)
  if s =~ /(\d+)/
    pat = nil
    take(pat = /(q)/, "zz" =~ pat)
    assert_type("Dynamic[top]", $1)
  end
end

def written_by_receiver(s, kind)
  if s =~ /(\d+)/
    pat = nil
    (pat = /(q)/; "zz") =~ pat
    assert_type("Dynamic[top]", $1)
  end
end

def element_in_arguments(s, kind)
  if s =~ /(\d+)/
    list = [nil]
    take(list[0] = /(q)/, "zz" =~ list[0])
    assert_type("Dynamic[top]", $1)
  end
end

def element_after_fill(s, kind)
  if s =~ /(\d+)/
    list = [nil]
    fill(list) =~ list[0]
    assert_type("Dynamic[top]", $1)
  end
end

def copied_after_neutral(s)
  return unless s =~ /(\d+)/

  own = OwnMatch.new
  own =~ "q"
  n = $1
  n.upcase # KEEPS-NARROWING
end

def copied_after_match(s)
  return unless s =~ /(\d+)/

  "zz" =~ /(q)/
  n = $1
  n.upcase # FORGETS-NARROWING
end
# Issue #4130 — the no-match edge. Each `$1` is bound to `nil` by the failed match and then bound again by a match
# Rigor does not see. Ruby prints "reached" from every method, so calling the condition always falsey would accuse
# correct code.

class AliasSub < String
  alias =~ match
end

class AliasNot < String
  def =~(_other) = nil
  alias !~ match
end

def operand_writes_match(s)
  s = "#{s}"
  v = nil
  unless s =~ /(\d+)/
    (v = /(\w)/; v) =~ s
    puts "reached" if $1
  end
end

def operand_writes_case_eq(s)
  s = "#{s}"
  v = nil
  unless s =~ /(\d+)/
    (v = /(\w)/; v) === s
    puts "reached" if $1
  end
end

def operand_writes_when(s)
  s = "#{s}"
  v = nil
  unless s =~ /(\d+)/
    case s
    when (v = /(\w)/; v)
      puts "reached" if $1
    end
  end
end

def operand_writes_in_arguments(s)
  s = "#{s}"
  v = nil
  unless s =~ /(\d+)/
    take((v = /(\w)/; v) === s)
    puts "reached" if $1
  end
end

def aliased_match(s)
  s = "#{s}"
  unless s =~ /(\d+)/
    AliasSub.new(s) =~ '(\w)'
    puts "reached" if $1
  end
end

def aliased_not_match(s)
  s = "#{s}"
  unless s =~ /(\d+)/
    AliasNot.new(s) !~ /(\w)/
    puts "reached" if $1
  end
end

def stale_local(s)
  s = "#{s}"
  pat = nil
  [1, 2].each do
    unless s =~ /(\d+)/
      pat === s
      puts "reached" if $1
    end
    pat = /(\w)/
  end
end

def stale_local_match(s)
  s = "#{s}"
  pat = "q"
  [1, 2].each do
    unless s =~ /(\d+)/
      begin
        s =~ pat
      rescue TypeError
        nil
      end
      puts "reached" if $1
    end
    pat = /(\w)/
  end
end

# `$2` sits in a negative lookahead, so it is nil on the match edge too.
def never_group(s)
  s = "#{s}"
  if s =~ /(\w)(?!(\d))/
    (v = /(a)(b)/; v) =~ s
    puts "reached" if $2
  end
end

# Past a call judged to run no match, a `nil` reads as `Dynamic[top]` too.
def forgotten_nil(s)
  s = "#{s}"
  unless s =~ /(\d+)/
    own = OwnMatch.new
    own =~ "q"
    assert_type("Dynamic[top]", $1)
    puts $~ ? "stale" : "none"
  end
end

# Issue #4130 — shapes on which a wrongly kept binding reported correct code. Ruby runs each without an error, and
# nothing is reported.

class Sometimes
  def ===(other) = other
end

def stale_receiver_global(s)
  s = "#{s}"
  pat = "q"
  [1, 2].each do
    if s =~ /(\d+)/
      pat === s
      marked = $~ ? :m : :none
      puts marked
      case $1
      when String then puts "string"
      end
      puts $~[2].upcase if $~ && $~[2]
    end
    pat = /(\d)(\w)/
  end
end

def installs_case_eq_in_a_defined_method(s)
  return unless s =~ /(\d+)/

  define_singleton_method(:case_eq_in_a_defined_method) do |k|
    String === k
    n = $1
    n.upcase
  end
  case_eq_in_a_defined_method(s)
end

def installs_match_in_a_defined_method(s)
  return unless s =~ /(\d+)/

  define_singleton_method(:match_in_a_defined_method) do |k|
    k =~ "q"
    n = $1
    n.upcase # FORGETS-NARROWING
  end
  match_in_a_defined_method(nil)
end

def array_literal(s)
  s = "#{s}"
  unless s =~ /(\d+)/
    v = /(\w)/
    [v === s]
    puts "reached" if $1
  end
end

def interpolation(s)
  s = "#{s}"
  unless s =~ /(\d+)/
    v = /(\w)/
    "#{v === s}"
    puts "reached" if $1
  end
end

def multiple_assignment(s)
  s = "#{s}"
  unless s =~ /(\d+)/
    v = /(\w)/
    _a, _b = v === s, 1
    puts "reached" if $1
  end
end

def rescue_modifier(s)
  s = "#{s}"
  unless s =~ /(\d+)/
    v = /(\w)/
    (v === s) rescue nil
    puts "reached" if $1
  end
end

def hash_and_range(s)
  s = "#{s}"
  unless s =~ /(\d+)/
    v = /(\w)/
    { a: (v === s) }
    ((v === s)..nil)
    puts "reached" if $1
  end
end

def negated(s)
  s = "#{s}"
  unless s =~ /(\d+)/
    v = /(\w)/
    !(v === s)
    puts "reached" if $1
  end
end

# A match that certainly runs forgets, and one judged to run none leaves `Dynamic[top]`, whichever runs last.
def both_in_one_statement(s)
  s = "#{s}"
  return unless s =~ /(\d+)/

  [s =~ /(q)/, Sometimes.new === s]
  n = $1
  n.upcase
end

# Control: an ordinary match still leaves `$1` possibly nil.
def still_reported(s)
  s = "#{s}"
  return unless s =~ /(\d+)/

  [s =~ /(q)/]
  n = $1
  n.upcase # FORGETS-NARROWING
end
# A later match that may run forgets a `Dynamic[top]` binding too.
def match_after_neutral(line, opt)
  return unless line =~ /^(\w+)/

  name = $1
  case opt
  when Integer then puts name
  end
  line =~ /(:\d+)?$/
  v = $1
  v.length # FORGETS-NARROWING
end

# `yield` is typed, not evaluated as a statement of its own.
def operator_under_yield(s)
  return unless s =~ /(\d+)/

  yield(1 === s)
  assert_type("Dynamic[top]", $1)
end
# rubocop:enable Style/PerlBackrefs
