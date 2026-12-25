# rubocop:disable Style/SpecialGlobalVars, Style/WhileUntilModifier, Lint/Loop, Lint/LiteralAsCondition, Lint/UselessAssignment
require "rigor/testing"

# Issues #1497 and #1458 — the edges a `while` / `until` loop is entered and left by. A post-condition loop
# (`begin … end while`) runs its body once before the condition is tested, so its body is entered from the scope
# before the loop as well as on the continue edge. A loop whose condition cannot be falsey (`while true`, `while
# readline`) leaves only through a `break`, so the scope after it joins its `break`s alone. Each comment gives what
# Ruby 4.0 answers; FIRES-<rule> marks the one report a line earns, and every other line is quiet. The file mixes
# nothing into `main`, which would decline its implicit-self `readline` (`lastline_implicit_self.rb`).

# The first pass reads `x` as 1 (Ruby: prints 1 once). After the loop Ruby has 2; the exit edge still narrows a join
# that holds the pre-loop 1.
def post_condition_first_pass
  x = 1
  begin
    Rigor::Testing.assert_type("1", x)
    x = 2
  end while x.nil?
  Rigor::Testing.assert_type("1 | 2", x)
end

# The body runs three times (Ruby: 0, 1, 2 at the top of the body, then 3 after the loop); `y` is set on the first.
def post_condition_counter
  i = 0
  begin
    Rigor::Testing.assert_type("0 | 1 | 2", i)
    i += 1
    y ||= 0
  end until i > 2
  Rigor::Testing.assert_type("Integer[3..]", i)
end

# No match has run on the first pass, so `$1` is nil there (Ruby: NoMethodError on `upcase`).
def post_condition_match_until(line)
  begin
    key = $1
    key.upcase # FIRES-call.possible-nil-receiver
    line = line.tr("a", "b")
  end until line !~ /(a)/
end

def post_condition_match_while(line)
  begin
    key = $1
    key.upcase # FIRES-call.possible-nil-receiver
    line = line.tr("a", "b")
  end while line =~ /(a)/
end

# Control: a match before the loop holds on the first pass too (Ruby with "aa": "A" twice).
def post_condition_match_guarded(line)
  line =~ /(a)/ or return
  begin
    key = $1
    key.upcase
  end while (line = line.sub("a", "")) =~ /(a)/
end

# A body that rebinds no local is evaluated once, from the join of both entries (Ruby with "a\n": 0, then "a\n").
def post_condition_single_pass
  line = 0
  begin
    Rigor::Testing.assert_type("0 | String", line)
  end while (line = gets)
end

# A `next` returns to the condition, which still ends the loop (Ruby: 3).
def post_condition_next
  i = 0
  begin
    i += 1
    next if i < 3
  end while i < 3
  Rigor::Testing.assert_type("Integer[3..]", i)
end

# `while true` leaves through its `break` alone (Ruby: "s").
def endless_break
  x = nil
  while true
    x = "s"
    break
  end
  Rigor::Testing.assert_type("\"s\"", x)
  x.upcase
end

# The same for `until false` (Ruby: 1): the fall-through `x = "s"` never leaves the loop.
def endless_until_break
  x = nil
  until false
    x = 1
    break if rand > 0.5
    x = "s"
  end
  Rigor::Testing.assert_type("1", x)
end

# Issue #4090 — a local the body binds first is bound past the loop when every `break` binds it. It keeps the loop's
# values, since a pass's entry does not carry what an earlier iteration stored and its `break` scope would miss them,
# and loses `nil`. Ruby reaches `z` as `nil` in the first row below when the first `rand` is above 0.5.
def endless_break_body_first
  while true
    y = 1
    break if rand > 0.5
    z = 2
  end
  Rigor::Testing.assert_type("1", y)
  y + 1
  Rigor::Testing.assert_type("2?", z)
end

# Ruby: 3. The `break` is reached only on a later pass.
def endless_break_body_first_counter
  until false
    n ||= 0
    n += 1
    break if n > 2
  end
  Rigor::Testing.assert_type("Dynamic[top]", n)
  n + 1
end

# The retry idiom (Ruby: the value `c` answers).
def endless_break_body_first_retry(c)
  while true
    begin
      conn = c.fetch(0).to_s
      break
    rescue IndexError
      next
    end
  end
  conn.upcase
end

# Ruby: nil when `c` answers true. The `break` is reached with `y` unbound.
def endless_break_before_write(c)
  while true
    break if c
    y = 1
    break
  end
  Rigor::Testing.assert_type("1?", y)
  y + 1 # FIRES-call.possible-nil-receiver
