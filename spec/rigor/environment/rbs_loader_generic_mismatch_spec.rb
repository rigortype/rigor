# frozen_string_literal: true

# Issue #3858 — on RBS 3.x a class whose declarations disagree on their generic parameters took the whole environment
# down. `RBS::Environment::ClassEntry#primary` validates the parameters of every declaration and raises
# `GenericParameterMismatchError`, and the env-build sweep (`stub_missing_referenced_types` → `project_entry?` →
# `primary_decl_for`) reached it unrescued. RBS 4's `primary_decl` does not validate, so there the mismatch fails only
# that class's definition build. Both versions now behave the RBS 4 way; CI's `rbs-compat` job runs this file on 3.x.

require "spec_helper"
require "tmpdir"
require "fileutils"
require "rigor/environment"

RSpec.describe Rigor::Environment::RbsLoader, "with a generic-parameter mismatch between declarations" do
  around do |example|
    Dir.mktmpdir("rigor-generic-mismatch-") { |dir| Dir.chdir(dir) { example.run } }
  end

  def environment_with(*sources)
    env = RBS::Environment.new
    sources.each_with_index do |text, index|
      buffer = RBS::Buffer.new(name: "sig/s#{index}.rbs", content: text)
      described_class.add_parsed_decls(env, buffer, *RBS::Parser.parse_signature(buffer).drop(1))
    end
    env
  end

  it "fails only the mismatched class's definition build and loads the rest of the environment" do
    sig = File.expand_path("sig")
    FileUtils.mkdir_p(sig)
    File.write(File.join(sig, "a.rbs"), "class Foo[T]\nend\nclass Other\n  def x: () -> Integer\nend\n")
    File.write(File.join(sig, "b.rbs"), "class Foo[A, B]\nend\n")
    loader = described_class.new(signature_paths: [sig])
    allow(loader).to receive(:warn)

    expect(loader.instance_definition("Other")&.methods&.keys).to include(:x)
    expect(loader.instance_definition("String")).not_to be_nil
    expect(loader.instance_definition("Foo")).to be_nil
    expect(loader.definition_build_failures.map { |row| row[0..1] })
      .to eq([["Foo", "RBS::GenericParameterMismatchError"]])
  end

  it "reads a mismatched class's representative declaration without validating, preferring the one with a superclass" do
    entry = environment_with("class Foo[T]\nend\n", "class Foo[A, B] < Object\nend\n")
            .class_decls[RBS::TypeName.parse("::Foo")]

    expect(described_class.primary_decl_for(entry).location.buffer.name.to_s).to eq("sig/s1.rbs")
    expect(Rigor::Environment::InlineRbsDrops::Members.primary_decl(entry).location.buffer.name.to_s)
      .to eq("sig/s1.rbs")
  end

  it "reads a mismatched module's first declaration without validating" do
    entry = environment_with("module M[T]\nend\n", "module M[A, B]\nend\n").class_decls[RBS::TypeName.parse("::M")]

    expect(described_class.primary_decl_for(entry).location.buffer.name.to_s).to eq("sig/s0.rbs")
    expect(Rigor::Environment::InlineRbsDrops::Members.primary_decl(entry).location.buffer.name.to_s)
      .to eq("sig/s0.rbs")
  end
end
