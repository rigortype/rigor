require "rigor/testing"
include Rigor::Testing

# Issue #4094 — a `h[k] ||= default` narrowing is a claim about the object `h` holds, so it must end when code the
# call site does not spell may write that object: a write through an alias, a hand-off that is no borrow, a closure
# that captured it, a method on `self` that reaches it through an instance variable. The slot then reads gradual,
# never the declared value type, so no nil report appears where the slot was never cleared. A call proven to leave the
# object alone (`puts h`, `h.size`, `h.key?(:k)`) keeps the narrowing. Each read below that says `Dynamic[top]` holds
# something other than `0` in Ruby; each read of `0` holds `0`.

class Writer
  def self.write(x) = x[:k] = 1
  def run(x) = x[:k] += 1
end

def write_it(x) = x[:k] = 1
def write_and_ask(x) = (x[:k] = 1) && rand < 2
def write_kw(k:) = k[:k] = 1
def run_it(l) = l.call
def bump_x = @x[:k] += 1
def take_all(*, **) = nil

def alias_made_after_the_narrowing
  h = {}
  h[:k] ||= 0
  g = h
  g[:k] += 1
  assert_type("Dynamic[top]", h[:k])
end

def alias_made_before_the_narrowing
  h = {}
  g = h
  h[:k] ||= 0
  g[:k] += 1
  assert_type("Dynamic[top]", h[:k])
end

def alias_cleared
  h = {}
  h[:k] ||= 0
  g = h
  g.clear
  assert_type("Dynamic[top]", h[:k])
end

def alias_handed_on
  h = {}
  h[:k] ||= 0
  g = h
  write_it(g)
  assert_type("Dynamic[top]", h[:k])
end

def held_in_an_ivar
  h = {}
  h[:k] ||= 0
  @x = h
  bump_x
  assert_type("Dynamic[top]", h[:k])
end

def held_in_an_array
  h = {}
  h[:k] ||= 0
  arr = [h]
  arr[0][:k] = 1
  assert_type("Dynamic[top]", h[:k])
end

def held_in_a_hash
  h = {}
  h[:k] ||= 0
  w = { o: h }
  w[:o][:k] += 1
  assert_type("Dynamic[top]", h[:k])
end

def yielded_from_an_array
  h = {}
  h[:k] ||= 0
  [h].each { |x| x[:k] = 1 }
  assert_type("Dynamic[top]", h[:k])
end

def passed_to_a_project_method
  h = {}
  h[:k] ||= 0
  write_it(h)
  assert_type("Dynamic[top]", h[:k])
end

def passed_to_a_singleton_method
  h = {}
  h[:k] ||= 0
  Writer.write(h)
  assert_type("Dynamic[top]", h[:k])
end

def passed_to_an_instance_method
  h = {}
  h[:k] ||= 0
  Writer.new.run(h)
  assert_type("Dynamic[top]", h[:k])
end

def passed_as_a_keyword
  h = {}
  h[:k] ||= 0
  write_kw(k: h)
  assert_type("Dynamic[top]", h[:k])
end

def passed_through_send
  h = {}
  h[:k] ||= 0
  send(:write_it, h)
  assert_type("Dynamic[top]", h[:k])
end

def passed_to_a_lambda
  write = ->(x) { x[:k] = 1 }
  h = {}
  h[:k] ||= 0
  write.call(h)
  assert_type("Dynamic[top]", h[:k])
end

def passed_as_a_memo
  h = {}
  h[:k] ||= 0
  [1].each_with_object(h) { |_, memo| memo[:k] = 1 }
  assert_type("Dynamic[top]", h[:k])
end

def yielded_by_tap
  h = {}
  h[:k] ||= 0
  h.tap { |x| x[:k] = 1 }
  assert_type("Dynamic[top]", h[:k])
end

def captured_by_a_lambda
  h = {}
  write = -> { h[:k] = 1 }
  h[:k] ||= 0
  run_it(write)
  assert_type("Dynamic[top]", h[:k])
