# frozen_string_literal: true

# ADR-140 S0 (#3790): overload selection's answers today. Every call below is a row of
# `spec/integration/overload_reach_pins_spec.rb`, named by its `# row:` label; the spec reads the row's `dump.type`
# diagnostics in column order and every other diagnostic on its line. The classes exist only so the file names them;
# their methods are declared in `sig/overload_reach.rbs`.
class Widget; end
class Gadget; end
class Animal; end
class Dog < Animal; end
class Cat < Animal; end
class Base1; end
class Sub1 < Base1; end
class MyNum < Numeric; end
class Src; end
class Pick; end
class Pref; end
class Mark; end
class Buf; end

class Rows
  # Calls the redesign must answer differently: each answer below is wrong today.
  def wrong(any, opts)
    pk = Pick.new
    sr = Src.new
    Rigor.dump_type(pk.pick2(Gadget)) # row: singleton_second_arm
    Rigor.dump_type(pk.d2(Animal.new)) # row: supertype_argument
    Rigor.dump_type(pk.d2(Cat.new)) # row: exact_second_arm
    Rigor.dump_type(pk.get_char) # row: identical_parameters
    Rigor.dump_type(pk.make("s")) # row: bounded_variable
    Rigor.dump_type(pk.mi(**opts)) # row: empty_double_splat
    pk.blk(any) { |v| Rigor.dump_type(v) } # row: block_probe_untyped
    pk.blk(any) { |v| v.upcase } # row: block_probe_report
    Rigor.dump_type(sleep(2**any)) # row: wide_facet_sleep
    Rigor.dump_type(sr.ai * sr.f) # row: array_times_float
    (sr.ai * sr.f).each_slice(2) # row: array_times_float_report
    Rigor.dump_type(1 + MyNum.new) # row: coerce_numeric
    (1 + MyNum.new).hello # row: coerce_numeric_report
    Rigor.dump_type(Pref.new.m(Sub1.new)) # row: affinity_object_arm
    Pref.new.m(Sub1.new) == :base ? 1 : 2 # row: affinity_object_arm_report
    Rigor.dump_type(sr.s <=> sr.i) # row: spaceship_non_string
    Rigor.dump_type(Buf.new.store(:top, Mark.new)) # row: second_arm_project_class
    Rigor.dump_type([{ "a" => 1 }, [1], 3].sample["a"]) # row: union_receiver_no_arm
    Rigor.dump_type(sr.i * (2**any)) # row: wide_facet_times
  end

  # Core precision the redesign must keep: each answer below is right today.
  def held(any)
    sr = Src.new
    i = sr.i
    s = sr.s
    ai = sr.ai
    rng = sr.rng
    Rigor.dump_type(ai[i]) # row: array_index_int
    Rigor.dump_type(ai[rng]) # row: array_index_range
    Rigor.dump_type(ai[i, i]) # row: array_index_start_length
    Rigor.dump_type([1, 2, 3][0]) # row: array_index_literal
    Rigor.dump_type(s[i]) # row: string_index_int
    Rigor.dump_type(s[rng]) # row: string_index_range
    Rigor.dump_type("abc"[0]) # row: string_index_literal
    Rigor.dump_type(ai * i) # row: array_times_int
    Rigor.dump_type(ai * s) # row: array_times_string
    Rigor.dump_type([1, 2] * ",") # row: array_times_literal_string
    Rigor.dump_type([1, 2] * 2) # row: array_times_literal_int
    Rigor.dump_type(i + i) # row: integer_plus_integer
    Rigor.dump_type(i + sr.f) # row: integer_plus_float
    Rigor.dump_type(i + sr.r) # row: integer_plus_rational
    Rigor.dump_type(i + sr.i_or_f) # row: integer_plus_union
    Rigor.dump_type(i - sr.n) # row: integer_minus_numeric
    Rigor.dump_type(i * any) # row: integer_times_untyped
    Rigor.dump_type(ai.map) # row: blockless_map
    Rigor.dump_type(ai.map { |x| x.to_s }) # row: block_map
    Rigor.dump_type(i.times) # row: blockless_times
    Rigor.dump_type(i.times { nil }) # row: block_times
    Rigor.dump_type(ai[sr.i_or_range]) # row: array_index_union
    Rigor.dump_type(ai.first(any)) # row: array_first_untyped
  end

  # Answers ADR-140's named priors keep (P1, P2, P3).
  def priors(any)
    sr = Src.new
    Rigor.dump_type(/a/.match?(any)) # row: prior_value_pin
    Rigor.dump_type(1 + Integer(any)) # row: prior_facet_nil
    Rigor.dump_type(sr.i + raise) # row: prior_bot_argument
  end

  # Precise answers the redesign gives up for `Dynamic` (ADR-140's known losses).
  def loss
    Rigor.dump_type(rand(Src.new.i)) # row: rand_integer
  end
end
