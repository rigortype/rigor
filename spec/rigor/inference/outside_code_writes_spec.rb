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

    [
      ["define_method", "class Base\ndefine_method(:run) { |*| $unset = 's' }\ndef x"],
      ["a method on an object", "OBJ = Object.new\ndef OBJ.run = $unset = 's'\nclass Other\ndef x"],
      ["a replaced method", "class Sample\nalias old run\ndef run(*) = $unset = 's'\ndef x"],
      ["a block with another after it", "Sample.new.run(1) { $unset = 's' }.then { 1 }\nclass Other\ndef x"],
      ["a block inside another", "[1].each { Sample.new.run(1) { $unset = 's' } }.map { 1 }\nclass Other\ndef x"]
    ].each do |writer, code|
      it "is unknown past a `yield` when the other writer is #{writer}" do
        expect(undefined_methods("$unset = nil\nyield\n$unset.upcase\nend\nend\n#{code}")).to eq([])
      end
    end

    it "is unknown past a block the method runs or forwards" do
      { "&blk" => ["blk.call", "[blk.call]", "puts(blk.call)", "[1].each { blk.call }", "[1].each(&blk)",
                   "each_one(&blk)"],
        "&" => ["[1].each(&)"], "..." => ["each_one(...)"] }.each_pair do |parameter, calls|
        calls.each do |call|
          body = "end\ndef each_one(*) = yield\ndef other(#{parameter})\n" \
                 "$unset = nil\n#{call}\n$unset.upcase\nend\nend\n" \
                 "Sample.new.other { $unset = 's' }\nclass Other\ndef x"
          expect(undefined_methods(body)).to eq([])
        end
      end
    end

    it "keeps its value past the `call` of a service object that writes nothing" do
      body = "$set = nil\nobj = Service.new\nobj.call\n$set.upcase\nend\nend\nclass Service\ndef call = 1\ndef x"
      expect(undefined_methods(body)).to match(nil_report)
    end

    it "is unknown past a `yield` in a method that replaces the writer" do
      body = "end\ndef twice = $unset = 's'\nalias old_twice twice\ndef twice\n$unset = nil\nyield\n$unset.upcase"
      expect(undefined_methods(body)).to eq([])
    end

    it "keeps its value at the top level past an unresolved call when only a block writes it" do
      body = "end\nend\nSample.new.run(1) { $top = 's' }\n$top = nil\nMissing.foo\n$top.upcase\nclass Other\ndef x"
      expect(undefined_methods(body)).to match(nil_report)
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
