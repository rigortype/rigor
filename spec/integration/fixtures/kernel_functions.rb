require "rigor/testing"
include Rigor::Testing

# Kernel module-function precision (2026-07-15 uplift). `Kernel#p` / `Kernel#pp` return their
# argument, so the engine types them as a precision-PRESERVING identity: one argument passes
# through verbatim (shapes, constants, and Dynamic alike), several come back as a Tuple, and the
# zero-arg form keeps the exact RBS `nil`. `format` / `sprintf` / `String()` constant-fold when
# every input is value-pinned; `Hash()` covers only the trivially-sound shapes.

# --- p / pp identity -------------------------------------------------------

# Each probe reads a local of its own: `p(h)` hands `h` to a method only a signature answers, so `h` reads
# `{ a: Dynamic[top] }` for the statements after it (ADR-135 S3, #3558).
h = { a: 1 }
assert_type("{ a: 1 }", p(h))
h_pp = { a: 1 }
assert_type("{ a: 1 }", pp(h_pp))

# One constant argument passes through as the constant itself.
assert_type("1", p(1))
assert_type('"hello"', pp("hello"))

# Several arguments come back as the Tuple of their types (`p 1, 2` returns `[1, 2]`).
assert_type("[1, 2]", p(1, 2))

# The zero-arg form stays the exact RBS nil.
assert_type("nil", p)
assert_type("nil", pp)

# A splatted argument list of unknown length has no static arity — the fold declines to the RBS envelope, where
# every overload some count of the splat's elements reaches joins (#1801): `()`'s `nil`, `[T] (T)`'s untyped `T`
# and the `Array[untyped]` of two or more.
xs = ARGV.map(&:size)
assert_type("Dynamic[Array[Dynamic[top]] | Dynamic[top] | nil]", p(*xs))

# A splat of a known tuple is the positional call it spells out (#1813): `p(1, 2)` takes `(*untyped)`.
ts = [1, 2]
assert_type("Array[Dynamic[top]]", p(*ts))

# --- composed with scalar-key Hash-literal shapes (branch-interaction probe) --
# The p/pp identity must pass a scalar-key HashShape through verbatim, including the
# duplicate-key last-wins resolution (`1` vs `1.0` distinct; `1.0` vs `1.00` collide).
scalar_h = { 1 => 1, 1 => 2, 1.0 => 3, 1.00 => 4 }
assert_type("{ 1 => 2, 1.0 => 4 }", scalar_h)
assert_type("{ 1 => 2, 1.0 => 4 }", p(scalar_h))
scalar_h_pp = { 1 => 1, 1 => 2, 1.0 => 3, 1.00 => 4 }
assert_type("{ 1 => 2, 1.0 => 4 }", pp(scalar_h_pp))

# --- format / sprintf constant folding -------------------------------------

assert_type('"1"', format("%d", 1))
assert_type('"00042"', format("%05d", 42))
assert_type('"pi = 3.14"', format("pi = %.2f", 3.141592))

# A directive/argument mismatch raises at fold time, so the exact fold declines and the
# literal-string lift answers instead.
assert_type("literal-string", format("%d", "abc"))

# A non-constant (but literal-bearing) value argument keeps the pre-existing literal-string
# lift: `"ab" * 4000` exceeds the constant-fold byte cap, so it stays a literal-string carrier
# rather than a value-pinned Constant, and the exact fold declines.
name = "ab" * 4000
assert_type("literal-string", format("hello %s", name))

# --- String() constant folding ----------------------------------------------

assert_type('"42"', String(42))
assert_type('"sym"', String(:sym))
assert_type('""', String(nil))
assert_type('"1.5"', String(1.5))

# --- Hash() trivially-sound slice -------------------------------------------

assert_type("{ a: 1 }", Hash({ a: 1 }))
assert_type("{}", Hash(nil))
assert_type("{}", {})

# --- conversion constructors (pre-existing, exercised for regression) --------

assert_type("42", Integer("42"))
assert_type("255", Integer("ff", 16))
assert_type("1.5", Float("1.5"))
assert_type("(1/2)", Rational(1, 2))
assert_type("(1+2i)", Complex(1, 2))
assert_type("Array[bot]", Array(nil))
assert_type("Array[5]", Array(5))

# --- explicit `Kernel.` receiver = the module_function spelling --------------
# `module_function` exposes each intrinsic as a public singleton on the Kernel module object, so
# the explicit `Kernel.` spelling dispatches to the same intrinsic and folds exactly like the
# implicit-self form. One polarity for the whole family (p/pp identity AND format/sprintf/String)
# — pinned after the rigor-rs port found `Kernel.p` declining while `Kernel.format` folded.
assert_type("42", Kernel.p(42))
assert_type("[1, 2]", Kernel.pp(1, 2))
assert_type('"1"', Kernel.format("%d", 1))
assert_type('"2"', Kernel.sprintf("%d", 2))
assert_type('"42"', Kernel.String(42))
# The conversion constructors are now behind the same ownership gate (ADR-91 WD1), so the explicit
# `Kernel.` spelling folds exactly like the implicit-self form.
assert_type("42", Kernel.Integer("42"))

# --- user redefinition must NOT be hijacked by the identity fold -------------

class KernelFunctionsPrinter
  def p(node)
    "printed:#{node}"
  end

  def show
    # Resolves to the user-defined `p` above, not Kernel#p — the fold declines on a discovered
    # redefinition, so the result must NOT be Constant[1].
    result = p(1)
    assert_type("Dynamic[top]", result)
  end
end

# --- format/sprintf observe the same ownership guard --------------------------

class KernelFunctionsFormatter
  def format(_template, _value)
    123
  end

  def show
    # Resolves to the user-defined `format` above, not Kernel#format — the fold declines on a
    # discovered redefinition, so the result must NOT be the hijacked Constant["9"] (the RBS
    # `Kernel#format -> String` envelope answers instead).
    result = format("%d", 9)
    assert_type("String", result)
  end
end

# An explicit non-Kernel receiver is a user method, never Kernel#format — the fold declines and
# the user method's inferred return (ADR-57 adoption) answers, not the hijacked Constant["5"].
formatter = KernelFunctionsFormatter.new
assert_type("123", formatter.format("%d", 5))

# --- the conversion constructors observe the same ownership guard (ADR-91 WD1) -----------------
# Before ADR-91 the `Integer` / `Float` / `Array` / `Rational` / `Complex` folds were NOT gated on
# ownership, so a user `def Integer(x)` was hijacked and `Integer("42")` folded to Constant[42].
# The single dispatcher-held gate now declines on the discovered redefinition, so the user method
# answers instead — the same hijack #110 removed from `format`, closed for the whole family.

class KernelFunctionsConverter
  def Integer(_x)
    :user
  end

  def show
    # Resolves against the discovered redefinition, so the fold declines — the result must NOT be
    # the hijacked Constant[42]. The RBS `Kernel#Integer -> Integer` envelope answers instead.
    result = Integer("42")
    assert_type("Integer", result)
  end
end

# An explicit non-Kernel receiver is a user method, never Kernel#Integer — the fold declines and
# the user method's inferred return (ADR-57 adoption) answers, not the hijacked Constant[42].
converter = KernelFunctionsConverter.new
assert_type(":user", converter.Integer("42"))
