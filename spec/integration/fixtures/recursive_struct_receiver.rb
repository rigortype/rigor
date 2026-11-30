require "rigor/testing"
include Rigor::Testing

# Issue #3184 — a `Struct` / `Data` method that recurses on a new instance (`Pt.new(x + 1).m`) used to
# present a new recursion-guard signature at every frame, because the receiver's description carries its
# field values (`Pt(x: 1)`, `Pt(x: 2)`, ...). The guard never fired and the analyzer overflowed its
# stack. The guard now keys such a receiver by its class and member names; pinned field values still
# unroll under the constant-value fuel, and a re-entry whose receiver the summary's frame does not cover
# answers `Dynamic[top]`. Every Ruby value is a member of the asserted type or covered by its
# `Dynamic[top]`.
def some_int = Integer(gets)

GrowStruct = Struct.new(:x) do
  def coin = [true, false].sample
  def up = coin ? x : GrowStruct.new(x + 1).up
  def ping = coin ? x : pong
  def pong = GrowStruct.new(x + 1).ping
  def nest = coin ? x : GrowStruct.new([x, 1]).nest
  def spread = coin ? x : GrowStruct.new([*x, some_int]).spread
  def retype = coin ? x : GrowStruct.new(x.to_s).retype
end

GrowData = Data.define(:x) do
  def coin = [true, false].sample
  def up = coin ? x : GrowData.new(x + 1).up
end

PlainStruct = Struct.new(:x) do
  def double = x * 2
  def down = x <= 0 ? x : PlainStruct.new(x - 1).down
  def nested = PlainStruct.new(x + 1).double
end

PlainData = Data.define(:x) do
  def down = x <= 0 ? x : PlainData.new(x - 1).down
end

# The repro: 1, 2, 3, ... (any Integer >= 1).
assert_type("1 | Dynamic[top]", GrowStruct.new(1).up)
# The `Data.define` twin.
assert_type("1 | Dynamic[top]", GrowData.new(1).up)
# Depth 2 through two methods: `ping` -> `pong` -> `ping` on a new instance.
assert_type("1 | Dynamic[top]", GrowStruct.new(1).ping)
# A field holding a tuple that grows each frame: [1], [[1, 1]], [[[1, 1], 1]], ...
assert_type("Dynamic[top] | [1]", GrowStruct.new([1]).nest)
# A tuple that grows by an unpinned element: [1], [1, n], [1, n, m], ...
assert_type("Dynamic[top]", GrowStruct.new([1]).spread)
# The field changes type at the next frame: an Integer here, a String below it. The summary is
# typed for `x: Integer` and does not cover the `x: String` re-entry.
assert_type("Dynamic[top] | Integer", GrowStruct.new(some_int).retype)

# Non-recursive and terminating calls keep their precise answers.
assert_type("6", PlainStruct.new(3).double)
assert_type("8", PlainStruct.new(3).nested)
assert_type("Integer", PlainStruct.new(some_int).double)
assert_type("0", PlainStruct.new(3).down)
assert_type("0", PlainData.new(3).down)
assert_type("Integer", PlainStruct.new(some_int).down)

# The field values are capped at 64 nodes like the arguments (separately from them). Past the cap the
# frame takes the plain guard: [1] * 50 grows by one element per frame and stops at 81, so Ruby returns
# 81, which `Dynamic[top]` covers.
CapStruct = Struct.new(:x, :y, :z) do
  def big = x.size > 80 ? x.size : CapStruct.new([*x, 1], y, z).big
end
CAP_SEED = [1] * 50
assert_type("Dynamic[top]", CapStruct.new(CAP_SEED, CAP_SEED, 0).big)
