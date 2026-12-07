# frozen_string_literal: true

# Issue #3795 — a class name inside a `rigor:v1:` payload written in Ruby source resolves where the method is declared,
# as RBS resolves the `@rbs` / `#:` type beside it, on both inline readers and in every spelling that reaches the
# engine as the annotation. A name that resolves to no class is reported and applies nothing.

require "spec_helper"

unless defined?(RBS_INLINE_PLUGIN_LIB)
  RBS_INLINE_PLUGIN_LIB = File.expand_path(
    "../../../plugins/rigor-rbs-inline/lib", __dir__
  )
end
$LOAD_PATH.unshift(RBS_INLINE_PLUGIN_LIB) unless $LOAD_PATH.include?(RBS_INLINE_PLUGIN_LIB)
require "rigor-rbs-inline"

# The spellings of a return refinement the issue's examples run under.
module PayloadNameSpellings
  # The comment lines that state `payload` (a refinement) for a method's return, beside the plain RBS type `plain`.
  # The built-in reader does not read an own-line `# @rbs %a{…}` (it reports the line), so it is the gem's alone.
  ALL = {
    "`# @rbs %a{…}`" => [%w[rbs-inline], lambda { |payload, plain|
      ["# @rbs %a{rigor:v1:return: #{payload}}", "# @rbs return: #{plain}"]
    }],
    "`#: %a{…}`" => [%w[rbs-inline builtin], lambda { |payload, plain|
      ["#: %a{rigor:v1:return: #{payload}} () -> #{plain}"]
    }],
    "`# @extrbs`" => [%w[rbs-inline builtin], ->(payload, _plain) { ["# @extrbs return: #{payload}"] }]
  }.freeze
end

RSpec.describe "plugins/rigor-rbs-inline: class names in a `rigor:v1:` payload (#3795)" do
  before { Rigor::Plugin.unregister! }
  after { Rigor::Plugin.unregister! }

  let(:plugin_class) { Rigor::Plugin::RbsInline }

  def check(reader, source)
    result = run_plugin(
      source: "require \"rigor/testing\"\n\n#{source}",
      plugin_entry: { "gem" => "rigor-rbs-inline", "config" => { "reader" => reader } }
    )
    result.diagnostics.map { |d| "#{d.qualified_rule}: #{d.message}" }
  end

  PayloadNameSpellings::ALL.each do |spelling, (readers, lines_for)|
    readers.each do |reader|
      context "with #{spelling} on the #{reader} reader" do
        define_method(:comment) do |payload, plain, indent|
          lines_for.call(payload, plain).map { |line| "#{' ' * indent}#{line}\n" }.join
        end

        it "names the class the enclosing module declares, not the top-level one it shadows" do
          diagnostics = check(reader, <<~RUBY)
            class Inner; def top_only = 1; end
            module Outer
              class Inner; def hi = "hi"; end
              class User
            #{comment('non-empty-array[Inner]', 'Array[Inner]', 4)}    def hand = [Inner.new]
              end
            end
            Rigor.assert_type("non-empty-array[Outer::Inner]", Outer::User.new.hand)
            Outer::User.new.hand.first.hi
          RUBY

          expect(diagnostics).to be_empty
        end

        it "reads a compact `class Outer::User` as Ruby and RBS do, without the enclosing `Outer`" do
          diagnostics = check(reader, <<~RUBY)
            class Inner; def top_only = 1; end
            module Outer
              class Inner; def hi = "hi"; end
            end
            class Outer::User
            #{comment('non-empty-array[Inner]', 'Array[Inner]', 2)}  def hand = [Inner.new]
            end
            Rigor.assert_type("non-empty-array[Inner]", Outer::User.new.hand)
          RUBY

          expect(diagnostics).to be_empty
        end

        it "still names a class only the top level declares" do
          diagnostics = check(reader, <<~RUBY)
            class Solo; end
            module Outer
              class User
            #{comment('non-empty-array[Solo]', 'Array[Solo]', 4)}    def hand = [Solo.new]
              end
            end
            Rigor.assert_type("non-empty-array[Solo]", Outer::User.new.hand)
          RUBY

          expect(diagnostics).to be_empty
        end

        it "reads a singleton method's payload in its class's namespace" do
          diagnostics = check(reader, <<~RUBY)
            class Inner; end
            module Outer
              class Inner; end
              class User
            #{comment('non-empty-array[Inner]', 'Array[Inner]', 4)}    def self.all = [Inner.new]
              end
            end
            Rigor.assert_type("non-empty-array[Outer::Inner]", Outer::User.all)
          RUBY

          expect(diagnostics).to be_empty
        end

        it "reads a payload inside `class << self` in its class's namespace" do
          diagnostics = check(reader, <<~RUBY)
            class Inner; end
            module Outer
              class Inner; end
              class User
                class << self
            #{comment('non-empty-array[Inner]', 'Array[Inner]', 6)}      def all = [Inner.new]
                end
              end
            end
            Rigor.assert_type("non-empty-array[Outer::Inner]", Outer::User.all)
          RUBY

          expect(diagnostics).to be_empty
        end

        it "reads each reopening of a class in its own namespace" do
          diagnostics = check(reader, <<~RUBY)
            class Inner; end
            module Outer
              class Inner; end
              class User
            #{comment('non-empty-array[Inner]', 'Array[Inner]', 4)}    def nested = [Inner.new]
              end
            end
            class Outer::User
            #{comment('non-empty-array[Inner]', 'Array[Inner]', 2)}  def compact = [Inner.new]
            end
            Rigor.assert_type("non-empty-array[Outer::Inner]", Outer::User.new.nested)
            Rigor.assert_type("non-empty-array[Inner]", Outer::User.new.compact)
          RUBY

          expect(diagnostics).to be_empty
        end

        # #2542: the built-in reader reads `@rbs use` too, and writes the directive the payload resolves through.
        it "names the class a `# @rbs use` imports" do
          diagnostics = check(reader, <<~RUBY)
            # @rbs use Ledger::Entry
            class Entry; end
            module Ledger
              class Entry; def hi = "hi"; end
            end
            class Book
            #{comment('non-empty-array[Entry]', 'Array[Entry]', 2)}  def hand = [Ledger::Entry.new]
            end
            Rigor.assert_type("non-empty-array[Ledger::Entry]", Book.new.hand)
          RUBY

          expect(diagnostics).to be_empty
        end

        it "reports a name nothing declares and applies nothing, rather than naming a class" do
          diagnostics = check(reader, <<~RUBY)
            module Outer
              class User
            #{comment('non-empty-array[Nope]', 'Array[untyped]', 4)}    def hand = [1]
              end
            end
          RUBY

          expect(diagnostics.join("\n")).to include("dynamic.rbs-extended.unresolved", "non-empty-array[Nope]")
          expect(diagnostics.grep_v(/\Adynamic\.rbs-extended\.unresolved/)).to be_empty
        end
      end
    end
  end
end
