# frozen_string_literal: true

# Issue #4509 — rbs 4.3 made the returns of `IO#pid` and `SystemCallError#errno` optional and narrowed the parameter of
# `Thread.handle_interrupt`, which reported correct code. `data/core_overlay/` adds an arm to each. Every program in an
# `accepts` example runs on CRuby 4.0.10.
#
# This file lives under `spec/rigor/environment` because that is what CI's rbs-compat job runs.
require "spec_helper"

RSpec.describe "signatures rbs 4.3 narrowed (#4509)", type: :runner do
  # Warnings too: a wrong fix would report a condition on the value as constant.
  def reports(source)
    analyze(source).diagnostics.map { |d| [d.line, d.qualified_rule] }
  end

  let(:rbs43) { Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.3") }

  describe "IO#pid" do
    it "accepts a popen pipe's pid as an argument and as a receiver" do
      expect(reports(<<~RUBY)).to eq([])
        io = IO.popen("true", "r+")
        Process.detach(io.pid)
        pid = io.pid
        puts pid + 1
        Process.detach(pid)
      RUBY
    end

    # Ruby answers `nil` for an IO `popen` did not make, as here, so neither answer of a condition is constant.
    [
      "puts 1 if io.pid", "puts 1 unless io.pid", "puts 1 if io.pid == nil", "puts io.pid&.to_s", "puts(io.pid || 0)",
      "case io.pid\nwhen nil then puts 1\nwhen Integer then puts 2\nend",
      # Each keeps what the nil test answered, which a plain `Integer` return would make constant.
      "none = io.pid.nil?\nputs 1 if none",
      "none = false\nnone = true unless io.pid\nputs 1 if none",
      "pid = io.pid\nchild = pid.nil? ? nil : 1\nputs 1 unless child"
    ].each do |use|
      it "reports nothing for #{use.inspect}" do
        expect(reports("io = IO.for_fd(0, autoclose: false)\n#{use}\n")).to eq([])
      end
    end

    it "reads a condition on a method or an instance variable that holds it as open" do
      expect(reports(<<~RUBY)).to eq([])
        class Child
          def initialize
            @io = IO.popen("true")
            @pid = @io.pid
          end

          def pid = @io.pid

          def go
            puts 1 if @pid
            puts 2 if pid.nil?
            Process.detach(pid)
          end
        end
      RUBY
    end

    # Each value leaves the method or the local that read it, where the mark of `%a{implicitly-returns-nil}` is lost.
    it "keeps the nil possible through a method's return" do
      expect(reports(<<~RUBY)).to eq([])
        module Pipes
          def self.pid_of(io) = io.pid
          def self.child?(io) = !pid_of(io).nil?
        end
        puts(Pipes.child?(IO.popen("true")) ? "child" : "none")   # child
        puts "child" if Pipes.child?(IO.popen("true"))            # child
        puts "none" unless Pipes.child?(File.open("/dev/null"))   # none
      RUBY
    end

    it "keeps the nil possible through a global variable" do
      expect(reports(<<~RUBY)).to eq([])
        $child = IO.for_fd(0, autoclose: false).pid
        missing = $child.nil?
        puts "none" if missing   # none
      RUBY
    end

    it "keeps the nil possible through the block of handle_interrupt" do
      expect(reports(<<~RUBY)).to eq([])
        MASK = { Exception => :never }.freeze
        def guarded(io) = Thread.handle_interrupt(MASK) { io.pid }
        missing = guarded(File.open("/dev/null")).nil?
        puts "none" if missing   # none
      RUBY
    end

    it "accepts a method that only nil has" do
      expect(reports("puts IO.for_fd(0, autoclose: false).pid.to_a.size\n")).to eq([]) # 0
    end

    it "accepts a project's own pid that answers another type" do
      rules = reports(<<~RUBY).map(&:last)
        class IO; def pid = "x"; end
        puts IO.for_fd(0, autoclose: false).pid.upcase   # X
      RUBY

      expect(rules).not_to include("call.undefined-method")
    end

    it "still reports a wrong argument to Process.detach" do
      expect(reports("Process.detach(\"x\")\nProcess.detach(nil)\n"))
        .to eq([[1, "call.argument-type-mismatch"], [2, "call.argument-type-mismatch"]])
    end

    # A known limit, not the wanted answer: the pid is `nil`, and CRuby raises `TypeError`.
    it "does not report the pid of an IO that popen did not make" do
      expect(reports("Process.detach(IO.for_fd(0, autoclose: false).pid)\n")).to eq([])
    end
  end

  describe "SystemCallError#errno" do
    it "accepts arithmetic on a rescued error's number, and a nil test of it" do
      expect(reports(<<~RUBY)).to eq([])
        begin
          File.open("/nonexistent")
        rescue SystemCallError => e
          code = e.errno
          puts code + 1
          none = e.errno.nil?
          puts 1 if none
        end
      RUBY
    end

    it "keeps the nil of an error without a number possible through a method's return" do
      expect(reports(<<~RUBY)).to eq([])
        def code_of(error) = error.errno
        begin
          raise SystemCallError, "b"
        rescue SystemCallError => e
          missing = code_of(e).nil?
          puts "no number" if missing   # no number
        end
      RUBY
    end
  end

  describe "Thread.handle_interrupt" do
    it "accepts a mask read from a constant" do
      expect(reports(<<~RUBY)).to eq([])
        NEVER = { Exception => :never }.freeze
        Thread.handle_interrupt(NEVER) { 1 }
        MANY = { RuntimeError => :never, Kernel => :on_blocking }.freeze
        Thread.handle_interrupt(MANY) { 1 }
      RUBY
    end

    it "accepts a literal mask, a local one, a module key and several keys" do
      expect(reports(<<~RUBY)).to eq([])
        require "timeout"
        Thread.handle_interrupt(Exception => :never) { 1 }
        mask = { Exception => :never }
        Thread.handle_interrupt(mask) { 1 }
        Thread.handle_interrupt(Timeout::ExitException => :immediate) { 1 }
        Thread.handle_interrupt(Object => :immediate) { 1 }
        Thread.handle_interrupt(Kernel => :immediate) { 1 }
        Thread.handle_interrupt(RuntimeError => :never, IOError => :on_blocking) { 1 }
      RUBY
    end

    # Below rbs 4.3 the method takes and answers `untyped`.
    it "keeps the type of the block's value" do
      expect(reports(<<~RUBY)).to eq(rbs43 ? [[2, "call.undefined-method"], [3, "call.undefined-method"]] : [])
        NEVER = { Exception => :never }.freeze
        Thread.handle_interrupt(NEVER) { "x" }.no_such
        Thread.handle_interrupt(Exception => :never) { "x" }.no_such
      RUBY
    end

    # No report shows the key: the argument check over several arms compares the class of the argument alone.
    it "declares a Module key and a Symbol value" do
      skip "the overlay loads from rbs 4.3" unless rbs43

      definition = Rigor::Environment::RbsLoader.new(libraries: []).singleton_definition("Thread")
      expect(definition.methods[:handle_interrupt].method_types.first.to_s)
        .to eq("[T] (::Hash[::Module, ::Symbol] hash) { (nil) -> T } -> T")
    end

    # CRuby raises `TypeError` and `ArgumentError`.
    it "still reports an argument that is not a Hash, and a missing one" do
      expected = [[2, "call.wrong-arity"]]
      expected.unshift([1, "call.argument-type-mismatch"]) if rbs43

      expect(reports("Thread.handle_interrupt(1) { 1 }\nThread.handle_interrupt { 1 }\n")).to eq(expected)
    end

    # Known limits, not the wanted answers: CRuby raises `TypeError` for a class in place of the mask and
    # `ArgumentError` for an unknown one.
    it "does not report a class in place of the mask, or an unknown mask in a constant" do
      expect(reports(<<~RUBY)).to eq([])
        Thread.handle_interrupt(Exception) { 1 }
        BAD = { Exception => :bogus }.freeze
        Thread.handle_interrupt(BAD) { 1 }
      RUBY
    end
  end
end
