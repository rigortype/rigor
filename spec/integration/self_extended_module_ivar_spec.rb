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

  # Ruby: `ran` twice: `Once.run` reads `@ready` as `true`, but an includer's instance reads it as `nil`.
  it "seeds no ivar only the body writes" do
    expect(folds(once("extend self", "def run", "return unless @ready", "@ready = true"))).to eq([])
  end

  # Review of #3681 — a def that is no module function runs only on an includer's instance, which never holds the
  # body's `"a"`. Ruby prints `1` for each. The last two are guards here: `get` reads `"a" | 1` without the fix, but the
  # rule does not fire on those layouts; the census examples in `class_ivar_index_spec.rb` pin them.
  [["  def helper = 1\n  module_function :helper\n", ""], ["", "  module_function\n"],
   ["  module_function\n  public\n", ""]].each do |before, after|
    it "does not join the body's write into a def that is no module function: #{(before + after).inspect}" do
      source = "module Helpers\n  @x = 'a'\n#{before}  def set = @x = 1\n  def get = @x\n#{after}" \
               "end\nclass User\n  include Helpers\n  def go = (set; get)\nend\np User.new.go\n"
      sig = { "helpers.rbs" => "module Helpers\n  def get: () -> Integer\nend\n" }
      rules = analyze(files: { "helpers.rb" => source }, sig: sig).diagnostics.map(&:rule)

      expect(rules).not_to include("def.return-type-mismatch")
    end
  end

  # Review round 2 of #3681 — `set` is a module function, but `get` reads `@x` on an includer's instance only, which
  # never holds the body's `"a"`. Ruby prints `1` for each.
  ["", "  public :set\n"].each do |reset|
    it "does not join the body's write into an ivar an instance-only def reads: #{reset.inspect}" do
      source = "module Shared\n  @x = 'a'\n  def helper = 1\n  module_function :helper\n  def set = @x = 1\n  " \
               "module_function :set\n#{reset}  def get = @x\nend\nclass User\n  include Shared\n  " \
               "def go = (set; get)\nend\np User.new.go\n"
      sig = { "shared.rbs" => "module Shared\n  def get: () -> Integer\nend\n" }
      rules = analyze(files: { "shared.rb" => source }, sig: sig).diagnostics.map(&:rule)

      expect(rules).not_to include("def.return-type-mismatch")
    end
  end

  # Review round 3 of #3681 — a reopening of the module, in the same file or another, holds `get`, which runs on an
  # includer's instance only. Ruby prints `1` for each. The other-file example is a guard: that file's census never
  # saw the body's `"a"` before this rule either.
  { "the same file" => { "shared.rb" => "%<a>s%<b>s%<use>s" },
    "another file" => { "shared.rb" => "%<a>s", "get.rb" => "%<b>s%<use>s" } }.each do |where, layout|
    it "does not join the body's write for a module reopened in #{where}" do
      parts = { a: "module Shared\n  @x = 'a'\n  def set = @x = 1\n  module_function :set\nend\n",
                b: "module Shared\n  def get = @x\nend\n",
                use: "class User\n  include Shared\n  def go = (set; get)\nend\np User.new.go\n" }
      files = layout.transform_values { |template| format(template, **parts) }
      sig = { "shared.rbs" => "module Shared\n  def get: () -> Integer\nend\n" }

      expect(analyze(files: files, sig: sig).diagnostics.map(&:rule)).not_to include("def.return-type-mismatch")
    end
  end
end
