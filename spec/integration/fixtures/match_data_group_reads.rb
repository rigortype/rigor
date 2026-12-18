# rubocop:disable Style/SpecialGlobalVars
require "rigor/testing"
include Rigor::Testing

# Issue #3735 — `MatchData#[]` with a constant Integer index or a constant name reads `String` only for a group every
# successful match sets, and `String?` for a group the pattern proves a match may leave unset, where the engine knows
# the match: the frame's proven `$~` (and `Regexp.last_match`), or a local bound to `str.match(re)`. Anything the walk
# is unsure of keeps RBS's `String`. Each answer is CRuby's for the subject in the comment beside it, or RBS's.

# The issue's repro: in a block `gsub` yields to after matching, `$~[1]` is the optional group, which is nil.
def repro(text)
  text.gsub(/(x)?(y)/) do
    assert_type("String?", $1)
    assert_type("String?", $~[1]) # "y": nil
    assert_type("String", $~[2])
    assert_type("String", $~[0])
    assert_type("String", $~[:zz]) # IndexError, not modelled: RBS
    "z"
  end
end

def numbered_groups(line)
  return unless line =~ /(x)?(y)/

  assert_type("String?", $~[1])
  assert_type("String", $~[2])
  assert_type("String?", $~[3]) # past the last group: nil
  assert_type("String", $~[-1]) # "y": counted from the last group
  assert_type("String?", $~[-2]) # nil
  assert_type("String", $~[-3]) # the whole match
  assert_type("String?", $~[-4]) # past the first: nil
  assert_type("String?", Regexp.last_match[1])
  assert_type("String", Regexp.last_match[2])
end

def named_groups(line)
  return unless line =~ /(?<a>x)?(?<b>y)/

  assert_type("String?", $~[:a]) # "y": nil
  assert_type("String", $~[:b])
  assert_type("String", $~["b"])
  assert_type("String", $~[:zz])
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
    assert_type("String", m[:zz])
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
  assert_type("nil", ahead[1]) if ahead # nil: no match ever sets a group inside a negative lookahead (#1476)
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

# Two writes that reach the read: a status counts only when both patterns give it.
def joined(flag)
  m = "xy".match(/(x)(y)/)
  m = "x".match(/(x)(y)?/) if flag
  return unless m

  assert_type("String", m[1])
  assert_type("String", m[2]) # required on one way in, optional on the other: unsure
end

# Shapes the walk cannot call optional for certain read RBS's String, and the code that calls a method on them is
# silent.
def duplicate_names_across_alternation
  quoted = %q('x').match(/(?:"(?<string>.*?)")|(?:'(?<string>.*?)')/)
  size = "3em".match(/(?<n>\d+)px|(?<n>\d+)em/)
  [quoted[:string].size, size[:n].to_i] if quoted && size # every branch sets the name
end

def nullable_optional_groups
  ident = "x".match(/([_a-z0-9]*)?x/)
  any = "".match(/(.*)?/)
  space = "a".match(/(\s*)?a/)
  star = "b".match(/(a*)*b/)
  [ident[1].size, any[1].size, space[1].size, star[1].size] if ident && any && space && star # "" each
end

def negative_index(line)
  return unless line =~ /(x)?(y)/

  last = $~[-1]
  last.size # "y"
end

def inline_options
  m = "xz".match(/(x)(?i)y|z/) # `(x)(?i:y|z)`: "xz" sets group 1
  m[1].size if m
end

# CRuby-pinned extended and stacked shapes the walk reads, or reads nothing from.
def pinned_shapes
  m = "1".match(/([[:alpha:]#]+)|(\d+)/x)
  assert_type("String?", m[1]) if m # "1": nil
  m = "foo ".match(/(foo)[[:space:]()]+(bar)?/)
  assert_type("String", m[1]) if m # "foo "
  assert_type("String?", m[2]) if m # "foo ": nil
  m = "bc".match(/(?#a\)(b)(c)/x)
  m[1].size if m # "bc": "c", one group
  m = "#".match(/(z)|(?u-x:#)/x)
  assert_type("String", m[1]) if m # "#": nil, but unread: RBS
  m = "b".match(/(a)(?#c)?b/)
  assert_type("String", m[1]) if m # "b": nil, but unread: RBS
  m = "(".match(/(a)|[[b](]/)
  assert_type("String", m[1]) if m # "(": nil, but unread: RBS
end

def stacked_quantifier(line)
  return unless line =~ /(a){2}?b/

  assert_type("String?", $1) # "b": nil
  assert_type("String", $~[1]) # unread: RBS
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

# A back-reference fails the match where its group is unset, so a pattern with one reports no optional group.
def back_references(text)
  m = %("x").match(/\A(["'])?(.*)\1\z/)
  return unless m

  quote = m[1]
  quote.upcase # "\""
  return unless "aba" =~ /(a)?b\1/

  group = $~[1]
  group.size # "a"
  named = "aba".match(/(?<q>a)?b\k<q>/)
  [named[:q].size, text] if named # "a"
  either = "a".match(/(a)|b\1/)
  either[1].size if either # "a"
  yard = ":'x'".match(/^:(['"])?(.+?)\1?$|^(:)(.+)/)
  assert_type("String", yard[1]) if yard # "'"
end

# Issue #1476 — a group inside a negative lookahead never participates, so every read of it is `nil` on the match
# edge (Ruby: `"xb" =~ /(?!(a))(b)/` leaves `$1` nil and sets `$2` to `"b"`). A plain group beside a named one
# carries no number (#1471), so the numbered reads use the unnamed pattern and the named reads their own.
def never_set_groups
  return unless "xb" =~ /(?!(a))(b)/

  assert_type("nil", $1)
  assert_type("String", $2)
  assert_type("nil", $~[1])
  assert_type("String", $~[2])
  assert_type("nil", Regexp.last_match(1))
  assert_type("String", Regexp.last_match(2))
  assert_type("nil", Regexp.last_match[1])
  assert_type("String", Regexp.last_match[2])

  m = "xb".match(/(?!(a))(b)/)
  return unless m

  assert_type("nil", m[1])
  assert_type("String", m[2])
end

def never_set_names
  return unless "xb" =~ /(?!(?<n>a))(b)/

  assert_type("nil", $~[:n])
  assert_type("nil", Regexp.last_match(:n))

  m = "xb".match(/(?!(?<n>a))(b)/)
  return unless m

  assert_type("nil", m[:n])
end