end

# Ruby: nil when `c.call` raises, since the `break` in `ensure` swallows the exception before the write.
def endless_break_in_ensure(c)
  while true
    begin
      c.call
      y = 1
    ensure
      break
    end
  end
  Rigor::Testing.assert_type("Dynamic[top]", y)
end

# Issue #4158 — past a loop with a `break` in an `ensure`, every name the loop writes is untyped: the scope that
# `break` carries does not say which state of the protected body the name is in. Ruby: "a" when `c.call` raises.
def endless_break_in_ensure_rebound(c)
  y = "a"
  kept = "k"
  while true
    begin
      c.call
      y = 1
    ensure
      break
    end
  end
  Rigor::Testing.assert_type("Dynamic[top]", y)
  Rigor::Testing.assert_type('"k"', kept)
  puts "kept" if y == "a"
end

# Ruby: "a", for an instance variable and for a name bound outside an enclosing `begin`.
def endless_break_in_ensure_ivar(c)
  @y = "a"
  while true
    begin
      c.call
      @y = 1
    ensure
      break
    end
  end
  Rigor::Testing.assert_type("Dynamic[top]", @y)
  puts "kept" if @y == "a"
end

def endless_break_in_ensure_nested(c)
  y = "a"
  begin
    while true
      begin
        begin
          c.call
          y = 1
        ensure
          break
        end
      rescue IndexError
      end
    end
  end
  Rigor::Testing.assert_type("Dynamic[top]", y)
  puts "kept" if y == "a"
end

# The state at the protected body's entry, which Ruby holds when `c.call` raises.
def endless_break_in_ensure_entry_state(c)
  state = :init
  while true
    state = :running
    begin
      c.call
      state = :done
    ensure
      break
    end
  end
  puts "kept" if state == :running
end

def endless_break_in_ensure_entry_compound(c)
  n = 0
  while true
    n += 10
    begin
      c.call
      n += 1
    ensure
      break
    end
  end
  puts "kept" if n == 10
end

def endless_break_in_ensure_entry_ivar(c)
  @state = :init
  while true
    @state = :running
    begin
      c.call
      @state = :done
    ensure
      break
    end
  end
  puts "kept" if @state == :running
end

def endless_break_in_ensure_entry_rewrite(c)
  y = 1
  while true
    y = "b"
    begin
      c.call
      y = 1
    ensure
      break
    end
  end
  puts "kept" if y == "b"
end

# A loop that writes only a global runs no rebind fixpoint. Ruby: "a".
def endless_break_in_ensure_global(c)
  $loop_ensure_y = "a"
  while true
    begin
      c.call
      $loop_ensure_y = 1
    ensure
      break
    end
  end
  Rigor::Testing.assert_type("Dynamic[top]", $loop_ensure_y)
  puts "kept" if $loop_ensure_y == "a"
end

class LoopEnsureClassVariable
  def self.run(c)
    @@y = "a"
    while true
      begin
        c.call
        @@y = 1
      ensure
        break
      end
    end
    Rigor::Testing.assert_type("Dynamic[top]", @@y)
    puts "kept" if @@y == "a"
  end
end

# A condition that can be falsey leaves on its natural exit too, so no floor (Ruby with `d.call` false: "a").
def endless_break_in_ensure_of_a_conditional_loop(c, d)
  $loop_cond_y = "a"
  while d.call
    begin
      c.call
      $loop_cond_y = 1
    ensure
      break
    end
  end
  Rigor::Testing.assert_type("1 | Dynamic[top]", $loop_cond_y)
end

# An endless loop with no `break` in an `ensure` is left as it was (Ruby: 1).
def endless_break_writing_only_a_global(c)
  $loop_plain_y = "a"
  while true
    c.call
    $loop_plain_y = 1
    break
  end
  Rigor::Testing.assert_type('"a" | 1', $loop_plain_y)
end

# Compound and multiple writes are writes (Ruby: 0 and "a", "b" when `c.call` raises).
def endless_break_in_ensure_compound_and_multiple(c)
  n = 0
  a = "a"
  b = "b"
  while true
    begin
      c.call
      n += 1
      a, b = 1, 2
    ensure
      break
    end
  end
  Rigor::Testing.assert_type("Dynamic[top]", n)
  Rigor::Testing.assert_type("Dynamic[top]", a)
  Rigor::Testing.assert_type("Dynamic[top]", b)
end

