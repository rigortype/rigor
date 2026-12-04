# frozen_string_literal: true

require "spec_helper"

# Issue #3635 — a one-time guard on the module object: the body sets `@done = false`, and a method the module runs on
# itself reads `@done` before setting it. Each comment gives Ruby 4.0.5's output of `Once.run; Once.run`.
RSpec.describe "a module ivar the body sets and a self-run method reads (#3635)", type: :runner do
  def folds(source)
    analyze(files: { "once.rb" => source }).diagnostics
                                           .select { |d| d.rule.start_with?("flow.always-") }
                                           .map { |d| [d.rule, d.line] }
  end

  def once(header, defn, guard = "return if @done", init = "@done = false")
    "module Once\n  #{init}\n  #{header}\n  #{defn}\n    #{guard}\n    @done = true\n    puts 'ran'\n  end\n" \
      "#{'  end' if header == 'class << self'}\nend\nOnce.run\nOnce.run\n"
  end

  # Ruby: `ran` once for each. `def self.run` and `class << self` are guards: their read was `Dynamic[top]` before.
  [["module_function", "def run"], ["extend self", "def run"], ["", "def self.run"],
   ["class << self", "def run"]].each do |header, defn|
    it "does not fold `return if @done` under `#{header} #{defn}`" do
      expect(folds(once(header, defn))).to eq([])
    end
  end

  # Ruby: `ran` twice: `@done` is `true` on the module object whenever `run` reads it (a control, and a guard).
  it "still folds a read the body and the def both set to `true`" do
    source = once("module_function", "def run", "return unless @done", "@done = true")

    expect(folds(source)).to eq([["flow.always-truthy-condition", 5]])
  end
end
