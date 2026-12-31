# frozen_string_literal: true

require "spec_helper"

# Issue #4478 — code a `yield`, a `super` or a call inside a literal runs may change a variable, which was still read
# at its old value. Each shape is paired with a control where nothing can have changed it, which must keep reporting.
RSpec.describe "Reads past code that may change a variable", type: :runner do
  def undefined_methods(body)
    source = <<~RUBY
      class Base
        def run(*) = nil
      end
      class Sample < Base
        def reset = ($set = @set = "s")
        def quiet = 1
        def run(other)
          #{body}
        end
      end
    RUBY
    analyze(source).diagnostics.select { |row| row.rule == "call.undefined-method" }.map(&:message)
  end

  let(:nil_report) { [/undefined method `upcase' for nil/] }

  describe "a block on `super`" do
    ["super(1) { %s }", "super() { %s }", "super { %s }", "x = super(1) { %s }", "[super(1) { %s }]"].each do |call|
      it "may have changed what it captures: `#{call}`" do
        expect(undefined_methods("n = []\n#{format(call, "n << 'a'")}\nn.first.upcase")).to eq([])
        expect(undefined_methods("h = {}\n#{format(call, "h[:a] = 'a'")}\nh[:a].upcase")).to eq([])
        expect(undefined_methods("n = nil\n#{format(call, "n = 'a'")}\nn.upcase")).to eq([])
        expect(undefined_methods("n = []\n#{format(call, 'n.size')}\nn.first.upcase")).to match(nil_report)
      end
    end
  end

  describe "a global" do
    ["yield", "super", "super(1)", "x = yield", "[yield]", "puts(yield)", "[1].each { yield }",
     "[reset]", '"#{reset}"', "{ a: reset }", "(reset rescue nil)"].each do |call| # rubocop:disable Lint/InterpolationCheck
      it "is unknown past `#{call}` when a method writes it" do
        expect(undefined_methods("$set = nil\n#{call}\n$set.upcase")).to eq([])
        expect(undefined_methods("$unset = nil\n#{call}\n$unset.upcase")).to match(nil_report)
      end
    end

    it "is unknown past a `super` when the method of the same name above it writes it" do
      body = "$unset = nil\nsuper\n$unset.upcase\nend\nend\nclass Base\ndef run(*) = $unset = 's'\ndef x"
      expect(undefined_methods(body)).to eq([])
    end

    it "is unknown past a `yield` when only a block outside any method writes it" do
      body = "$unset = nil\nyield\n$unset.upcase\nend\nend\nSample.new.run(1) { $unset = 's' }\nclass Other\ndef x"
      expect(undefined_methods(body)).to eq([])
      expect(undefined_methods(body.sub("yield", "quiet"))).to match(nil_report)
    end

    it "keeps its value past a literal whose calls write nothing" do
      expect(undefined_methods("$set = nil\n[quiet, 1.succ]\n$set.upcase")).to match(nil_report)
    end

    it "keeps its value past a call whose own body yields to a block that writes nothing" do
      body = "$set = nil\neach_one { 1 }\n$set.upcase\nend\ndef each_one\nyield"
      expect(undefined_methods(body)).to match(nil_report)
    end
  end

  describe "an instance variable" do
    ["[yield]", "[reset]", '"#{reset}"', "{ a: reset }", "x = [super]", "(reset rescue nil)"].each do |call| # rubocop:disable Lint/InterpolationCheck
      it "reads its class's writes again past `#{call}`" do
        expect(undefined_methods("@set = nil\n#{call}\n@set.upcase")).to eq([])
        expect(undefined_methods("@unset = nil\n#{call}\n@unset.upcase")).to match(nil_report)
      end
    end

    it "keeps its value past a literal whose calls write nothing" do
      expect(undefined_methods("@set = nil\n[quiet, 1.succ]\n@set.upcase")).to match(nil_report)
    end
  end
end
