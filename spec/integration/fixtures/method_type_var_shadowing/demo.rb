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
class ShadowUList < Array; end
class ShadowAColl; end
class ShadowMid; end
class ShadowLeaf < ShadowMid; end
class ShadowIntLeaf < ShadowMid; end
class ShadowSubColl < ShadowUColl; end
class ShadowRenamed < Array; end
class ShadowAliased < Hash; end
class ShadowAliasedSub < ShadowAliased; end
module ShadowSelfTyped; end
class ShadowLazy; end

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

# Issue #4081 — RBS's definition builder substitutes the class's `U` under the method's own `[U]` in every overload
# below, so the two were one name. They are renamed apart at lookup: the class's slots read the class's argument, and
# the method's read the call's. The block leaves the memo unwritten, so the call's type is the dispatch's own answer
# rather than the statement evaluator's memo join (#2411).
def captured_by_an_ancestor_substitution
  hash_enum = ShadowFactory.hash.each_with_object(String.new)
  assert_type("Enumerator[[[Symbol, Integer], String], String]", hash_enum)
  hash_enum.each { |(_k, v), memo| v.bit_length + memo.length }

  coll_enum = ShadowFactory.ucoll.each_with_object(String.new)
  assert_type("Enumerator[[Integer, String], String]", coll_enum)
  coll_enum.each { |v, memo| v.bit_length + memo.length }

  pairs_enum = ShadowFactory.pairs.each_with_object(String.new)
  assert_type("Enumerator[[[Symbol, Integer], String], String]", pairs_enum)

  assert_type("Integer", ShadowFactory.cx.only_class(String.new))
  ShadowFactory.cx.only_class(String.new).bit_length
end

def block_return_beside_a_captured_name
  grouped = ShadowFactory.hash.group_by { |key, _value| key.to_s }
  assert_type("Hash[String, Array[[Symbol, Integer]]]", grouped)
  grouped.each_value { |pairs| pairs.each { |_key, value| value.bit_length } }

  listed = ShadowFactory.ulist.group_by { |value| value.to_s }
  assert_type("Hash[decimal-int-string, Array[Integer]]", listed)
  listed.each_value { |values| values.each(&:bit_length) }

  chunks = ShadowFactory.ucoll.chunk { |value| value.to_s }
  assert_type("Enumerator[[decimal-int-string, Array[Integer]]]", chunks)

  mapped = ShadowFactory.hash.map { |_key, value| value.to_s }
  assert_type("Array[decimal-int-string]", mapped)

  zipped = ShadowFactory.ucoll.zip([String.new])
  zipped.each { |value, _other| value.bit_length }

  assert_type("Integer", ShadowFactory.ucoll.sum(0) { |_value| 1 })

  # The control: a name the captured slot no longer reads must still report on the block's own return.
  ShadowFactory.ulist.group_by { |value| value.to_s }.each_key { |key| key.bit_length } # GENUINE-UNDEFINED
end

def block_parameters_beside_a_captured_name
  ShadowFactory.hash.each_with_object([]) { |pair, memo| assert_type("[Symbol, Integer]", pair) }
  ShadowFactory.ucoll.each_with_object([]) { |value, _memo| assert_type("Integer", value) }
  # `inject`'s accumulator is the method's `A`, which nothing binds on the block path, not the class's.
  ShadowFactory.acoll.inject(String.new) do |acc, value|
    assert_type("Dynamic[top]", acc)
    assert_type("Integer", value)
    acc
  end
end

# RBS substitutes a method's own names in no later step, so `Mid[A]`'s `A` stays in the copy a subclass reads.
def captured_through_two_levels
  ShadowFactory.leaf.inject(0) do |acc, value|
    assert_type("Integer", value)
    acc
  end
  ShadowFactory.int_leaf.inject(0) do |acc, value|
    assert_type("Integer", value)
    acc
  end
  grouped = ShadowFactory.sub_coll.group_by { |value| value.to_s }
  assert_type("Hash[decimal-int-string, Array[Integer]]", grouped)
end

# A class parameter spelled like no method variable captures nothing and keeps its precise answer.
def renamed_parameter_captures_nothing
  enum = ShadowFactory.renamed.each_with_object(String.new)
  assert_type("Enumerator[[Integer, String], String]", enum)
  grouped = ShadowFactory.renamed.group_by { |value| value.to_s }
  assert_type("Hash[decimal-int-string, Array[Integer]]", grouped)
end

def captured_behind_an_alias
  grouped = ShadowFactory.aliased.grouped { |pair| pair.first.to_s }
  assert_type("Hash[String, Array[[Symbol, Integer]]]", grouped)
  grouped.each_value { |pairs| pairs.each { |key, value| [key.to_proc, value.bit_length] } }

  again = ShadowFactory.aliased.again { |pair| pair.first.to_s }
  assert_type("Hash[String, Array[[Symbol, Integer]]]", again)

  inherited = ShadowFactory.aliased_sub.again { |pair| pair.first.to_s }
  assert_type("Hash[String, Array[[Symbol, Integer]]]", inherited)

  # A module's self type is none of its ancestors, so the element reads `untyped` and the block still binds the key.
  self_typed = ShadowFactory.self_typed.grouped { |value| value.to_s }
  self_typed.each_value { |values| values.each(&:bit_length) }
end

def module_receiver_keeps_the_block_return
  assert_type("Array[decimal-int-string]", ShadowFactory.self_typed.map { |value| value.to_s })
end

def singleton_alias_is_left_as_built
  assert_type("ShadowLazy[\"a\"]", ShadowLazy.build { "a".dup })
end

def arms_classified_one_by_one
  assert_type("Integer", ShadowFactory.cx.ov("k", 5))
  assert_type("5 | 6", ShadowFactory.cx.ov(:k, 5, 6))
  assert_type("Integer", ShadowFactory.cx.ov(1.5))
end

# A guard: RBS's definition builder substitutes `Integer` for the superclass's `T` and leaves the method's
# own `[T]` alone, so the receiver carries no `T` binding to shadow and this reads `String` without #4027.
def inherited_through_a_generic_superclass
  assert_type("String", ShadowFactory.int_box.plain(String.new) { |_v| nil })
  assert_type("Integer", ShadowFactory.int_box.get)
end

def selection_reads_the_overloads_own_variable
  box = ShadowSelFactory.box
  assert_type("\"s\"", box.picked("s"))
  assert_type(":sym", box.multi("s", :sym))
  assert_type("Array[Dynamic[top]]", box.key(a: "s"))
  assert_type("Array[Dynamic[top]]", box.aliased("x", k: "s"))
  assert_type("Symbol", box.contested(ShadowSelFactory.num, 1))
  assert_type("Float | String", box.distributed(a: ShadowSelFactory.flag ? 1 : "s"))
  assert_type("Float | Symbol", box.wider(ShadowSelFactory.num, "s"))
end

def a_shadowed_block_parameter_is_not_the_receivers
  box = ShadowSelFactory.box
  box.yields("s") { |value| assert_type("Dynamic[top]", value) }
  box.picks("s") { |value| assert_type("Dynamic[top]", value) }
end

def a_block_call_no_overload_takes_does_not_join_the_two_variables
  result = ShadowSelFactory.box.run(Pathname.new("x")) { "str" }
  assert_type("Dynamic[top]", result)
  result.upcase
end

def reached_overloads_disagree_on_a_shadowed_block_parameter
  ShadowSelFactory.box.either(ShadowSelFactory.flag ? :k : 5) do |value|
    assert_type("Dynamic[top]", value)
    value.upcase
  end
end
