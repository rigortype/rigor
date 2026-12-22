require "rigor/testing"
include Rigor::Testing

# Issue #1795 — a method-level type variable nested inside a parameter's type is read off the argument.
n = Nested.new

# --- the issue's calls ---
assert_type("Array[Integer]", Nested.list([1]))
assert_type("Array[Integer]", n.list([1]))
assert_type("Hash[Symbol, Integer]", n.hash({ a: 1 }))

# --- other shapes that state the variable ---
assert_type("Array[String]", n.list(n.strs))
assert_type("Array[Integer]", n.each_of([1, 2]))
assert_type("Array[Integer]", n.list(n.ints))
assert_type("Array[[Symbol, Integer]]", n.each_of(n.syms))
assert_type("Array[[Symbol, Integer]]", n.each_of({ a: 1 }))
assert_type("String", n.deep({ a: ["x"] }))
assert_type("Hash[Symbol, Integer]", n.pairs([[:a, 1], [:b, 2]]))
assert_type("Array[String]", n.maybe(n.maybe_strs))
assert_type("Array[String]", n.aliased(n.strs))
assert_type("Array[Integer | String]", n.two([1], ["x"]))
assert_type("Array[Integer | Symbol]", n.same({ a: 1 }))

# --- invariant and contravariant parameters ---
assert_type("Integer", n.box(n.int_box))
assert_type("Integer", n.boxes(n.int_box, n.int_box))
assert_type("Dynamic[top]", n.boxes(n.int_box, n.str_box))
assert_type("Integer", n.box_value(n.int_box, 1))
assert_type("Dynamic[top]", n.box_value(n.int_box, "x"))
assert_type("Dynamic[top]", n.sink(n.int_sink))

# --- nothing stated, nothing bound ---
assert_type("Array[Dynamic[top]]", n.list([]))
assert_type("Array[Dynamic[top]]", n.list(n.raw))
assert_type("Array[Dynamic[top]]", n.maybe(nil))
assert_type("Array[Dynamic[top]]", n.either(n.strs))
assert_type("Array[Dynamic[top]]", n.two(n.strs, []))
assert_type("Array[Dynamic[top]]", n.same(n.half))
assert_type("Hash[Dynamic[top], Integer]", n.hash(n.half))
assert_type("Array[Dynamic[top]]", n.each_like(n.strs))

# --- core signatures: `Array#+: [U] (array[U]) -> Array[E | U]` ---
joined = n.diags + n.diags
assert_type("Array[NestedDiag]", joined)
joined.each(&:code)
joined.each { |diag| diag.codee } # GENUINE-UNDEFINED
assert_type("Array[Integer | String]", n.strs + n.ints)
(n.strs + n.ints).each { |v| v.to_s }
