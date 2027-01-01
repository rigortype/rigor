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

  # A signature resolves the alias `Monitor` to its target while the guard spells the alias. `Mutex` and `Queue` are
  # aliases on every rbs line, and had the same gap.
  describe "a guard that names an aliased class" do
    %w[Monitor MonitorMixin::ConditionVariable Mutex Queue].each do |name|
      {
        "is_a?" => "raise if value.is_a?(#{name})\nholder.str(value)",
        "instance_of?" => "raise if value.instance_of?(#{name})\nholder.str(value)",
        "===" => "raise if #{name} === value\nholder.str(value)",
        "case" => "case value\nwhen #{name} then value.hash\nelse holder.str(value)\nend"
      }.each do |guard, body|
        it "rules #{name} out of the false edge of #{guard}" do
          sig = { "holder.rbs" => <<~RBS }
            class Holder
              def value: () -> (String | #{name})
              def str: (String s) -> void
            end
          RBS
          expect(reports("holder = Holder.new\nvalue = holder.value\n#{body}\n", sig: sig)).to eq([])
        end
      end
    end

    it "finds the methods the project adds to the class on every guard's true edge" do
      sig = { "lock.rbs" => "class Lock\n  def monitor: () -> Monitor\n  def queue: () -> Queue\nend\n" }
      expect(reports(<<~RUBY, sig: sig)).to eq([[14, "call.undefined-method"]])
        class Monitor
          def mine = 1
        end
        class Queue
          def mine = 1
        end
        monitor = Lock.new.monitor
        queue = Lock.new.queue
        monitor.mine if monitor.is_a?(Monitor)
        monitor.mine if monitor.instance_of?(Monitor)
        queue.mine if Queue === queue
        case queue
        when Queue then queue.mine
        end; monitor.no_such_method if monitor.is_a?(Monitor)
      RUBY
    end

    it "finds a refinement of the class on a value typed from a signature" do
      sig = { "lock.rbs" => "class Lock\n  def monitor: () -> Monitor\n  def mutex: () -> Mutex\nend\n" }
      # rbs 3.x does not declare the top-level `using`, which is another rule's report.
      undefined = reports(<<~RUBY, sig: sig).select { |_, rule| rule == "call.undefined-method" }
        module Twice
          refine Monitor do
            def twice = 2
          end
          refine Mutex do
            def twice = 2
          end
        end
        using Twice
        Lock.new.monitor.twice
        Lock.new.mutex.twice
        monitor = Lock.new.monitor
        monitor.twice
        monitor.no_such_method
      RUBY
      expect(undefined).to eq([[14, "call.undefined-method"]])
    end

    it "keeps the class's methods on the true edge, and another class on the false edge" do
      sig = { "holder.rbs" => <<~RBS }
        class Holder
          def value: () -> (String | Mutex)
          def other: () -> (String | Queue)
          def str: (String s) -> void
        end
      RBS
      expect(reports(<<~RUBY, sig: sig)).to eq([[3, "call.undefined-method"], [6, "call.argument-type-mismatch"]])
        value = Holder.new.value
        value.lock if value.instance_of?(Mutex)
        value.no_such_method if value.is_a?(Mutex)
        other = Holder.new.other
        raise if other.is_a?(Mutex)
        Holder.new.str(other)
      RUBY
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

  # `Socket` and `Delegator` would otherwise be classes nothing else declares.
  it "opens no class whose library is not loaded" do
    loader = Rigor::Environment::RbsLoader.new(libraries: [])
    expect(%w[Delegator Socket TCPSocket OpenSSL::SSL::SocketForwarder].select { |name| loader.class_known?(name) })
      .to eq([])
  end

  # A second direct `def` of an overlay's method would take the whole class down to `Dynamic[top]` from rbs 4.4 on.
  it "lets a project signature declare the same method" do
    skip "rbs declares _id2ref itself below 4.4" unless RbsLine.v4_4?

    sig = { "object_space.rbs" => "module ObjectSpace\n  def self._id2ref: (Integer) -> String\nend\n" }
    expect(reports("ObjectSpace._id2ref(1).upcase\nObjectSpace._id2ref(1).nope\nObjectSpace.nope\n", sig: sig))
      .to eq([[2, "call.undefined-method"], [3, "call.undefined-method"]])
  end
end
