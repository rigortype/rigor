# frozen_string_literal: true

# Issue #4131 — a `$1` returned after a block judged to run no match is `String?` and marked, so a declared `String`
# return is not reported. Each method returns "1" for the argument "a1" unless noted; REPORTED marks a method whose
# return type is still reported.

class BlockMatchGlobalsReturn
  def direct(s)
    return "" unless s =~ /(\d+)/

    lit = "abc"
    [1].each { |v| lit === v }
    $1
  end

  def copy(s)
    return "" unless s =~ /(\d+)/

    lit = "abc"
    [1].each { |v| lit === v }
    n = $1
    n
  end

  def whole_match(s)
    return "" unless s =~ /(\d+)/

    lit = "abc"
    [1].each { |v| lit === v }
    $&
  end

  def rescued(s)
    return "" unless s =~ /(\d+)/

    lit = "abc"
    [1].each { |v| lit === v }
    $1
  rescue ArgumentError
    ""
  end

  # Not a plain read.
  def branch(s, flag) # REPORTED
    return "" unless s =~ /(\d+)/

    lit = "abc"
    [1].each { |v| lit === v }
    flag ? $1 : ""
  end

  # Ruby: nil. No block: the second match forgets nothing here, and its group may not have matched.
  def later_match(s) # REPORTED
    return "" unless s =~ /(\d+)/

    "x" =~ /(y)/
    $1
  end
end

r = BlockMatchGlobalsReturn.new
p r.direct("a1"), r.copy("a1"), r.whole_match("a1"), r.rescued("a1"), r.branch("a1", true), r.later_match("a1")
