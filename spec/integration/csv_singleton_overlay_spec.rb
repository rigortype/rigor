# frozen_string_literal: true

require "spec_helper"

# Issue #4308 — no rbs line declares `CSV.filter`, `generate_line`, `generate_lines`, `instance`, `open` or `table`, so
# Rigor reported calls csv 3.3.5 answers under Ruby 4.0, and `CSV.open` resolved to `Kernel#open`.
# `data/core_overlay/csv_gaps.rbs` declares them, untyped.
RSpec.describe "CSV singleton overlay (#4308)", type: :runner do
  def analyzed(source, sig: {})
    analyze(%(require "csv"\nrequire "rigor/testing"\ninclude Rigor::Testing\n#{source}), sig: sig)
  end

  def reports(source, sig: {})
    # On rbs 3.x the preamble's top-level `include` reads as an unresolved top-level call.
    shown = analyzed(source, sig: sig).diagnostics.reject do |d|
      d.severity == :info || d.qualified_rule == "call.unresolved-toplevel"
    end
    shown.map { |d| [d.qualified_rule, d.message] }
  end

  def dumped(source, sig: {})
    analyzed(source, sig: sig).diagnostics.filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
    end
  end

  it "reports nothing on the calls csv answers" do
    expect(reports(<<~RUBY)).to eq([])
      def f(path)
        CSV.table(path)                                       # CSV::Table
        CSV.generate_line(%w[a b]).upcase                     # "A,B\\n"
        CSV.generate_lines([%w[a b]]).upcase                  # "A,B\\n"
        CSV.instance($stdout).flush                           # a CSV
        CSV.instance($stdout) { |csv| csv.add_row([1]) }
        CSV.filter("a,b\\n", +"") { |row| row }
        CSV.open(path, "a") { |w| w.add_row(%w[7 8]) }        # appends the row
        io = CSV.open(path)
        io.shift
        io.close
      end
    RUBY
  end

  it "still reports a method CSV does not have" do
    expect(reports("CSV.no_such_method\n")).to eq(
      [["call.undefined-method", "undefined method `no_such_method' for singleton(CSV)"]]
    )
  end

  # `Kernel#open` typed the block form as the block's answer; the declaration keeps that.
  it "answers what the block answers for open and instance, and Dynamic without one" do
    expect(dumped(<<~RUBY)).to eq(["1", "2", "Dynamic[top]", "Dynamic[top]", "Dynamic[top]"])
      def f(path)
        dump_type(CSV.open(path) { |_csv| 1 })                # 1
        dump_type(CSV.instance($stdout) { |_csv| 2 })         # 2
        dump_type(CSV.open(path))                             # a CSV
        dump_type(CSV.generate_line([1]))                     # "1\\n"
        dump_type(CSV.table(path))                            # CSV::Table
      end
    RUBY
  end

  # A second direct `def self.open` would be a DuplicatedMethodDefinitionError; the extended module stands down.
  it "lets a project's own signature win" do
    sig = { "csv.rbs" => "class CSV\n  def self.open: (String) -> Symbol\nend\n" }

    expect(dumped(%(dump_type(CSV.open("a"))\n), sig: sig)).to eq(["Symbol"])
  end
end
