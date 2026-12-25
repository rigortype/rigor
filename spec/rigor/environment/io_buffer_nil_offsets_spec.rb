# frozen_string_literal: true

# Issue #4198 — CRuby reads a `nil` offset or length of `IO::Buffer#get_string`, `#clear` and `#hexdump` as its
# default, and `#hexdump` takes `(offset, length, width)`. rbs declares them narrower on every line Rigor supports, so
# `data/core_overlay/io_buffer_offsets.rbs` adds an arm to each.
#
# This file lives under `spec/rigor/environment` because that is what CI's rbs-compat job runs.
require "spec_helper"

RSpec.describe "IO::Buffer's nil offsets and lengths (#4198)", type: :runner do
  def errors(source)
    analyze("b = IO::Buffer.new(16)\n#{source}").diagnostics.select(&:error?).map { |d| [d.line, d.qualified_rule] }
  end

  [
    "b.get_string(nil)", "b.get_string(nil, 2)", "b.get_string(1, nil)",
    "b.clear(0, nil, 2)", "b.clear(0, 1, nil)",
    "b.hexdump(1)", "b.hexdump(1, 2)", "b.hexdump(nil, 2, 8)"
  ].each do |call|
    it "accepts #{call}" do
      expect(errors(call)).to eq([])
    end
  end

  # What CRuby raises `TypeError` for, and controls that the arms did not stop the class or the parameters being typed.
  [
    "b.get_string(0, 2, nil)", "b.clear(nil)", "b.copy(b, nil)", "b.get_string(\"x\")", "b.clear(0, \"x\")"
  ].each do |call|
    it "reports #{call}" do
      expect(errors(call)).to eq([[2, "call.argument-type-mismatch"]])
    end
  end

  # Controls on methods no overlay touches. rbs below 4.3 declares them differently: `slice` takes no `nil`,
  # `set_string` is untyped and `each_byte` is absent.
  describe "on rbs 4.3+", if: Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.3") do
    it "accepts b.slice(nil, nil)" do
      expect(errors("b.slice(nil, nil)")).to eq([])
    end

    ["b.set_string(\"a\", nil)", "b.each_byte(0, nil) { }"].each do |call|
      it "reports #{call}" do
        expect(errors(call)).to eq([[2, "call.argument-type-mismatch"]])
      end
    end
  end

  it "still reports an undefined method on a buffer" do
    expect(errors("b.no_such_buf")).to eq([[2, "call.undefined-method"]])
  end

  it "reports a fourth argument to hexdump" do
    expect(errors("b.hexdump(1, 2, 3, 4)")).to eq([[2, "call.wrong-arity"]])
  end

  # A known limit, not the wanted answer: CRuby raises `TypeError` here. rbs's own `hexdump: ()` arm has no parameter
  # at any position, and the argument check over several arms skips a position that one of them lacks. Flip this when
  # the check reads only the arms that can take the call, or when rbs drops the empty arm.
  it "does not check the arguments of hexdump" do
    expect(errors("b.hexdump(0, 8, nil)")).to eq([])
  end

  # Why the arms are continuations and not a prepended module, which would replace the class's definition whole.
  it "keeps an overload a project adds to hexdump" do
    signature = "class IO::Buffer\n  def hexdump: (Symbol style) -> String | ...\nend\n"
    result = analyze("b = IO::Buffer.new(16)\nb.hexdump(:x)\nb.no_such_buf\n", sig: { "buffer.rbs" => signature })

    expect(result.diagnostics.select(&:error?).map { |d| [d.line, d.qualified_rule] })
      .to eq([[3, "call.undefined-method"]])
  end

  # The declared types, which no `check` example can ask of `hexdump` while its arguments go unchecked. The first arm
  # wins the selection, so the order is part of the pin.
  it "prepends an arm to each of the three methods" do
    definition = Rigor::Environment::RbsLoader.new(libraries: []).instance_definition("IO::Buffer")
    arms = %i[get_string clear hexdump].to_h { |name| [name, definition.methods[name].method_types.first.to_s] }
    offsets = "?::Integer | ::NilClass offset, ?::Integer | ::NilClass length"

    expect(arms).to eq(
      get_string: "(#{offsets}, ?::Encoding encoding) -> ::String",
      clear: "(?::Integer value, #{offsets}) -> self",
      hexdump: "(#{offsets}, ?::Integer width) -> ::String"
    )
  end
end
