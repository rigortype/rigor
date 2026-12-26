# rubocop:disable Style/PerlBackrefs
require "rigor/testing"
include Rigor::Testing

s = "abc123"

# Truthy =~ edge: unconditional group 1 narrows to String.
assert_type("String", $1) if /(\d+)/ =~ s

# $~ narrows to MatchData on the match edge.
assert_type("MatchData", $~) if /(\d+)/ =~ s

# $& narrows to String on the match edge.
assert_type("String", $&) if /(\d+)/ =~ s

# Receiver order swapped narrows identically.
assert_type("String", $1) if s =~ /(\d+)/

# Optional group stays nilable even on the match edge.
assert_type("String?", $1) if /x(y)?/ =~ s

# Alternation disqualifies group promotion.
assert_type("String?", $1) if /(a)|(b)/ =~ s


# No-match edge: every global is nil.
assert_type("nil", $1) unless /(\d+)/ =~ s
assert_type("nil", $~) unless /(\d+)/ =~ s

# match? does NOT set globals.
assert_type("String?", $1) if s.match?(/(z)/)

# case/when /re/ body edge narrows like the =~ truthy edge.
case s
when /a(b)c/
  assert_type("String", $1)
end
case s
when /(p)(q)?/
  assert_type("String?", $2)
end

# Regexp.last_match(N) mirrors $N narrowing on a proven-match edge.
# Both groups unconditional: last_match(N) -> String.
# The locals date from when an implicit-self call such as `assert_type`
# forgot the match globals; since #1364 it no longer does.
if /([a-z]+)(\d+)/ =~ s
  lm1 = Regexp.last_match(1)
  lm2 = Regexp.last_match(2)
  assert_type("String", lm1)
  assert_type("String", lm2)
end
# Optional group: last_match(N) -> String?.
if /([a-z]+)(\d+)?/ =~ s
  lm1_uncond = Regexp.last_match(1)
  lm2_opt    = Regexp.last_match(2)
  assert_type("String", lm1_uncond)
  assert_type("String?", lm2_opt)
end
# Optional group via alternation: last_match(N) -> String?.
assert_type("String?", Regexp.last_match(1)) if /(a)|(b)/ =~ s
# Off-edge (no proven match): last_match(N) defers to RBS -> String?.
assert_type("String?", Regexp.last_match(1))

# Issue #1358 — the match globals live in the method frame's special-variable slot, which the method's blocks and
# closures share, so a match a block or closure runs rebinds the enclosing method's `$~`. Each case is a method, so
# a closure's frame is that method's rather than this file's top level.

# A block whose body matches rebinds `$~` (Ruby: `block_match("a1", ["q"])` returns nil).
def block_match(str, items)
  if str =~ /(\d+)/
    items.each { |i| i =~ /(zzz)/ }
    group = $1
    no_match = $~.nil?
    assert_type("String?", group)
    assert_type("bool", no_match)
  end
end

# Control: a block with no match in its body keeps the narrowing.
def block_without_match(str, items)
  if str =~ /(\d+)/
    items.each { |i| puts i }
    group = $1
    no_match = $~.nil?
    assert_type("String", group)
    assert_type("false", no_match)
  end
end

# Control: a match inside a nested `def` runs in that method's own frame.
def block_with_nested_def(str, items)
  if str =~ /(\d+)/
    items.each { |_i| def nested_matcher(x) = (x =~ /(q)/) }
    assert_type("String", $1)
  end
end

# A `when /re/` condition runs `Regexp#===`, which rebinds `$~` as well.
def block_case_when(str, items)
  if str =~ /(\d+)/
    items.each { |i| case i when /(z)/ then i end }
    assert_type("String?", $1)
  end
end

# A read before the body's own match can see an earlier iteration's failed match (Ruby: on this edge with
# `items = %w[q q]`, the first iteration reads "1" and the second nil).
def per_iteration(str, items)
  if str =~ /(\d+)/
    items.each do |i|
      assert_type("String?", $1)
      i =~ /(z)/
    end
  end
end

# Control: a body with no match reads the narrowing on every iteration.
def per_iteration_without_match(str, items)
  if str =~ /(\d+)/
    items.each { |_i| assert_type("String", $1) }
  end
end

# The block-return pass types the body under the same view (Ruby: ["1", nil] for `per_iteration_value("1q")`).
def per_iteration_value(str)
  chars = String(str).chars
  if str =~ /(\d+)/
    values = chars.map { |c| r = $1; c =~ /(z)/; r }
    assert_type("Array[String?]", values)
  end
end

# A `&expr` block argument may be a proc made in this frame, here by a method that keeps its block (Ruby:
# `block_pass("a1", ["q"])` returns nil).
def keep_block(&block) = block

def block_pass(str, items)
  matcher = keep_block { |i| i =~ /(zzz)/ }
  if str =~ /(\d+)/
    items.each(&matcher)
    assert_type("String?", $1)
  end
end

# Control: an anonymous `&` forwards the block this method was called with, which the caller made in its own
# frame (Ruby: `block_forward("a1", ["q"]) { |i| i =~ /(zzz)/ }` returns "1").
def block_forward(str, items, &)
  if str =~ /(\d+)/
    items.each(&)
    assert_type("String", $1)
  end
end

# Control: a Symbol block argument whose method cannot match (`&:freeze`) leaves the narrowing.
def block_pass_symbol(str, items)
  if str =~ /(\d+)/
    items.each(&:freeze)
    assert_type("String", $1)
  end
end

# A lambda made in the method rebinds the method's `$~` whenever it runs (Ruby: `lambda_call("a1")` returns nil).
def lambda_call(str)
  matcher = -> { "zz" =~ /(q)/ }
  if str =~ /(\d)/
    matcher.call
    assert_type("String?", $1)
  end
end

# `proc { }` likewise (Ruby: `proc_call("a1")` returns nil).
def proc_call(str)
  matcher = proc { "zz" =~ /(q)/ }
  if str =~ /(\d)/
    matcher.call
    assert_type("String?", $1)
  end
end

# Control: a lambda whose body cannot match leaves later calls match-free.
def lambda_without_match(str)
  shout = -> { "zz".upcase }
  if str =~ /(\d)/
    shout.call
    assert_type("String", $1)
  end
end

# Controls: inside a block, `[]`, `split` and `index` are lookups unless an argument is known to be a Regexp, so a
# hash copy, a String split and a lookup lambda leave the narrowing (Ruby: `lookup_copy("ab=c", [:a], {}, {})`
# returns "AB").
def lookup_copy(line, fields, row, out)
  if line =~ /^(\w+)=/
    fields.each { |f| out[f] = row[f] }
    key = $1
    assert_type("String", key)
    key.upcase
  end
end

def split_parts(line, parts)
  if line =~ /^(\w+)=/
    parts.each { |part| part.split(":") }
    key = $1
    assert_type("String", key)
    key.upcase
  end
end

def lookup_lambda(line, table)
  lookup = ->(k) { table[k] }
  if line =~ /^(\w+)=/
    lookup.call(:a)
    key = $1
    assert_type("String", key)
    key.upcase
  end
end

# Control: the method's own `&block` parameter forwards the block its caller made, in the caller's frame (Ruby:
# `own_block("ab=c", ["q"]) { |i| i =~ /(zzz)/ }` returns "ab").
def own_block(line, env, &blk)
  if line =~ /^(\w+)=/
    env.each(&blk)
    key = $1
    assert_type("String", key)
    key.downcase
  end
end

# A `when` condition or an `in` pattern that may be a Regexp runs a match: a Regexp constant or a pinned variable
# (Ruby: nil for `block_when_constant("a1", ["zz"])` and `block_in_pinned("a1", ["zz"], /(q)/)`).
WORD_RE = /(\w)!/

def block_when_constant(str, items)
  if str =~ /(\d+)/
    items.each { |i| case i when WORD_RE then i end }
    assert_type("String?", $1)
  end
end

# Control: a `when` on a class runs `Module#===`, which does not match.
def block_when_class(str, items)
  if str =~ /(\d+)/
    items.each { |i| case i when String then i end }
    assert_type("String", $1)
  end
end

def block_in_pinned(str, items, pattern)
  if str =~ /(\d+)/
    items.each { |i| i in ^pattern }
    assert_type("String?", $1)
  end
end

# A matching block in the receiver chain runs while the statement does (Ruby: `chained("a1", ["q"])` reads nil).
def chained(str, items)
  if str =~ /(\d+)/
    items.select { |i| i =~ /(z)/ }.map(&:upcase)
    assert_type("String?", $1)
  end
end

# A parameter default runs in the method's frame, so a lambda there is the method's closure (Ruby:
# `default_closure("a1")` reads nil).
def default_closure(str, matcher = -> { "zz" =~ /(q)/ })
  if str =~ /(\d)/
    matcher.call
    assert_type("String?", $1)
  end
end

# `&:=~` runs `=~` on each element in this frame, and `$~ = …` in a block rebinds the slot directly (Ruby: nil for
# `symbol_match("a1", ["zz", /(q)/])` and `match_data_write("a1", [nil])`).
def symbol_match(str, pairs)
  if str =~ /(\d)/
    pairs.inject(&:=~)
    assert_type("String?", $1)
  end
end

def match_data_write(str, items)
  if str =~ /(\d)/
    items.each { |m| $~ = m }
    assert_type("String?", $1)
  end
end

# The per-element fold over a literal array types each position under the same view (Ruby: ["1", nil] for
# `per_element_value("a1")`).
def per_element_value(str)
  if str =~ /(\d+)/
    values = %w[q q].map { |c| r = $1; c =~ /(z)/; r }
    assert_type("[String?, String?]", values)
  end
end

# A captured local read before the body rebinds it carries an earlier iteration's `$1` (Ruby:
# `captured_previous("a1q")` returns ["x", "1", nil]).
def captured_previous(raw)
  str = String(raw)
  chars = str.chars
  last = "x"
  if str =~ /(\d+)/
    values = chars.map { |c| prev = last; last = $1; c =~ /(z)/; prev }
    assert_type('Array["x" | String | nil]', values)
  end
end

# A class body is a frame of its own, so a lambda made there rebinds the body's `$~` when it is called (Ruby: nil
# with `ARGV == ["a1"]`).
class ClassBodyFrame
  MATCHER = -> { "zz" =~ /(q)/ }
  LINE = ARGV.join
  if LINE =~ /(\d)/
    MATCHER.call
    assert_type("String?", $1)
  end
end

# Controls: none of these runs a `===` that can match, so the narrowing stays and `key.upcase` is quiet (Ruby: "AB"
# for each with `line = "ab=c"`). A `case` without a subject tests each condition for truth; `*KEYS`, `KEYS` and
# `LIMITS` are collections, whose `===` is equality; an `in` guard is ordinary code; and a constant that does not
# resolve is read as a class.
KEYS = %w[a b].freeze
LIMITS = { a: 1 }.freeze

def subjectless_case(line, items)
  if line =~ /^(\w+)=/
    items.each { |i| case; when i.empty? then i; end }
    key = $1
    assert_type("String", key)
    key.upcase
  end
end

def splat_constant_when(line, items)
  if line =~ /^(\w+)=/
    items.each { |i| case i when *KEYS then i end }
    key = $1
    assert_type("String", key)
    key.upcase
  end
end

def collection_constant_when(line, items)
  if line =~ /^(\w+)=/
    items.each { |i| case i when KEYS, LIMITS then i end }
    key = $1
    assert_type("String", key)
    key.upcase
  end
end

def pattern_guard(line, items)
  if line =~ /^(\w+)=/
    items.each do |i|
      case i
      in { k: v } if LIMITS.key?(v) && v.to_s.match?(/\A[a-z]\z/) then v
      else nil
      end
    end
    key = $1
    assert_type("String", key)
    key.upcase
  end
end

def unresolved_constant_when(line, items)
  if line =~ /^(\w+)=/
    items.each { |i| case i when Some::Unknown::Klass then i end }
    key = $1
    assert_type("String", key)
    key.upcase
  end
end

# Control: `grep` without a block leaves the caller's `$~` alone (Ruby: "AB" for
# `grep_without_block("ab=c", [["zz"]])`).
def grep_without_block(line, groups)
  if line =~ /^(\w+)=/
    groups.each { |g| g.grep(/(z)/) }
    key = $1
    assert_type("String", key)
    key.upcase
  end
end

# `grep` with a block rebinds it (Ruby: nil for `grep_with_block("a1", [["zz"]])`).
def grep_with_block(str, groups)
  if str =~ /(\d+)/
    groups.each { |g| g.grep(/(q)/) { |x| x } }
    assert_type("String?", $1)
  end
end

# A lookup argument bound to a Regexp where the block is written rebinds `$~` (Ruby: nil for
# `local_regexp_lookup("a1", ["zz"])` and `constructed_regexp_index("a1", ["zz"])`).
def local_regexp_lookup(str, items)
  pattern = /(q)/
  if str =~ /(\d+)/
    items.each { |i| i[pattern] }
    assert_type("String?", $1)
  end
end

def constructed_regexp_index(str, items)
  pattern = Regexp.new("(q)")
  if str =~ /(\d+)/
    items.each { |i| i.index(pattern) }
    assert_type("String?", $1)
  end
