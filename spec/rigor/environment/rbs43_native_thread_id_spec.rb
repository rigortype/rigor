# frozen_string_literal: true

# Issue #4517 — rbs 4.3 made the return of `Thread#native_thread_id` optional. `data/core_overlay/` adds the
# `Integer | untyped` arm that #4514 gave `IO#pid` (`rbs43_narrowed_signatures_spec.rb`), on every rbs line. Every
# program in an `accepts` example runs on CRuby 4.0.10.
#
# This file lives under `spec/rigor/environment` because that is what CI's rbs-compat job runs.
require "spec_helper"

RSpec.describe "Thread#native_thread_id under rbs 4.3 (#4517)", type: :runner do
  def reports(source)
    analyze(source).diagnostics.map { |d| [d.line, d.qualified_rule] }
  end

  it "accepts arithmetic on the thread id, as the issue's program does" do
    expect(reports(<<~RUBY)).to eq([])
      id = Thread.current.native_thread_id
      puts id + 1
    RUBY
  end

  # The nil a method's return carries stays possible, so a test of it is not constant.
  it "keeps the nil possible through a method's return" do
    expect(reports(<<~RUBY)).to eq([])
      def tid_of = Thread.current.native_thread_id
      missing = tid_of.nil?
      puts "none" if missing   # none
    RUBY
  end

  # Guard, not a fix pin: it passes on the upstream `Integer?` too, so it only stops a change from reporting a global's
  # value as possibly nil.
  it "keeps the nil possible through a global variable" do
    expect(reports(<<~RUBY)).to eq([])
      $tid = Thread.current.native_thread_id
      puts $tid + 1
    RUBY
  end

  # The same answer `IO#pid` gives: the `untyped` arm lets a misspelled method on the value through.
  it "reports nothing for a misspelled method on the value, as on IO#pid" do
    expect(reports("Thread.current.native_thread_id.no_such\n")).to eq([])
    expect(reports("io = IO.for_fd(0, autoclose: false)\nio.pid.no_such\n")).to eq([])
  end

  # Guard: `Thread#name` keeps its optional return, where `nil` is an ordinary answer, and this example survives the
  # overlay's removal too. It stops a widening of the arm from reaching `Thread#name`.
  it "still reports a possible nil receiver on Thread#name through a local" do
    expect(reports("name = Thread.current.name\nputs name.upcase\n")).to eq([[2, "call.possible-nil-receiver"]])
  end
end
