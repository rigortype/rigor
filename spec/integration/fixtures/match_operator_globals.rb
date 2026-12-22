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

# Issue #4130 — `=~` and `!~` leave the caller's `$~` alone where the receiver, and for a String or Symbol the argument,
# cannot rebind it, so `$1`, bound by the entry match, stays a String.
def own_match(s, kind)
  if s =~ /(\d+)/
    own = OwnMatch.new
    own =~ "q"
    assert_type("String", $1)
  end
end

def own_match_not(s, kind)
  if s =~ /(\d+)/
    own = OwnMatch.new
    own !~ "q"
    assert_type("String", $1)
  end
end

def own_not_only(s, kind)
  if s =~ /(\d+)/
    own = OwnNot.new
    own !~ "q"
    assert_type("String", $1)
  end
end

def own_new_direct(s, kind)
  if s =~ /(\d+)/
    OwnMatch.new =~ "q"
    assert_type("String", $1)
  end
end

def nil_local(s, kind)
  if s =~ /(\d+)/
    none = nil
    none =~ /z/
    assert_type("String", $1)
  end
end

def nil_local_not(s, kind)
  if s =~ /(\d+)/
    none = nil
    none !~ /z/
    assert_type("String", $1)
  end
end

def nil_literal(s, kind)
  if s =~ /(\d+)/
    nil =~ /z/
    assert_type("String", $1)
  end
end

def nil_literal_not(s, kind)
  if s =~ /(\d+)/
    nil !~ /z/
    assert_type("String", $1)
  end
end

def string_nil_arg(s, kind)
  if s =~ /(\d+)/
    lit = "abc"
    lit =~ nil
    assert_type("String", $1)
  end
end

def literal_nil_arg(s, kind)
  if s =~ /(\d+)/
    "abc" =~ nil
    assert_type("String", $1)
  end
end

def string_subclass_own(s, kind)
  if s =~ /(\d+)/
    str = MyStr.new("abc")
    str =~ /(z)/
    assert_type("String", $1)
  end
end

def string_subclass_own_not(s, kind)
  if s =~ /(\d+)/
    str = MyStr.new("abc")
    str !~ /(z)/
    assert_type("String", $1)
  end
end

def nil_or_own(s, kind)
  if s =~ /(\d+)/
    own = kind ? OwnMatch.new : nil
    own =~ "q"
    assert_type("String", $1)
  end
end

def assigned(s, kind)
  if s =~ /(\d+)/
    own = OwnMatch.new
    _ = own =~ "q"
    assert_type("String", $1)
  end
end

def condition(s, kind)
  if s =~ /(\d+)/
    own = OwnMatch.new
    nil if own =~ "q"
    assert_type("String", $1)
  end
end

# Controls: each of these may rebind `$~`.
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
    assert_type("String?", $1)
  end
end

def string_subclass_plain_not(s, kind)
  if s =~ /(\d+)/
    str = PlainStr.new("zz")
    str !~ /(q)/
    assert_type("String?", $1)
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
    assert_type("String?", $1)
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
    assert_type("String?", $1)
  end
end

def written_in_arguments(s, kind)
  if s =~ /(\d+)/
    pat = nil
    take(pat = /(q)/, "zz" =~ pat)
    assert_type("String?", $1)
  end
end

def written_by_receiver(s, kind)
  if s =~ /(\d+)/
    pat = nil
    (pat = /(q)/; "zz") =~ pat
    assert_type("String?", $1)
  end
end

def element_in_arguments(s, kind)
  if s =~ /(\d+)/
    list = [nil]
    take(list[0] = /(q)/, "zz" =~ list[0])
    assert_type("String?", $1)
  end
end

def element_after_fill(s, kind)
  if s =~ /(\d+)/
    list = [nil]
    fill(list) =~ list[0]
    assert_type("String?", $1)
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

# Past a call that does keep, a `nil` is forgotten and reads as `String?`; a String stays one.
def forgotten_nil(s)
  s = "#{s}"
  unless s =~ /(\d+)/
    own = OwnMatch.new
    own =~ "q"
    assert_type("String?", $1)
    puts $~ ? "stale" : "none"
  end
end
# rubocop:enable Style/PerlBackrefs