# A reflective write with an unnameable target may write any instance variable.
def endless_break_in_ensure_reflective(c, name)
  @z = "a"
  while true
    begin
      c.call
      instance_variable_set(name, 1)
    ensure
      break
    end
  end
  Rigor::Testing.assert_type("Dynamic[top]", @z)
end

# Ruby: 1 for each. A `break` in an `ensure` under a block, a lambda or a nested loop's body leaves that construct,
# so the arms still decide.
def endless_break_in_ensure_of_a_nested_construct(d)
  y = "a"
  w = "a"
  v = "a"
  u = "a"
  while true
    begin
      y = 1
    ensure
      [1].each do
        break
      end
    end
    break
  end
  while true
    begin
      w = 1
    ensure
      -> { break }.call
    end
    break
  end
  while true
    begin
      v = 1
    ensure
      for item in [1]
        break
      end
    end
    break
  end
  while true
    begin
      u = 1
    ensure
      while d
        break
      end
    end
    break
  end
  Rigor::Testing.assert_type("1", y)
  Rigor::Testing.assert_type("1", w)
  Rigor::Testing.assert_type("1", v)
  Rigor::Testing.assert_type("1", u)
end

# Issue #4163 — a name bound before the loop, whose recorded arm misses what the silent `break` leaves. Ruby: puts
# "none".
class LoopStopFlagRebound
  def run_until(jobs)
    @stop = false
    last = nil
    until false
      break if @stop

      job = jobs.shift
      if job
        handle(job)
        next
      end
      last = 1
      break
    end
    Rigor::Testing.assert_type("Dynamic[top]", last)
    puts "none" unless last
  end

  def handle(_job)
    @stop = true
  end
end

# A global and a class variable flag (Ruby: "none" for both).
def endless_break_global_flag
  $loop_stop = false
  y = nil
  while true
    break if $loop_stop
    set_loop_stop
    next if $loop_stop
    y = 1
    break
  end
  puts "none" unless y
end

def set_loop_stop = ($loop_stop = true)

class LoopClassFlag
  def self.tick = (@@stop = true)

  def self.run
    @@stop = false
    y = nil
    while true
      break if @@stop
      tick
      next if @@stop
      y = 1
      break
    end
    puts "none" unless y
  end
end

# The silent `break` leaves with what the body wrote before it, which neither the pre-loop value nor the recorded arm
# holds (Ruby: "b"), so no join answers for it. The same when no other `break` records an arm.
class LoopStopFlagMidBody
  def run
    @stop = false
    y = nil
    while true
      y = "b"
      break if @stop
      y = 1
      stop
      break if done?
    end
    Rigor::Testing.assert_type("Dynamic[top]", y)
    puts "b" if y == "b"
  end

  def only_silent
    @stop = false
    y = nil
    while true
      y = "b"
      break if @stop
      y = 1
      stop
    end
    Rigor::Testing.assert_type("Dynamic[top]", y)
    puts "b" if y == "b"
  end

  def stop = (@stop = true)
  def done? = false
end

# A loop that writes only a global or a class variable runs no fixpoint; a silent `break` floors it too.
# Ruby: "b" with `flag` false (the stop flag's `break`), 1 with it true — never "a".
class LoopStopFlagNonLocalOnly
  def initialize
    @stop = false
  end

  def global_only(flag)
    @stop = false
    $stop_only_y = "a"
    while true
      $stop_only_y = "b"
      break if @stop
      stop
      $stop_only_y = 1
      break if flag
    end
    Rigor::Testing.assert_type("Dynamic[top]", $stop_only_y)
    puts "b" if $stop_only_y == "b"
  end

  # Ruby: "b" with `flag` false, 1 with it true.
  def class_variable_only(flag)
    @stop = false
    @@stop_only_y = "a"
    while true
      @@stop_only_y = "b"
      break if @stop
      stop
      @@stop_only_y = 1
      break if flag
    end
    Rigor::Testing.assert_type("Dynamic[top]", @@stop_only_y)
    puts "b" if @@stop_only_y == "b"
  end

  # Ruby: "b" with `finished` false. The loop's locals are written before it, not by it.
  def class_variable_written_mid_body(finished)
    @stop = false
    @@stop_mid_y = nil
    while true
      @@stop_mid_y = "b"
      break if @stop
      stop
      @@stop_mid_y = 1
      break if finished
    end
    Rigor::Testing.assert_type("Dynamic[top]", @@stop_mid_y)
    puts "b" if @@stop_mid_y == "b"
  end

  def stop = @stop = true
end

