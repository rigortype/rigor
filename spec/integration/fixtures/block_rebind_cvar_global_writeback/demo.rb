require "rigor/testing"
include Rigor::Testing

# The ADR-56 rebind write-back and the escaping-block drop took a local
# and an instance variable only, so a class variable a block rebinds kept
# its pre-call binding after the call, and a multi-assign bound no class
# variable or global target at all (issue #3122). Every comparison below
# is TRUE at runtime unless it is marked, and nothing but the marked
# lines may report. A global a block rebinds is not written back yet
# (issues #3789, #3794), so no read of one follows a block here.

class CvarGlobalRebindWriteback
  # --- A counter the block rebinds. ---
  @@n = 0
  [1, 2].each { |x| @@n += x }
  assert_type("Integer", @@n)
  puts "three" if @@n == 3

  # --- A class variable counter beside a local converges apart from it. ---
  mode = :a
  @@cc = 0
  [1, 2].each { |x| mode = :b; @@cc += x }
  assert_type(":a | :b", mode)
  assert_type("Integer", @@cc)

  # --- A rebind followed by an in-place append. ---
  @@rm = []
  [1, 2].each { |x| @@rm = [x.to_s]; @@rm << x }
  assert_type('Array["1" | "2" | 1 | 2 | Dynamic[top]]', @@rm)
  puts "two" if @@rm.last == 2

  # --- A block that may not run keeps the entry binding joined. ---
  @@z = 0
  [].each { @@z = "s" }
  assert_type('"s" | 0', @@z)
  puts "zero" if @@z == 0

  # --- A block that runs once. ---
  @@q = 0
  1.then { @@q = :s }
  assert_type("0 | :s", @@q)
  puts "s" if @@q == :s

  # --- A multi-assign target in the block, and straight-line. ---
  @@ma = 0
  @ma = 0
  [1].each { |x| @@ma, @ma = x.to_s, x }
  assert_type('"1" | 0', @@ma)
  puts "one" if @@ma == "1"

  @@sa = 0
  $cgr_sb = 0
  @@sa, $cgr_sb = "a", :b
  assert_type('"a"', @@sa)
  assert_type(":b", $cgr_sb)

  # --- An escaping block: the binding is dropped, as an ivar's is. ---
  @@l = 0
  @l = 0
  f = -> { @@l = "s"; @l = "s" }
  assert_type("Dynamic[top]", @@l)
  assert_type("Dynamic[top]", @l)
  f.call
  puts "s" if @@l == "s"

  # --- A block that runs on another `self`: a class variable still resolves here. ---
  @@c = 0
  Class.new { @@c = 9 }
  assert_type("Dynamic[top]", @@c)
  puts "nine" if @@c == 9

  # --- Control: a class variable the block only reads keeps its exact binding. ---
  @@k = 0
  [1].each { |x| x + @@k }
  assert_type("0", @@k)
  puts "never" if @@k == 1 # GENUINE-FALSEY

  def rebound_in_method
    @@dm = 0
    [1, 2].each { |x| @@dm += x }
    puts "three" if @@dm == 3
  end
end

module CvarGlobalRebindModule
  @@mm = 0
  [1].each { @@mm = :x }
  assert_type("0 | :x", @@mm)
  puts "x" if @@mm == :x
end