end

# Issue #1364 — a method defined in Ruby runs in a frame of its own, so a match in its body rebinds its own `$~`,
# never its caller's: an implicit-self or `self.` call between the match and the read keeps the narrowing (Ruby: "AB"
# for each with `line = "ab=c"`). None of these frames holds a block that may match.
def log_1364(msg) = msg

def callee_frame_log(line)
  if line =~ /^(\w+)=(.*)$/
    log_1364("parsed")
    key = $1
    assert_type("String", key)
    key.upcase # CALLEE-FRAME
  end
end

def callee_frame_warn(line)
  if line =~ /^(\w+)=(.*)$/
    warn "debug"
    key = $1
    assert_type("String", key)
    key.upcase # CALLEE-FRAME
  end
end

class CalleeFrameParser
  def log(msg) = msg

  def callee_frame_self_log(line)
    if line =~ /^(\w+)=(.*)$/
      self.log("x")
      key = $1
      assert_type("String", key)
      key.upcase # CALLEE-FRAME
    end
  end
end

# A `send` whose name is a literal that cannot match dispatches to a Ruby method, which is a frame of its own.
def callee_frame_send_literal(line)
  if line =~ /^(\w+)=(.*)$/
    send(:log_1364, line)
    key = $1
    assert_type("String", key)
    key.upcase # CALLEE-FRAME
  end
end

# A block whose body cannot match leaves the frame's implicit-self calls match-free (Ruby: "AB" for
# `callee_frame_plain_block("ab=c", ["q"])`).
def callee_frame_plain_block(line, items)
  items.each { |i| log_1364(i) }
  if line =~ /^(\w+)=(.*)$/
    log_1364("parsed")
    key = $1
    assert_type("String", key)
    key.upcase # CALLEE-FRAME
  end
end

# The call's own arguments run in this frame: a match there rebinds `$~` although the callee cannot, on any receiver
# and through a literal method name too, while an argument that only reads the globals leaves them (Ruby: nil for
# `operand_match("ab=c")`, for each `operand_*("a1", "q")` with `src = %q("zz" =~ /(q)/)` and `u = "zz"` for the
# `send`, and for `CalleeFrameRows.new(["zz", /(q)/]).inject_match("a1")`; "AB" for `operand_read("ab=c")`).
def operand_match(line)
  if line =~ /^(\w+)=(.*)$/
    log_1364(line.sub(/=/, ": "))
    assert_type("String?", $1)
  end
end

def operand_not_match(str, u)
  if str =~ /(\d+)/
    log_1364(u !~ /(z)/)
    assert_type("String?", $1)
  end
end

def operand_start_with(str, u)
  if str =~ /(\d+)/
    log_1364(u.start_with?(/(z)/))
    assert_type("String?", $1)
  end
end

def operand_any(str, u)
  if str =~ /(\d+)/
    log_1364([u].any?(/(z)/))
    assert_type("String?", $1)
  end
end

def operand_kernel_eval(str, src)
  if str =~ /(\d+)/
    log_1364(Kernel.eval(src))
    assert_type("String?", $1)
  end
end

def operand_send(str, u)
  if str =~ /(\d+)/
    log_1364(u.send(:=~, /(q)/))
    assert_type("String?", $1)
  end
end

# A `yield` in an argument runs the caller's block there, which may be a C-function proc (Ruby: nil for
# `operand_yield("a1", &:=~)`).
def operand_yield(str)
  if str =~ /(\d+)/
    log_1364(yield("zz", /(q)/))
    assert_type("String?", $1)
  end
end

def operand_read(line)
  if line =~ /^(\w+)=(.*)$/
    log_1364("#{$2.strip}: parsed")
    key = $1
    assert_type("String", key)
    key.upcase
  end
end

# Control: after a call that does reach this frame's slot the read is unproven, and calling a method on it reports
# (Ruby: `frame_eval_read("ab=c", %q("zz" =~ /(q)/))` raises NoMethodError on nil).
def frame_eval_read(line, src)
  if line =~ /^(\w+)=(.*)$/
    eval(src)
    key = $1
    key.upcase # GENUINE-NIL
  end
end

# The implicit-self calls that reach this frame's slot forget it: `eval` runs its String here, and so does
# `instance_eval` in its String form; a `send` whose name is not a literal may be either (Ruby: nil for each with
# `str = "a1"` and `src = %q("zz" =~ /(q)/)`, and for `frame_send("a1", :eval, src)`).
def frame_eval(str, src)
  if str =~ /(\d+)/
    eval(src)
    assert_type("String?", $1)
  end
end

def frame_instance_eval(str, src)
  if str =~ /(\d+)/
    instance_eval(src)
    assert_type("String?", $1)
  end
end

def frame_send(str, name, src)
  if str =~ /(\d+)/
    send(name, src)
    assert_type("String?", $1)
  end
end

# A core-class `self` inherits builtins that match on the caller's behalf, and an `Enumerable` runs a pattern or a
# Symbol-named method from C (Ruby: nil for `CalleeFrameLine.new("ab=c").inherited_match` and for
# `CalleeFrameRows.new(["q"]).pattern_predicate("a1")`).
class CalleeFrameLine < String
  def inherited_match
    if self =~ /(\w+)=/
      start_with?(/(z)/)
      assert_type("String?", $1)
    end
  end
end

class CalleeFrameRows
  include Enumerable

  def initialize(rows) = @rows = rows
  def each(&) = @rows.each(&)

  def pattern_predicate(str)
    if str =~ /(\d+)/
      any?(/(z)/)
      assert_type("String?", $1)
    end
  end

  def inject_match(str)
    if str =~ /(\d+)/
      inject(:=~)
      assert_type("String?", $1)
    end
  end
end

# A block that runs while the statement does rebinds `$~` through `!~` or a Regexp-valued `start_with?` (Ruby: nil for
# `block_not_match("a1", ["q"])` and `block_start_with("a1", ["q"])`).
def block_not_match(str, items)
  if str =~ /(\d+)/
    items.each { |l| l !~ /(z)/ }
    assert_type("String?", $1)
  end
end

def block_start_with(str, items)
  if str =~ /(\d+)/
    items.each { |l| l.start_with?(/(z)/) }
    assert_type("String?", $1)
  end
end

# A frame that holds a block that may match forgets at every implicit-self call, as before #1364: the block runs in
# this frame, and a method it is handed to may keep it and run it from any later call, including through a lazy
# enumerator or `super` (Ruby: nil for `frame_block("a1")`, `CalleeFrameEmitter.new.kept_block("a1", "q")`,
# `CalleeFrameChild.new.hook("a1")` and `kept_lazy("a1", ["zz"])`).
def run_block_1364 = yield("q")

def frame_block(str)
  if str =~ /(\d+)/
    run_block_1364 { |x| x =~ /(z)/ }
    assert_type("String?", $1)
  end
end

class CalleeFrameEmitter
  def on(&handler) = @handler = handler
  def emit(*args) = @handler.call(*args)

  def kept_block(str, text)
    on { |l| l =~ /(z)/ }
    if str =~ /(\d+)/
      emit(text)
      assert_type("String?", $1)
    end
  end

  # The broad reading counts an `eval` in a kept block, which runs in this frame (Ruby: nil for
  # `CalleeFrameEmitter.new.kept_eval("a1")`).
  def kept_eval(str)
    on { |src| eval(src) }
    if str =~ /(\d+)/
      emit(%q("zz" =~ /(q)/))
      assert_type("String?", $1)
    end
  end

  # The block scan reads `!~` and a Regexp-valued `start_with?`, and the frame's broad reading counts a lookup whose
  # Regexp arrives as a block parameter (Ruby: nil for each with `str = "a1"`).
  def kept_not_match(str)
    on { |l| l !~ /(z)/ }
    if str =~ /(\d+)/
      emit("q")
      assert_type("String?", $1)
    end
  end

  def kept_start_with(str)
    on { |l| l.start_with?(/(z)/) }
    if str =~ /(\d+)/
      emit("q")
      assert_type("String?", $1)
    end
  end

  def kept_parameter_pattern(str)
    on { |l, pattern| l.index(pattern) }
    if str =~ /(\d+)/
      emit("zz", /(q)/)
      assert_type("String?", $1)
    end
  end
end

class CalleeFrameHooks
  def hook(_str, &handler) = @handler = handler
  def fire(*args) = @handler.call(*args)
end

class CalleeFrameChild < CalleeFrameHooks
  def hook(str)
    super { |l| l =~ /(z)/ }
    if str =~ /(\d+)/
      fire("q")
      assert_type("String?", $1)
    end
  end
end

def force_1364(enum) = enum.first

def kept_lazy(str, items)
  lazy = items.lazy
  mapped = lazy.map { |i| i =~ /(q)/ }
  if str =~ /(\d+)/
    force_1364(mapped)
    assert_type("String?", $1)
  end
end

# A lambda literal is read broadly too, and so are a `yield` and a call on the method's own block inside a block the
# frame hands out, which run the caller's block, perhaps a C-function proc, in this frame (Ruby: nil for
# `CalleeFrameLambda.new.stored_lambda("a1")`, `yield_in_block_arg("a1", &:=~)` and
# `block_call_in_block_arg("a1", &:=~)`).
class CalleeFrameLambda
  def run_b(*args) = @b.call(*args)

  def stored_lambda(str)
    @b = ->(l, pattern) { l.index(pattern) }
    if str =~ /(\d+)/
      run_b("zz", /(q)/)
      assert_type("String?", $1)
    end
  end
end

def run_pair_1364 = yield("zz", /(q)/)

def yield_in_block_arg(str)
  if str =~ /(\d+)/
    run_pair_1364 { |a, b| yield a, b }
    assert_type("String?", $1)
  end
end

def block_call_in_block_arg(str, &blk)
  if str =~ /(\d+)/
    run_pair_1364 { |a, b| blk.call(a, b) }
    assert_type("String?", $1)
  end
end

# So does a frame that makes a `binding` in any spelling, which lets another method eval in this frame, or forwards
# its own block, which may be a C-function proc (Ruby: nil for `frame_binding("a1")`, `proc_binding("a1")`,
# `sent_binding("a1")` and `forwarded_block("a1", &:=~)`).
def eval_in_1364(frame) = frame.eval(%q("zz" =~ /(q)/))

def frame_binding(str)
  if str =~ /(\d+)/
    eval_in_1364(binding)
    assert_type("String?", $1)
  end
end

def proc_binding(str)
  if str =~ /(\d+)/
    eval_in_1364(proc {}.binding)
    assert_type("String?", $1)
  end
end

def sent_binding(str)
  if str =~ /(\d+)/
    eval_in_1364(send(:binding))
    assert_type("String?", $1)
  end
end

def forwarded_block(str, &blk)
  if str =~ /(\d+)/
    instance_exec("zz", /(q)/, &blk)
    assert_type("String?", $1)
  end
end

# `...` forwards the block as well (Ruby: nil for `forwarded_all("a1", "zz", /(q)/, &:=~)`).
def forwarded_all(str, ...)
  if str =~ /(\d+)/
    instance_exec(...)
    assert_type("String?", $1)
  end
end

# Control: the entry of a `then` / `tap` / `yield_self` block reads its body as every block's was read before #1364,
# without `!~` and the Regexp-valued `start_with?` family, so it stays as it was; the call still forgets afterwards
# (Ruby: "AB" for `once_block("ab=c")`).
def once_block(line)
  if line =~ /^(\w+)=/
    line.then do |l|
      k = $1
      assert_type("String", k)
      k.upcase if l !~ /x/
    end
    assert_type("String?", $1)
  end
end

# The same block with `=~` enters with the globals forgotten, as it did before #1364 (#1370's per-iteration rule):
# Kernel's `then` runs it once and Ruby reads "ab" (`once_match("ab=c")`), but the name alone cannot show that — a
# user `then` may keep the block, and a loop runs the call again (#1375).
def once_match(line)
  if line =~ /^(\w+)=/
    line.then do |l|
      k = $1
      assert_type("String?", k)
      l =~ /x/
    end
  end
end

# Ruby: `deferred_then("a1", CalleeFrameDeferred.new)` reads "1" on the first `resolve` and nil on the second, and
# `loop_then("a1", %w[q q])` reads "1" on the first pass and nil on the second.
class CalleeFrameDeferred
  def then(&blk) = (@blk = blk; self)
  def resolve(value) = @blk.call(value)
end

def deferred_then(str, deferred)
  if str =~ /(\d+)/
    deferred.then do |v|
      k = $1
      assert_type("String?", k)
      v =~ /(z)/
    end
    deferred.resolve("q")
    deferred.resolve("q")
  end
end

def loop_then(str, items)
  if str =~ /(\d+)/
    i = 0
    while i < items.size
      items[i].then do |v|
        k = $1
        assert_type("String?", k)
        v =~ /(z)/
      end
      i += 1
    end
  end
end