# A `break` in a nested loop's predicate leaves that loop, but the engine does not follow it (issue #4287), so the
# enclosing endless loop floors what it writes. Ruby: 1, so the report the line below earned is lost.
def endless_break_in_a_nested_loop_predicate(c)
  y = nil
  while true
    y = "b"
    while (break if c; false)
    end
    y = 1
    break
  end
  Rigor::Testing.assert_type("Dynamic[top]", y)
  puts "b" if y == "b"
end

# Here the `break` skips a write of the predicate. Ruby with `c` true: "b", else 2.
def endless_nested_predicate_break_skips_its_write(c)
  y = nil
  while true
    y = "b"
    while (break if c; y = 2; false)
    end
    break
  end
  Rigor::Testing.assert_type("Dynamic[top]", y)
  puts "b" if y == "b"
end

# The same in an `ensure`, `while` and `until`, writing only a global, and with a `rescue` (Ruby with `c` true: "b",
# and 1 for the `rescue` form, whose earlier writes `c` does not undo).
def endless_nested_predicate_break_in_ensure(c, d)
  y = nil
  while true
    begin
      y = "b"
      d.call
    ensure
      while (break if c; y = 2; false)
      end
    end
    break
  end
  Rigor::Testing.assert_type("Dynamic[top]", y)
  puts "b" if y == "b"
end

def endless_nested_until_predicate_break_in_ensure(c, d)
  y = nil
  while true
    begin
      y = "b"
      d.call
    ensure
      until (break if c; y = 2; true)
      end
    end
    break
  end
  Rigor::Testing.assert_type("Dynamic[top]", y)
  puts "b" if y == "b"
end

def endless_nested_predicate_break_in_ensure_global(c, d)
  $nested_pred_y = "a"
  while true
    begin
      $nested_pred_y = "b"
      d.call
    ensure
      while (break if c; $nested_pred_y = 2; false)
      end
    end
    break
  end
  Rigor::Testing.assert_type("Dynamic[top]", $nested_pred_y)
  puts "b" if $nested_pred_y == "b"
end

def endless_nested_predicate_break_in_ensure_with_rescue(c, d)
  y = nil
  while true
    begin
      y = "b"
      raise "x" if d.call
      y = 1
    rescue
      y = :r
    ensure
      while (break if c; y = 2; false)
      end
    end
    break
  end
  Rigor::Testing.assert_type("Dynamic[top]", y)
  puts "one" if y == 1
end

# A `break` under a nested `until`'s body is that loop's own (Ruby: 1).
def endless_break_in_a_nested_until_body(d)
  y = nil
  while true
    y = "b"
    until d.call
      break
    end
    y = 1
    break
  end
  Rigor::Testing.assert_type("1", y)
end

# The only `break` is in a `for` collection, which the loop does not list as its own (Ruby with `c`: nil).
def endless_only_break_in_for_collection(c)
  y = nil
  while true
    for item in (c ? break : [1])
    end
    y = 1
    c = true
  end
  Rigor::Testing.assert_type("Dynamic[top]", y)
  puts "one" if y == 1
end

# Issues #4090 and #4163 — past a loop with a `break` that records no scope, every name the loop writes is untyped,
# since nothing says what that `break` leaves bound. Here `@stop` folds to `false`, but the helper sets it and the
# first `break` is taken. Ruby: puts "none".
class LoopStopFlag
  def run_until(jobs)
    @stop = false
    until false
      break if @stop

      job = jobs.shift
      if job
        handle(job)
        next
      end
      last = 1
      break
    end
    Rigor::Testing.assert_type("Dynamic[top]", last)
    puts "none" unless last
  end

  def handle(_job)
    @stop = true
  end
end

# The same for a `break` in an operand position that is typed without being evaluated (Ruby with `c`: nil).
def endless_break_in_interpolation(c)
  while true
    /#{break if c}/
    y = 1
    break
  end
  Rigor::Testing.assert_type("Dynamic[top]", y)
  puts "none" unless y
end

# And for a `break` in a `for` collection or a `class <<` operand, which targets this loop (Ruby with `c`: nil).
def endless_break_in_for_collection(c)
  while true
    for item in (c ? break : [1])
    end
    y = 1
    break
  end
  Rigor::Testing.assert_type("Dynamic[top]", y)
  puts "none" unless y
end

def endless_break_in_singleton_operand(c)
  while true
    class << (c ? break : +"")
    end
    y = 1
    break
  end
  Rigor::Testing.assert_type("Dynamic[top]", y)
  puts "none" unless y
end

