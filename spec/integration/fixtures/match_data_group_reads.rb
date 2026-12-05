# rubocop:disable Style/SpecialGlobalVars
require "rigor/testing"
include Rigor::Testing

# Issue #3735 — `MatchData#[]` with a constant Integer index or a constant name reads `String` only for a group every
# successful match sets, and `String?` for any other group, where the engine knows the match: the frame's proven `$~`
# (and `Regexp.last_match`), or a local bound to `str.match(re)`. Each answer is CRuby's for the subject in the
# comment beside it.

# The issue's repro: in a block `gsub` yields to after matching, `$~[1]` is the optional group, which is nil.
def repro(text)
  text.gsub(/(x)?(y)/) do
    assert_type("String?", $1)
    assert_type("String?", $~[1]) # "y": nil
    assert_type("String", $~[2])
    assert_type("String", $~[0])
    assert_type("String?", $~[:zz]) # IndexError, not modelled
    "z"
  end
end

def numbered_groups(line)
  return unless line =~ /(x)?(y)/

  assert_type("String?", $~[1])
  assert_type("String", $~[2])
  assert_type("String?", $~[3]) # past the last group: nil
  assert_type("String?", $~[-1]) # negative: counted from the end
  assert_type("String?", Regexp.last_match[1])
  assert_type("String", Regexp.last_match[2])
end

def named_groups(line)
  return unless line =~ /(?<a>x)?(?<b>y)/

  assert_type("String?", $~[:a]) # "y": nil
  assert_type("String", $~[:b])
  assert_type("String", $~["b"])
  assert_type("String?", $~[:zz])
  assert_type("String?", Regexp.last_match(:a))
  assert_type("String", Regexp.last_match("b"))
  assert_type("String", $~[2]) # numbered through the named groups
end

def case_when_names(line)
  case line
  when /(?<a>x)?(?<b>y)/
    assert_type("String?", $~[:a])
    assert_type("String", $~[:b])
  end
end

# A `when` whose pattern the walk does not read, or with two patterns, keeps RBS's String.
def case_when_unread(line)
  case line
  when /(x)?(?x) (y)/ then assert_type("String", $~[1])
  when /(?<a>x)?/, /(?<a>y)/ then assert_type("String", $~[:a])
  end
end

def local_match
  m = "y".match(/(x)?(y)/)
  return unless m

  assert_type("String?", m[1]) # nil
  assert_type("String", m[2])
  assert_type("String", m[0])
end

def local_match_names
  if (m = /(?<a>x)?(?<b>y)/.match("y"))
    assert_type("String?", m[:a]) # nil
    assert_type("String", m["b"])
    assert_type("String?", m[:zz])
  end
end

def nested_optional
  m = "b".match(/((a)?b)/)
  return unless m

  assert_type("String", m[1]) # "b"
  assert_type("String?", m[2]) # nil
end

def alternation
  m = "b".match(/(a)|(b)/)
  return unless m

  assert_type("String?", m[1]) # nil
  assert_type("String?", m[2]) # "b"
end

def quantifiers
  star = "b".match(/(a)*b/)
  plus = "ab".match(/(a)+b/)
  assert_type("String?", star[1]) if star # nil
  assert_type("String", plus[1]) if plus # "a"
end

def lookaround
  ahead = "b".match(/(?!(a))b/)
  behind = "ab".match(/(?<=(a))b/)
  assert_type("String?", ahead[1]) if ahead # nil
  assert_type("String", behind[1]) if behind # "a"
end

def duplicate_names
  m = "x".match(/(?<a>x)(?<a>y)?/)
  assert_type("String", m[:a]) if m # "x": the last group of the name that matched
end

# An extended pattern is read without its whitespace and comments: the `(z)` in the comment is no group.
def extended(line)
  return unless line =~ /(?<a>x)? # (z) is a comment
                         (?<b>y) [ #]/x

  assert_type("String?", $~[:a])
  assert_type("String", $~[:b])
  assert_type("String", $~[2])
  assert_type("String", $2)
  assert_type("String?", $~[3])
  m = "y #".match(/(x)? \ (y) # (z)
                  /x)
  assert_type("String?", m[1]) if m
  assert_type("String", m[2]) if m
end

# A pattern the walk does not read keeps RBS's String: an inline `x` toggle, a `gsub` block over a constant pattern.
LINKS = /(x)?(y)/
def unread(text)
  toggled = "y".match(/(x)?(?x) (y)/)
  assert_type("String", toggled[1]) if toggled
  text.gsub(LINKS) do
    assert_type("String", $~[1])
    assert_type("String", $~[:a])
    "z"
  end
end

# Two writes that reach the read: a group counts only when both patterns set it.
def joined(flag)
  m = "xy".match(/(x)(y)/)
  m = "x".match(/(x)(y)?/) if flag
  return unless m

  assert_type("String", m[1])
  assert_type("String?", m[2])
end

# Where the engine does not know the match, the read keeps RBS's answer.
def declines(text)
  m = "y".match(/#{text}(x)?/)
  assert_type("String", m[1]) if m
  copy = "y".match(/(x)?(y)/)
  other = copy
  assert_type("String", other[1]) if other
end

# A guarded optional group is silent; the unguarded one is reported (the rule reads a local receiver).
def guarded(line)
  return unless line =~ /(?<sign>-)?(?<digits>\d+)/

  sign = $~[:sign]
  digits = $~[:digits]
  [sign ? sign.size : 0, digits.size]
end

def unguarded(line)
  return unless line =~ /(?<sign>-)?(?<digits>\d+)/

  sign = $~[:sign]
  sign.size # GENUINE-NIL
end
