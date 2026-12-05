# frozen_string_literal: true

require "objspace"
require "timeout"

# ADR-135 WD4's five oracles over the object-effects table (`data/effects/object_effects.yml`), read by
# `spec/rigor/effects/object_effects_oracle_spec.rb`. Each method of a row is called under the interpreter on every
# receiver sample the row's class names, with every argument shape, with and without a block, and the calls are
# observed for what a row could claim wrongly:
#
# - frozen receiver: whether some form raised `FrozenError` on a frozen receiver (refutes "reads");
# - result identity: whether a result was `equal?` to the receiver, to an argument, to the block's value or to a
#   part of the receiver, or a new container;
# - reachability: whether the receiver was reachable from a result that was not the receiver ("holds self");
# - retention: whether an argument, or the block's value, was reachable from the receiver afterwards ("kept");
# - block: whether a block form returned before its block ran and ran it once its result was consumed
#   ("immediate"), whether `self` inside the block was the receiver ("rebinds self"), and whether a truthy and a
#   falsy block left a different result or receiver (the block's value is read, so not "discarded").
#
# An oracle refutes a row; none proves one. A method no sample can call (every form raised) is observed as
# "exercised: 0", which the samples spec reads as a row whose hand claim has nothing behind it.
module ObjectEffectsOracle
  # The receiver samples, by the class whose rows they exercise. A module's rows (Kernel, Enumerable, Comparable) are
  # exercised on every class below that includes it. Each sample is built fresh per call.
  RECEIVERS = {
    "Array" => {
      "populated" => -> { [[1], nil, [2]] },
      "empty" => -> { [] },
      "ordered" => -> { %w[c a b] }
    },
    "Hash" => {
      "populated" => -> { { a: [1], b: nil } },
      "empty" => -> { {} }
    },
    "Set" => {
      "populated" => -> { Set[[1], nil] },
      "empty" => -> { Set[] },
      "nested" => -> { Set[Set[1], 2] }
    },
    "String" => {
      "populated" => -> { +"ab" },
      "empty" => -> { +"" },
      "ascii" => -> { (+"ab").encode("US-ASCII") },
      "invalid" => -> { (+"a\xFF").force_encoding("UTF-8") }
    },
    "Enumerator" => {
      "populated" => -> { [[1], [2]].each },
      "empty" => -> { [].each }
    },
    "Integer" => {
      "three" => -> { 3 },
      "zero" => -> { 0 }
    },
    "Range" => {
      "populated" => -> { 1..3 },
      "empty" => -> { 1...1 }
    },
    "IO" => {
      "file" => -> { File.open(__FILE__) }
    }
  }.freeze

  # The argument shapes every method is called with. Mutable values are copied per call, so a result or the
  # receiver can be compared with the very object passed.
  ARGUMENT_SHAPES = [
    [], [0], [1], [-1], [:a], [[2]], [:a, 1], [:a, [2]], [1, 1], [0, 1], [1, 0], [0, [2]], [0, "x"], [{ b: 2 }],
    [nil], ["a"], [/a/], ["aa", "zz"], ["ad"], ["a", "b"], ["a", "aa"], ["a", ""], ["a", "_"], [Comparable], [[1], nil],
    [Set[[1]]], [0..0], [0, 1, "x"]
  ].freeze

  # Methods no sample calls: `cycle` never returns with a block on a populated receiver; `display` writes to
  # standard output; the rest change the receiver's singleton or instance variables, which no row claims.
  SKIPPED = %i[cycle display instance_variable_set remove_instance_variable extend define_singleton_method].freeze

  # Each form is called without a block, with a block answering a truthy value (the marker a result is compared
  # with) and with one answering `nil`: a filter (`select!`) changes its receiver only under the second.
  BLOCK_FORMS = [nil, :truthy, :falsy].freeze

  # The classes whose samples exercise a module's rows.
  INCLUDERS = {
    "Kernel" => %w[Array Hash Set String],
    "Object" => %w[Array Hash Set String],
    "BasicObject" => %w[Array Hash Set String],
    "Enumerable" => %w[Array Hash Set],
    "Comparable" => %w[String],
    "Numeric" => %w[Integer]
  }.freeze

  Observation = Struct.new(
    :exercised, :frozen_raise, :results, :argument_results, :kept_arguments, :result_kept_arguments, :kept_block_value, :block_ran,
    :block_not_run, :block_deferred, :block_self, :block_value_used, :emptied, :holds_self, :part, :fresh,
    :fresh_parts, :value,
    keyword_init: true
  )

  module_function

  # The classes whose samples exercise the rows of `owner`.
  def sampled_classes(owner) = INCLUDERS.fetch(owner) { RECEIVERS.key?(owner) ? [owner] : [] }

  def mutable?(value) = value.is_a?(String) || value.is_a?(Array) || value.is_a?(Hash) || value.is_a?(Set)

  def arguments(shape) = shape.map { |value| mutable?(value) ? value.dup : value }

  # Whether `target` is reachable from `root` through the objects Ruby marks from it, to a small depth.
  def reachable?(root, target, depth = 0, seen = {}.compare_by_identity)
    return true if root.equal?(target)
    return false if depth > 3 || seen.key?(root) || root.is_a?(ObjectSpace::InternalObjectWrapper)

    seen[root] = true
    (ObjectSpace.reachable_objects_from(root) || []).any? { |child| reachable?(child, target, depth + 1, seen) }
  rescue StandardError
    false
  end

  # Whether `value` is an object Ruby never allocates (`nil`, `true`, an Integer, a Symbol), which identity cannot
  # tell from a part of the receiver.
  def immediate?(value) = value.nil? || value == true || value == false || value.is_a?(Integer) || value.is_a?(Symbol)

  # `receiver`'s own parts: its elements, or its keys and values.
  def parts(receiver)
    case receiver
    when Hash then receiver.keys + receiver.values
    when Array, Set then receiver.to_a.dup
    else []
    end
  end

  # Whether `value` is one of `parts` (a receiver's, taken before the call: `pop` answers a part it removed).
  def part_of?(parts, value)
    return false if immediate?(value)

    parts.any? { |part| part.equal?(value) }
  end

  # Whether a new container `result` holds one of `before` (the receiver's parts), directly or one level down.
  def holds_parts?(before, result)
    parts(result).any? { |value| part_of?(before, value) || (value.is_a?(Array) && value.any? { part_of?(before, it) }) }
  end

  # Everything the samples showed `name` does on the classes that answer for `owner`, memoised per row.
  def observe(owner, name)
    (@observations ||= {})[[owner, name]] ||= begin
      verbose = $VERBOSE
      $VERBOSE = nil
      collect(owner, name.to_sym)
    ensure
      $VERBOSE = verbose
    end
  end

  def collect(owner, name)
    seen = Observation.new(
      exercised: 0, frozen_raise: false, results: Set.new, argument_results: Set.new, kept_arguments: false,
      result_kept_arguments: false,
      kept_block_value: false, block_ran: 0, block_not_run: 0, block_deferred: false, block_self: false,
      block_value_used: false,
      emptied: false, holds_self: false, part: false, fresh: false, fresh_parts: false, value: false
    )
    return seen if SKIPPED.include?(name)

    sampled_classes(owner).each do |klass|
      RECEIVERS.fetch(klass).each_value do |make|
        next unless answers?(make, name, owner)

        ARGUMENT_SHAPES.each do |shape|
          outcomes = BLOCK_FORMS.to_h { |block| [block, observe_form(seen, make, name, shape, block)] }
          truthy, falsy = outcomes.values_at(:truthy, :falsy)
          seen.block_value_used = true if truthy && falsy && truthy != falsy
        end
      end
    end
    seen
  end

  # Whether the sample answers `name` with `owner`'s own method: a module's row is not observed through a class that
  # overrides it (`Array#map` is not `Enumerable#map`).
  def answers?(make, name, owner)
    probe = make.call
    probe.respond_to?(name) && probe.method(name).owner.to_s == owner
  ensure
    probe.close if probe.is_a?(IO)
  end

  def observe_form(seen, make, name, shape, block)
    frozen_form(seen, make, name, shape, block)
    receiver = make.call
    was_empty = receiver.respond_to?(:empty?) && receiver.empty?
    before = parts(receiver)
    passed = arguments(shape)
    marker = +"block value"
    ran = false
    block_self = nil
    callable = proc do |*|
      ran = true
      block_self = self
      marker if block == :truthy
    end
    result = Timeout.timeout(1) { receiver.public_send(name, *passed, &(callable if block)) }
    seen.exercised += 1
    record(seen, receiver, before, result, passed, block, marker)
    seen.emptied = true if !was_empty && receiver.respond_to?(:empty?) && receiver.empty?
    if block
      ran ? seen.block_ran += 1 : seen.block_not_run += 1
      seen.block_self = true if ran && block_self.equal?(receiver)
      seen.block_deferred = true if !ran && ran_later?(result) { ran }
    end
    # What the form left, compared between a truthy and a falsy block: a call whose result or receiver differs read
    # its block's value.
    [result.inspect, receiver.inspect]
  rescue StandardError, NotImplementedError, Timeout::Error
    nil
  ensure
    receiver.close if receiver.is_a?(IO) && !receiver.closed?
  end

  # Whether `result` is no Enumerator, or one that yields without raising: a blockless form that builds its
  # Enumerator before it checks its arguments (`permutation([2])`) holds them in a form no program can use.
  def consumable?(result)
    return true unless result.is_a?(Enumerator)

    Timeout.timeout(1) { result.first(1) }
    true
  rescue StandardError, NotImplementedError, Timeout::Error
    false
  end

  # Whether a block that had not run when its call returned runs once the result is consumed: an Enumerator that
  # holds the block (`chunk`, `slice_when`, a lazy `map`) runs it on the first element it yields.
  def ran_later?(result)
    return false unless result.is_a?(Enumerator)

    Timeout.timeout(1) { result.first(1) }
    yield
  rescue StandardError, NotImplementedError, Timeout::Error
    nil
  end

  def frozen_form(seen, make, name, shape, block)
    receiver = make.call
    return if receiver.is_a?(IO)

    Timeout.timeout(1) { receiver.freeze.public_send(name, *arguments(shape), &(proc { |*| } if block)) }
  rescue FrozenError
    seen.frozen_raise = true
  rescue StandardError, NotImplementedError, Timeout::Error
    nil
  end

  def record(seen, receiver, before, result, passed, block, marker)
    if result.equal?(receiver)
      seen.results << (block ? :self_block : :self)
    elsif block && result.equal?(marker)
      seen.results << :block
    elsif (index = passed.index { |value| mutable?(value) && result.equal?(value) })
      seen.argument_results << index
    elsif part_of?(before, result)
      seen.part = true
    elsif mutable?(result)
      holds_parts?(before, result) ? seen.fresh_parts = true : seen.fresh = true
    elsif !immediate?(result) && reachable?(result, receiver)
      seen.holds_self = true
    else
      seen.value = true
    end
    passed.each do |value|
      next if !mutable?(value) || result.equal?(value)

      if reachable?(receiver, value)
        seen.kept_arguments = true
      elsif consumable?(result) && reachable?(result, value)
        seen.result_kept_arguments = true
      end
    end
    seen.kept_block_value = true if block && reachable?(receiver, marker)
  end
end
