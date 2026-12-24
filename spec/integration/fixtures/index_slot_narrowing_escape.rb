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
def write_nothing(x) = x

# A `Hash` nominal, which no literal-shape floor rewrites: only the slot narrowing's own floor changes its reads.
def open_hash
  h = {}
  h[rand.to_s] = 1
  h
end
def write_and_ask(x) = (x[:k] = 1) && rand < 2
def write_kw(k:) = k[:k] = 1
def run_it(l) = l.call
def bump_x = @x[:k] += 1
def bump_h = @h[:k] += 1
def take_all(*, **) = nil
def one = 1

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
  h = open_hash
  h[:k] ||= 0
  write_it(h)
  assert_type("Dynamic[top]", h[:k])
end

def passed_to_a_singleton_method
  h = open_hash
  h[:k] ||= 0
  Writer.write(h)
  assert_type("Dynamic[top]", h[:k])
end

def passed_to_an_instance_method
  h = open_hash
  h[:k] ||= 0
  Writer.new.run(h)
  assert_type("Dynamic[top]", h[:k])
end

def passed_to_an_untyped_receiver(writer = Writer.new)
  h = {}
  h[:k] ||= 0
  writer.run(h)
  assert_type("Dynamic[top]", h[:k])
end

def self_call_on_an_ivar_receiver
  @h = {}
  @h[:k] ||= 0
  bump_h
  assert_type("Dynamic[top]", @h[:k])
end

def passed_as_a_keyword
  h = open_hash
  h[:k] ||= 0
  write_kw(k: h)
  assert_type("Dynamic[top]", h[:k])
end

def passed_through_send
  h = open_hash
  h[:k] ||= 0
  send(:write_it, h)
  assert_type("Dynamic[top]", h[:k])
end

def passed_to_a_lambda
  write = ->(x) { x[:k] = 1 }
  h = open_hash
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
  h = open_hash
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

def computed_value_on_a_held_receiver
  h = {}
  @x = h
  h[:k] ||= 0
  h[:k] += one
  assert_type("1", h[:k])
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

# A mutator on the element keeps a floored slot floored, and floors a slot whose widening declines. Dropping the
# narrowing instead read the slot back as the receiver's declared value type.
def array_mutator_after_a_hand_off
  h = open_hash
  h[:k] ||= []
  write_nothing(h)
  h[:k] << 1
  assert_type("Dynamic[top]", h[:k])
end

def second_array_mutator
  h = open_hash
  h[:k] ||= []
  h[:k] << 1
  h[:k] << 2
  assert_type("Dynamic[top]", h[:k])
end

def string_mutator_after_a_hand_off
  h = open_hash
  h[:k] ||= "a"
  write_nothing(h)
  h[:k] << "b"
  assert_type("Dynamic[top]", h[:k])
end

def nested_hash_store_after_a_hand_off
  h = open_hash
  h[:k] ||= {}
  write_nothing(h)
  h[:k][:x] = 1
  assert_type("Dynamic[top]", h[:k])
end

def mutator_on_a_slot_of_a_held_receiver
  h = open_hash
  h[:k] ||= []
  keep = { all: h }
  h[:k] << 1
  assert_type("Dynamic[top]", h[:k])
  keep
end

def mutator_on_a_slot_of_an_appended_receiver(out = [])
  h = open_hash
  h[:k] ||= []
  out << h
  h[:k] << 1
  assert_type("Dynamic[top]", h[:k])
end

def sent_by_public_send
  h = {}
  h[:k] ||= 0
  h.public_send(:store, :k, 1)
  assert_type("Dynamic[top]", h[:k])
end

def sent_by_send
  h = {}
  h[:k] ||= 0
  h.send(:[]=, :k, 1)
  assert_type("Dynamic[top]", h[:k])
end

def sent_under_a_computed_name(name = :store)
  h = {}
  h[:k] ||= 0
  h.send(name, :k, 1)
  assert_type("Dynamic[top]", h[:k])
end

def called_through_a_method_object
  h = {}
  h[:k] ||= 0
  h.method(:store).call(:k, 1)
  assert_type("Dynamic[top]", h[:k])
end

def written_through_a_ternary(flag = true)
  h = {}
  h[:k] ||= 0
  (flag ? h : {})[:k] = 1
  assert_type("Dynamic[top]", h[:k])
end

def written_through_an_or
  h = {}
  h[:k] ||= 0
  (h || {}).store(:k, 1)
  assert_type("Dynamic[top]", h[:k])
end

def written_through_to_h
  h = {}
  h[:k] ||= 0
  h.to_h[:k] = 1
  assert_type("Dynamic[top]", h[:k])
end

