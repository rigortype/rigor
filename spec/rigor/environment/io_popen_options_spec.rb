# frozen_string_literal: true

# Issue #4516 — `IO.popen(env, cmd, mode, { … })` with a braced options Hash. `data/core_overlay/io_popen_options.rbs`
# adds the two arms (with and without a block). Every program runs through `analyze`, so warnings count too.
require "spec_helper"

RSpec.describe "IO.popen with a braced options Hash (#4516)", type: :runner do
  def reports(source)
    analyze(source).diagnostics.map { |d| [d.line, d.qualified_rule] }
  end

  describe "the four-argument form" do
    it "is quiet for the issue's call" do
      expect(reports(<<~RUBY)).to eq([])
        IO.popen({ "A" => "b" }, "echo hi", "r+", { err: File::NULL })
      RUBY
    end

    it "is quiet for the block form" do
      expect(reports(<<~RUBY)).to eq([])
        IO.popen({ "A" => "b" }, "echo hi", "r+", { err: File::NULL }) { |io| io.read }
      RUBY
    end

    it "is quiet for an Integer key and for an Array key" do
      expect(reports(<<~RUBY)).to eq([])
        IO.popen({ "A" => "b" }, "echo hi", "r+", { 2 => 1 })
        IO.popen({ "A" => "b" }, "echo hi", "r+", { [:out, :err] => File::NULL })
      RUBY
    end

    # The block form answers the block's value, here a String, so a method the String lacks is reported on it.
    # The probe names the receiver's class in its message, so the type is pinned, not only the rule.
    it "answers the block's value for the block form" do
      diagnostics = analyze(<<~RUBY).diagnostics
        value = IO.popen({ "A" => "b" }, "echo hi", "r+", { err: File::NULL }) { |io| io.read }
        value.zz_probe
      RUBY
      expect(diagnostics.map { |d| [d.line, d.qualified_rule, d.message] }).to eq(
        [[2, "call.undefined-method", "undefined method `zz_probe' for String"]]
      )
    end

    it "answers the IO for the no-block form" do
      diagnostics = analyze(<<~RUBY).diagnostics
        io = IO.popen({ "A" => "b" }, "echo hi", "r+", { err: File::NULL })
        io.zz_probe
      RUBY
      expect(diagnostics.map { |d| [d.line, d.qualified_rule, d.message] }).to eq(
        [[2, "call.undefined-method", "undefined method `zz_probe' for IO"]]
      )
    end
  end

  # No checked program tells these apart: the argument check skips the fourth position, and a block-less call fits the
  # block arm too. So the two arms are read as the loader holds them.
  it "takes any options key and answers the receiver's own class, without and with a block" do
    loader = Rigor::Environment.default.rbs_loader
    arms = loader.singleton_method(class_name: "IO", method_name: :popen).method_types
                 .select { |arm| arm.type.required_positionals.size == 4 }

    expect(arms.map { |arm| arm.type.required_positionals.last.type.to_s }).to eq(["::Hash[untyped, untyped]"] * 2)
    expect(arms.map { |arm| [arm.type.return_type.to_s, arm.block&.type&.param_to_s] })
      .to eq([["instance", nil], %w[X instance]])
  end

  describe "the arity and the argument type" do
    it "still reports five positional arguments as wrong arity" do
      expect(reports(<<~RUBY)).to eq([[1, "call.wrong-arity"]])
        IO.popen({ "A" => "b" }, "ls", "r", { err: File::NULL }, 5)
      RUBY
    end

    it "still reports a non-string command" do
      expect(reports("IO.popen(1)\n")).to eq([[1, "call.argument-type-mismatch"]])
    end
  end
end
