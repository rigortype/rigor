# frozen_string_literal: true

require "spec_helper"
require "timeout"

# Issue #3540 — `CalleeWriteCensus::RECEIVER_RESULTS` and `ARGUMENT_RESULTS` list the calls whose result may be their
# receiver or one of their arguments, which the alias floor reads. This pins both against Ruby rather than against a
# hand list. Every public method Array, Hash, Set and String define or inherit (`Kernel`'s included) is called on a
# populated and an empty receiver (and, for String, a US-ASCII one and, since 135-S2 (#3719), one holding an invalid
# byte, the only receiver `scrub!` writes), under each argument shape below (Integers, Symbols, nil, Arrays, Hashes,
# Strings, a Regexp and a Module), with and without a block. Each form that answers an object `equal?` to its receiver
# must be in the receiver table (`:always`, or `:with_block` for a block form), and each argument it answers must be
# in the argument table at that index. The receiver mutators (the methods that refuse a frozen receiver) are left
# out: their own widening reads them.
module ReceiverResultOracle
  module_function

  RECEIVERS = {
    Array => [-> { [[1], [2]] }, -> { [] }],
    Hash => [-> { { a: [1] } }, -> { {} }],
    Set => [-> { Set[[1]] }, -> { Set[] }],
    String => [-> { +"ab" }, -> { +"" }, -> { (+"ab").encode("US-ASCII") }, -> { +"a\xFFb" }]
  }.freeze
  ARGUMENT_SHAPES = [
    [], [0], [1], [:a], [[2]], [:a, 1], [1, 1], [{ b: 2 }], [nil], ["a"], [/a/], %w[aa zz], ["ad"], [:a, [2]],
    [0, [2]], [Comparable], %w[a b], %w[a aa]
  ].freeze
  # Methods the oracle does not call: `cycle` never returns with a block on a populated receiver, and `display`
  # writes to standard output.
  SKIPPED = %i[cycle display].freeze

  # The first `Ractor.new` in a process prepends Ruby's `<RactorRequire>` to `Kernel`, whose `require` is public and
  # lives in `<internal:ractor>`. A Ractor spec that ran earlier in the same rspec process would otherwise hand the
  # oracle `require`, and `["a"]` would raise `LoadError`, which no rescue below catches.
  def core_methods(klass)
    klass.public_instance_methods.select do |name|
      location = klass.instance_method(name).source_location
      location.nil? || (location.first.start_with?("<internal:") && location.first != "<internal:ractor>")
    end - SKIPPED
  end

  def mutable?(value) = value.is_a?(String) || value.is_a?(Array) || value.is_a?(Hash)

  # A fresh copy of `shape`'s mutable arguments, so a result can be compared with the very objects passed.
  def arguments(shape) = shape.map { |value| mutable?(value) ? value.dup : value }

  def refuses_frozen?(make, name)
    ARGUMENT_SHAPES.any? do |shape|
      [nil, proc {}].any? do |block|
        Timeout.timeout(1) { make.call.freeze.public_send(name, *arguments(shape), &block) }
        false
      rescue FrozenError
        true
      rescue StandardError, NotImplementedError
        false
      end
    end
  end

  # `{ receiver: [[name, block?], ...], argument: [[name, index], ...] }` for each form the oracle saw answer its
  # receiver or one of its Array, Hash or String arguments. Ruby warns about a block a method does not use; the oracle
  # passes one to every method on purpose.
  def results(klass)
    (@results ||= {})[klass] ||= begin
      verbose = $VERBOSE
      $VERBOSE = nil
      collect(klass)
    ensure
      $VERBOSE = verbose
    end
  end

  def collect(klass)
    makers = RECEIVERS.fetch(klass)
    found = { receiver: [], argument: [] }
    core_methods(klass).each do |name|
      next if makers.any? { |make| refuses_frozen?(make, name) }

      makers.product(ARGUMENT_SHAPES, [false, true]).each do |make, shape, block|
        observe(found, name, make.call, arguments(shape), block)
      end
    end
    found.transform_values(&:uniq)
  end

  def observe(found, name, receiver, passed, block)
    result = Timeout.timeout(1) { receiver.public_send(name, *passed, &(proc {} if block)) }
    found[:receiver] << [name, block] if result.equal?(receiver)
    passed.each_with_index do |value, index|
      found[:argument] << [name, index] if mutable?(value) && result.equal?(value)
    end
  rescue StandardError, NotImplementedError
    nil
  end

  def all(kind) = RECEIVERS.keys.flat_map { |klass| results(klass).fetch(kind) }.uniq
