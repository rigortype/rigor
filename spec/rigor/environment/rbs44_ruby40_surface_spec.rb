# frozen_string_literal: true

# rbs 4.4 follows Ruby 4.1: it drops methods Ruby 4.0 still has, moves `IO::Buffer`'s memory methods to subclasses
# Ruby 4.0 lacks, and makes `Monitor` an alias of `Thread::Monitor`. Each reported correct Ruby 4.0 code. Every call in
# an `accepts` example exists on CRuby 4.0.10, and every example holds on each supported rbs line.
#
# This file lives under `spec/rigor/environment` because that is what CI's rbs-compat job runs.
require "spec_helper"

RSpec.describe "the Ruby 4.0 surface rbs 4.4 no longer declares", type: :runner do
  def reports(source, **)
    analyze(source, **).diagnostics.map { |d| [d.line, d.qualified_rule] }
  end

  describe "Monitor in a signature" do
    let(:sig) do
      { "lock.rbs" => <<~RBS }
        class Lock
          def initialize: (Monitor m) -> void
          def make: () -> Monitor
          def set: (?Monitor? m) -> void
          def cond: (MonitorMixin::ConditionVariable c) -> void
        end
      RBS
    end

    let(:lock) do
      <<~RUBY
        require "monitor"
        class Lock
          def initialize(mon) = @mon = mon
          def make = Monitor.new
          def set(mon = nil) = @mon = mon
          def cond(cond) = @cond = cond
        end
      RUBY
    end

    it "accepts a Monitor, a subclass's instance and a condition variable" do
      expect(reports(<<~RUBY, sig: sig)).to eq([])
        #{lock}
        lock = Lock.new(Monitor.new)
        lock.set(Monitor.new)
        lock.set(Class.new(Monitor).new)
        lock.cond(Monitor.new.new_cond)
        MonitorMixin::ConditionVariable.new(Monitor.new)
      RUBY
    end

    it "still reports a value of another class" do
      source = "#{lock}Lock.new(Monitor.new).set(\"no\")\n"
      expect(reports(source, sig: sig)).to eq([[source.lines.size, "call.argument-type-mismatch"]])
    end
  end

  describe "methods Ruby 4.0 still answers" do
    {
      "IO::Buffer.new(8).slice(0, 4)" => %w[free external? internal? mapped? private? resize(4) shared? transfer],
      "ObjectSpace" => ["_id2ref(8)"],
      "Socket" => ['gethostbyname("localhost")', 'gethostbyaddr("abcd")'],
      "TCPSocket" => ['gethostbyname("localhost")'],
      "Delegator" => ["delegating_block(:size)"],
      "SimpleDelegator" => ["delegating_block(:size)"]
    }.each do |receiver, calls|
      it "accepts #{calls.join(', ')} on #{receiver} and reports a misspelling" do
        source = calls.map { |call| "#{receiver}.#{call}\n" }.join
        expect(reports("#{source}#{receiver}.no_such_method\n")).to eq([[calls.size + 1, "call.undefined-method"]])
      end
    end

    it "accepts the memory methods on a parameter narrowed to IO::Buffer" do
      expect(reports(<<~RUBY)).to eq([[4, "call.undefined-method"]])
        def release(buffer)
          buffer.free if buffer.is_a?(IO::Buffer)
          buffer.resize(4) if IO::Buffer === buffer
          buffer.no_such_method if buffer.is_a?(IO::Buffer)
        end
      RUBY
    end

    it "accepts SSLServer#timeout and #timeout=" do
      skip "rbs 3.x declares neither" unless RbsLine.v4_3?

      expect(reports(<<~RUBY, config: { "libraries" => ["openssl"] })).to eq([[4, "call.undefined-method"]])
        def limit(server)
          server.timeout if server.is_a?(OpenSSL::SSL::SSLServer)
          server.timeout = 1 if server.is_a?(OpenSSL::SSL::SSLServer)
          server.no_such_method if server.is_a?(OpenSSL::SSL::SSLServer)
        end
      RUBY
    end
  end

  # A second direct `def` of an overlay's method would take the whole class down to `Dynamic[top]` from rbs 4.4 on.
  it "lets a project signature declare the same method" do
    skip "rbs declares _id2ref itself below 4.4" unless RbsLine.v4_4?

    sig = { "object_space.rbs" => "module ObjectSpace\n  def self._id2ref: (Integer) -> String\nend\n" }
    expect(reports("ObjectSpace._id2ref(1).upcase\nObjectSpace._id2ref(1).nope\nObjectSpace.nope\n", sig: sig))
      .to eq([[2, "call.undefined-method"], [3, "call.undefined-method"]])
  end
end