# Controls: an explicit-receiver call stays as before #1364 in a frame holding a block that may match, whatever the
# block is handed to (Ruby: "AB" for each with `line = "ab=c"`, `lines = ["x "]`, `h = {}`, `k = :user_id` and
# `cmd = "echo ok"`, and `ARGV == ["ab=c"]` for the class body).
def after_map_bang(line, lines)
  lines.map! { |l| l.sub(/\s+$/, "") }
  if line =~ /^(\w+)=/
    lines.push("x")
    name = $1
    name.upcase
  end
end

def after_sort_by_bang(line, lines)
  lines.sort_by! { |l| l[/\d+/].to_i }
  if line =~ /^(\w+)=/
    lines.push("x")
    name = $1
    name.upcase
  end
end

def after_reject_bang(line, lines)
  lines.reject! { |l| l =~ /^#/ }
  if line =~ /^(\w+)=/
    lines.push("x")
    name = $1
    name.upcase
  end
end

def after_to_h(line, lines)
  pairs = lines.to_h { |l| [l[/\A\w+/], l] }
  if line =~ /^(\w+)=/
    pairs.store("x", "y")
    name = $1
    name.upcase
  end
end

def after_popen(line, cmd)
  out = []
  IO.popen(cmd) { |io| io.each_line { |l| out << l if l =~ /ok/ } }
  if line =~ /^(\w+)=/
    out.push("x")
    name = $1
    name.upcase
  end
end

def after_fetch(line, h, k)
  label = h.fetch(k) { |kk| kk.to_s.sub(/_id$/, "") }
  if line =~ /^(\w+)=/
    label.freeze
    name = $1
    name.upcase
  end
end

class CalleeFrameLocked
  def initialize = (@mutex = Mutex.new; @line = "k=v")

  def read(line)
    @mutex.synchronize { @line =~ /(k)/ }
    if line =~ /^(\w+)=/
      @line.freeze
      name = $1
      name.upcase
    end
  end
end

class CalleeFrameEngine
  def self.initializer(_name, &blk) = blk

  initializer "x" do |app| app.to_s =~ /(y)/ end
  line = ARGV.join
  if line =~ /^(\w+)=/
    line.dup
    name = $1
    name.upcase
  end
end

# Controls: `yield` and a call on the method's own `&block` keep the narrowing, as before #1364. They rebind this frame
# only when the caller passes a C-function proc such as `&:=~`, a gap the specification states (Ruby: "AB" for each
# with `line = "ab=c"` and a block that does not match).
def yield_parsed(line)
  if line =~ /^(\w+)=(.*)$/
    yield :parsed
    key = $1
    key.upcase
  end
end

def block_call_parsed(line, &blk)
  if line =~ /^(\w+)=(.*)$/
    blk.call(:parsed)
    key = $1
    key.upcase
  end
end

def yield_split(line)
  if line =~ /^(\w+)=(.*)$/
    $2.split(",").each { |v| yield v }
    key = $1
    key.upcase
  end
end

def yield_in_each(line, items)
  if line =~ /^(\w+)=(.*)$/
    items.each { |i| k = $1; yield k.upcase, i }
  end
end

# Issue #1365 — a call rebinds the frame's `$~` by the method it calls, on any receiver, and in any position of the
# statement: Ruby runs a call's receiver chain and arguments, an array or hash literal's values and an interpolation
# in the same frame. Each read below is Ruby's nil with `str = "a1"` and the arguments its comment gives.

# Builtins outside the old name table that set their caller's `$~` (`u = "q"`).
def rebind_not_match(str, u)
  if str =~ /(\d+)/
    u !~ /(z)/
    assert_type("String?", $1)
  end
end

def rebind_start_with(str, u)
  if str =~ /(\d+)/
    u.start_with?(/q(z)?/)
    assert_type("String?", $1)
  end
end

def rebind_byteindex(str, u)
  if str =~ /(\d+)/
    u.byteindex(/(z)/)
    assert_type("String?", $1)
  end
end

def rebind_byterindex(str, u)
  if str =~ /(\d+)/
    u.byterindex(/(z)/)
    assert_type("String?", $1)
  end
end

# `u = +"q"`: the store matches `q`, whose optional group did not participate.
def rebind_index_assign(str, u)
  if str =~ /(\d+)/
    u[/q(z)?/] = "x"
    assert_type("String?", $1)
  end
end

# Unary `~` matches `$_`.
def rebind_tilde(str)
  if str =~ /(\d+)/
    $_ = "k"
    ~/(z)/
    assert_type("String?", $1)
  end
end

# `send` with a literal name that matches, or a computed one sent a Regexp, and an eval on any receiver of a String
# whose code matches, literal, heredoc or interpolated (`u = "zz"`, `name = :=~`, `obj = Object.new`, `n = 1`).
def rebind_send_literal(str, u)
  if str =~ /(\d+)/
    u.send(:=~, /(q)/)
    assert_type("String?", $1)
  end
end

def rebind_send_computed(str, u, name)
  if str =~ /(\d+)/
    u.public_send(name, /(q)/)
    assert_type("String?", $1)
  end
end

def rebind_binding_eval(str)
  if str =~ /(\d+)/
    binding.eval('"zz" =~ /(q)/')
    assert_type("String?", $1)
  end
end

def rebind_kernel_eval(str)
  if str =~ /(\d+)/
    Kernel.eval('"zz".sub("q", "")')
    assert_type("String?", $1)
  end
end

def rebind_instance_eval(str, obj)
  if str =~ /(\d+)/
    obj.instance_eval <<~RUBY
      "zz" =~ /(q)/
    RUBY
    assert_type("String?", $1)
  end
end

def rebind_class_eval_interpolated(str, n)
  if str =~ /(\d+)/
    RebindEvalTarget.class_eval "x = #{n}; 'zz' =~ /(q)/"
    assert_type("String?", $1)
  end
end

class RebindEvalTarget; end

# A lookup with a Regexp argument, in statement or assignment position, and `scan` / `sub` with a String pattern, `===`
# on a Regexp and `grep` / `any?` with one (`u = "abc"`, `items = ["zz"]`, `pattern = /(q)/`). A Regexp held in a
# local or an unannotated parameter counts too.
def rebind_split(str, u)
  if str =~ /(\d+)/
    parts = u.split(/(,)/)
    [parts, assert_type("String?", $1)]
  end
end

def rebind_element(str, u)
  if str =~ /(\d+)/
    hit = u[/(z)/]
    [hit, assert_type("String?", $1)]
  end
end

def rebind_index_local(str, u)
  pattern = Regexp.new("(q)")
  if str =~ /(\d+)/
    u.index(pattern)
    assert_type("String?", $1)
  end
end

def rebind_index_parameter(str, u, pattern)
  if str =~ /(\d+)/
    u.index(pattern)
    assert_type("String?", $1)
  end
end

def rebind_scan_string(str, u)
  if str =~ /(\d+)/
    u.scan("q")
    assert_type("String?", $1)
  end
end

def rebind_sub_string(str, u)
  if str =~ /(\d+)/
    u.sub("q", "")
    assert_type("String?", $1)
  end
end

def rebind_case_equality(str, u)
  if str =~ /(\d+)/
    /(q)/ === u
    assert_type("String?", $1)
  end
end

def rebind_grep_block(str, items)
  if str =~ /(\d+)/
    items.grep(/(q)/) { |x| x }
    assert_type("String?", $1)
  end
end

def rebind_any(str, items)
  if str =~ /(\d+)/
    items.any?(/(q)/)
    assert_type("String?", $1)
  end
end

# A name the table always forgot on keeps forgetting on any argument that is not a literal, whatever its flow type:
# a Regexp subclass, a forwarded `...` and a splat (Ruby: nil for each with `u = "z"`, and for
# `rebind_forwarded("a1", "z", /(q)/)`).
class RebindRegexp < Regexp
  def self_case_equality(str)
    if str =~ /(\d+)/
      self === str
      assert_type("Dynamic[top]", $1)
    end
  end
end

def rebind_subclass_argument(str, u)
  if str =~ /(\d+)/
    u.index(RebindRegexp.new("(q)"))
    assert_type("String?", $1)
  end
end

def rebind_forwarded(str, u, ...)
  if str =~ /(\d+)/
    u.index(...)
    assert_type("String?", $1)
  end
end

def rebind_splat(str, u)
  if str =~ /(\d+)/
    u.index(*[/(q)/])
    assert_type("String?", $1)
  end
end

# A call in an operand: an array element, an argument, a receiver chain, a `rescue` modifier and an index `||=` (`u =
# "z"`, and `u = +"q"` for the `||=`, whose read matches `q` without the optional group).
def operand_array_element(str, u)
  if str =~ /(\d+)/
    [u.index(/(q)/)]
    assert_type("String?", $1)
  end
end

def operand_argument(str, u)
  out = []
  if str =~ /(\d+)/
    out.push(u.sub(/q/, ""))
    assert_type("String?", $1)
  end
end

def operand_receiver_chain(str, u)
  if str =~ /(\d+)/
    size = u.sub(/q/, "").size
    [size, assert_type("String?", $1)]
  end
end

def operand_rescue_modifier(str, u)
  if str =~ /(\d+)/
    hit = u[/(q)/] rescue nil
    [hit, assert_type("String?", $1)]
  end
end

def operand_index_or_write(str, u)
  if str =~ /(\d+)/
    u[/q(z)?/] ||= "x"
    assert_type("String?", $1)
  end
end

# `+=` and `&&=` on a Regexp index read it, and a written literal element or `rescue` modifier is threaded but still
# forgets (`u = +"zq"` for the index writes, whose read matches `q` without the optional group, `u = "z"` for the
# others).
def operand_index_operator_write(str, u)
  if str =~ /(\d+)/
    u[/q(z)?/] += "x"
    assert_type("String?", $1)
  end
end

def operand_index_and_write(str, u)
  if str =~ /(\d+)/
    u[/q(z)?/] &&= "x"
    assert_type("String?", $1)
  end
end

def operand_threaded_array(str, u)
  n = 0
  if str =~ /(\d+)/
    pair = [n += 1, u.index(/(q)/)]
    [pair, assert_type("String?", $1)]
  end
end

def operand_threaded_rescue(str, u)
  if str =~ /(\d+)/
    hit = (found = u[/(q)/]) rescue nil
    [hit, found, assert_type("String?", $1)]
  end
end

# The receiver chain runs before the call's own block, which reads the rebound `$1`, and so does the fold over a
# literal receiver (Ruby: `[nil]` for `operand_before_block("a1", "z")` and `operand_before_fold("a1", "z")`).
def operand_before_block(str, u)
  if str =~ /(\d+)/
    u.sub(/q/, "").each_char.map { |_c| assert_type("String?", $1) }
  end
end

def operand_before_fold(str, u)
  if str =~ /(\d+)/
    values = [u.index(/(q)/)].map { $1 }
    assert_type("[String?]", values)
  end
end

# A block literal that may match, in an array, hash or interpolation value (`items = ["q"]`).
def operand_array_block(str, items)
  if str =~ /(\d+)/
    found = [items.find { |i| i =~ /(z)/ }]
    [found, assert_type("String?", $1)]
  end
end

def operand_hash_block(str, items)
  if str =~ /(\d+)/
    found = { a: items.find { |i| i =~ /(z)/ } }
    [found, assert_type("String?", $1)]
  end
end

def operand_interpolation_block(str, items)
  if str =~ /(\d+)/
    text = "#{items.map { |i| i =~ /(z)/ }}"
    [text, assert_type("String?", $1)]
  end
end

# After a call that rebinds `$~`, the read is unproven and calling a method on it reports (Ruby: NoMethodError on nil
# for `explicit_rebind_read("ab=c", "q")` and `operand_rebind_read("ab=c", "q")`).
def explicit_rebind_read(line, u)
  if line =~ /^(\w+)=/
    u !~ /(z)/
    key = $1
    key.upcase # GENUINE-NIL
  end
end

def operand_rebind_read(line, u)
  if line =~ /^(\w+)=/
    [u.index(/(z)/)]
    key = $1
    key.upcase # GENUINE-NIL
  end
end

# Controls: none of these rebinds `$~` in Ruby, because a lookup's argument is not a Regexp, `match?` never sets it,
# `String === s` runs `Module#===`, and `grep` without a block leaves the caller's `$~` alone. Each reads "AB" with
# `line = "ab=c"`, `row = {name: 1}`, `csv = "a,b"`, `list = [1, 3]`, `s = "a-b"`, `lines = ["zz"]` and
# `patterns = {}`.
def keep_hash_lookup(line, row)
  if line =~ /^(\w+)=/
    val = row[:name]
    key = $1
    assert_type("String", key)
    [val, key.upcase] # KEEPS-1365
  end
end

def keep_split(line, csv)
  if line =~ /^(\w+)=/
    csv.split(",")
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

def keep_array_index(line, list)
  if line =~ /^(\w+)=/
    pos = list.index(3)
    key = $1
    assert_type("String", key)
    [pos, key.upcase] # KEEPS-1365
  end
end

def keep_string_index(line, s)
  if line =~ /^(\w+)=/
    s.index("z")
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

def keep_string_element(line, s)
  if line =~ /^(\w+)=/
    hit = s["z"]
    key = $1
    assert_type("String", key)
    [hit, key.upcase] # KEEPS-1365
  end
end

def keep_match_predicate(line, s)
  if line =~ /^(\w+)=/
    s.match?(/x/)
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

def keep_partition(line, s)
  if line =~ /^(\w+)=/
    head, _sep, tail = s.partition("-")
    key = $1
    assert_type("String", key)
    [head, tail, key.upcase] # KEEPS-1365
  end
end

def keep_slice(line, s)
  if line =~ /^(\w+)=/
    s.slice("q")
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

def keep_class_case_equality(line, s)
  if line =~ /^(\w+)=/
    String === s
    key = $1
    assert_type("Dynamic[top]", key)
    key.upcase # KEEPS-1365
  end
end

def keep_grep_without_block(line, lines)
  if line =~ /^(\w+)=/
    lines.grep(/(z)/)
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

def keep_start_with_string(line, s)
  if line =~ /^(\w+)=/
    s.start_with?("x")
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

# `[]=` reads its index, not the value it stores.
def keep_index_store(line, patterns)
  if line =~ /^(\w+)=/
    patterns[:word] = /(\w+)/
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

def keep_send_literal(line, s)
  if line =~ /^(\w+)=/
    s.send(:match?, /x/)
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

# A write or lookup whose key the analyzer cannot type, an attribute writer or computed name through `send`, and a
# `class_eval` that defines a method, in positions that never forgot, do not forget now either (Ruby: "AB" for each
# with `line = "ab=c"`, `k = :k`, `row = {id: 1}`, `rows = [row]`, `h = {}`, `config = {}`, `section = :s`,
# `out = []` (a `StringIO` for `puts`), `obj = "x"`, `meth = :size`, `packet` a String and `sock` a `UDPSocket`-like object whose `send`
# takes it, and `record` a `Struct` with an `ab` member).
class KeepSeen
  def initialize = @seen = {}

  def mark(line, k)
    if line =~ /(\w+)=(.*)/
      @seen[k] = true
      key = $1
      assert_type("String", key)
      key.upcase # KEEPS-1365
    end
  end
end

def keep_counts(line, rows)
  counts = Hash.new(0)
  if line =~ /(\w+)=(.*)/
    rows.each { |row| counts[row[:id]] += 1 }
    key = $1
    assert_type("String", key)
    [counts, key.upcase] # KEEPS-1365
  end
end

def keep_index_store_key(line, row, index)
  if line =~ /(\w+)=(.*)/
    index[row[:id]] = true
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

def keep_untyped_store(line, h, k)
  if line =~ /(\w+)=(.*)/
    h[k] = 1
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

def keep_config_or_write(line, config, section)
  if line =~ /(\w+)=(.*)/
    config[section] ||= {}
    key = $1
    config[section][key.downcase] = $2
    key.upcase # KEEPS-1365
  end
end

def keep_append_lookup(line, out, row, k)
  if line =~ /(\w+)=(.*)/
    out << row[k]
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

def keep_puts_lookup(line, out, row, k)
  if line =~ /(\w+)=(.*)/
    out.puts "v: #{row[k]}"
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

def keep_literal_lookup(line, h, k)
  if line =~ /(\w+)=(.*)/
    x = [h[k], 1]
    key = $1
    assert_type("String", key)
    [x, key.upcase] # KEEPS-1365
  end
end

def keep_operator_store(line, h, k)
  if line =~ /(\w+)=(.*)/
    h[k] += 1
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

def keep_setter_send(line, record)
  if line =~ /(\w+)=(.*)/
    record.public_send("#{$1}=", $2)
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

def keep_computed_send(line, obj, meth)
  if line =~ /(\w+)=(.*)/
    obj.public_send(meth)
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

def keep_socket_send(line, sock, packet)
  if line =~ /(\w+)=(.*)/
    sock.send(packet, 0)
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

class KeepClassEval
  def define_heredoc(line)
    if line =~ /(\w+)=(.*)/
      self.class.class_eval <<~RUBY
        def foo; end
      RUBY
      key = $1
      assert_type("String", key)
      key.upcase # KEEPS-1365
    end
  end

  def define_literal(line, klass)
    if line =~ /(\w+)=(.*)/
      klass.class_eval("def foo; end")
      key = $1
      assert_type("String", key)
      key.upcase # KEEPS-1365
    end
  end
end

# `split` without a separator splits on `$;`, which this file never writes, so the split runs no match (Ruby: "AB"
# for each with `line = "ab=c"` and `row = "a b"`; `regex_global_field_separator.rb` writes a Regexp there).
def keep_default_split(line, row)
  if line =~ /(\w+)=(.*)/
    row.split
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

def keep_default_split_limit(line, row)
  if line =~ /(\w+)=(.*)/
    row.split(nil, 2)
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

# An implicit-self call whose argument is such a lookup runs a Ruby method, and the lookup leaves `$~` alone.
def keep_implicit_self_lookup(line, row)
  if line =~ /^(\w+)=/
    log_1364(row[:name])
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

# The same calls in an operand leave it alone too.
def keep_operand_lookup(line, row, csv)
  out = []
  if line =~ /^(\w+)=/
    out.push(row[:name], [csv.split(",")], "#{row[:name]}")
    key = $1
    assert_type("String", key)
    key.upcase # KEEPS-1365
  end
end

# Issue #1361 — a block handed to `Thread.new`, `Thread.start`, `Thread.fork`, `Fiber.new` or `Ractor.new` runs as
# the root of a new thread, fiber or ractor, whose execution context keeps its own special-variable slot for the
# block and every block nested in it. So the block reads `$1` and `$~` nil whatever the creator matched (Ruby: each
# entry below reads nil with `str = "a1"`), whether the evaluator enters the block or it sits in a receiver chain.
def fresh_thread_entry(str)
  if str =~ /(\d+)/
    Thread.new { assert_type("String?", $1) }.value
  end
end

def fresh_thread_statement_entry(str)
  if str =~ /(\d+)/
    ::Thread.new { assert_type("bool", $~.nil?) }
  end
end

def fresh_thread_start_entry(str)
  if str =~ /(\d+)/
    Thread.start { assert_type("String?", $1) }.join
  end
end

def fresh_thread_fork_entry(str)
  if str =~ /(\d+)/
    worker = Thread.fork { assert_type("String?", $1) }
    worker.join
  end
end

def fresh_fiber_entry(str)
  if str =~ /(\d+)/
    Fiber.new { assert_type("String?", $1) }.resume
  end
end

def fresh_ractor_entry(str)
  if str =~ /(\d+)/
    Ractor.new { assert_type("String?", $1) }.value
  end
end

def fresh_nested_entry(str)
  if str =~ /(\d+)/
    Thread.new { [1].map { assert_type("String?", $1) } }.value
  end
end

# A `define_method` / `define_singleton_method` body reads the defining frame's slot whenever the method is called,
# and each call's own matches write it too, so the narrowing where it is defined neither proves nor refutes what it
# reads: a global narrowed there reads `Dynamic[top]` in the body, and an unbound one stays `String?` (Ruby: with
# `str = "a1"`, `x` reads "1" when called right after, and nil once the defining frame or a call's own body has run
# a failed match; `FreshDefineMethod.new.digit` reads "9"; `FreshDefineUnguarded.new.plain` reads nil).
def fresh_define_singleton_entry(str)
  target = Object.new
  if str =~ /(\d+)/
    target.define_singleton_method(:x) { assert_type("Dynamic[top]", $1) }
  end
  target
end

class FreshDefineMethod
  if "c9" =~ /(\d)/
    define_method(:digit) { assert_type("Dynamic[top]", $1) }
  end
end

class FreshDefineUnguarded
  define_method(:plain) { assert_type("String?", $1) }
end

# So the dynamic-finder idiom, which defines a method from its guard's `$1`, reads it quietly (Ruby:
# `FreshFinder.find_by_email("x")` returns `{email: "x"}`, and `FreshDefineDigit.new.dm` returns "9").
class FreshFinder
  def self.where(conditions) = conditions

  def self.method_missing(name, *args)
    if name.to_s =~ /\Afind_by_(\w+)\z/
      define_singleton_method(name) { |v| attr = $1; where(attr.to_sym => v) } # DEFINER-ENTRY
      send(name, *args)
    else
      super
    end
  end

  def self.respond_to_missing?(*) = true
end

class FreshDefineDigit
  if "c9" =~ /(\d)/
    define_method(:dm) { key = $1; key.upcase } # DEFINER-ENTRY
  end
end

# A match inside such a root block rebinds the new thread's, fiber's or ractor's slot, never the creator's, so the
# creator's read after it keeps the narrowing (Ruby: "1" for each with `str = "a1"`, and `key.upcase` returns it).
# This holds for the statement's own block, a block in its receiver chain or arguments, a block nested inside the
# root block, a stored fiber resumed later, and an implicit-self call in a frame whose only matching block is a
# root block.
def fresh_thread_join(str)
  if str =~ /(\d+)/
    Thread.new { "zz" =~ /(q)/ }.join
    key = $1
    assert_type("String", key)
    key.upcase # FRESH-FRAME
  end
end

def fresh_thread_start_join(str)
  if str =~ /(\d+)/
    Thread.start { "zz" =~ /(q)/ }.join
    key = $1
    assert_type("String", key)
    key.upcase # FRESH-FRAME
  end
end

def fresh_thread_statement(str)
  if str =~ /(\d+)/
    worker = Thread.new { "zz" =~ /(q)/ }
    worker.join
    key = $1
    assert_type("String", key)
    key.upcase # FRESH-FRAME
  end
end

def fresh_fiber_resume(str)
  if str =~ /(\d+)/
    Fiber.new { "zz" =~ /(q)/ }.resume
    key = $1
    assert_type("String", key)
    key.upcase # FRESH-FRAME
  end
end

def fresh_stored_fiber(str)
  fiber = Fiber.new { "zz" =~ /(q)/ }
  if str =~ /(\d+)/
    fiber.resume
    key = $1
    assert_type("String", key)
    key.upcase # FRESH-FRAME
  end
end

def fresh_ractor_value(str)
  if str =~ /(\d+)/
    Ractor.new { "zz" =~ /(q)/ }.value
    key = $1
    assert_type("String", key)
    key.upcase # FRESH-FRAME
  end
end

def fresh_nested_block(str)
  if str =~ /(\d+)/
    Thread.new { %w[zz].each { |i| i =~ /(q)/ } }.join
    key = $1
    assert_type("String", key)
    key.upcase # FRESH-FRAME
  end
end

def fresh_thread_argument(str)
  if str =~ /(\d+)/
    [Thread.new { "zz" =~ /(q)/ }].each(&:join)
    key = $1
    assert_type("String", key)
    key.upcase # FRESH-FRAME
  end
end

def fresh_thread_fallback(str)
  worker = Thread.new { "zz" =~ /(q)/ }
  if str =~ /(\d+)/
    log_1364("joined")
    worker.join
    key = $1
    assert_type("String", key)
    key.upcase # FRESH-FRAME
  end
end

def fresh_thread_in_block(str, items)
  if str =~ /(\d+)/
    items.each do |_i|
      Thread.new { "zz" =~ /(q)/ }.join
      key = $1
      assert_type("String", key)
      key.upcase # FRESH-FRAME
    end
  end
end

# A closure made inside the root block may be handed back to the creator's thread, where it runs with the
# creator's slot, so it still counts (Ruby: `fresh_escaping_lambda("a1")` and `fresh_escaping_proc("a1")` return
# nil).
def fresh_escaping_lambda(str)
  maker = Thread.new { -> { "zz" =~ /(q)/ } }
  if str =~ /(\d+)/
    maker.value.call
    assert_type("String?", $1)
  end
end

def fresh_escaping_proc(str)
  store = []
  Thread.new { store << proc { "zz" =~ /(q)/ } }.join
  if str =~ /(\d+)/
    store.first.call
    assert_type("String?", $1)
  end
end

# Controls: an iterator's block shares the frame, `Enumerator.new`'s block runs on a fiber whose root is not the
# block, and a class that only shares the name runs its block where it is called, so each reads and rebinds the
# creator's `$~` (Ruby with `str = "a1"`: the entries read "1", the reads after a match nil).
def fresh_control_iterator(str, items)
  if str =~ /(\d+)/
    items.each { assert_type("String", $1) }
    items.lazy.map { assert_type("String", $1) }.first
  end
end

# Issue #1246 — the enumerator's body is evaluated as a block whose call holds it is, and its entry reads `$1` as
# `String?` because a later block in the method rebinds `$~` (`e = Enumerator.new { … }` reads the same): the
# sound side of a closure that may run after that block. The walk read the narrowing as it stood.
def fresh_control_enumerator(str)
  if str =~ /(\d+)/
    Enumerator.new { |y| assert_type("String?", $1); y << 1 }.to_a
    Enumerator.new { |y| "zz" =~ /(q)/; y << 1 }.to_a
    assert_type("String?", $1)
  end
end

class InlineThread
  def self.new = yield
end

def fresh_control_inline_thread(str)
  if str =~ /(\d+)/
    InlineThread.new { assert_type("String", $1) }
    InlineThread.new { "zz" =~ /(q)/ }
    assert_type("String?", $1)
  end
end

module FreshFramePool
  class Thread
    def self.new = yield
  end

  def self.entry(str)
    if str =~ /(\d+)/
      Thread.new { assert_type("String", $1) }
    end
  end

  def self.rebind(str)
    if str =~ /(\d+)/
      Thread.new { "zz" =~ /(q)/ }
      assert_type("String?", $1)
    end
  end
end

# The block of an implicit-self call is read for what it may run in this frame later, and a root block in it runs
# nothing here; nor does the proc a `&handler` argument hands a thread as its root, while the `handler` expression
# itself runs no match (Ruby: "1" for each with `str = "a1"` and `handler = proc { "zz" =~ /(q)/ }`).
def schedule_1361(&blk) = blk

def fresh_handed_root_block(str)
  schedule_1361 { Thread.new { "zz" =~ /(q)/ }.join }
  if str =~ /(\d+)/
    log_1364("scheduled")
    key = $1
    assert_type("String", key)
    key.upcase # FRESH-FRAME
  end
end

def fresh_block_argument(str, handler)
  if str =~ /(\d+)/
    log_1364(Thread.new(&handler).join)
    key = $1
    assert_type("String", key)
    key.upcase # FRESH-FRAME
  end
end

# A block kept inside a root block runs with this frame's slot once it is run on this frame's thread, so an
# implicit-self call still forgets there (Ruby: `FreshFrameEmitter.new.parse("a1")` returns nil).
class FreshFrameEmitter
  def on(&blk) = (@handler = blk)
  def emit(line) = @handler.call(line)

  def parse(str)
    Thread.new { on { |l| l =~ /(q)/ } }.join
    if str =~ /(\d+)/
      emit("zz")
      assert_type("String?", $1)
    end
  end
end

# A `&expr` block argument's expression runs in the creator's frame before the thread or fiber starts, so a match
# in it rebinds the creator's `$~`, whether the call is a statement's receiver, an assignment's value or a fiber's
# (Ruby: nil for each with `str = "a1"`, `handlers = { "x" => proc {} }`, `name = "x"` and `handler = proc {}`).
def fresh_block_argument_rebinds(str, handlers, name)
  if str =~ /(\d+)/
    Thread.new(&handlers.fetch(name.sub(/_(q)/, ""))).join
    assert_type("String?", $1)
  end
end

def fresh_block_argument_condition(str, handler)
  if str =~ /(\d+)/
    Thread.new(&((("zz" =~ /(q)/) ? handler : handler))).join
    assert_type("String?", $1)
  end
end

def fresh_block_argument_assignment(str, handlers, name)
  if str =~ /(\d+)/
    worker = Thread.new(&handlers.fetch(name.sub(/_(q)/, "")))
    worker.join
    assert_type("String?", $1)
  end
end

def fresh_block_argument_fiber(str, handlers, name)
  if str =~ /(\d+)/
    Fiber.new(&handlers.fetch(name.sub(/_(q)/, ""))).resume
    assert_type("String?", $1)
  end
end

# A block kept by an explicit-receiver call and run through it is a stated gap, and one kept inside a root block is
# no exception (Ruby: nil with `str = "a1"` and `emitter = FreshFrameEmitter.new`). The read below keeps the
# narrowing although Ruby rebinds it.
def fresh_kept_block_gap(str, emitter)
  Thread.new { emitter.on { |l| l =~ /(q)/ } }.join
  if str =~ /(\d+)/
    emitter.emit("zz")
    assert_type("String", $1) # flip this when #1400 is fixed
  end
end

# Issue #1385 — a successful match rebinds every match global, so a group an earlier match narrowed and the new pattern
# does not have reads nil (Ruby: `("abc", "x")` gives `$1 == "x"` and `$3 == nil`), in a `when` arm and in the right
# operand of `&&`. The new pattern's own groups still narrow.
def successful_arm_after_match(line, t)
  return unless line =~ /(a)(b)(c)/

  case t
  when /(x)/
    assert_type("String", $1)
    assert_type("String?", $3)
  end
end

def successful_and_operand_after_match(line, t)
  return unless line =~ /(a)(b)(c)/ && t =~ /(x)/

  assert_type("String", $1)
  assert_type("String?", $3)
end

# Issue #1471 — once a pattern has a named group, a plain `(…)` does not capture, so `$2` of `/(?<x>a)(b)/` is nil
# (Ruby: `"ab" =~ /(?<x>a)(b)/` leaves `$~.size == 2`). `(?'name'…)` is a named group too.
def named_and_plain_groups(line)
  return unless line =~ /(?<x>a)(b)/

  assert_type("String", $1)
  assert_type("String?", $2)
end

def quoted_named_group(line)
  return unless line =~ /(?'x'a)(?'y'b)/

  assert_type("String", $2)
end

# Issue #1379 — `subject !~ pattern` is `Kernel#!~`, `!(subject =~ pattern)`: the same match with the result inverted,
# so its falsey edge is the match edge and its truthy edge the no-match edge. The guard forms read `$1` as the match
# edge's `String` (Ruby: "AB" for each with `line = "ab=c"`, and `["AB"]` for `not_match_next(["ab=c"])`).
def not_match_guard(line)
  return if line !~ /\A(\w+)=/

  key = $1
  key.upcase # NOT-MATCH-1379
end

def not_match_unless(line)
  unless line !~ /\A(\w+)=/
    key = $1
    key.upcase # NOT-MATCH-1379
  end
end

def not_match_next(lines)
  lines.map do |l|
    next if l !~ /\A(\w+)=/

    key = $1
    key.upcase # NOT-MATCH-1379
  end
end

def not_match_or(line)
  return if line !~ /\A(\w+)=/ || (key = $1).empty?

  key.upcase # NOT-MATCH-1379
end

def not_match_regexp_receiver(line)
  return if /\A(\w+)=/ !~ line

  key = $1
  key.upcase # NOT-MATCH-1379
end

NOT_MATCH_KEY = /\A(\w+)=(\d+)?/

def not_match_constant(line)
  return if line !~ NOT_MATCH_KEY

  assert_type("String", $1)
  assert_type("String?", $2)
  key = $1
  key.upcase # NOT-MATCH-1379
end

# The match edge also narrows a local subject to the refinement a whole-string anchored pattern names, as `=~`'s
# does (Ruby: "12" for `not_match_whole_receiver("12")`).
def not_match_whole_receiver(raw)
  digits = String(raw)
  return if digits !~ /\A\d+\z/

  assert_type("decimal-int-string", digits)
end

# A subject that may be nil is refined too: nil never reaches the match edge (Ruby: "12" for
# `not_match_nilable_subject("12")` and `not_match_nilable_argument("12")`).
def not_match_nilable_subject(raw)
  digits = raw ? String(raw) : nil
  return if digits !~ /\A\d+\z/

  assert_type("decimal-int-string", digits)
end

def not_match_nilable_argument(raw)
  digits = raw ? String(raw) : nil
  return if /\A\d+\z/ !~ digits

  assert_type("decimal-int-string", digits)
end

# The refinement names a String, so a Symbol subject keeps its type (Ruby: `:"12"` for `not_match_symbol_subject("12")`).
def not_match_symbol_subject(raw)
  name = String(raw).to_sym
  return if name !~ /\A\d+\z/

  assert_type("Symbol", name)
end

# So does an untyped subject, which may be a Symbol, whichever side of `!~` it is on (Ruby: a Proc for
# `not_match_untyped_subject(:"12")` and `not_match_untyped_argument(:"12")`).
def not_match_untyped_subject(raw)
  return if raw !~ /\A\d+\z/

  assert_type("Dynamic[top]", raw)
  raw.to_proc # NOT-MATCH-1379
end

def not_match_untyped_argument(raw)
  return if /\A\d+\z/ !~ raw

  assert_type("Dynamic[top]", raw)
  raw.to_proc # NOT-MATCH-1379
end

# The no-match edge reads nil only when the receiver is a String or a Symbol: `String#=~` and `Symbol#=~` clear `$~` on
# a failed match (Ruby: nil for `$1` and `$~` in the `if` arm with `raw = "x"`, and "ab" / nil in the `else` arm with
# `raw = "ab=c"`).
def not_match_string_edges(raw)
  line = String(raw)
  if line !~ /\A(\w+)=(\d+)?/
    assert_type("nil", $1)
    assert_type("nil", $~)
  else
    assert_type("String", $1)
    assert_type("String?", $2)
    assert_type("MatchData", $~)
  end
end

def not_match_symbol_edges(raw)
  name = String(raw).to_sym
  if name !~ /\A(\w+)=/
    assert_type("nil", $1)
  else
    assert_type("String", $1)
  end
end

# `NilClass#=~` answers nil and leaves `$~` alone, so a receiver that may be nil — an untyped one included — keeps the
# no-match edge unnarrowed; nil never reaches the match edge (Ruby: "a" in the `if` arm for `not_match_untyped_edges(nil)`
# and `not_match_nilable_edges(nil)`).
def not_match_untyped_edges(line)
  "ab" =~ /(a)/
  if line !~ /\A(\w+)=/
    assert_type("String?", $1)
  else
    assert_type("String", $1)
  end
end

def not_match_nilable_edges(raw)
  line = raw ? String(raw) : nil
  "ab" =~ /(a)/
  if line !~ /\A(\w+)=/
    assert_type("String?", $1)
  else
    assert_type("String", $1)
  end
end

# A match rebinds every match global, the one a `!~` runs included (#1385): after `/(x)(y)/`, `$2` reads unnarrowed
# (Ruby: "ab" and nil for `not_match_in_when("ab=c", "xy")`, and "x" and nil for `not_match_after_match("abc", "x")`).
def not_match_in_when(line, t)
  case t
  when /(x)(y)/
    return if line !~ /\A(\w+)=/

    assert_type("String", $1)
    assert_type("String?", $2)
  end
end

def not_match_after_match(line, t)
  return if line !~ /(a)(b)(c)/ || t !~ /(x)/

  assert_type("String", $1)
  assert_type("String?", $3)
end

# An extended-mode pattern is read without its comments (#3735): `(b)` is in a comment, so `$2` is no group. A
# pattern with an inline `x` toggle is not read, as `=~` declines it; the read stays `String?`.
def not_match_extended(line)
  return if line !~ /(a) # (b)
                    /x

  assert_type("String", $1)
  assert_type("String?", $2)
end

def not_match_inline_extended(line)
  return if line !~ /(a)(?x) # (b)
                    /

  assert_type("String?", $1)
end

# A receiver whose `=~` is defined in Ruby binds `$~` in its own frame, so `!~`'s match edge proves nothing here, nor
# does a safe-navigation `!~` that skipped a nil receiver; an optional group is nil on a successful match, and a match
# between the guard and the read rebinds it (Ruby: NoMethodError on nil for `not_match_custom_receiver`,
# `not_match_safe_navigation(nil)`, `not_match_optional_group("=")` and `not_match_rebound("ab=c", "q")`).
class NotMatchMatcher
  def =~(_other) = 0
end

def not_match_custom_receiver
  return if NotMatchMatcher.new !~ /(z)/

  key = $1
  key.upcase # GENUINE-NIL
end

def not_match_safe_navigation(line)
  return if line&.!~(/\A(\w+)=/)

  key = $1
  key.upcase # GENUINE-NIL
end

def not_match_optional_group(line)
  return if line !~ /\A(\w+)?=/

  key = $1
  key.upcase # GENUINE-NIL
end

def not_match_rebound(line, u)
  return if line !~ /\A(\w+)=/

  u !~ /(z)/
  key = $1
  key.upcase # GENUINE-NIL
end
# Issue #1494 — `=~` gates its edges on the subject as `!~` does. A Symbol subject is not refined to the String an
# anchored pattern names, nor is an untyped one, which may be a Symbol (Ruby: a Proc for `match_symbol_subject("12")`,
# `match_symbol_argument("12")` and `match_untyped_subject(:"12")`).
def match_symbol_subject(raw)
  name = String(raw).to_sym
  return unless name =~ /\A\d+\z/

  assert_type("Symbol", name)
  name.to_proc # MATCH-1494
end

def match_symbol_argument(raw)
  name = String(raw).to_sym
  return unless /\A\d+\z/ =~ name

  assert_type("Symbol", name)
  name.to_proc # MATCH-1494
end

def match_untyped_subject(raw)
  return unless raw =~ /\A\d+\z/

  assert_type("Dynamic[top]", raw)
  raw.to_proc # MATCH-1494
end

# A subject that may be a Symbol keeps its type too; `String#=~` and `Symbol#=~` both set `$~`, so the edges stay
# narrowed (Ruby: a MatchData for `match_string_or_symbol(false, "1")`, nil for `match_string_or_symbol(true, "x")`).
def match_string_or_symbol(flag, raw)
  subject = flag ? String(raw) : String(raw).to_sym
  if subject =~ /\A\d+\z/
    assert_type("String | Symbol", subject)
    assert_type("MatchData", $~)
  else
    assert_type("nil", $~)
  end
end

# A String subject keeps both edges, as does a Regexp receiver, which sets `$~` whatever its argument, `nil` included
# (Ruby: nil for `$1` and `$~` in the `else` arm of each with `raw = nil`).
def match_string_edges(raw)
  line = String(raw)
  if line =~ /(a)/
    assert_type("String", $1)
  else
    assert_type("nil", $1)
    assert_type("nil", $~)
  end
end

def match_regexp_receiver_nilable(raw)
  line = raw ? String(raw) : nil
  "ab" =~ /(a)/
  if /(z)/ =~ line
    assert_type("String", $1)
  else
    assert_type("nil", $1)
  end
end

# `NilClass#=~` answers nil and leaves `$~` alone, so a subject that may be nil, or an untyped one, reaches the
# no-match edge with the previous match bound; nil never reaches the match edge, so it stays narrowed (Ruby: "a" in
# the `else` arm for `match_nilable_subject(nil)` and `match_untyped_edges(nil)`).
def match_nilable_subject(raw)
  "ab" =~ /(a)/
  x = raw ? String(raw) : nil
  if x =~ /(z)/
    assert_type("String", $1)
  else
    assert_type("String?", $1)
  end
end

def match_untyped_edges(line)
  "ab" =~ /(a)/
  if line =~ /(z)/
    assert_type("String", $1)
  else
    assert_type("String?", $1)
  end
end

# The same edges in an `unless`, a ternary and an `&&` operand (Ruby: "a" in each no-match read for `raw = nil`).
def match_nilable_forms(raw)
  "ab" =~ /(a)/
  x = raw ? String(raw) : nil
  assert_type("String?", $1) unless x =~ /(z)/
  x =~ /(z)/ ? assert_type("String", $1) : assert_type("String?", $1)
  x =~ /(z)/ && assert_type("String", $1)
end

# A receiver whose `=~` is defined in Ruby binds `$~` in its own frame, so neither edge says anything about the
# caller's (Ruby: "a" for `$1` on both arms of `match_custom_receiver`).
class MatchMatcher
  def =~(_other) = [0, nil].sample
end

def match_custom_receiver
  "ab" =~ /(a)/
  if MatchMatcher.new =~ /(z)/
    assert_type("String?", $1)
  else
    assert_type("String?", $1)
  end
end

# A project subclass of String matches in the caller's frame as String does, so both edges hold, though the
# refinement, which names a String, leaves it out; a union member with no `=~` (`Integer`, since Ruby 3.2 dropped
# `Object#=~`) never reaches the match edge (Ruby: "A" for `match_string_subclass("a")` and for
# `MatchUnionHolder.new.run` when `@v` is "a" and nil in the `else` arm for `match_string_subclass("b")`).
class MatchSubStr < String
end

def match_string_subclass(raw)
  s = MatchSubStr.new(raw)
  if s =~ /(a)/
    key = $1
    key.upcase # MATCH-1494
  else
    assert_type("nil", $1)
  end
end

def match_string_subclass_refinement(raw)
  s = MatchSubStr.new(raw)
  return unless s =~ /\A\d+\z/

  assert_type("MatchSubStr", s)
end

class MatchUnionHolder
  def run
    @v = rand(2).zero? ? "a" : 1
    return unless @v =~ /(a)/

    key = $1
    key.upcase # MATCH-1494
  end
end

# A safe-navigation `=~` answers nil without matching on a nil receiver, which reaches the no-match edge only
# (Ruby: "A" for `match_safe_navigation("a")`, and "a" in the `else` arm for `match_safe_navigation_edges(nil)`).
def match_safe_navigation(raw)
  x = raw ? String(raw) : nil
  return unless x&.=~(/(a)/)

  key = $1
  key.upcase # MATCH-1494
end

def match_safe_navigation_edges(raw)
  "ab" =~ /(a)/
  x = raw ? String(raw) : nil
  if x&.=~(/(z)/)
    assert_type("String", $1)
  else
    assert_type("String?", $1)
  end
end

# `!~` reads a project String subclass as a String too: `String#=~` clears `$~` on a failed match, so its no-match
# edge binds `$1` to nil (Ruby: nil for `not_match_string_subclass("ab")`).
def not_match_string_subclass(raw)
  "ab" =~ /(a)/
  s = MatchSubStr.new(raw)
  assert_type("nil", $1) if s !~ /(z)/
end

# A `=~` a module gives the receiver's class binds `$~` in that method's frame too, so neither edge holds (Ruby:
# "a" for `$1` on both arms of `match_mixin_receiver("q")`).
module MatchOwnOperator
  def =~(_other) = [0, nil].sample
end

class MatchMixinStr < String
  include MatchOwnOperator
end

def match_mixin_receiver(raw)
  "ab" =~ /(a)/
  if MatchMixinStr.new(raw) =~ /(z)/
    assert_type("String?", $1)
  else
    assert_type("String?", $1)
  end
end

# A String subclass that defines its own `=~` binds `$~` in that method's frame, so neither edge holds (Ruby:
# NoMethodError on nil for `match_custom_string_subclass("a")` whenever that `=~` answers 0).
class MatchCustomStr < String
  def =~(_other) = [0, nil].sample
end

def match_custom_string_subclass(raw)
  s = MatchCustomStr.new(raw)
  return unless s =~ /(a)/

  key = $1
  key.upcase # GENUINE-NIL
end

# Issue #1955 — `match?`, `Regexp#===` and `case`/`when` share `=~`'s gate: a Symbol or untyped subject is not
# narrowed to a String (Ruby: a Proc for each of `whole_match_untyped_subject(:"12")`,
# `whole_match_symbol_subject("12")`, `case_equality_symbol_subject("12")`, `case_when_symbol_subject("12")`,
# `case_equality_untyped_subject(:"12")` and `case_when_untyped_subject(:"12")`).
def whole_match_untyped_subject(raw)
  return unless raw.match?(/\A\d+\z/)

  assert_type("Dynamic[top]", raw)
  raw.to_proc # MATCH-1955
end

def whole_match_symbol_subject(raw)
  name = String(raw).to_sym
  return unless name.match?(/\A\d+\z/)

  assert_type("Symbol", name)
  name.to_proc # MATCH-1955
end

def case_equality_symbol_subject(raw)
  name = String(raw).to_sym
  return unless /\A\d+\z/ === name

  assert_type("Symbol", name)
  name.to_proc # MATCH-1955
end

def case_when_symbol_subject(raw)
  name = String(raw).to_sym
  case name
  when /\A\d+\z/
    assert_type("Symbol", name)
    name.to_proc # MATCH-1955
  end
end

def case_equality_untyped_subject(raw)
  return unless /\A\d+\z/ === raw

  assert_type("Dynamic[top]", raw)
  raw.to_proc # MATCH-1955
end

def case_when_untyped_subject(raw)
  case raw
  when /\A\d+\z/
    assert_type("Dynamic[top]", raw)
    raw.to_proc # MATCH-1955
  end
end

# A String subject is still narrowed: `match?` to the refinement the anchored pattern names, `===` and `when` to
# String.
def whole_match_string_subject(raw)
  s = String(raw)
  assert_type("decimal-int-string", s) if s.match?(/\A\d+\z/)
end

# A `String | nil` receiver is refined too: `nil.match?` raises, so a nil never reaches the truthy edge.
def whole_match_nilable_subject(raw)
  s = raw ? String(raw) : nil
  assert_type("decimal-int-string", s) if s.match?(/\A\d+\z/) # GENUINE-NIL
end

def case_equality_string_subject(raw)
  s = String(raw)
  assert_type("String", s) if /\A\d+\z/ === s
end

# `Regexp#===` answers false for nil, so a `String | nil` subject reads String on the match edge, and keeps its type
# on the no-match edge, which a String that does not match also reaches (Ruby: the `else` arm of
# `case_when_nilable_subject("x")` receives "x").
def case_equality_nilable_subject(raw)
  s = raw ? String(raw) : nil
  if /\A\d+\z/ === s
    assert_type("String", s)
  else
    assert_type("String?", s)
  end
end

def case_when_nilable_subject(raw)
  s = raw ? String(raw) : nil
  case s
  when /\A\d+\z/
    assert_type("String", s)
  else
    assert_type("String?", s)
  end
end

# A `String | Symbol` subject keeps both members on the match edge, and both on the `else` edge; an Integer member,
# which `Regexp#===` never matches, leaves the match edge (Ruby: the `else` arm of `case_when_string_or_integer(true,
# "x")` receives "x").
def case_when_string_or_symbol(flag, raw)
  s = flag ? String(raw) : String(raw).to_sym
  case s
  when /\A\d+\z/
    assert_type("String | Symbol", s)
  else
    assert_type("String | Symbol", s)
  end
end

def case_equality_string_or_symbol(flag, raw)
  s = flag ? String(raw) : String(raw).to_sym
  assert_type("String | Symbol", s) if s.match?(/\A\d+\z/)
  assert_type("String | Symbol", s) if /\A\d+\z/ === s
end

def case_when_string_or_integer(flag, raw)
  s = flag ? String(raw) : 1
  case s
  when /\A\d+\z/
    assert_type("String", s)
  else
    assert_type("1 | String", s)
  end
end

# Issue #2002 — `Regexp#===` converts a subject that defines `to_str`, so the match edge keeps such a member whole, and
# so it does a String subclass and a class no signature declares (the classes here have none; the signature-declared
# rows are in `regexp_to_str_subject/`). Any other member narrows to its String and Symbol parts, an `Object` one
# included. Ruby: `/\A\d+\z/ === ToStrSubject2002.new` is
# true, `case_when_to_str_subject` returns :hit, `/\d/ === StringSubclass2002.new("1")` is true, `/\d/ === 1` and
# `/\d/ === nil` are false.
class ToStrSubject2002
  def to_str = "12"
end

class StringSubclass2002 < String
end

def case_equality_to_str_subject
  c = ToStrSubject2002.new
  assert_type("ToStrSubject2002", c) if /\A\d+\z/ === c
end

def case_when_to_str_subject
  c = ToStrSubject2002.new
  case c
  when /\A\d+\z/
    assert_type("ToStrSubject2002", c)
    :hit
  end
end

def case_when_to_str_or_integer(flag)
  c = flag ? ToStrSubject2002.new : 1
  case c
  when /\A\d+\z/
    assert_type("ToStrSubject2002", c)
  else
    assert_type("1 | ToStrSubject2002", c)
  end
end

def case_equality_to_str_or_nil(flag)
  c = flag ? ToStrSubject2002.new : nil
  assert_type("ToStrSubject2002", c) if /\A\d+\z/ === c
end

def case_equality_string_subclass_subject
  s = StringSubclass2002.new("1")
  assert_type("StringSubclass2002", s) if /\d/ === s
end

def case_when_object_subject
  object = Object.new
  case object
  when /\d/
    assert_type("String | Symbol", object)
  end
end

# A String that does not match reaches the next `when`, so a `when String` after a regex arm is not dead (Ruby: 2 for
# `when_string_after_regex("x")` and `when_string_after_regex_nilable("x")`).
def when_string_after_regex(raw)
  s = String(raw)
  case s
  when /\A\d+\z/ then 1
  when String then 2 # REACHABLE-1955
  end
end

def when_string_after_regex_nilable(raw)
  s = raw ? String(raw) : nil
  case s
  when /\A\d+\z/ then 1
  when String then 2 # REACHABLE-1955
  when nil then 3
  end
end

# Issue #1384 — a call that may re-run a match forgets every numbered global, not only `$1`..`$9`. After the `sub`,
# `$9`, `$10` and `$12` all read `String?` (Ruby: nil for each on "abcdefghijkl".sub(/q/, "")).
def numbered_forgotten_after_sub(s)
  if s =~ /(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)(k)(l)/
    s.sub(/q/, "")
    assert_type("String?", $9)
    assert_type("String?", $10)
    assert_type("String?", $12)
  end
end

# The control: with nothing between the match and the read, `$10` and `$12` keep the match edge's `String`.
def numbered_kept_without_intervening_call(s)
  if s =~ /(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)(k)(l)/
    assert_type("String", $10)
    assert_type("String", $12)
  end
end


# Issue #2443 — `scan`, `gsub`, `gsub!`, `sub` and `sub!` set the caller's `$~` to the current match before every
# yield, with a Regexp or a String pattern, so their block reads a `MatchData` whatever the frame held. erubi's
# idiom: an untyped receiver and an untyped pattern (Ruby: `match_block_erubi("a<%x%>", /<%(.*?)%>/)` and
# `match_block_methods(+"axa")` run without a nil receiver).
def match_block_erubi(input, regexp)
  pos = 0
  input.scan(regexp) do |_code|
    match = Regexp.last_match
    len = match.begin(0) - pos
    pos = match.end(0)
    assert_type("MatchData", Regexp.last_match)
    assert_type("Integer", len)
  end
end

def match_block_methods(str)
  str.gsub(/x/) { m = Regexp.last_match; m.begin(0).to_s }
  str.gsub("x") { m = Regexp.last_match; m.begin(0).to_s }
  str.sub(/x/) { m = Regexp.last_match; m.end(0).to_s }
  str.sub("x") { assert_type("String", $&); assert_type("String", $`); assert_type("String", $'); $~.pre_match }
  str.gsub!(/x/) { m = Regexp.last_match; m.end(0).to_s }
  str.sub!("x") { m = Regexp.last_match; m.end(0).to_s }
  str&.scan(/x/) { assert_type("MatchData", $~) }
end

# The numbered groups read the call's own pattern (#1371): a group every match sets is a `String`, and one a match
# may leave unset reads the RBS `String?` (Ruby: `"ab".scan(/(\w)(\d)?/) { p $2 }` prints nil).
def match_block_groups(str)
  str.scan(/(\w)(\d)?/) do
    second = $2
    assert_type("String", $1)
    assert_type("String", Regexp.last_match(1))
    assert_type("MatchData", Regexp.last_match)
    second.upcase # GENUINE-NIL
  end
end

# After an earlier match in the method, the block still reads its own call's groups, here ones every match sets (Ruby:
# `match_block_prior_group("a1")` and `match_block_prior_group_last_match("a1")` return "A1", and
# `match_block_prior_group_scan("ab1")` returns "ab1").
def match_block_prior_group(str)
  return unless str =~ /(\d+)/

  str.gsub(/(\w)/) { assert_type("String", $1); w = $1; w.upcase }
end

def match_block_prior_group_last_match(str)
  return unless str =~ /(\d+)/

  str.gsub(/(\w)/) { w = Regexp.last_match(1); w.upcase }
end

def match_block_prior_group_scan(str)
  if str =~ /\A(\w+)/
    str.scan(/(\d)/) { w = $1; w.to_sym }
  end
end

# A typed receiver reads the same, its `nil` aside, since a `nil` receiver never runs the block.
def match_block_typed(raw)
  s = raw ? String(raw) : nil
  s&.scan(/(a)/) { assert_type("MatchData", $~) }
  s.scan(/(a)/) { assert_type("MatchData", $~) } # GENUINE-NIL
end

# An implicit-self call keeps the frame-wide entry: its receiver is `self`, which a block entry does not type.
class MatchBlockString2443 < String
  def first_group = gsub(/(x)/) { assert_type("MatchData?", Regexp.last_match) }
end

# Issue #1371 — past the `=~`'s falsey edge the `gsub` block reads its own group, not the edge's nil (Ruby:
# `match_block_stale_edge("ab cd")` returns "Ab Cd").
def match_block_stale_edge(line)
  return if line =~ /^(#)/

  line.gsub(/(\w+)/) { assert_type("String", $1); w = $1; w.capitalize }
end

# Control: a match the body runs rebinds `$~` past the entry (Ruby: nil after the failed match).
def match_block_body_rebinds(str)
  str.scan(/x/) do
    "zz" =~ /q/
    m = Regexp.last_match
    m.begin(0) # GENUINE-NIL
  end
end

# Control: outside any match `Regexp.last_match` stays nilable, and a plain iterator with no match keeps the
# enclosing narrowing (#1358).
def match_block_outside(str, items)
  m = Regexp.last_match
  m.begin(0) # GENUINE-NIL
  return unless str =~ /(\d+)/

  items.each { assert_type("String", $1) }
end

# A receiver known to be something else keeps the frame-wide entry: a method defined in Ruby matches in a frame of its
# own, so its block reads the caller's `$~`, here the guard's (Ruby: `match_block_project_receiver("a12")` returns
# "12", `match_block_project_gsub("a12")` and `match_block_union("a12", false)` return 1, and
# `match_block_pathname("a12", "ab")` returns `Pathname("a1")`).
class MatchBlockTok2443
  def scan(_pattern) = yield
  def gsub(_pattern) = yield
end

def match_block_project_receiver(str)
  return unless str =~ /(\d+)/

  MatchBlockTok2443.new.scan(/(x)/) { w = $1; w.upcase }
end

# Without a match in the frame, the project class's block reads no match either (Ruby: nil).
def match_block_project_unbound
  MatchBlockTok2443.new.scan(/(x)/) { assert_type("MatchData?", Regexp.last_match) }
end

def match_block_project_gsub(str)
  return unless str =~ /(\d+)/

  MatchBlockTok2443.new.gsub(/x/) { m = Regexp.last_match; m.begin(0) }
end

def match_block_pathname(str, path)
  return unless str =~ /(\d+)/

  Pathname.new(path).sub(/(b)/) { m = Regexp.last_match; m.begin(0).to_s }
end

def match_block_union(str, flag)
  return unless str =~ /(\d+)/

  v = flag ? +"abc" : Pathname.new("x")
  v.sub(/(b)/) { m = Regexp.last_match; m.begin(0).to_s }
  1
end

# A project subclass of String is a String (Ruby: `match_block_string_subclass("a")` returns "a").
class MatchBlockStr2443 < String; end

def match_block_string_subclass(raw)
  ms = MatchBlockStr2443.new(raw.to_s)
  ms.scan(/(a)/) { m = Regexp.last_match; m.begin(0) }
end

# Issue #1371 — a block of `scan`, `gsub`, `gsub!`, `sub` or `sub!` does not read a group the enclosing frame
# narrowed: Ruby rebinds `$~` to the call's own match before every yield (Ruby: `own_match_optional_group("a1b")`
# raises NoMethodError on nil, and each `$1` in `own_match_names(+"a1b")` reads nil).
def own_match_optional_group(str)
  return unless str =~ /(\d+)/

  str.gsub(/(a)?b/) { assert_type("String?", $1); w = $1; w.upcase } # GENUINE-NIL
end

def own_match_names(str)
  return unless str =~ /(\d+)/

  str.sub(/(x)?b/) { assert_type("String?", $1); "" }
  return unless str =~ /(\d+)/

  str.scan(/(x)?b/) { assert_type("String?", $1) }
  return unless str =~ /(\d+)/

  str.gsub!(/(x)?b/) { assert_type("String?", $1); "b" }
  return unless str =~ /(\d+)/

  str.sub!(/(x)?b/) { assert_type("String?", $1); "b" }
end

# The typing pass that reads a block's value enters it the same way (Ruby: `own_match_value("a1b")` returns nil).
def own_match_value(str)
  return unless str =~ /(\d+)/

  v = str.scan(/(x)?b/) { break $1 }
  assert_type("Dynamic[top] | String | nil", v)
  v
end

# A group is read as always set only from a regex literal whose source is plain: literals, `.`, anchors, quantifiers,
# `|`, plain and `(?:…)` groups, class escapes and a bracket class with no bracket inside (Ruby: "a" for
# `own_match_plain("a1")`).
def own_match_plain(str)
  return unless str =~ /(\d+)/

  str.gsub(/(?:x|y)?([a-z_]+)(\d){1,2}/) { assert_type("String", $1); assert_type("String", $2); assert_type("String", $+); "" }
  str.sub(/([a-z]+)|(\d)/) { assert_type("String?", $1); assert_type("String?", $2); "" }
end

# `\n`, `\r`, `\t` and a `#` outside the `x` flag are plain too (Ruby: `"a\nb#c".sub(/([^\n]+)\n(\w)#\t?/) { [$1, $2] }`
# reads `["a", "b"]`).
def own_match_plain_escapes(str)
  return unless str =~ /(\d+)/

  str.sub(/([^\n]+)\n(\w)#\t?/) { assert_type("String", $1); assert_type("String", $2); "" }
  str.sub(/\r(a)?/) { assert_type("String?", $1); "" }
end

# Any other pattern vouches for no group, so each reads `String?` even where Ruby always sets it: the group walk
# misreads these forms (#2472, #1476). A nested class, a named group, a lookaround, a quantifier on a quantifier
# (`(a)+{0}`, `(a)+??` and `(a){1}?` match without the group), the `x` flag (`(a) ?` is an optional group there), an
# interpolation, a String, a `%r` literal (its source escapes the delimiter: `%r,(a){\,1}b,` is `/(a){,1}b/`), and a
# variable.
def own_match_declined(str, re)
  return unless str =~ /(\d+)/

  str.sub(/[a[b](c)]/) { assert_type("String?", $1); "" }
  str.sub(/(?<n>a)/) { assert_type("String?", $1); "" }
  str.sub(/(?!(x))(a)/) { assert_type("String?", $1); assert_type("String?", $2); "" }
  str.sub(/(a)+{0}/) { assert_type("String?", $1); "" }
  str.sub(/(a)+??/) { assert_type("String?", $1); "" }
  str.sub(/(a){1}?/) { assert_type("String?", $1); "" }
  str.sub(/(a) # (b)/x) { assert_type("String?", $1); "" }
  str.sub(/(a) ?/x) { assert_type("String?", $1); "" }
  str.sub(/(a)#{str}/) { assert_type("String?", $1); "" }
  str.sub("(a)") { assert_type("String?", $1); assert_type("MatchData", $~); "" }
  str.sub(%r,(a){\,1}b,) { assert_type("String?", $1); "" }
  str.sub(%r{(a)}) { assert_type("String?", $1); "" }
  str.sub(re) { assert_type("String?", $1); "" }
end

# The block form of `grep` runs `pattern === element` in the caller's frame before each yield, so with a regex literal
# its block reads that match; a `grep_v` block runs after a failed one and enters with the globals unbound (Ruby:
# `own_match_grep("a1", ["bc", "x"])` returns `[[nil, "c"]]`, `own_match_grep_v("a1", ["x"])` returns `[nil]`).
def own_match_grep(str, items)
  return unless str =~ /(\d+)/

  items.grep(/(a)?b(c)/) do
    assert_type("String?", $1)
    assert_type("String", $2)
    assert_type("MatchData", $~)
    [$1, $2]
  end
end

# An interpolated literal is a Regexp too, and vouches for no group (Ruby: `own_match_grep_interpolated("a1", ["ac"])`
# returns `[nil]`).
def own_match_grep_interpolated(str, items)
  return unless str =~ /(\d+)/

  items.grep(/(a)?#{str}?c/) { assert_type("String?", $1); assert_type("MatchData", $~); $1 }
end

def own_match_grep_v(str, items)
  return unless str =~ /(\d+)/

  items.grep_v(/(a)b/) { assert_type("String?", $1); assert_type("MatchData?", Regexp.last_match); $1 }
end

def own_match_grep_value(str)
  return unless str =~ /(\d+)/

  assert_type("Array[String?]", ["ab"].grep(/(x)?b/) { $1 })
  return unless str =~ /(\d+)/

  assert_type("Array[String]", ["ab"].grep(/(a)b/) { $1 })
end

# Control: a pattern that is not a regex literal keeps the entry, since its `===` may leave `$~` alone (Ruby:
# `own_match_grep_class("a1", [2])` returns `[3]`).
def own_match_grep_class(str, items)
  return unless str =~ /(\d+)/

  items.grep(Integer) { |i| assert_type("String", $1); w = $1; i + w.to_i }
end

# A receiver whose `grep` the project defines keeps the entry, as a project `scan` does: the method matches, if at
# all, in a frame of its own, so its block reads the caller's `$~` (Ruby: `own_match_project_grep("a1")` returns "1",
# and `own_match_project_grep_unbound` returns nil).
class OwnMatchTok1371
  def grep(_pattern) = yield("x")
  def grep_v(_pattern) = yield("x")
end

def own_match_project_grep(str)
  return unless str =~ /(\d+)/

  OwnMatchTok1371.new.grep(/(x)?/) { assert_type("String", $1); w = $1; w.upcase }
end

def own_match_project_grep_v(str)
  return unless str =~ /(\d+)/

  OwnMatchTok1371.new.grep_v(/(x)/) { assert_type("String", $1) }
end

def own_match_project_grep_unbound
  OwnMatchTok1371.new.grep(/(x)/) { assert_type("String?", $1); assert_type("MatchData?", Regexp.last_match) }
end

# A receiver whose class cannot be resolved, here an anonymous Struct, keeps the entry too.
def own_match_unresolved_grep
  Struct.new(:a).new("a").grep(/(a)/) { assert_type("String?", $1) }
end

# Issue #1371 — a lambda or proc body runs when it is called, so the narrowing where it is written proves nothing
# about the `$~` it reads (Ruby: `closure_stale_lambda("a1", "zy")` returns nil).
def closure_stale_lambda(str, other)
  f = nil
  f = -> { assert_type("String?", $1); $1 } if str =~ /(\d+)/
  other =~ /(x)?y/
  f&.call
end

def closure_forms(str)
  return unless str =~ /(\d+)/

  a = -> { assert_type("String?", $1); assert_type("MatchData?", Regexp.last_match) }
  b = lambda { assert_type("String?", $1) }
  c = proc { assert_type("String?", $1) }
  d = Proc.new { assert_type("String?", $1) }
  e = Kernel.lambda { assert_type("String?", $1) }
  f = -> { w = $1; w.upcase } # GENUINE-NIL
  assert_type("String", $1)
  [a, b, c, d, e, f]
end

# Gap: a `->` literal written as an operand (an argument, a `<<` operand, an array element, a `return` value) is not
# entered, so its body still reads the narrowing where it is written; `proc { }` and `lambda { }` there enter unbound
# (Ruby: `closure_operand_gap("a1", "zy", [])` raises NoMethodError on nil).
def closure_operand_gap(str, other, callbacks)
  callbacks << -> { assert_type("String", $1); w = $1; w.upcase } if str =~ /(\d+)/
  callbacks << proc { assert_type("String?", $1) } if str =~ /(\d+)/
  other =~ /(x)?y/
  callbacks.first&.call
end

# A match the body runs narrows inside it as anywhere else (Ruby: `closure_own_match.call("a1")` returns "1").
def closure_own_match
  ->(s) { s =~ /(\d+)/ ? assert_type("String", $1) : nil }
end

# Controls: a plain iterator's block still reads the enclosing narrowing, and so do the block of a project class that
# only shares `Proc`'s name and a project method named `lambda` on another receiver (Ruby: "1" for
# `ClosurePool1371.entry("a1")`).
module ClosurePool1371
  class Proc
    def self.new = yield
  end

  def self.lambda = yield

  def self.entry(str)
    return unless str =~ /(\d+)/

    Proc.new { assert_type("String", $1) }
    ClosurePool1371.lambda { assert_type("String", $1) }
  end
end

# Issue #3195 — the block of `Enumerator.new` or `Hash.new` runs later too, when the enumerator is read or a key is
# missing, so it reads a narrowed global untyped. #1371 pinned both as `String` here.
def closure_control_other_keepers(str)
  return unless str =~ /(\d+)/

  e = Enumerator.new { |y| assert_type("Dynamic[top]", $1); y << 1 }
  h = Hash.new { |_h, _k| assert_type("Dynamic[top]", $1) }
  [e, h]
end

def closure_control_each(str, items)
  return unless str =~ /(\d+)/

  items.each { assert_type("String", $1); w = $1; w.upcase }
end

# Issue #1475 — `{,n}` permits zero repetitions like `?` and `*`, so a group it quantifies, and any group
# nested inside it, stays `String | nil` on the match edge (Ruby: `"b" =~ /(a){,3}(b)/` leaves
# `$1 == nil`, `$2 == "b"`; `"b" =~ /((a)){,2}/` leaves both nil).
def open_lower_bounded_group(line)
  return unless line =~ /(a){,3}(b)/

  assert_type("String?", $1)
  assert_type("String", $2)
end

def nested_in_open_lower_bounded(line)
  return unless line =~ /((a)){,2}/

  assert_type("String?", $1)
  assert_type("String?", $2)
end

# `{0,n}` and `{0}` read optional as before, while `{1,n}`, `{n}` and `+` still require the group
# (Ruby: `"aab" =~ /(a){1,2}(b)/` leaves `$1 == "a"`, `"aab" =~ /(a){2}(b)/` leaves `$1 == "a"`).
def zero_lower_bounded_group(line)
  return unless line =~ /(a){0,2}(b)/

  assert_type("String?", $1)
  assert_type("String", $2)
end

def exact_zero_bounded_group(line)
  return unless line =~ /(a){0}(b)/

  assert_type("String?", $1)
  assert_type("String", $2)
end

def nonzero_lower_bounded_group(line)
  return unless line =~ /(a){1,2}(b)/

  assert_type("String", $1)
  assert_type("String", $2)
end

def exact_bounded_group(line)
  return unless line =~ /(a){2}(b)/

  assert_type("String", $1)
  assert_type("String", $2)
end

# `{,}` with no digit after the comma is literal braces, not a quantifier, so the group still
# participates (Ruby: `"a{,}b" =~ /(a){,}(b)/` leaves `$1 == "a"`, `$2 == "b"`).
def literal_brace_after_group(line)
  return unless line =~ /(a){,}(b)/

  assert_type("String", $1)
  assert_type("String", $2)
end

# Issue #3195 — an enumerator's generator runs when the enumerator is read, and a hash's default proc on a missing
# key, so the narrowing where either is written does not prove the `$~` it reads, and a narrowed global reads
# untyped there (Ruby: `deferred_stale_enumerator("a1", "zy")` and `deferred_stale_hash("a1", "zy")` return nil).
def deferred_stale_enumerator(str, other)
  e = nil
  e = Enumerator.new { |y| assert_type("Dynamic[top]", $1); y << $1 } if str =~ /(\d+)/
  other =~ /(x)?y/
  e&.first
end

def deferred_stale_hash(str, other)
  h = nil
  h = Hash.new { |_h, _k| assert_type("Dynamic[top]", $1); $1 } if str =~ /(\d+)/
  other =~ /(x)?y/
  h && h[:missing]
end

def deferred_forms(str)
  return unless str =~ /(\d+)/

  a = ::Enumerator.new { |y| assert_type("Dynamic[top]", $1); assert_type("Dynamic[top]", $~); y << 1 }
  b = ::Hash.new { |_h, _k| assert_type("Dynamic[top]", $1) }
  c = Hash.new(capacity: 4) { |_h, _k| assert_type("Dynamic[top]", $&) }
  assert_type("String", $1)
  [a, b, c]
end

# The block often runs in the statement that makes it, where it does read the narrowing, so a copy of a narrowed
# group used there is not reported (Ruby: `["1"]`, "1", "1" and `[:a, "b"]` for `"a1"`, `"a1"`, `"a1"` and `"a=b"`).
def deferred_runs_now_to_a(str)
  return [] unless str =~ /(\d+)/

  Enumerator.new { |y| w = $1; y << w.upcase }.to_a
end

def deferred_runs_now_next(str)
  return unless str =~ /(\d+)/

  e = Enumerator.new { |y| w = $1; y << w.upcase }
  e.next
end

def deferred_runs_now_hash(str)
  return unless str =~ /(\d+)/

  Hash.new { |_h, _k| w = $1; w.upcase }[:k]
end

def deferred_runs_now_pair(str)
  return unless str =~ /(\w+)=(\w+)/

  Enumerator.new do |y|
    k = $1
    v = $2
    y << k.to_sym
    y << v.strip
  end.first(2)
end

# Controls: a block whose own body may match forgets the globals on entry, as any block's does, and a group nothing
# narrowed is unbound, so a copy of either is still reported.
def deferred_body_matches(str)
  return unless str =~ /(\d+)/

  Enumerator.new { |y| w = $1; y << w.upcase; "zz" =~ /(q)/ }.to_a # GENUINE-NIL
end

def deferred_unbound
  Hash.new { |_h, _k| w = $1; w.upcase }[:k] # GENUINE-NIL
end

# A match the block runs narrows inside it as anywhere else, and still rebinds the frame's slot.
def deferred_own_match(str, other)
  return unless str =~ /(\d+)/

  e = Enumerator.new { |y| y << (other =~ /(\d+)/ ? assert_type("String", $1) : nil) }
  assert_type("String?", $1)
  e
end

# Controls: a project class that only shares the name runs its block as its own method does, a receiver that is not
# the literal constant naming the core class (a variable, a subclass, an alias) is not read as that class, and a
# plain iterator's block shares the frame, so each still reads the enclosing narrowing (Ruby: "1" for
# `DeferredPool3195.entry("a1", Array)`).
module DeferredPool3195
  class Enumerator
    def self.new = yield
  end

  class Hash
    def self.new = yield
  end

  def self.entry(str, klass)
    return unless str =~ /(\d+)/

    Enumerator.new { assert_type("String", $1) }
    Hash.new { assert_type("String", $1) }
    klass.new(1) { assert_type("String", $1) }
    [1].each { assert_type("String", $1); w = $1; w.upcase }
  end
end

class DeferredTable3195 < Hash; end
DeferredAlias3195 = Enumerator

def deferred_other_spellings(str)
  return unless str =~ /(\d+)/

  a = DeferredTable3195.new { |_h, _k| assert_type("String", $1) }
  b = DeferredAlias3195.new { |y| assert_type("String", $1); y << 1 }
  c = Object::Enumerator.new { |y| assert_type("String", $1); y << 1 }
  [a, b, c]
end

# Issue #3198 — where a refinement that defines `grep` is in effect, the call may run the refinement's method, which
# matches, if at all, in a frame of its own, or `Enumerable`'s; the refined class is not compared with the receiver.
# The block reads what `Enumerable`'s would bind untyped, so it neither claims a `String` the refined method never
# set (Ruby: nil for `RefinedGrep3198.refined`) nor reports the copy `Enumerable`'s sets (Ruby: `["A"]` for
# `RefinedGrep3198.unrefined(%w[a b])`). The control outside the refinement enters with the call's own match.
module RefinedGrepRange3198
  refine Range do
    def grep(_pattern) = yield("x")
  end
end

def unrefined_grep_control
  (1..3).grep(/(a)/) { assert_type("String", $1) }
end

module RefinedGrep3198
  using RefinedGrepRange3198

  def self.refined
    (1..3).grep(/(a)/) { assert_type("Dynamic[top]", $1); $1 }
  end

  def self.unrefined(items)
    %w[a b].grep(/(a)/) { w = $1; w.upcase }
    items.grep(/(a)/) { w = $1; w.upcase }
  end

  # Controls: a group the pattern does not always set, and any group in a `grep_v` block, is unbound there as it is
  # without the refinement, so a copy of it is still reported.
  def self.optional_group(items)
    items.grep(/(a)?/) { w = $1; w.upcase } # GENUINE-NIL
  end

  def self.inverted(items)
    items.grep_v(/(a)/) { w = $1; w.upcase } # GENUINE-NIL
  end
end

# A group inside a negative lookahead never participates, so it reads nil on the match edge (#1476).
assert_type("nil", $1) if s =~ /(?!(a))(b)/
assert_type("String", $2) if s =~ /(?!(a))(b)/

# Issue #1477 — a guard on `$1` or a back-reference narrows it with no match predicate. The copies below stay
# quiet; the `sub` rebinds `$1`, so that copy still reports.
def guard_narrowed_copy
  s = "abc123"
  s.match(/(\d+)/)
  if $1
    assert_type("String", $1)
    c = $1
    c.upcase # GUARD-1477
  end
  if $&
    assert_type("String", $&)
    d = $&
    d.upcase # GUARD-1477
  end
end

def guard_narrowed_unless(str)
  str.match(/x/)
  return unless $1
  c = $1
  c.upcase # GUARD-1477
end

def guard_rematched
  s = "abc123"
  s.match(/(\d+)/)
  if $1
    s.sub(/x/, "")
    c = $1
    c.upcase # GENUINE-NIL
  end
end

# Issue #1375 — a loop's predicate and body run again after they ran, so a match global the body rebinds reads
# untyped at the head: `String` held on the first pass only, and `String?` would report a copy of it in a loop that
# carries its own match from one pass to the next, `loop_head_carried` below (Ruby: `loop_head_while("a1", %w[q q])` collects "1" on the first pass and nil on
# the second, and so do the `until`, `for` and `begin … end while` forms).
def loop_head_while(str, items)
  out = []
  if str =~ /(\d+)/
    i = 0
    while i < items.size
      out << $1
      assert_type("Dynamic[top]", $1)
      items[i] =~ /(z)/
      i += 1
    end
  end
  out
end

def loop_head_until(str, items)
  out = []
  if str =~ /(\d+)/
    i = 0
    until i >= items.size
      out << $1
      assert_type("Dynamic[top]", $1)
      case items[i]
      when /(z)/ then 1
      end
      i += 1
    end
  end
  out
end

def loop_head_for(str, items)
  out = []
  if str =~ /(\d+)/
    for item in items
      out << $1
      assert_type("Dynamic[top]", $1)
      item =~ /(z)/
    end
  end
  out
end

def loop_head_post_condition(str, items)
  out = []
  if str =~ /(\d+)/
    i = 0
    begin
      out << $1
      assert_type("Dynamic[top]", $1)
      items[i] =~ /(z)/
      i += 1
    end while i < items.size
  end
  out
end

# After a failed match the head read `nil` on every pass, and the `upcase` a later pass runs on the body's own match
# was reported (Ruby: ["Z", "Z"] for `loop_head_after_failed_match("ab", %w[z z z])`, and for the `carried` form
# ["1", "2", "3"] with `"a1", %w[b2 c3 x]`).
def loop_head_after_failed_match(str, items)
  str = "#{str}"
  return if str =~ /(\d+)/

  i = 0
  out = []
  until i >= items.size
    assert_type("Dynamic[top]", $1)
    out << $1.upcase if i > 0 # LOOP-HEAD-1375
    case items[i]
    when /(z)/ then 1
    end
    i += 1
  end
  out
end

def loop_head_carried(str, rest)
  return [] unless str =~ /(\d+)/

  ok = true
  out = []
  while ok
    assert_type("Dynamic[top]", $1)
    group = $1
    out << group.upcase # LOOP-HEAD-1375
    ok = rest.shift =~ /(\d+)/
  end
  out
end

# Controls: a body no pass of which rebinds them keeps the narrowing, and so does one whose only match leaves the
# loop (Ruby: ["1", "1"] for each with `"a1", %w[q q]`).
def loop_head_kept(str, items)
  return [] unless str =~ /(\d+)/

  i = 0
  out = []
  while i < items.size
    assert_type("String", $1)
    out << $1.upcase # LOOP-HEAD-1375
    i += 1
  end
  out
end

def loop_head_kept_past_break(str, items)
  return [] unless str =~ /(\d+)/

  out = []
  for item in items
    assert_type("String", $1)
    out << $1.upcase # LOOP-HEAD-1375
    if item == "z"
      item =~ /(z)/
      break
    end
  end
  out
end

# rubocop:enable Style/PerlBackrefs