def compound_write_through_an_or
  h = {}
  h[:k] ||= 0
  (h || {})[:k] += 1
  assert_type("Dynamic[top]", h[:k])
end

def each_given_a_writer_symbol
  h = {}
  h[:k] ||= 0
  [h].each(&:clear)
  assert_type("Dynamic[top]", h[:k])
end

def inject_given_a_writer_symbol
  h = {}
  h[:k] ||= 0
  [h, { k: 1 }].inject(:merge!)
  assert_type("Dynamic[top]", h[:k])
end

def each_given_a_method_object
  h = {}
  h[:k] ||= 0
  [h].each(&method(:write_it))
  assert_type("Dynamic[top]", h[:k])
end

def each_given_a_method_object_of_the_receiver
  h = {}
  h[:k] ||= 0
  [:k].each(&h.method(:delete))
  assert_type("Dynamic[top]", h[:k])
end

def read_through_an_expression_or_a_reader_symbol
  h = {}
  h[:k] ||= 0
  (h || {}).size
  h.to_h.key?(:k)
  [h].map(&:size)
  h.method(:fetch)
  assert_type("0", h[:k])
end

# The raise edge of the clause sees the slot both before and after the floor, and keeps the floor.
def floored_on_one_raise_path(text = "1")
  h = open_hash
  h[:k] ||= 0
  g = h
  begin
    Integer(text)
    g[:k] += 1
    Integer(text)
  rescue ArgumentError
    assert_type("Dynamic[top]", h[:k])
  end
  assert_type("Dynamic[top]", h[:k])
end

# Each example below turns on one clause of the floor.

def one_of(_x) = 1

def recorded_by_the_statement_that_calls
  h = {}
  keep = [h]
  h[:j] ||= 0
  pair = [h[:k] ||= 1, one]
  assert_type("1 | Dynamic[top] | Integer", h[:k])
  [keep, pair]
end

def recorded_again_inside_a_branch(flag = true)
  h = open_hash
  h[:k] ||= 0
  if flag
    write_nothing(h)
    h.delete(:k)
    h[:k] ||= 7
  else
    write_nothing(h)
    h.delete(:k)
    h[:k] ||= 7
  end
  assert_type("7 | Dynamic[top]", h[:k])
end

def block_parameter_of_the_same_name
  h = {}
  h[:k] ||= 0
  [[]].each { |h| write_nothing(h) }
  assert_type("0", h[:k])
end

def defined_but_not_run
  h = {}
  h[:k] ||= 0
  def self.go(h) = write_it(h)
  assert_type("0", h[:k])
end

def guarded_presence_is_not_a_value(name = :k)
  h = open_hash
  keep = [h]
  return unless h.key?(name)

  one
  assert_type("Dynamic[top] | Integer", h[name])
  keep
end

def instance_evaluated
  h = open_hash
  h[:k] ||= 0
  h.instance_eval { store(:k, 1) }
  assert_type("Dynamic[top]", h[:k])
end

def instance_executed
  h = open_hash
  h[:k] ||= 0
  h.instance_exec { self }
  assert_type("Dynamic[top]", h[:k])
end

def tapped_through_an_expression
  h = open_hash
  h[:k] ||= 0
  h.itself.tap { nil }
  assert_type("Dynamic[top]", h[:k])
end

def keep_kw(k:) = (@kept = k)

def passed_by_keyword
  h = open_hash
  h[:k] ||= 0
  keep_kw(k: h)
  assert_type("Dynamic[top]", h[:k])
end

def passed_by_shorthand_keyword
  k = open_hash
  k[:k] ||= 0
  keep_kw(k:)
  assert_type("Dynamic[top]", k[:k])
end

def passed_to_super_by_shorthand
  k = open_hash
  k[:k] ||= 0
  super(k:)
  assert_type("Dynamic[top]", k[:k])
end

class Keeper
  def keep(k:) = (@kept = k)
end
KEEPER = Keeper.new

def passed_to_super_and_yield
  h = open_hash
  h[:k] ||= 0
  super(h)
  assert_type("Dynamic[top]", h[:k])
end

def passed_to_yield
  h = open_hash
  h[:k] ||= 0
  yield h
  assert_type("Dynamic[top]", h[:k])
end

class Writer
  def warn(x) = x[:k] = 1
end

def warned_by_a_project_object(io = Writer.new)
  h = open_hash
  h[:k] ||= 0
  io.warn(h)
  assert_type("Dynamic[top]", h[:k])
end

def sent_without_a_receiver
  h = open_hash
  h[:k] ||= 0
  send(:write_it, h)
  assert_type("Dynamic[top]", h[:k])
end

