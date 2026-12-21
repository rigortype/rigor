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
module ShadowMx; end
class ShadowCx; end
class ShadowUColl; end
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

def two_shadowed_names
  assert_type("[String, Float]", ShadowFactory.pair.both(String.new, Float(ARGV.size)))
end

# RBS's definition builder captured the class's `U` under the method's own `[U]` in every overload below, so a
# `U` slot may be either: each reads `Dynamic[top]`, neither the class's argument nor the call's. The block leaves
# the memo unwritten, so the call's type is the dispatch's own answer rather than the statement evaluator's memo
# join (#2411), which reads a block that writes the memo whatever the dispatch says.
def captured_by_an_ancestor_substitution
  collected = ShadowFactory.hash.each_with_object({}) { |pair, _memo| pair.first.to_s }
  assert_type("Dynamic[top]", collected)
  collected.keys

  listed = ShadowFactory.pairs.each_with_object({}) { |pair, _memo| pair.first.to_s }
  assert_type("Dynamic[top]", listed)
  listed.keys

  hash_enum = ShadowFactory.hash.each_with_object(String.new)
  assert_type("Enumerator[[[Symbol, Dynamic[top]], Dynamic[top]], Dynamic[top]]", hash_enum)
  hash_enum.each { |(_k, v), _memo| v.bit_length }

  coll_enum = ShadowFactory.ucoll.each_with_object(String.new)
  assert_type("Enumerator[[Dynamic[top], Dynamic[top]], Dynamic[top]]", coll_enum)
  coll_enum.each { |v, _memo| v.bit_length }

  assert_type("Dynamic[top]", ShadowFactory.cx.only_class(String.new))
  ShadowFactory.cx.only_class(String.new).bit_length
end

def arms_classified_one_by_one
  assert_type("Dynamic[top]", ShadowFactory.cx.ov("k", 5))
  assert_type("5 | 6", ShadowFactory.cx.ov(:k, 5, 6))
  assert_type("Integer", ShadowFactory.cx.ov(1.5))
end

# A guard: RBS's definition builder substitutes `Integer` for the superclass's `T` and leaves the method's
# own `[T]` alone, so the receiver carries no `T` binding to shadow and this reads `String` without #4027.
def inherited_through_a_generic_superclass
  assert_type("String", ShadowFactory.int_box.plain(String.new) { |_v| nil })
  assert_type("Integer", ShadowFactory.int_box.get)
end
