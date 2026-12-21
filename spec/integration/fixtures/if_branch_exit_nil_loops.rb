require "rigor/testing"
include Rigor::Testing

# Issue #3118 — a local only an exiting arm binds reads `nil` after the
# merge only when the merge cannot run again with that binding still in
# place. Ruby's locals persist across a `while` / `until` / `for` pass
# and across a `begin` that `retry`s, so inside one a later pass reads
# the value an earlier pass's exiting arm bound. Every method here is a
# correct program that Ruby runs without error: nothing reports unless
# the line is marked.

# `next` in a `while`: the second pass reads the first pass's header.
def while_next(lines)
  out = []
  while (line = lines.shift)
    if line.start_with?("#")
      header = line
      next
    end
    out << header.upcase
  end
  out
end

# The same with `unless`.
def while_unless_next(lines)
  out = []
  while (line = lines.shift)
    unless line.start_with?("-")
      header = line
      next
    end
    out << header.upcase
  end
  out
end

# `next` in an `until`, from a `case` / `when` arm.
def until_case_next(lines)
  out = []
  until lines.empty?
    line = lines.shift
    case line
    when /\A#/ then header = line; next
    else nil
    end
    out << header.upcase
  end
  out
end

# `next` in a `for`.
def for_next(lines)
  out = []
  for line in lines
    if line.start_with?("#")
      header = line
      next
    end
    out << header.upcase
  end
  out
end

# `raise` caught by a `rescue` that `retry`s.
def raise_retry
  tries = 0
  begin
    tries += 1
    if tries == 1
      header = "#h"
      raise "again"
    end
    header.upcase
  rescue RuntimeError
    retry
  end
end

# `raise` caught by a `begin` / `rescue` inside the `while` body.
def while_rescue(lines)
  out = []
  while (line = lines.shift)
    begin
      if line.start_with?("#")
        header = line
        raise "skip"
      end
      out << header.upcase
    rescue RuntimeError
      nil
    end
  end
  out
end

# `break` out of an inner `while` inside an outer one.
def nested_while_break(rows)
  out = []
  while (row = rows.shift)
    while row
      if row.start_with?("#")
        header = row
        break
      end
      out << header.upcase
      break
    end
  end
  out
end

# A ternary arm inside a `while`.
def while_ternary(lines)
  out = []
  while (line = lines.shift)
    line.start_with?("#") ? (header = line; next) : nil
    out << header.upcase
  end
  out
end

# `begin … end while`.
def begin_end_while(lines)
  out = []
  begin
    line = lines.shift
    if line.start_with?("#")
      header = line
      next
    end
    out << header.upcase
  end while lines.any?
  out
end

# A later read after a guarded one.
def while_later_read(lines)
  out = []
  while (line = lines.shift)
    if line.start_with?("#")
      header = line
      next
    end
    out << header.upcase if header
    out << header.size
  end
  out
end

# Control: the same arm outside any loop reads `nil`.
def straight_control(line)
  if line.start_with?("#")
    header = line
    return
  end
  assert_type("nil", header)
end

# A `def` inside nothing is a fresh frame, even when an earlier method
# looped.
def straight_after_loop(lines, line)
  while lines.shift
    nil
  end
  if line.start_with?("#")
    header = line
    raise "e"
  end
  assert_type("nil", header)
end

# The `for … break` search: `found` is nil when nothing matches, as in
# Ruby, but the `if` sits in a loop, so `found` is not bound to `nil`
# after it and the read after the loop does not report, as on the base.
def for_break_search(items, wanted)
  for item in items
    if item == wanted
      found = "s"
      break
    end
  end
  found.upcase
end

# `redo` re-runs a block body with its locals kept: here a `rescue`
# catches the arm's `raise` and redoes the pass. A guard: the engine
# already reads `header` untyped here without the `redo` region rule.
def block_redo(lines)
  tries = 0
  lines.each do |line|
    tries += 1
    begin
      if tries == 1
        header = line
        raise "again"
      end
      return header.upcase
    rescue RuntimeError
      redo
    end
  end
end

# A `def` inside a loop is a fresh frame: its own `if` reads `nil`.
until defined?(LoopDefined)
  class LoopDefined
    def straight(line)
      if line.start_with?("#")
        header = line
        raise "e"
      end
      assert_type("nil", header)
    end
  end
end

# Issue #3118 — inside a block, a name whose write resolves to the
# enclosing frame keeps its value across the block's calls, as across a
# loop's passes. Each frame local below is declared but left unbound
# before the block, and an exiting arm inside the block binds it: a
# later call reads the earlier call's value.
def block_frame_if_false(items)
  if false
    last = "z" # DEAD-BRANCH
  end
  items.map do |it|
    if it == 1
      last = "s"
      next
    end
    last.upcase
  end
end

def block_frame_modifier_false(items)
  last = "z" if false # DEAD-BRANCH
  items.map do |it|
    if it == 1
      last = "s"
      next
    end
    last.upcase
  end
end

FOLDED = false
def block_frame_folded(items)
  if FOLDED # FOLDED-CONDITION
    last = "z"
  end
  items.map do |it|
    if it == 1
      last = "s"
      next
    end
    last.upcase
  end
end

def block_frame_defined(items)
  defined?(last = 1)
  items.map do |it|
    if it == 1
      last = "s"
      next
    end
    last.upcase
  end
end

def block_frame_unless_nil(items)
  unless nil
    nil
  else # DEAD-BRANCH
    last = "z"
  end
  items.map do |it|
    if it == 1
      last = "s"
      next
    end
    last.upcase
  end
end

def block_frame_retry(items)
  tries = 0
  begin
    tries += 1
    if tries == 1
      last = "z"
      raise "again"
    end
  rescue RuntimeError
    retry
  end
  items.map do |it|
    if it == 1
      last = "s"
      next
    end
    last.upcase
  end
end

# Control: a name the block itself binds first is fresh on each call,
# so it reads `nil` after the exiting arm.
def block_local_control(items)
  items.map do |it|
    if it == 1
      own = "s"
      next
    end
    assert_type("nil", own)
  end
end
