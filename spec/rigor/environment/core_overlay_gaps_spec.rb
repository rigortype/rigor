# frozen_string_literal: true

# Issue #4200 — methods and arguments CRuby has and rbs omits, which `data/core_overlay/` declares. Each accepted call
# runs on Ruby 4.0.10; the comment beside it is what it printed there.
#
# This file lives under `spec/rigor/environment` because that is what CI's rbs-compat job runs.
require "spec_helper"

module CoreOverlayGapsSpec
  PRELUDE = <<~RUBY
    is = RubyVM::InstructionSequence
    iseq = is.compile("1 + 1")
  RUBY

  # `overlay file => calls`, each a single line after {PRELUDE}.
  ACCEPTED = {
    "ruby_vm.rbs (RubyVM)" => [
      "RubyVM.stat",                                      # a Hash
      "RubyVM.stat(:next_shape_id).succ",                 # an Integer
      "RubyVM.stat({}).keys",                             # an Array
      "RubyVM.keep_script_lines",                         # false
      "RubyVM.keep_script_lines = true"                   # true
    ],
    "ruby_vm.rbs (InstructionSequence)" => [
      "is.compile(\"1\", \"a\", \"a\", 1, nil).to_a",     # an Array
      "is.compile(\"1\", nil, nil, nil, false).to_a",     # an Array
      "is.compile(\"1\", tailcall_optimization: false)",  # an InstructionSequence
      "is.compile_prism(\"1\", \"f\").to_a",              # an Array
      "is.compile_parsey(\"1\").to_a",                    # an Array
      "is.compile_file(__FILE__, false).to_a",            # an Array
      "is.compile_file_prism(__FILE__).to_a",             # an Array
      "is.compile_option = is.compile_option",            # a Hash
      "is.disasm(-> {}).lines",                           # an Array of the listing's lines
      "is.disassemble(-> {}).lines",                      # the same
      "is.load_from_binary(iseq.to_binary).to_a",         # an Array
      "is.load_from_binary_extra_data(iseq.to_binary(\"x\")).bytesize" # 1
    ],
    "ruby_vm.rbs (AbstractSyntaxTree::Node)" => [
      "RubyVM::AbstractSyntaxTree.parse(\"1\").node_id.succ", # an Integer
      "RubyVM::AbstractSyntaxTree.parse(\"1\", keep_script_lines: true).script_lines.size", # 1
      "RubyVM::AbstractSyntaxTree.parse(\"1\", keep_script_lines: true).source.lines" # ["1"]
    ],
    "ruby_vm_to_binary.rbs" => [
      "iseq.to_binary(\"x\").bytesize",                   # an Integer
      "iseq.to_binary(nil).bytesize"                      # an Integer
    ],
    "ruby_vm_runtime_stats.rbs" => [
      "RubyVM::YJIT.runtime_stats(:code_region_size)",    # nil without --yjit
      "RubyVM::YJIT.runtime_stats(nil)"                   # nil without --yjit
    ],
    "ractor.rbs" => ["Ractor.main.close"],                # a Ractor::Port
    "open3.rbs" => [
      "Open3.popen2e(\"true\") { |i, o, t| t.value.success? }",                  # true
      "Open3.popen2e({ \"A\" => \"1\" }, \"true\", chdir: \".\").last.value",    # a Process::Status
      "Open3.pipeline(\"true\", \"true\").map(&:success?)",                      # [true, true]
      "Open3.pipeline_r(\"echo hi\").first.read",                                # "hi\n"
      "Open3.pipeline_r([\"echo\", \"x\"]) { |o, ts| o.read }",                  # "x\n"
      "Open3.pipeline_w(\"cat\").first.close",                                   # nil
      "Open3.pipeline_rw(\"cat\").size",                                         # 3
      "Open3.pipeline_start(\"true\") { |ts| ts.size }",                         # 1
      "Open3.pipeline_start(\"true\").size"                                      # 1
    ],
    "addrinfo.rbs" => [
      "Addrinfo.getaddrinfo(\"127.0.0.1\", 80, nil, :STREAM, nil).size",                  # 1
      "Addrinfo.getaddrinfo(\"127.0.0.1\", 80, :INET, :STREAM, 6, 0).size",               # 1
      "Addrinfo.getaddrinfo(\"127.0.0.1\", \"80\", nil, nil, nil, nil, timeout: 1).size"  # 3
    ]
  }.freeze

  # Positive controls, `[call, rule]`: each raises on Ruby 4.0.10, so the receiver is still typed.
  REPORTED = [
    ["RubyVM.no_such", "call.undefined-method"],
    ["RubyVM.stat(\"x\")", "call.argument-type-mismatch"],        # TypeError
    ["is.no_such", "call.undefined-method"],
    ["is.compile(\"1\", 1)", "call.argument-type-mismatch"],      # TypeError
    ["is.load_from_binary(1)", "call.argument-type-mismatch"],    # TypeError
    ["iseq.no_such", "call.undefined-method"],
    ["iseq.to_binary(\"a\", \"b\")", "call.wrong-arity"],         # ArgumentError
    ["RubyVM::YJIT.runtime_stats(:a, :b)", "call.wrong-arity"],   # ArgumentError
    ["RubyVM::AbstractSyntaxTree.parse(\"1\").no_such", "call.undefined-method"],
    ["Ractor.new { }.no_such", "call.undefined-method"],
    ["Open3.no_such", "call.undefined-method"],
    ["Addrinfo.getaddrinfo(\"h\", 80, nil, nil, nil, nil, nil)", "call.wrong-arity"] # ArgumentError
  ].freeze
