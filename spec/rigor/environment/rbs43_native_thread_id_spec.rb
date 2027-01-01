# frozen_string_literal: true

# Issue #4517 — rbs 4.3 made the return of `Thread#native_thread_id` optional. `data/core_overlay/` adds the
# `Integer | untyped` arm that #4514 gave `IO#pid` (`rbs43_narrowed_signatures_spec.rb`), on every rbs line. Every
# program in an `accepts` example runs on CRuby 4.0.10.
#
# This file lives under `spec/rigor/environment` because that is what CI's rbs-compat job runs.
require "spec_helper"

RSpec.describe "Thread#native_thread_id under rbs 4.3 (#4517)", type: :runner do
  let(:rbs43) { Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.3") }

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
      puts "none" if missing
    RUBY
  end

  it "keeps the nil possible through a global variable" do
    expect(reports(<<~RUBY)).to eq([])
      $tid = Thread.current.native_thread_id
      missing = $tid.nil?
      puts "none" if missing
    RUBY
  end

  # The same answer `IO#pid` gives: the `untyped` arm lets a misspelled method on the value through.
  it "reports nothing for a misspelled method on the value, as on IO#pid" do
    expect(reports("Thread.current.native_thread_id.no_such\n")).to eq([])
    expect(reports("io = IO.for_fd(0, autoclose: false)\nio.pid.no_such\n")).to eq([])
  end

  # Guard: `Thread#name` keeps the return its rbs declares, which is optional from 4.3 on and where `nil` is an
  # ordinary answer. This example survives the overlay's removal; it stops a widening of the arm from reaching it.
  it "still reports a possible nil receiver on Thread#name through a local, where rbs declares it" do
    expected = rbs43 ? [[2, "call.possible-nil-receiver"]] : []
    expect(reports("name = Thread.current.name\nputs name.upcase\n")).to eq(expected)
  end
end