class Loud
  def puts(x) = x

  def printed_by_the_projects_puts
    h = {}
    g = h
    h[:k] ||= 0
    puts g
    assert_type("Dynamic[top]", h[:k])
  end
end

def block_parameter_written_beside_an_alias(list = [])
  other = list
  h = {}
  h[:k] ||= 0
  [[1]].each { |h| h[0] += 1 }
  assert_type("0", h[:k])
  other
end

def probed_while_held
  h = {}
  keep = [h]
  h[:k] ||= 0
  dump_type(h)
  assert_type("0", h[:k])
  keep
end

def stored_by_a_kernel_writer
  h = open_hash
  h[:k] ||= 0
  instance_variable_set(:@kept, h)
  assert_type("Dynamic[top]", h[:k])
end

def linked_after_the_closure_is_made
  h = open_hash
  h[:k] ||= 0
  g = nil
  writer = -> { g[:k] += 1 }
  g = h
  writer.call
  assert_type("Dynamic[top]", h[:k])
end

def injected_into_the_receiver_by_symbol
  h = {}
  h[:k] ||= 0
  [{ k: 4 }].inject(h, :merge!)
  assert_type("Dynamic[top]", h[:k])
end

def reduced_into_the_receiver_by_block_argument
  h = {}
  h[:k] ||= 0
  [{ k: 4 }].reduce(h, &:merge!)
  assert_type("Dynamic[top]", h[:k])
end

def reduce_given_a_writer_symbol
  h = {}
  h[:k] ||= 0
  [h, { k: 1 }].reduce(:merge!)
  assert_type("Dynamic[top]", h[:k])
end

def called_through_a_public_method_object
  h = {}
  h[:k] ||= 0
  h.public_method(:store).call(:k, 1)
  assert_type("Dynamic[top]", h[:k])
end

def multi_assigned_through_an_alias
  h = {}
  h[:k] ||= 0
  g = h
  g[:k], _z = 1, 2
  assert_type("Dynamic[top]", h[:k])
end

def looped_into_a_slot_of_an_alias
  h = {}
  h[:k] ||= 0
  g = h
  for g[:k] in [1] do end
  assert_type("Dynamic[top]", h[:k])
end

def rescued_into_a_slot_of_an_alias
  h = {}
  h[:k] ||= 0
  g = h
  begin
    raise "x"
  rescue => g[:k]
    nil
  end
  assert_type("Dynamic[top]", h[:k])
end

class Cache
  def bump = @h[:k] += 1
  def with_block = yield

  def self_call
    @h = open_hash
    @h[:k] ||= 0
    bump
    assert_type("Dynamic[top]", @h[:k])
  end

  def yielding
    @h = open_hash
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
    @h = open_hash
    @h[:k] ||= 0
    write_it(@h)
    assert_type("Dynamic[top]", @h[:k])
  end

  def looped
    @h = open_hash
    @h[:k] ||= 0
    2.times { bump }
    assert_type("Dynamic[top]", @h[:k])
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

  def tapped
    @h = {}
    @h[:k] ||= 0
    @h.tap { |x| x[:k] = 1 }
    assert_type("Dynamic[top]", @h[:k])
  end

  def pushed_with_a_self_call_argument
    @h = open_hash
    @h[:k] ||= []
    @h[:k].push(helper_that_empties)
    assert_type("Dynamic[top]", @h[:k])
  end

  def helper_that_empties
    @h.clear
    1
  end

  def second_mutator_on_an_ivar
    @h = open_hash
    @h[:k] ||= []
    @h[:k] << 1
    @h[:k] << 2
    assert_type("Dynamic[top]", @h[:k])
  end

  def string_mutator_on_an_ivar
    @h = open_hash
    @h[:k] ||= "a"
    write_nothing(@h)
    @h[:k] << "b"
    assert_type("Dynamic[top]", @h[:k])
  end

  def nested_hash_store_on_an_ivar
    @h = open_hash
    @h[:k] ||= {}
    write_nothing(@h)
    @h[:k][:x] = 1
    assert_type("Dynamic[top] | Integer | {}", @h[:k])
  end

  def counter = 0

  def counter=(_value)
    @h[:k] = 1
  end

  def written_by_a_compound_call_on_self
    @h = open_hash
    @h[:k] ||= 0
    self.counter += 1
    assert_type("Dynamic[top]", @h[:k])
  end

  def rebound_by_a_kernel_writer
    @h = {}
    @h[:k] ||= 0
    instance_variable_set(:@h, { k: 1 })
    assert_type("1", @h[:k])
  end


  def passed_by_keyword_to_an_object
    @h = open_hash
    @h[:k] ||= 0
    KEEPER.keep(k: @h)
    assert_type("Dynamic[top]", @h[:k])
  end

  def bump_free = 1
end
