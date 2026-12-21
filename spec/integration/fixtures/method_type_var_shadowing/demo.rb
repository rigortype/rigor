require "rigor/testing"
include Rigor::Testing

# Issue #4027 — a method's own type variable shadows the receiver class's of the same name on the
# return path: `[T] (T) -> T` on a `ShadowBox[Integer]` is bound from the argument, not to `Integer`.
# Every class lives only in `sig/` (a method the project source defines on the resolved class declines
# argument binding); no method in this file is called, so the fixture loads under MRI.

class ShadowBox; end
class ShadowPair; end
class ShadowHash < Hash; end
class ShadowPairs; end
class ShadowIntBox < ShadowBox; end
class ShadowFactory; end

def bound_from_the_argument
  box = ShadowFactory.box
  assert_type("String", box.plain(String.new) { |_v| nil })
end

def unbound_method_variable
  assert_type("Dynamic[top]", ShadowFactory.box.unbound)
end

def class_variable_in_a_non_shadowing_method
  assert_type("Integer", ShadowFactory.box.get)
end

def shadowed_beside_a_class_variable
  assert_type("[String, Symbol]", ShadowFactory.pair.mix(String.new))
end

# The block leaves the memo unwritten, so the call's type is the dispatch's own answer rather than the
# statement evaluator's memo join (#2411), which reads a block that writes the memo whatever the dispatch says.
def memo_of_each_with_object
  collected = ShadowFactory.hash.each_with_object({}) { |pair, _memo| pair.first.to_s }
  assert_type("{}", collected)
  collected.keys

  listed = ShadowFactory.pairs.each_with_object({}) { |pair, _memo| pair.first.to_s }
  assert_type("{}", listed)
  listed.keys
end

# A guard: RBS's definition builder substitutes `Integer` for the superclass's `T` and leaves the method's
# own `[T]` alone, so the receiver carries no `T` binding to shadow and this reads `String` without #4027.
def inherited_through_a_generic_superclass
  assert_type("String", ShadowFactory.int_box.plain(String.new) { |_v| nil })
  assert_type("Integer", ShadowFactory.int_box.get)
end