end

RSpec.describe "core overlays for methods and arguments rbs omits (#4200)", type: :runner do
  def errors(call)
    result = analyze("#{CoreOverlayGapsSpec::PRELUDE}#{call}\n")
    result.diagnostics.select(&:error?).map { |d| [d.line, d.qualified_rule] }
  end

  CoreOverlayGapsSpec::ACCEPTED.each do |overlay, calls|
    calls.each do |call|
      it "accepts #{call} (#{overlay})" do
        expect(errors(call)).to eq([])
      end
    end
  end

  CoreOverlayGapsSpec::REPORTED.each do |call, rule|
    it "reports #{call}" do
      expect(errors(call)).to eq([[3, rule]])
    end
  end

  # `obj.method(:name)` types as a bound method, on which an unknown name is never reported (#4343), so `Method#box`
  # and its control ask a declared parameter.
  it "reports an undefined method on a Method parameter, and accepts #box there" do
    source = <<~RUBY
      class Holder
        def run(m)
          m.box
          m.no_such
        end
      end
    RUBY
    result = analyze(source, sig: { "holder.rbs" => "class Holder\n  def run: (Method m) -> void\nend\n" })

    expect(result.diagnostics.select(&:error?).map { |d| [d.line, d.qualified_rule] })
      .to eq([[4, "call.undefined-method"]])
  end

  # The declared types of the three arms, which no `check` example can ask where an upstream arm lacks the position.
  # The first arm wins the selection, so the order is part of the pin.
  it "prepends an arm to to_binary, runtime_stats and getaddrinfo" do
    loader = Rigor::Environment::RbsLoader.new(libraries: %w[resolv])
    arms = [
      loader.instance_definition("RubyVM::InstructionSequence").methods[:to_binary],
      loader.singleton_definition("RubyVM::YJIT").methods[:runtime_stats],
      loader.singleton_definition("Addrinfo").methods[:getaddrinfo]
    ].map { |method| method.method_types.first.to_s }
    text = "::String | ::Integer | ::NilClass"
    hint = "?::Symbol | ::Integer | ::String | ::NilClass"

    expect(arms).to eq(
      [
        "(?::String | ::NilClass extra_data) -> ::String",
        "(::Symbol | ::NilClass key) -> untyped",
        "(::String | ::NilClass nodename, #{text} service, #{hint} family, #{hint} socktype, " \
        "?::Integer | ::NilClass protocol, ?::Integer | ::NilClass flags, ?timeout: untyped) -> ::Array[::Addrinfo]"
      ]
    )
  end

  # A supplement that loaded without its library would declare a class holding these methods alone, and report every
  # other method on it.
  it "declares nothing on Open3 or Addrinfo where their libraries are not loaded" do
    loader = Rigor::Environment::RbsLoader.new(libraries: [])

    expect(loader.class_known?("Open3")).to be(false)
    expect(loader.class_known?("Addrinfo")).to be(false)
  end

  # Known limits, not the wanted answers: CRuby raises `TypeError` for all four. rbs's own arms have no parameter at
  # these positions, and the argument check over several arms skips a position that one of them lacks. Flip this when
  # the check reads only the arms that can take the call, or when rbs drops those arms.
  it "does not check the argument of to_binary, runtime_stats or getaddrinfo past the fourth" do
    expect(errors("iseq.to_binary(1)")).to eq([])
    expect(errors("RubyVM::YJIT.runtime_stats(\"x\")")).to eq([])
    expect(errors("Addrinfo.getaddrinfo(\"127.0.0.1\", 80, 2, 1, \"tcp\")")).to eq([])
    expect(errors("Addrinfo.getaddrinfo(\"127.0.0.1\", 80, 2, 1, 6, \"x\")")).to eq([])
  end

  # What a later rbs release, or a project `sig/` written for Steep, may declare.
  describe "a direct declaration of the same methods" do
    let(:sig_dir) { Dir.mktmpdir("rigor-overlay-gaps-") }

    after { FileUtils.remove_entry(sig_dir) }

    [
      ["RubyVM", :singleton, :stat, "class RubyVM\n  def self.stat: () -> Integer\nend\n"],
      ["RubyVM::InstructionSequence", :singleton, :compile,
       "class RubyVM\n  class InstructionSequence\n    def self.compile: () -> Integer\n  end\nend\n"],
      ["RubyVM::AbstractSyntaxTree::Node", :instance, :source,
       "module RubyVM::AbstractSyntaxTree\n  class Node\n    def source: () -> String\n  end\nend\n"],
      ["Ractor", :instance, :close, "class Ractor\n  def close: () -> void\nend\n"],
      ["Method", :instance, :box, "class Method\n  def box: () -> nil\nend\n"],
      ["Open3", :singleton, :popen2e, "module Open3\n  def self.popen2e: () -> nil\nend\n"]
    ].each do |class_name, kind, name, signature|
      it "builds #{class_name} and answers #{kind} #{name} from it" do
        File.write(File.join(sig_dir, "direct.rbs"), signature)
        loader = Rigor::Environment::RbsLoader.new(libraries: %w[open3], signature_paths: [sig_dir])
        definition = if kind == :instance
                       loader.instance_definition(class_name)
                     else
                       loader.singleton_definition(class_name)
                     end

        expect(definition).not_to be_nil, "#{class_name} did not build"
        files = definition.methods[name].defs.map { |d| File.basename(d.member.location.buffer.name.to_s) }.uniq
        expect(files).to eq(["direct.rbs"])
      end
    end
  end
end
