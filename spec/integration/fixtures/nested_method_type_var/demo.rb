require "rigor/testing"
include Rigor::Testing

# Issue #1795 — a method-level type variable nested inside a parameter's type is read off the argument.
n = Nested.new

# --- the issue's calls ---
assert_type("Array[Integer]", Nested.list([1]))
assert_type("Array[Integer]", n.list([1]))
assert_type("Hash[Dynamic[top] | Symbol, Dynamic[top] | Integer]", n.hash({ a: 1 }))

# --- other shapes that state the variable ---
assert_type("Array[String]", n.list(n.strs))
assert_type("Array[Integer]", n.each_of([1, 2]))
assert_type("Array[Integer]", n.list(n.ints))
assert_type("Array[Dynamic[top] | [Symbol, Integer]]", n.each_of(n.syms))
assert_type("Array[Dynamic[top] | [Symbol, Integer]]", n.each_of({ a: 1 }))
assert_type("String", n.deep({ a: ["x"] }))
assert_type("Hash[Dynamic[top] | Symbol, Dynamic[top] | Integer]", n.pairs([[:a, 1], [:b, 2]]))
assert_type("Array[String]", n.maybe(n.maybe_strs))
assert_type("Array[String]", n.aliased(n.strs))
assert_type("Array[Dynamic[top]]", n.two([1], ["x"]))
assert_type("Array[Dynamic[top]]", n.same({ a: 1 }))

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
assert_type("Hash[Dynamic[top], Dynamic[top] | Integer]", n.hash(n.half))
assert_type("Array[Dynamic[top]]", n.each_like(n.strs))

# --- core signatures: `Array#+: [U] (array[U]) -> Array[E | U]` ---
joined = n.diags + n.diags
assert_type("Array[NestedDiag]", joined)
joined.each(&:code)
joined.each { |diag| diag.codee } # GENUINE-UNDEFINED
assert_type("Array[String]", n.strs | ["x"])

# --- a variable that would put a union into the answer stays unbound: every line below runs in Ruby ---
assert_type("Array[Dynamic[top] | String]", n.strs + n.ints)
assert_type("Array[Dynamic[top] | String]", n.strs + [n.maybe_str])
assert_type("Array[Dynamic[top]?]", [nil] + n.strs)
assert_type("Array[Dynamic[top]]", n.list([nil]))
assert_type("Array[Dynamic[top]]", n.list([false]))
assert_type("Array[Dynamic[top]]", n.list(n.nil_objects))
assert_type("Array[\"a\" | String]", ["a"] + n.strs)
args = n.strs + [n.maybe_str]
args.compact!
args.each { |arg| puts arg.upcase }
(n.strs + [("-v" if ARGV.any?)]).reject(&:nil?).each { |arg| puts arg.upcase }
(n.strs + [nil]).each_cons(2) { |cur, _nxt| puts cur.upcase }
([nil] + n.strs).each_cons(2) { |_prv, cur| puts cur.upcase }
flags = n.strs + [ARGV.any? && "-v"]
flags.select! { |flag| flag }
flags.each { |flag| n.take(flag) }
sized = n.str_opts.under({ size: 1 })
assert_type("Hash[Dynamic[top] | Symbol, Dynamic[top] | String]", sized)
n.take(sized[:name])
tried = Hash.try_convert({ name: "x", size: 1 })
n.take(tried[:name]) if tried
n.take(n.hash({ name: "x", size: 1 })[:name])

# --- a store into the result: every line below runs in Ruby ---
opts = n.hash({ retries: 3 })
opts[:name] = "n"
opts.fetch(:name).upcase
opts[:name].upcase
merged = n.hash({ tags: [], owner: nil })
merged[:tags] << "a"
merged[:tags].first.upcase
merged[:owner] = "o"
merged[:owner].upcase
converted = Hash.try_convert({ retries: 3 })
if converted
  converted[:name] = "n"
  converted.fetch(:name).upcase
end
declared = n.hash(n.syms)
declared[:name] = "n"
declared[:name].upcase
nested = n.list([[], []])
nested.first << 1
nested.first.first.succ
filled = n.list([["x"], ["y"]])
filled.first << 1
filled.first.last.succ
grown = n.list([1])
grown << "x"
grown.last.upcase

# --- a variable the block's return type names too ---
assert_type("Array[Dynamic[top]]", n.block_list([1]) { ["x"] })
n.block_list([1]) { ["x"] }.last.upcase
n.build([1]) { |a| a << "x" }.last.upcase
assert_type("Array[Integer]", n.yields([1]) { |v| v })
assert_type("1", n.optional_block(1))

# --- a precise answer only where a store re-grows it ---
assert_type("Set[Integer]", n.set_of([1]))
assert_type("[Array[Integer], Integer?]", n.split([1]))
assert_type("Array[Integer]", n.last_opt([1]))
assert_type("NestedMap[Dynamic[top] | Symbol, Dynamic[top] | Integer]", n.map_of({ a: 1 }))
assert_type("Hash[Symbol, Dynamic[top]]", n.alias_of([1]))
assert_type("Array[Array[Dynamic[top] | Integer]]", n.rows_of([1]))
assert_type("Array[Array[String] | Dynamic[top]]", n.list(n.lists))
map = n.map_of({ a: 1 })
map[:b] = "x"
map[:b].upcase
rows = n.rows_of([1])
rows.first << "x"
rows.first.last.upcase
people = n.strs.map { |name| { name: name, id: nil, tags: [] } } + n.strs.map { |name| { name: name, id: nil, tags: [] } }
people.first[:id] = 1
people.first[:id].succ
people.first[:tags] << "x"
people.first[:tags].first.upcase
slot = n.slot([[], 1])
slot.first << 1
slot.first.first.succ
shapes = n.list([{ a: nil }])
shapes.first[:a] = 1
shapes.first[:a].succ

# --- a carrier whose members a store may change, and a union of shapes ---
Row = Data.define(:opts, :pos)
data = n.strs.map { |_| Row.new(opts: { id: nil }, pos: [0]) } + n.strs.map { |_| Row.new(opts: { id: nil }, pos: [0]) }
assert_type("Array[Dynamic[top] | Row(opts: { id: nil }, pos: [0])]", data)
data.each { |row| row.opts[:id] = 1 }
data.last.opts[:id].succ
data.first.pos << "x"
data.first.pos.last.upcase
variants = n.list([{ a: nil }, { b: nil }])
variants.first[:a] = 1
variants.first[:a].succ
assert_type("Array[Dynamic[top]] | Hash[Symbol, Dynamic[top]]", n.either_way([1]))
assert_type("Array[Array[Dynamic[top]] | Dynamic[top]]", n.mixed([1]))

# --- a block given the variable in its `self`, and a block the call does not pass ---
n.instance([1]) { self << "x" }.last.upcase
assert_type("Array[Array[\"x\"]]", n.groups(1, "x"))
assert_type("Array[Array[Dynamic[top]]]", n.groups(1, "x") { |group| group << 1 })
