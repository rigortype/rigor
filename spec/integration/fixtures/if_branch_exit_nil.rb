require "rigor/testing"
include Rigor::Testing

# Issue #3118 — after a branch merge where one arm exits, a local that
# only the exiting arm binds is still declared on the surviving path:
# Ruby's parser hoists it, so it reads `nil` there. Rigor reads it as
# `nil` too, not `Dynamic[top]`. A local the surviving path already
# binds keeps that binding. An arm that exits only by a `bot`-typed
# project helper may return (issue #3110), so its local keeps the
# arm's binding beside `nil`. Nothing in this file reports unless the
# line is marked.

def stop_here = raise("x")

# The issue's shape: the then-branch binds `y` and raises.
def then_raises(c)
  if c
    y = 1
    raise "e"
  else
    z = 2
  end
  assert_type("nil", y)
  assert_type("2", z)
end

# The else-branch binds `y` and returns.
def else_returns(c)
  if c
    z = 2
  else
    y = 1
    return
  end
  assert_type("nil", y)
  assert_type("2", z)
end

# A local bound before the if keeps its pre-branch value.
def declared_before(c)
  y = 5
  if c
    y = 1
    raise "e"
  else
    z = 2
  end
  assert_type("5", y)
  assert_type("2", z)
end

# An arm that rebinds a pre-declared local and binds a new one: only
# the new one reads `nil`.
def declared_before_and_new(c)
  y = 5
  if c
    y = 1
    w = 2
    raise "e"
  else
    z = 2
  end
  assert_type("5", y)
  assert_type("nil", w)
  assert_type("2", z)
end

# The then-branch exits with no else.
def then_raises_no_else(c)
  if c
    y = 1
    raise "e"
  end
  assert_type("nil", y)
end

# An `unless` body exits with no else.
def unless_raises(c)
  unless c
    y = 1
    raise "e"
  end
  assert_type("nil", y)
end

# An `unless` else-clause exits.
def unless_else_returns(c)
  unless c
    z = 2
  else
    y = 1
    return
  end
  assert_type("nil", y)
  assert_type("2", z)
end

# `next` exits the block pass.
def next_in_block(c)
  [1].each do
    if c
      y = 1
      next
    else
    end
    assert_type("nil", y)
  end
end

# A ternary is an `if` node.
def ternary(c)
  x = (c ? (y = 1; raise) : 2)
  assert_type("nil", y)
  assert_type("2", x)
end

# A `case` clause exits beside a live else.
def case_when_raises(c)
  case c
  when 1 then y = 1; raise
  else z = 2
  end
  assert_type("nil", y)
  assert_type("2", z)
end

# A multi-assign in the exiting branch.
def multi_assign(c)
  if c
    a, y = 1, 2
    raise
  else
    z = 2
  end
  assert_type("nil", y)
  assert_type("nil", a)
  assert_type("2", z)
end

# An `||=` in the exiting branch.
def or_assign(c)
  if c
    y ||= 1
    raise
  else
    z = 2
  end
  assert_type("nil", y)
  assert_type("2", z)
end

# An arm ending in a `bot`-typed project helper may still return
# (issue #3110), so `y` keeps its binding beside `nil`.
def bot_helper_no_else(c)
  if c
    y = 1
    stop_here
  end
  assert_type("1?", y)
end

# The same beside a `case` else.
def bot_helper_case(c)
  case c
  when 1 then y = 1; stop_here
  else z = 2
  end
  assert_type("1?", y)
  assert_type("2", z)
end

# A `retry` inside a `def` nested in a rescue clause belongs to that
# def's frame, so the outer `begin` cannot retry and `y` reads `nil`.
def retry_in_nested_def(c)
  begin
    if c
      y = 1
      return
    end
    assert_type("nil", y)
  rescue ArgumentError
    def nested_retry
      yield
    rescue ArgumentError
      retry
    end
  end
end
