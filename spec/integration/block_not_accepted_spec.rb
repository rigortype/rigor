# frozen_string_literal: true

# Issue #4193 — `call.block-not-accepted`: a block passed to a project `def` that declares `&nil` (Ruby 4.1).
#
# The rule reads the same source lane as `call.wrong-arity` (#992), so most of this file is declines. Every
# decline is a pair over one fixture: the control without the trigger fires, and the same project with the
# trigger added stays silent.
require "spec_helper"
require "fileutils"
require "tmpdir"
require "prism"

require "rigor/analysis/runner"
require "rigor/configuration"

RSpec.describe "call.block-not-accepted on a `def` that declares `&nil` (#4193)" do
  before do
    skip "prism 1.x does not parse `&nil`" unless Prism.const_defined?(:NoBlockParameterNode, false)
  end

  around do |example|
    Dir.mktmpdir("rigor-block-not-accepted-") { |dir| Dir.chdir(dir) { example.run } }
  end

  def write_files(files)
    files.each do |relative, contents|
      FileUtils.mkdir_p(File.dirname(relative))
      File.write(relative, contents)
    end
  end

  def configuration(extra = {})
    defaults = Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib], "workers" => 0, "target_ruby" => "4.1")
    Rigor::Configuration.new(defaults.merge(extra))
  end

  def diagnostics(files, extra_config = {})
    write_files(files)
    runner = Rigor::Analysis::Runner.new(configuration: configuration(extra_config), cache_store: nil)
    guarded_run(runner, %w[lib]).diagnostics
  end

  # `[path, line, message]` for every `call.block-not-accepted` the run reports.
  def rejected(files, extra_config = {})
    diagnostics(files, extra_config)
      .select { |d| d.rule == "call.block-not-accepted" }
      .map { |d| [d.path.delete_prefix("lib/"), d.line, d.message] }
  end

  def lines(files, extra_config = {})
    rejected(files, extra_config).map { |_path, line, _message| line }
  end

  let(:widget) do
    <<~RUBY
      class Widget
        def quiet(&nil)
          42
        end

        def self.build(name, &nil)
          name
        end

        def loud(&block)
          42
        end

        def plain
          42
        end
      end
    RUBY
  end

  describe "the issue's repro" do
    it "fires on a literal block, a `do` block, a symbol block-pass and a lambda block-pass" do
      expect(rejected("lib/widget.rb" => widget, "lib/use.rb" => <<~RUBY)).to eq(
        Widget.new.quiet { 1 }
        Widget.new.quiet do
          1
        end
        Widget.new.quiet(&:to_s)
        Widget.new.quiet(&-> { 1 })
        Widget.build("a") { 1 }
      RUBY
        [["use.rb", 1, "block passed to `quiet' on Widget, which accepts no block (`&nil`)"],
         ["use.rb", 2, "block passed to `quiet' on Widget, which accepts no block (`&nil`)"],
         ["use.rb", 5, "block passed to `quiet' on Widget, which accepts no block (`&nil`)"],
         ["use.rb", 6, "block passed to `quiet' on Widget, which accepts no block (`&nil`)"],
         ["use.rb", 7, "block passed to `build' on Widget, which accepts no block (`&nil`)"]]
      )
    end

    it "is an error under every severity profile, by each profile's own row" do
      %w[lenient balanced strict].each do |profile|
        found = diagnostics({ "lib/widget.rb" => widget, "lib/use.rb" => "Widget.new.quiet { 1 }\n" },
                            "severity_profile" => profile)
        expect(found.select { |d| d.rule == "call.block-not-accepted" }.map(&:severity)).to eq([:error])
        expect(Rigor::Configuration::SeverityProfile::PROFILES.fetch(profile.to_sym))
          .to include("call.block-not-accepted" => :error)
      end
      expect(Rigor::Analysis::CheckRules::ALL_RULES).to include("call.block-not-accepted")
    end

    it "is silenced by a `rigor:disable` marker on the call line" do
      expect(lines("lib/widget.rb" => widget, "lib/use.rb" => <<~RUBY)).to eq([1])
        Widget.new.quiet { 1 }
        Widget.new.quiet { 1 } # rigor:disable call.block-not-accepted
      RUBY
    end
  end

  describe "calls that pass no block, or may pass none" do
    it "stays silent without a block, with `&nil`, and with a block-pass that may be nil" do
      expect(lines("lib/widget.rb" => widget, "lib/use.rb" => <<~RUBY)).to eq([1])
        Widget.new.quiet { 1 }
        Widget.new.quiet
        Widget.new.quiet(&nil)
        handler = ARGV.empty? ? nil : proc { 1 }
        Widget.new.quiet(&handler)
        Widget.new.quiet(&method(:puts))
      RUBY
    end

    it "stays silent on a method that takes a block parameter or declares none" do
      expect(lines("lib/widget.rb" => widget, "lib/use.rb" => <<~RUBY)).to eq([1])
        Widget.new.quiet { 1 }
        Widget.new.loud { 1 }
        Widget.new.plain { 1 }
      RUBY
    end

    it "stays silent on an implicit-self call" do
      expect(lines("lib/widget.rb" => <<~RUBY)).to eq([10])
        class Widget
          def quiet(&nil)
            42
          end

          def run
            quiet { 1 }
          end
        end
        Widget.new.quiet { 1 }
      RUBY
    end
  end

  describe "definitions the rule cannot attribute the call to" do
    # Each trigger is appended to the fixture whose control fires on line 1 of `use.rb`.
    def lines_with(trigger)
      files = { "lib/widget.rb" => widget, "lib/use.rb" => "Widget.new.quiet { 1 }\n" }
      files["lib/trigger.rb"] = trigger unless trigger.nil?
      lines(files)
    end

    it "fires on the control" do
      expect(lines_with(nil)).to eq([1])
    end

    it "declines when a reopening defines the name without `&nil`" do
      expect(lines_with(<<~RUBY)).to eq([])
        class Widget
          def quiet(&block) = 1
        end
      RUBY
    end

    it "declines when a project subclass redefines the name without `&nil`" do
      expect(lines_with(<<~RUBY)).to eq([])
        class Gadget < Widget
          def quiet = 1
        end
      RUBY
    end

    it "keeps firing when a project subclass redefines the name with the same `&nil` list" do
      expect(lines_with(<<~RUBY)).to eq([1])
        class Gadget < Widget
          def quiet(&nil) = 1
        end
      RUBY
    end

    it "declines when the name is also an alias target" do
      expect(lines_with(<<~RUBY)).to eq([])
        class Widget
          alias_method :quiet, :loud
        end
      RUBY
    end

    it "declines when `define_method` contributes the name" do
      expect(lines_with(<<~RUBY)).to eq([])
        class Widget
          define_method(:quiet) { |&block| 1 }
        end
      RUBY
    end

    it "declines when the class answers unknown names through `method_missing`" do
      expect(lines_with(<<~RUBY)).to eq([])
        class Widget
          def method_missing(name, *args, &block) = 1
          def respond_to_missing?(name, include_private = false) = true
        end
      RUBY
    end

    it "declines when a mixin the project does not declare sits on the chain" do
      expect(lines_with(<<~RUBY)).to eq([])
        class Widget
          prepend UnknownExtension
        end
      RUBY
    end
  end

  describe "a method a signature declares" do
    it "leaves the call to the signature" do
      files = {
        "lib/widget.rb" => widget,
        "lib/use.rb" => "Widget.new.quiet { 1 }\n",
        "sig/widget.rbs" => <<~RBS
          class Widget
            def quiet: () ?{ () -> Integer } -> Integer
          end
        RBS
      }
      expect(lines(files)).to eq([])
    end
  end

  describe "the positional rule beside it" do
    it "leaves a call whose count is wrong to `call.wrong-arity`, as Ruby raises for the count first" do
      found = diagnostics("lib/widget.rb" => widget, "lib/use.rb" => <<~RUBY)
        Widget.new.quiet(1) { 1 }
        Widget.build { 1 }
        Widget.build("a") { 1 }
      RUBY
      expect(found.map { |d| [d.line, d.rule] }).to contain_exactly(
        [1, "call.wrong-arity"], [2, "call.wrong-arity"], [3, "call.block-not-accepted"]
      )
    end

    it "keeps the count checked where a subclass or a mixin differs from the class only in `&nil`" do
      found = diagnostics("lib/a.rb" => <<~RUBY)
        class Base
          def run(a) = 1
        end

        class Sub < Base
          def run(a, &nil) = 2
        end

        module Mixed
          def go(a, &nil) = 1
        end

        class Host
          include Mixed
        end

        Base.new.run
        Sub.new.run
        Host.new.go
      RUBY
      expect(found.select { |d| d.rule == "call.wrong-arity" }.map(&:line)).to eq([17, 18, 19])
    end

    it "keeps the count checked where a conditional `def` differs from the one it shadows only in `&nil`" do
      found = diagnostics("lib/a.rb" => <<~RUBY)
        class Base
          def run(a) = 1
          def self.build(a) = a
        end

        class Sub < Base
          if ENV["X"]
            def run(a, &nil) = 2
            def self.build(a, &nil) = a
          end
        end

        Sub.new.run
        Sub.build
      RUBY
      expect(found.select { |d| d.rule == "call.wrong-arity" }.map(&:line)).to eq([13, 14])
    end

    it "keeps the count checked where a mixin and a conditional `def` at one level differ only in `&nil`" do
      found = diagnostics("lib/a.rb" => <<~RUBY)
        module Plain
          def go(a) = 1
        end

        class Base
          def go(a) = 0
        end

        class Sub < Base
          include Plain
          def go(a, &nil) = 2 if ENV["X"]
        end

        Sub.new.go
      RUBY
      expect(found.select { |d| d.rule == "call.wrong-arity" }.map(&:line)).to eq([14])
    end

    it "requires a class and its mixin to agree on `&nil` for the block, and only on the count for the count" do
      found = diagnostics("lib/a.rb" => <<~RUBY)
        module Plain
          def go(a) = 1
        end

        class Host
          prepend Plain
          def go(a, &nil) = 2
        end

        Host.new.go
        Host.new.go(1) { 1 }
      RUBY
      expect(found.map { |d| [d.line, d.rule] }).to eq([[10, "call.wrong-arity"]])
    end

    it "reports the block where the method takes a required keyword or the call passes a splat" do
      expect(lines("lib/a.rb" => <<~RUBY)).to eq([7, 8])
        class Keyed
          def need(a, key:, &nil) = a
          def take(a, &nil) = a
        end

        args = [1]
        Keyed.new.need { 1 }
        Keyed.new.take(*args, *args) { 1 }
      RUBY
    end

    it "stays silent on the block where only the subclass declares `&nil`" do
      expect(lines("lib/a.rb" => <<~RUBY)).to eq([10])
        class Base
          def run(&block) = 1
        end

        class Sub < Base
          def run(&nil) = 2
        end

        Base.new.run { 1 }
        Sub.new.run { 1 }
      RUBY
    end
  end

  describe "a definition on the receiver object itself" do
    it "declines when the local's object defines the name, and fires on another local" do
      expect(lines("lib/widget.rb" => widget, "lib/use.rb" => <<~RUBY)).to eq([2])
        plain = Widget.new
        plain.quiet { 1 }
        stubbed = Widget.new
        def stubbed.quiet(&block) = block.call
        stubbed.quiet { 1 }
        opened = Widget.new
        class << opened
          def quiet = 1
        end
        opened.quiet { 1 }
        given = Widget.new
        given.define_singleton_method(:quiet) { |&block| 1 }
        given.quiet { 1 }
      RUBY
    end

    # Issue #4201 — a definition on an object no local in scope names is invisible to the source lane, as it is
    # to `call.wrong-arity`. Flip this when #4201 is fixed: the line must then be silent.
    it "still fires when a constant's object defines the name (#4201)" do
      expect(lines("lib/widget.rb" => widget, "lib/use.rb" => <<~RUBY)).to eq([3])
        STUB = Widget.new
        def STUB.quiet(&block) = block.call
        STUB.quiet { 1 }
      RUBY
    end
  end

  describe "a refinement in effect" do
    it "declines where a refinement of the class redefines the name, and fires without `using`" do
      files = {
        "lib/widget.rb" => widget,
        "lib/refined.rb" => <<~RUBY,
          module Louder
            refine Widget do
              def quiet(&block) = block.call
            end
          end
        RUBY
        "lib/plain.rb" => "Widget.new.quiet { 1 }\n",
        "lib/using.rb" => "using Louder\nWidget.new.quiet { 1 }\n"
      }
      expect(rejected(files).map { |path, line, _message| [path, line] }).to eq([["plain.rb", 1]])
    end
  end

  describe "target_ruby below 4.1" do
    it "reports the syntax error and no block diagnostic" do
      found = diagnostics({ "lib/widget.rb" => widget, "lib/use.rb" => "Widget.new.quiet { 1 }\n" },
                          "target_ruby" => "4.0")
      expect(found.map(&:rule)).not_to include("call.block-not-accepted")
      expect(found.map(&:path)).to include("lib/widget.rb")
    end
  end
end