# A `break` of a nested loop, a block or a lambda is not this loop's, so `y` still loses its `nil`
# (Ruby: 1).
def endless_break_beside_inner_breaks(c)
  while true
    while c
      break
    end
    [1].each { break }
    ->(x) { break x }
    y = 1
    break
  end
  Rigor::Testing.assert_type("1", y)
  y + 1
end

# `c1` and `c2` stand for calls whose answers vary by pass. Ruby: 2 when each answers false, then true.
def back_edge_unless(c1, c2)
  while true
    y = 1 unless c1
    break if c2
    y = 2
  end
  Rigor::Testing.assert_type("1 | 2 | nil", y)
  puts "two" if y == 2
end

# Ruby: false when `c1` answers true, true, then false and `c2` false, then true.
def back_edge_flag(c1, c2)
  while true
    seen = true if c1
    break if c2
    seen = false if c1
  end
  Rigor::Testing.assert_type("bool?", seen)
  puts "unseen" if seen == false
end

# Ruby: :b when `c1` answers false and `c2` false, then true.
def back_edge_mode(c1, c2)
  while true
    if c1
      mode = :a
    end
    break if c2
    mode = :b
  end
  Rigor::Testing.assert_type(":a | :b | nil", mode)
  puts "b" if mode == :b
end

# Ruby with "x\n\n": :body.
def back_edge_readline
  while (line = $stdin.readline)
    kind = :header if line.start_with?("#")
    break if line.strip.empty?
    kind = :body
  end
  Rigor::Testing.assert_type(":body | :header | nil", kind)
  puts "body" if kind == :body
rescue EOFError
  nil
end

# Ruby: 2 when `c` answers false, then true.
def back_edge_or_write(c)
  while true
    first ||= 1
    break if c
    first = 2
  end
  Rigor::Testing.assert_type("1 | 2 | Dynamic[top]", first)
  puts "two" if first == 2
end

# An instance variable the body rebinds takes its `break` arms as a local does (Ruby: "s"), and keeps the join when
# the `break` comes before the write (Ruby with `c` true: nil).
class LoopIvar
  def fill
    @x = nil
    while true
      @x = "s"
      break
    end
    Rigor::Testing.assert_type("\"s\"", @x)
  end

  def fill_late(c)
    @x = nil
    while true
      break if c
      @x = "s"
    end
    Rigor::Testing.assert_type("\"s\"?", @x)
  end
end

# A name the fixpoint floors keeps its floor (Ruby: a nested Array).
def endless_break_floor
  a = []
  while true
    a = [a]
    break if rand > 0.5
  end
  Rigor::Testing.assert_type("Dynamic[top]", a)
end

# `Kernel#readline` raises `EOFError` rather than answer nil, on implicit `self`, `self.`, `$stdin` or as a local
# write's value (Ruby with "a\nbx\n": "s", "bx", "a").
def readline_break
  x = nil
  while readline
    x = "s"
    break
  end
  x.chomp
rescue EOFError
  nil
end

def stdin_readline_break
  x = nil
  while $stdin.readline
    x = $_
    break if x.start_with?("b")
  end
  x.chomp
rescue EOFError
  nil
end

def self_readline_break
  x = nil
  while self.readline
    x = $_
    break
  end
  x.chomp
rescue EOFError
  nil
end

def readline_write_break
  x = nil
  while (line = readline)
    x = line
    break
  end
  Rigor::Testing.assert_type("String", x)
rescue EOFError
  nil
end

# Controls: a condition that can be falsey still leaves on its natural exit (Ruby at end of input: nil), and so do an
# `until readline`, which leaves on the first line (Ruby: nil), and a safe-navigation reader, which answers nil when
# its receiver is.
def gets_break
  x = nil
  while gets
    x = "s"
    break
  end
  Rigor::Testing.assert_type("\"s\"?", x)
end

def variable_break(cond)
  x = nil
  while cond
    x = "s"
    break
  end
  Rigor::Testing.assert_type("\"s\"?", x)
end

def until_readline_break
  x = nil
  until readline
    x = "s"
    break
  end
  Rigor::Testing.assert_type("\"s\"?", x)
rescue EOFError
  nil
end

def safe_navigation_readline_break
  x = nil
  while $stdin&.readline
    x = "s"
    break
  end
  Rigor::Testing.assert_type("\"s\"?", x)
rescue EOFError
  nil
end

# Control: with no `break` the loop only returns or raises, and the scope after it is left as the join rather than
# made unreachable (Ruby never reaches the last line).
def endless_without_break
  x = nil
  while true
    x = "s"
    return x if rand > 0.5
  end
  Rigor::Testing.assert_type("\"s\"?", x)
end
