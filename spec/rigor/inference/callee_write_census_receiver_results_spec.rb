# frozen_string_literal: true

require "spec_helper"
require "timeout"

# Issue #3540 — `CalleeWriteCensus::RECEIVER_RESULTS` is the one list of calls whose result may be their receiver, which
# the callee write census and the alias floor both read. This pins it against Ruby rather than against a hand list:
# every public method Array, Hash, Set and String define or inherit from a core module is called on a populated and
# an empty receiver, under a handful of argument shapes, with and without a block, and each form that answers an
# object `equal?` to its receiver must be in the table (`:always`, or `:with_block` for a block form). The receiver
# mutators (the methods that refuse a frozen receiver) are left out: their own widening reads them.
module ReceiverResultOracle
  module_function

  RECEIVERS = {
    Array => [-> { [[1], [2]] }, -> { [] }],
    Hash => [-> { { a: [1] } }, -> { {} }],
    Set => [-> { Set[[1]] }, -> { Set[] }],
    String => [-> { +"ab" }, -> { +"" }]
  }.freeze
  ARGUMENT_SHAPES = [[], [0], [1], [:a], [[2]], [:a, 1], [1, 1], [{ b: 2 }], [nil]].freeze
  # Methods the oracle does not call: `cycle` never returns with a block on a populated receiver.
  SKIPPED = %i[cycle].freeze
  # `Kernel`'s methods (`tap`, `then`, `instance_eval`, …) are not called: the class's own `to_s` is.
  GENERIC_OWNERS = [Object, Kernel, BasicObject].freeze

  def core_methods(klass)
    klass.public_instance_methods.select do |name|
      method = klass.instance_method(name)
      location = method.source_location
      !GENERIC_OWNERS.include?(method.owner) && (location.nil? || location.first.start_with?("<internal:"))
    end - SKIPPED
  end

  def refuses_frozen?(make, name)
    ARGUMENT_SHAPES.any? do |arguments|
      [nil, proc {}].any? do |block|
        make.call.freeze.public_send(name, *arguments, &block)
        false
      rescue FrozenError
        true
      rescue StandardError, NotImplementedError
        false
      end
    end
  end

  # `[name, block?]` for each form the oracle saw answer its receiver.
  # Ruby warns about a block a method does not use; the oracle passes one to every method on purpose.
  def receiver_forms(klass)
    verbose = $VERBOSE
    $VERBOSE = nil
    forms(klass)
  ensure
    $VERBOSE = verbose
  end

  def forms(klass)
    makers = RECEIVERS.fetch(klass)
    core_methods(klass).flat_map do |name|
      next [] if makers.any? { |make| refuses_frozen?(make, name) }

      makers.product(ARGUMENT_SHAPES, [false, true]).filter_map do |make, arguments, block|
        receiver = make.call
        result = Timeout.timeout(1) { receiver.public_send(name, *arguments.map(&:dup), &(proc {} if block)) }
        [name, block] if result.equal?(receiver)
      rescue StandardError, NotImplementedError
        nil
      end.uniq
    end
  end
end

RSpec.describe Rigor::Inference::CalleeWriteCensus do
  let(:always) { described_class::RECEIVER_RESULTS.fetch(:always) }
  let(:with_block) { described_class::RECEIVER_RESULTS.fetch(:with_block) }

  ReceiverResultOracle::RECEIVERS.each_key do |klass|
    it "lists every #{klass} form Ruby answers the receiver from" do
      missing = ReceiverResultOracle.receiver_forms(klass).reject do |name, block|
        always.include?(name) || (block && with_block.include?(name))
      end

      expect(missing).to eq([])
    end
  end

  # The other direction: a name the table lists answers its receiver in the form the table says, somewhere. `tap` and
  # `itself` are `Kernel`'s, which the oracle leaves out, so they are witnessed here.
  it "lists no name Ruby never answers the receiver from" do
    seen = ReceiverResultOracle::RECEIVERS.keys.flat_map { |klass| ReceiverResultOracle.receiver_forms(klass) }
    unwitnessed = always.reject { |name| seen.any? { |seen_name, _| seen_name == name } }
    unwitnessed += with_block.reject { |name| seen.include?([name, true]) }

    expect(unwitnessed).to match_array(%i[tap itself])
    receiver = +"ab"
    expect([receiver.tap(&:itself), receiver.itself]).to all(equal(receiver))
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

  describe "ARGUMENT_RESULTS" do
    # One witness per name: Ruby answers the argument itself.
    it "names calls Ruby answers an argument from" do
      default = [2]
      hash = {}
      string = +"q"
      witnesses = {
        fetch: [{}.fetch(:k, default), [].fetch(3, default)],
        sum: [[].sum(default)],
        tally: [[1].tally(hash)],
        each_with_object: [[3].each_with_object(default) { |_, memo| memo }],
        inject: [[].inject(default, :+)],
        reduce: [[].reduce(default, :+)],
        Array: [Array(default)],
        Hash: [Hash(hash)],
        String: [String(string)],
        try_convert: [Array.try_convert(default), Hash.try_convert(hash), String.try_convert(string)]
      }

      expect(witnesses.keys).to match_array(described_class::ARGUMENT_RESULTS.keys)
      witnesses.each do |name, results|
        index = described_class::ARGUMENT_RESULTS.fetch(name)
        expect(index).to be_a(Integer)
        expect(results).to all(satisfy { |r| r.equal?(default) || r.equal?(hash) || r.equal?(string) }), name.to_s
      end
    end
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
end
