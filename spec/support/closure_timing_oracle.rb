# frozen_string_literal: true

require "stringio"
require "timeout"
require_relative "object_effects_oracle"

# ADR-138 G3 (#3779 R1) — the timing oracle behind spec/rigor/inference/closure_escape_timing_oracle_spec.rb. Its
# rows are not a list of its own: they are every (class, side, selector) `ClosureEscapeAnalyzer.classify` answers
# `:non_escaping` for, asked of every public method of a sample of each catalogue class and of the class object, and
# `MIXIN_NON_ESCAPING` on a class that only includes the module. Each is called under the interpreter with a counting
# block, and a call refutes its row when the block ran after the call returned (its result drained), or when the
# result or the receiver still reaches the block. An oracle refutes a row; none proves one.
module ClosureTimingOracle
  # A class the catalogue reaches only through its ancestry (#1234): `each` is its own, the rest `Enumerable`'s.
  class Includer
    include Enumerable

    def each
      yield [1]
      yield [2]
      self
    end
  end

  # A file of several lines, for the IO rows and `IO.foreach`: this one.
  LINES = __FILE__

  def self.pipe
    reader, writer = IO.pipe
    writer.write("a\nb\n")
    writer.close
    reader
  end

  # Receiver samples, one entry per key of `NON_ESCAPING` and `MIXIN_NON_ESCAPING`. Each is built fresh per call.
  SAMPLES = {
    "Array" => { "populated" => -> { [[1], [2], [3]] }, "empty" => -> { [] }, "ordered" => -> { [3, 1, 2] } },
    "Hash" => { "populated" => -> { { a: 1, b: 2 } }, "empty" => -> { {} } },
    "Range" => { "populated" => -> { 1..3 }, "empty" => -> { 1...1 }, "float" => -> { 1.0..2.0 } },
    "Set" => { "populated" => -> { Set[1, 2] }, "empty" => -> { Set[] } },
    "Integer" => { "three" => -> { 3 }, "zero" => -> { 0 } },
    "Enumerator" => {
      "each" => -> { [[1], [2]].each }, "empty" => -> { [].each }, "slices" => -> { [1, 2, 3].each_slice(2) },
      "generator" => -> { Enumerator.new { |y| y << 1 << 2 } }, "chars" => -> { "ab".each_char },
      "indexed" => -> { [1, 2].each_with_index }
    },
    "Enumerator::Lazy" => {
      "populated" => -> { [[1], [2], [3]].lazy }, "empty" => -> { [].lazy },
      "chained" => -> { (1..3).lazy.map { it } }
    },
    "IO" => { "pipe" => -> { pipe } },
    "File" => { "file" => -> { File.open(LINES) } },
    "StringIO" => { "populated" => -> { StringIO.new("a\nb\n") }, "empty" => -> { StringIO.new("") } },
    "Enumerable" => { "includer" => -> { Includer.new } }
  }.freeze

  # Instances of a core subclass, which a value typed as the parent class may be: the parent's rows speak for them.
  SUBCLASS_SAMPLES = {
    "Enumerator" => {
      "lazy" => -> { [[1], [2], [3]].lazy }, "lazy slices" => -> { [1, 2, 3].lazy.each_slice(2) },
      "chain" => -> { [1].each + [2].each }
    }
  }.freeze

  ARGUMENT_SHAPES = [
    [], [1], [2], [0], [:a], ["a"], [/a/], [[1]], [[]], [1, 1], [1, 2], [0, 1], [LINES], [nil], [3], [1.0],
    ["\n"], [[4, 5]]
  ].freeze
  # What the block answers: `nil` and `true` steer a filter both ways, `1` is what `sum` and `sort_by` can use.
  BLOCK_VALUES = [nil, 1, true].freeze
  # `cycle` never returns on a populated receiver.
  SKIPPED = %i[cycle].freeze
  LIMIT = 0.5
  # Rows the oracle does not call, each with its reason: the catalogue lists the name for the class's instances, and
  # the class object answers it with a method that takes no block.
  NO_BLOCK = {
    ["IO", :singleton, :select] => "IO.select takes no block, and waits on the descriptors it is given",
    ["File", :singleton, :select] => "File.select is IO.select"
  }.freeze

  Observation = Struct.new(:calls, :ran_inside, :ran_after, :kept, :witness)

  module_function

  def analyzer = Rigor::Inference::ClosureEscapeAnalyzer

  def non_escaping?(type, name) = analyzer.classify(receiver_type: type, method_name: name) == :non_escaping

  # Every row: `[class name, :instance | :singleton, selector]`.
  def rows
    @rows ||= analyzer::NON_ESCAPING.keys.flat_map { |name| class_rows(name) } +
              analyzer::MIXIN_NON_ESCAPING.flat_map { |name, list| list.map { |selector| [name, :instance, selector] } }
  end

  def class_rows(name)
    nominal = Rigor::Type::Combinator.nominal_of(name)
    singleton = Rigor::Type::Combinator.singleton_of(name)
    public_names(SAMPLES.fetch(name)).select { |selector| non_escaping?(nominal, selector) }
                                     .map { |selector| [name, :instance, selector] } +
      (Object.const_get(name).public_methods - SKIPPED).select { |selector| non_escaping?(singleton, selector) }
                                                       .map { |selector| [name, :singleton, selector] }
  end

  def public_names(samples)
    samples.values.flat_map { |make| with_sample(make, &:public_methods) }.uniq - SKIPPED
  end

  def with_sample(make)
    sample = make.call
    yield sample
  ensure
    sample.close if sample.is_a?(IO) && !sample.closed?
  end

  def observe(name, side, selector, samples: SAMPLES)
    seen = Observation.new(0, 0, 0, 0, nil)
    makers = side == :singleton ? { "class" => -> { Object.const_get(name) } } : samples.fetch(name)
    verbose = $VERBOSE
    $VERBOSE = nil
    makers.each do |label, make|
      ARGUMENT_SHAPES.product(BLOCK_VALUES) { |shape, value| observe_form(seen, make, selector, shape, value, label) }
    end
    seen
  ensure
    $VERBOSE = verbose
  end

  def observe_form(seen, make, selector, shape, value, label)
    receiver = make.call
    return unless receiver.respond_to?(selector)

    count = 0
    block = proc do |*|
      count += 1
      value
    end
    arguments = shape.map { |item| item.is_a?(Array) || item.is_a?(String) ? item.dup : item }
    result = Timeout.timeout(LIMIT) { receiver.public_send(selector, *arguments, &block) }
    record(seen, receiver, result, block, count, "#{label} #{shape.inspect}") { count }
  rescue StandardError, NotImplementedError
    seen.calls += 1 if count&.positive?
    seen.ran_inside += 1 if count&.positive?
  ensure
    receiver.close if receiver.is_a?(IO) && !receiver.closed?
  end

  def record(seen, receiver, result, block, at_return, form)
    seen.calls += 1
    seen.ran_inside += 1 if at_return.positive?
    drain(result)
    if yield > at_return
      seen.ran_after += 1
      seen.witness ||= "#{form}: ran #{at_return} time(s) in the call and #{yield} once its result was drained"
    end
    return unless keeps?(receiver, result, block)

    seen.kept += 1
    seen.witness ||= "#{form}: the block is reachable after the call"
  end

  def keeps?(receiver, result, block)
    return false if result.equal?(block)

    reach = ObjectEffectsOracle.method(:reachable?)
    reach.call(result, block) || (!receiver.is_a?(Module) && reach.call(receiver, block))
  end

  # Runs whatever the result still holds: an Enumerator is read, and a lazy one forced.
  def drain(result)
    Timeout.timeout(LIMIT) do
      result.first(3) if result.is_a?(Enumerator)
      result.to_a if result.is_a?(Enumerator::Lazy)
    end
  rescue StandardError, NotImplementedError
    nil
  end

  def verdict(seen)
    return :deferred if seen.ran_after.positive?
    return :kept if seen.kept.positive?
    return :uncallable if seen.calls.zero?

    seen.ran_inside.zero? ? :never_ran : :immediate
  end
end
