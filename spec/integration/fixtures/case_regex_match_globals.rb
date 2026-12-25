# rubocop:disable Style/PerlBackrefs
require "rigor/testing"
include Rigor::Testing

WRE = /(\w+)!/
NRE = /(n)/
URE = /(u)/

# Issues #1372 and #3147 — a regex `when` condition or `in` pattern runs `Regexp#===`, which rebinds the frame's
# `$~` whether it matches or not. Each method's entry match `s =~ /(\d+)/` binds `$1` to a String first.

# #3147 — the clause after a failed regex clause starts from that clause's no-match edge: with `x = "lit"`, Ruby
# reads `$1` as nil in the second clause.
def after_failed_clause(s, x)
  if s =~ /(\d+)/
    case x
    when /(b)/ then 1
    when "lit", /(a)/ then assert_type("String?", $1)
    end
  end
end

# #3147 — a plain literal clause after a regex clause.
def literal_after_failed_clause(s, x)
  if s =~ /(\d+)/
    case x
    when /(b)/ then 1
    when "lit" then assert_type("String?", $1)
    end
  end
end

# Control: in the first clause, a literal that hits before the regex is tried leaves the entry `$1`.
def literal_first(s, x)
  if s =~ /(\d+)/
    case x
    when "lit", /(a)/ then assert_type("String", $1)
    end
  end
end

# #1372 — past a `case` whose regex arm failed, Ruby reads `$1` as nil.
def after_case(s, t)
  if s =~ /(\d+)/
    case t
    when /(\w+)!/ then 1
    end
    assert_type("String?", $1)
  end
end

# Control: inside the matching arm `$1` reads the arm's own group.
def inside_arm(s, t)
  if s =~ /(\d+)/
    case t
    when /(\w+)!/ then assert_type("String", $1)
    end
  end
end

# #1372 — a one-line `in` with a regex pattern runs the match too.
def one_line_in(s, t)
  if s =~ /(\d+)/
    t in /(\w+)!/
    assert_type("String?", $1)
  end
end

# #1372 — a rightward `=>` with a regex pattern raises unless it matched, so past it `$1` is the pattern's group.
def rightward(s, t)
  if s =~ /(\d+)/
    t => /(\w+)!/
    assert_type("String", $1)
  end
end

# #1372 — a regex nested in a rightward pattern runs too, and past it the group read fails open.
def rightward_nested(s, t)
  if s =~ /(\d+)/
    t => [/(\w+)!/, *]
    assert_type("String?", $1)
  end
end

# A `case` without a regex arm reads the entry `$1` as `Dynamic[top]`: nothing proves what its `===` left (#4085).
def no_regex_arm(s, t)
  if s =~ /(\d+)/
    case t
    when Integer then 1
    end
    assert_type("Dynamic[top]", $1)
  end
end

# #1372 — a Regexp constant arm runs the match: the `else` reads nil in Ruby.
def constant_arm(s, t)
  if s =~ /(\d+)/
    case t
    when WRE then 1
    else assert_type("String?", $1)
    end
  end
end

# A bare class `in` pattern is a `===` too.
def class_pattern(s, t)
  if s =~ /(\d+)/
    case t
    in String then assert_type("Dynamic[top]", $1)
    end
  end
end

# #1372 — an `in` clause after a failed regex `in` clause.
def in_after_failed(s, t)
  if s =~ /(\d+)/
    case t
    in /(\w+)!/ then 1
    in _ then assert_type("String?", $1)
    end
  end
end

# Control: inside a bare regex `in` arm `$1` reads the pattern's group, as a `when` arm does.
def inside_in_arm(s, t)
  if s =~ /(\d+)/
    case t
    in /(\w+)!/ then assert_type("String", $1)
    end
  end
end

# #1372 — an arm whose type is a Regexp (a method returning one) runs `===`, so the read past the `case` fails open.
def typed_call_arm(s, t)
  if s =~ /(\d+)/
    case t
    when word_pattern then 1
    end
    assert_type("String?", $1)
  end
end

def word_pattern = /(\w+)!/

# An arm the analyzer cannot type (an untyped local or call) reads `Dynamic[top]`: under ADR-5 a missed `nil`
# outranks a report on correct code, which most such arms are.
def untyped_local_arm(s, t, pat)
  if s =~ /(\d+)/
    case t
    when pat then 1
    end
    assert_type("Dynamic[top]", $1)
  end
end

# #1372 — a `when` test that rebinds the subject still runs its `===` first, with whatever it evaluated to.
def rebound_subject(s, t)
  if s =~ /(\d+)/
    case t
    when (t = WRE) then 1
    end
    assert_type("String?", $1)
  end
end

# #1372 — the body of an `in` pattern that nests a regex reads the globals forgotten.
def nested_in_body(s, t)
  if s =~ /(\d+)/
    case t
    in [/(q)/, *] then assert_type("String?", $1)
    end
  end
end

# Controls: a condition whose type excludes Regexp runs no match, so the reads past each `case` keep the narrowing
# and report nothing.
def default_key = "name"

class Kind
  def name = "k"
end

def parse(line)
  return unless line =~ /^(\w+):\s*(.*)$/

  case $1
  when default_key then :default
  when "id" then :id
  end
  value = $2
  value.strip # KEEPS-NARROWING
end

def typed_conditions(line, lit, sym, kind)
  return unless line =~ /^(\w+):\s*(.*)$/

  lit = String(lit)
  sym = sym.to_s.to_sym
  case line
  when lit, sym then 1
  when kind.to_s, [1, 2], 1.0, self then 2
  when Kind.new.name then 3
  when (1..) then 4
  when ->(v) { v.size > 1 } then 5
  when 1..line.size then 6
  end
  value = $2
  value.strip # KEEPS-NARROWING
end

# Issue #4149 — every pin reads the globals `Dynamic[top]`, a String one included, so the copy is still not reported.
def pinned_non_regexp(line, pair)
  return unless line =~ /^(\w+):\s*(.*)$/

  s = String(pair)
  case pair
  in [Integer, ^s] then 1
  else 2
  end
  value = $2
  value.strip # KEEPS-NARROWING
end

# Issue #4149 — a one-line pattern with an untyped pin reads the globals untyped: the pin may be a Regexp, whose
# `===` rebinds them.
def untyped_pin(s, kind, obj)
  if s =~ /(\d+)/
    kind in ^obj
    assert_type("Dynamic[top]", $1)
  end
end

# #1372 — a `when` condition that runs a match itself rebinds `$~` before its `===`.
def matching_condition(s, t, u)
  if s =~ /(\d+)/
    case t
    when u =~ /(z)/ then 1
    end
    assert_type("String?", $1)
  end
end

def matching_call_condition(s, t, u)
  if s =~ /(\d+)/
    case t
    when u.match(/(z)/) then 1
    end
    assert_type("String?", $1)
  end
end

# #1372 — a pin typed as a Regexp runs the match.
def typed_local_pin(s, t)
  if s =~ /(\d+)/
    r = /(a)/
    t in ^r
    assert_type("String?", $1)
  end
end

def typed_ivar_pin(s, t)
  if s =~ /(\d+)/
    @re = /(a)/
    t in ^(@re)
    assert_type("String?", $1)
  end
end

# #1372 — and so does a Regexp constant nested in an array or hash pattern.
def constant_in_array_pattern(s, t)
  if s =~ /(\d+)/
    t in [NRE, *]
    assert_type("String?", $1)
  end
end

def constant_in_hash_pattern(s, t)
  if s =~ /(\d+)/
    t in {k: URE}
    assert_type("String?", $1)
  end
end