end

def handed_on_in_an_operand
  h = {}
  h[:k] ||= 0
  puts([write_it(h)])
  assert_type("Dynamic[top]", h[:k])
end

def handed_on_in_a_condition
  h = {}
  h[:k] ||= 0
  if rand < write_it(h)
    1
  end
  assert_type("Dynamic[top]", h[:k])
end

def handed_on_in_a_loop
  h = {}
  h[:k] ||= 0
  i = 0
  while i < 2
    i += 1
    write_it(h)
  end
  assert_type("Dynamic[top] | Integer", h[:k])
end

def aliased_in_a_retrying_body
  h = {}
  h[:k] ||= 0
  tries = 0
  begin
    tries += 1
    g = h
    g[:k] = 1
    raise "x" if tries < 2
  rescue StandardError
    retry
  end
  assert_type("Dynamic[top]", h[:k])
end

class Hash
  def poke! = (self[:k] = 1)
end

def called_on_the_receiver_itself
  h = {}
  h[:k] ||= 0
  h.poke!
  assert_type("Dynamic[top]", h[:k])
end

def printed
  h = {}
  h[:k] ||= 0
  puts h
  p h
  pp h
  print h
  warn h
  assert_type("0", h[:k])
end

def formatted
  h = {}
  h[:k] ||= 0
  format("%p", h)
  sprintf("%p", h)
  "#{h}"
  assert_type("0", h[:k])
end

def read_by_core_methods
  h = {}
  h[:k] ||= 0
  h.size
  h.key?(:k)
  h.to_a
  h.inspect
  h.each { |a, b| a }
  h.map { |_a, b| b }
  {}.merge(h)
  [1].include?(h)
  assert_type("0", h[:k])
end

def read_through_an_alias
  h = {}
  h[:k] ||= 0
  g = h
  g.size
  puts g
  assert_type("0", h[:k])
end

def splatted
  h = {}
  h[:k] ||= 0
  take_all(**h)
  take_all(*h)
  [:k].map(&h)
  assert_type("0", h[:k])
end

def another_object_written
  g = {}
  h = {}
  h[:k] ||= 0
  g[:k] = 1
  take_all(g)
  assert_type("0", h[:k])
end

def another_slot_written
  h = {}
  h[:k] ||= 0
  h[:j] = 1
  assert_type("0", h[:k])
end

class Cache
  def bump = @h[:k] += 1
  def with_block = yield

  def self_call
    @h = {}
    @h[:k] ||= 0
    bump
    assert_type("Dynamic[top] | Integer", @h[:k])
  end

  def yielding
    @h = {}
    @h[:k] ||= 0
    with_block { @h[:k] += 1 }
    assert_type("Dynamic[top]", @h[:k])
  end

  def aliased
    @h = {}
    @h[:k] ||= 0
    g = @h
    g[:k] += 1
    assert_type("Dynamic[top]", @h[:k])
  end

  def passed
    @h = {}
    @h[:k] ||= 0
    write_it(@h)
    assert_type("Dynamic[top] | Integer", @h[:k])
  end

  def looped
    @h = {}
    @h[:k] ||= 0
    2.times { bump }
    assert_type("Dynamic[top] | Integer", @h[:k])
  end

  def read_in_the_branch_the_call_guards
    @h = {}
    @h[:k] ||= 0
    if write_and_ask(@h)
      assert_type("Dynamic[top]", @h[:k])
    end
  end

  def read_in_the_branch_an_operand_guards
    @h = {}
    @h[:k] ||= 0
    if rand < write_it(@h)
      assert_type("Dynamic[top]", @h[:k])
    end
  end

  def read_only
    @h = {}
    @h[:k] ||= 0
    puts @h
    @h.size
    @h.key?(:k)
    assert_type("0", @h[:k])
  end

  def computed_default
    @h = {}
    @h[:k] ||= bump_free
    assert_type("1", @h[:k])
  end

  def bump_free = 1
end