end

RSpec.describe Rigor::Inference::CalleeWriteCensus do
  let(:always) { described_class::RECEIVER_RESULTS.fetch(:always) }
  let(:with_block) { described_class::RECEIVER_RESULTS.fetch(:with_block) }
  let(:argument_results) { described_class::ARGUMENT_RESULTS }

  ReceiverResultOracle::RECEIVERS.each_key do |klass|
    it "lists every #{klass} form Ruby answers the receiver from" do
      missing = ReceiverResultOracle.results(klass).fetch(:receiver).reject do |name, block|
        always.include?(name) || (block && with_block.include?(name))
      end

      expect(missing).to eq([])
    end

    it "lists every #{klass} argument Ruby answers, at its index" do
      missing = ReceiverResultOracle.results(klass).fetch(:argument).reject do |name, index|
        argument_results.fetch(name, []).include?(index)
      end

      expect(missing).to eq([])
    end
  end

  # The other direction: a name the table lists answers its receiver in the form the table says, somewhere. `extend`
  # refuses a frozen receiver, which the oracle leaves to the mutator tables, so it is witnessed here.
  it "lists no receiver result Ruby never answers the receiver from" do
    seen = ReceiverResultOracle.all(:receiver)
    unwitnessed = always.reject { |name| seen.any? { |seen_name, _| seen_name == name } }
    unwitnessed += with_block.reject { |name| seen.include?([name, true]) }

    expect(unwitnessed).to eq([:extend])
    receiver = [1]
    expect(receiver.extend(Comparable)).to equal(receiver)
  end

  # Each `[name, index]` the table lists: the oracle saw it, or, for the conversion functions, which are no instance
  # method of the four classes, a witness here answers that very argument.
  it "lists no argument index Ruby never answers" do
    seen = ReceiverResultOracle.all(:argument)
    unwitnessed = argument_results.flat_map { |name, indices| indices.map { |index| [name, index] } } - seen
    expect(unwitnessed).to contain_exactly([:Array, 0], [:Hash, 0], [:String, 0], [:try_convert, 0])

    array = [2]
    hash = {}
    string = +"q"
    expect([Array(array), Array.try_convert(array)]).to all(equal(array))
    expect([Hash(hash), Hash.try_convert(hash)]).to all(equal(hash))
    expect([String(string), String.try_convert(string)]).to all(equal(string))
  end

  # Without a block, the `:with_block` names answer a new object on every class the oracle calls, so the alias is
  # recorded only for the block form.
  it "answers a new object from each :with_block name without a block" do
    a = [1]
    expect(%i[each each_with_index each_slice product combination].map do |name|
      arguments = %i[each_slice combination].include?(name) ? [1] : []
      a.public_send(name, *arguments).equal?(a)
    end).to all(be(false))
  end

  describe ".receiver_result?" do
    def call(source) = Prism.parse(source).value.statements.body.first

    it "reads a :with_block name only with a block or a block argument" do
      expect(described_class.receiver_result?(call("a.each { }"))).to be(true)
      expect(described_class.receiver_result?(call("a.each(&blk)"))).to be(true)
      expect(described_class.receiver_result?(call("a.each"))).to be(false)
    end

    it "reads an :always name in either form" do
      expect(described_class.receiver_result?(call("a.to_ary"))).to be(true)
      expect(described_class.receiver_result?(call("+a"))).to be(true)
    end
  end

  describe ".argument_results" do
    def call(source) = Prism.parse(source).value.statements.body.first

    it "answers the argument at each listed index" do
      expect(described_class.argument_results(call("h.fetch(k, d)")).map(&:name)).to eq([:d])
      expect(described_class.argument_results(call("s.clamp(lo, hi)")).map(&:name)).to eq(%i[lo hi])
      expect(described_class.argument_results(call("h.fetch(k)"))).to eq([])
    end
  end

  # Only `tap`, `itself` and `freeze` answer their receiver on every receiver; every other name is a may-alias.
  it "reads every name but the identity results as a may-alias" do
    call = ->(name) { Prism.parse("a.#{name}").value.statements.body.first }
    expect(%i[tap itself freeze].map { |name| described_class.may_result?(call.call(name)) }).to all(be(false))
    expect(described_class.may_result?(call.call(:to_ary))).to be(true)
  end
end
