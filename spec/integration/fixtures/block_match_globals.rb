# frozen_string_literal: true

require "rigor/testing"
include Rigor::Testing

# Issue #4131 — a `===`, `when` or pin inside a block that reads a local or instance variable which cannot hold a
# Regexp runs no match: the match globals read `String?` inside the block and past the call, as any forgotten one
# does, but carry a mark, so a copy of `$1` is not reported. Each comment gives what Ruby prints for `$1` with the
# argument "a1"; FORGETS marks a use of a copy that is still reported.

# Ruby: "1"
def case_eq_local(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { |v| lit === v }
  n = $1
  n.upcase
  assert_type("String?", n)
end

# Ruby: "1"
def when_local(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { |v| case v when lit then 1 end }
  n = $1
  n.upcase
  assert_type("String?", n)
end

# Ruby: "1"
def when_integer(s)
  return unless s =~ /(\d+)/
  i = 3
  [1].each { |v| case v when i then 1 end }
  n = $1
  n.upcase
  assert_type("String?", n)
end

# Ruby: "1"
def pinned_local(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { |v| case v; in ^lit then 1; else 2; end }
  n = $1
  n.upcase
  assert_type("String?", n)
end

# Ruby: "1"
def ivar_receiver(s)
  return unless s =~ /(\d+)/
  @lit = "abc"
  [1].each { |v| @lit === v }
  n = $1
  n.upcase
  assert_type("String?", n)
end

# Ruby: "1"
def pinned_ivar(s)
  return unless s =~ /(\d+)/
  @lit = "abc"
  [1].each { |v| case v; in [^@lit] then 1; else 2; end }
  n = $1
  n.upcase
  assert_type("String?", n)
end

# Ruby: "1"
def nested_block(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [[1]].each { |xs| xs.each { |v| lit === v } }
  n = $1
  n.upcase
  assert_type("String?", n)
end

# Ruby: "1"
def numbered_parameter(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { lit === _1 }
  n = $1
  n.upcase
  assert_type("String?", n)
end

# Ruby: "1"
def it_parameter(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { lit === it }
  n = $1
  n.upcase
  assert_type("String?", n)
end

# Ruby: "1"
def next_in_block(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1, 2].each { |v| next if lit === v; v }
  n = $1
  n.upcase
  assert_type("String?", n)
end

# Ruby: "1"
def each_with_object(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each_with_object([]) { |v, acc| acc << (lit === v) }
  n = $1
  n.upcase
  assert_type("String?", n)
end

# Ruby: "1"
def call_in_an_array(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  x = [[1].map { |v| lit === v }]
  n = $1
  n.upcase
  assert_type("String?", n)
end

# Ruby: "1"
def then_block(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].then { |v| lit === v }
  n = $1
  n.upcase
  assert_type("String?", n)
end

# Ruby: "1"
def inside_the_block(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].map do |v|
    lit === v
    n = $1
    n.upcase
    assert_type("String?", n)
  end
end

# Ruby: "1"
def when_then_copy_inside_the_block(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].map do |v|
    case v
    when lit then 0
    end
    n = $1
    n.upcase
  end
end

# Ruby: "1"
def copy_of_a_copy(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { |v| lit === v }
  n = $1
  m = n
  m.upcase
end

# Ruby: "1"
def or_written_copy(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { |v| lit === v }
  n = nil
  n ||= $1
  n.upcase
end

# Ruby: "1"
def multiple_assignment_copy(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { |v| lit === v }
  a, b = $1, $&
  a.upcase + b.upcase
end

# Ruby: "1"
def back_references(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { |v| lit === v }
  whole = $&
  pre = $`
  post = $'
  last = $+
  data = $~
  whole.upcase + pre.upcase + post.upcase + last.upcase + data[0]
end

# Ruby: "1"
def value_computed_from_a_copy(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { |v| lit === v }
  n = $1&.strip
  n.upcase
end

# Ruby: "1". The guarded branches cannot run.
def guard_that_cannot_hold(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { |v| lit === v }
  case $1
  when Integer then $1.upcase
  else :no
  end
end

# Ruby: "ITEM 1"
def value_as_a_condition(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { |v| lit === v }
  id = $1.to_s
  label = nil
  label = "item #{id}" if id
  label.upcase
end

# A match or a forget after the block drops the mark.

# Ruby: nil
def match_after_the_block(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { |v| lit === v }
  "x" =~ /(y)/
  n = $1
  n.upcase rescue :raised # FORGETS
  assert_type("String?", n)
end

# What is not judged forgets as before.

# Ruby: "1"
def call_receiver(s)
  return unless s =~ /(\d+)/
  [1].each { |v| s.to_s === v }
  n = $1
  n.upcase # FORGETS
  assert_type("String?", n)
end

# Ruby: "1"
def block_parameter_receiver(s)
  return unless s =~ /(\d+)/
  [1].each { |v| v === 1 }
  n = $1
  n.upcase # FORGETS
  assert_type("String?", n)
end

# Ruby: nil, given /(z)/ for `lit`
def untyped_parameter(s, lit = "x")
  return unless s =~ /(\d+)/
  [1].each { |v| lit === v.to_s }
  n = $1
  n.upcase rescue :raised # FORGETS
  assert_type("String?", n)
end

# Ruby: nil
def regexp_local(s)
  return unless s =~ /(\d+)/
  lit = /(z)/
  ["q"].each { |v| lit === v }
  n = $1
  n.upcase rescue :raised # FORGETS
  assert_type("String?", n)
end

# Ruby: nil
def written_in_the_block(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  ["q", "q"].each { |v| lit === v; lit = /(z)/ }
  n = $1
  n.upcase rescue :raised # FORGETS
  assert_type("String?", n)
end

# Ruby: nil
def ivar_written_in_the_block(s)
  return unless s =~ /(\d+)/
  @lit = "abc"
  ["q", "q"].each { |v| @lit === v; @lit = /(z)/ }
  n = $1
  n.upcase rescue :raised # FORGETS
  assert_type("String?", n)
end

# Ruby: nil
def multiple_assignment_in_the_block(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { |v| lit, _w = /(z)/, v; lit === "q" }
  n = $1
  n.upcase rescue :raised # FORGETS
  assert_type("String?", n)
end

# Ruby: nil
def shadowing_block_parameter(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [/(z)/].each { |lit| lit === "q" }
  n = $1
  n.upcase rescue :raised # FORGETS
  assert_type("String?", n)
end

# Ruby: nil
def mixed_body(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { |v| lit === v; v.to_s =~ /(z)/ }
  n = $1
  n.upcase rescue :raised # FORGETS
  assert_type("String?", n)
end

# Ruby: nil
def matching_closure(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  f = -> { s =~ /(z)/ }
  [1].each { |v| lit === v; f.call }
  n = $1
  n.upcase rescue :raised # FORGETS
  assert_type("String?", n)
end

# Ruby: nil
def matching_closure_inside(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  f = -> { s =~ /(z)/ }
  f.call
  [1].each do |v|
    lit === v
    n = $1
    n.upcase rescue :raised # FORGETS
    assert_type("String?", n)
  end
end

# Ruby: nil
def matching_operand(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [s.index(/(z)/)].each { |v| lit === v }
  n = $1
  n.upcase rescue :raised # FORGETS
  assert_type("String?", n)
end

# Ruby: nil
def matching_operand_inside(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [s.index(/(z)/)].each do |v|
    lit === v
    n = $1
    n.upcase rescue :raised # FORGETS
    assert_type("String?", n)
  end
end

# Ruby: nil
def matching_call_name(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  s.gsub(/(z)/) { lit === 1 }
  n = $1
  n.upcase rescue :raised # FORGETS
  assert_type("String?", n)
end

# Ruby: "1"
def lambda_block(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  f = lambda { lit === 1 }
  n = $1
  n.upcase # FORGETS
  assert_type("String?", n)
end

# A thread's matches are its own, so the call changes nothing.

# Ruby: "1"
def root_block(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  Thread.new { lit === 1 }.join
  n = $1
  n.upcase
  assert_type("String", n)
end

# A block with no such construct changes nothing either.

# Ruby: "1"
def plain_block(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { |v| lit == v }
  n = $1
  n.upcase
  assert_type("String", n)
end

# The implicit-self call still forgets (the frame hands its slot to the block).

# Ruby: "1"
def implicit_self_call_after(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { |v| lit === v }
  puts "between"
  n = $1
  n.upcase # FORGETS
end

# Positive control: a match the block runs.

# Ruby: nil
def match_in_the_block(s)
  return unless s =~ /(\d+)/
  ["q"].each { |v| v =~ /(z)/ }
  n = $1
  n.upcase rescue :raised # FORGETS
  assert_type("String?", n)
end

# A `retry` leaves its own mark on `$~` and `$1`. The judged block unbinds them, and the match that follows forgets
# nothing they were bound to, so that mark stands over the new binding.

# Ruby: 6
def retry_then_a_condition(s)
  return 1 unless s =~ /(\d+)/
  lit = "abc"
  tries = 0
  begin
    tries += 1
    [1].each { |v| lit === v }
    Integer("q") if tries < 2
  rescue ArgumentError
    retry if tries < 3
  end
  return 1 unless s =~ /(a)/
  if $~ == nil then 5 else 6 end
end

# Ruby: 1
def retry_then_a_call(s)
  return 1 unless s =~ /(\d+)/
  lit = "abc"
  tries = 0
  begin
    tries += 1
    [1].each { |v| lit === v }
    Integer("q") if tries < 2
  rescue ArgumentError
    retry if tries < 3
  end
  return 1 unless s =~ /(a)/
  $1.foo rescue 1
end

# Ruby: "1"
def guarded_pin(s)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { |v| case v; in ^lit if true then 1; else 2; end }
  n = $1
  n.upcase
end

# A statement that forgets by name drops the mark.

# Ruby: "1"
def unjudged_operator_after(s, other)
  return unless s =~ /(\d+)/
  lit = "abc"
  [1].each { |v| lit === v }
  other === 1
  n = $1
  n.upcase # FORGETS
end

# A forgotten global's mark moves no other. Ruby raises on the last line; past the loop, the mark its head put stays
# over the later statement match (#4474), and no block makes that match drop it.

def loop_mark_beside_a_forgotten_one(s, items, flag)
  return unless s =~ /(\d+)/
  lit = "abc"
  if flag
    [1].each { |v| lit === v }
  else
    i = 0
    while i < items.size
      items[i] =~ /(z)/
      i += 1
    end
  end
  s =~ /(\d+)/
  $1.no_such_method if $1
end

p((loop_mark_beside_a_forgotten_one("a1", ["z"], true) rescue :raised))
# The same join, with each other way a caller asks before it forgets. Ruby raises in none.

def a_match_in_an_argument_past_the_join(s, flag)
  return unless s =~ /(\d+)/
  lit = "abc"
  if flag
    [1].each { |v| lit === v }
  else
    i = 0
    while i < 1
      s =~ /(z)/
      i += 1
    end
  end
  [s[/(\d+)/]].first
  return 1 unless $1
  $1.foo rescue 1
end

def a_match_in_a_value_past_the_join(s, flag)
  return unless s =~ /(\d+)/
  lit = "abc"
  if flag
    [1].each { |v| lit === v }
  else
    i = 0
    while i < 1
      s =~ /(z)/
      i += 1
    end
  end
  arr = [s[/(\d+)/]]
  return 1 unless $1
  $1.foo rescue 1
end

def a_match_in_a_when_clause_past_the_join(s, flag)
  return unless s =~ /(\d+)/
  lit = "abc"
  if flag
    [1].each { |v| lit === v }
  else
    i = 0
    while i < 1
      s =~ /(z)/
      i += 1
    end
  end
  re = /(\d+)/
  case s
  when re then 1
  when Integer then 2
  else ($1.foo rescue 1) if $1
  end
end

def a_match_in_a_later_block_past_the_join(s, flag)
  return unless s =~ /(\d+)/
  lit = "abc"
  if flag
    [1].each { |v| lit === v }
  else
    i = 0
    while i < 1
      s =~ /(z)/
      i += 1
    end
  end
  [1].each { |e| ($1.foo rescue 1) if $1; s =~ /(\d+)/ }
end

p a_match_in_an_argument_past_the_join("a1", true), a_match_in_an_argument_past_the_join("a1", false)
p a_match_in_a_value_past_the_join("a1", true), a_match_in_a_value_past_the_join("a1", false)
p a_match_in_a_when_clause_past_the_join("a1", true), a_match_in_a_when_clause_past_the_join("a1", false)
p a_match_in_a_later_block_past_the_join("a1", true), a_match_in_a_later_block_past_the_join("a1", false)
p retry_then_a_condition("a1"), retry_then_a_call("a1"), guarded_pin("a1"), unjudged_operator_after("a1", "b")
p case_eq_local("a1"), when_local("a1"), when_integer("a1")
p pinned_local("a1"), ivar_receiver("a1"), pinned_ivar("a1")
p nested_block("a1"), numbered_parameter("a1"), it_parameter("a1")
p next_in_block("a1"), each_with_object("a1"), call_in_an_array("a1")
p then_block("a1"), inside_the_block("a1"), call_receiver("a1")
p block_parameter_receiver("a1"), untyped_parameter("a1"), regexp_local("a1")
p written_in_the_block("a1"), ivar_written_in_the_block("a1"), multiple_assignment_in_the_block("a1")
p shadowing_block_parameter("a1"), mixed_body("a1"), matching_closure("a1")
p matching_closure_inside("a1"), matching_operand("a1"), matching_operand_inside("a1")
p matching_call_name("a1"), lambda_block("a1"), root_block("a1")
p plain_block("a1"), implicit_self_call_after("a1"), match_in_the_block("a1")
p when_then_copy_inside_the_block("a1"), copy_of_a_copy("a1"), or_written_copy("a1")
p multiple_assignment_copy("a1"), back_references("a1"), value_computed_from_a_copy("a1")
p guard_that_cannot_hold("a1"), value_as_a_condition("a1"), match_after_the_block("a1")
