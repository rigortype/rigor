# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "rigor/environment"

# Issue #4347 — rbs declares `JSON::Fragment < Struct[String]` without `[]`. `data/core_overlay/json_fragment.rbs` adds
# it, where the `json` library loads on an rbs line that declares the class. Outputs are CRuby 4.0.10's.
RSpec.describe "core overlay for JSON::Fragment.[] (#4347)", type: :runner do
  def errors(source)
    result = analyze("require \"json\"\n#{source}\n")
    result.diagnostics.select(&:error?).map { |d| [d.line, d.qualified_rule] }
  end

  let(:declared) { Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.3") }

  it "accepts the issue's program" do
    source = <<~RUBY
      f = JSON::Fragment["{}"]
      puts JSON.generate({ a: f })    # {"a":{}}
    RUBY

    expect(errors(source)).to eq([])
  end

  it "accepts what Struct gives the class object and the instance" do
    source = <<~RUBY
      JSON::Fragment.members          # [:json]
      JSON::Fragment.keyword_init?    # nil
      f = JSON::Fragment["[1]"]
      f.members                       # [:json]
      f.to_a                          # ["[1]"]
      f.to_json                       # "[1]"
    RUBY

    expect(errors(source)).to eq([])
  end

  # Each raises on CRuby: NoMethodError, NoMethodError, ArgumentError, ArgumentError.
  it "still reports an unknown method and a wrong argument count" do
    skip "rbs #{RBS::VERSION} declares no JSON::Fragment" unless declared

    source = <<~RUBY
      JSON::Fragment.zzz
      f = JSON::Fragment["{}"]
      f.zzz
      JSON::Fragment["a", "b"]
      JSON::Fragment[]
    RUBY

    expect(errors(source)).to eq(
      [
        [2, "call.undefined-method"],
        [4, "call.undefined-method"],
        [5, "call.wrong-arity"],
        [6, "call.wrong-arity"]
      ]
    )
  end

  it "answers JSON::Fragment" do
    skip "rbs #{RBS::VERSION} declares no JSON::Fragment" unless declared

    result = analyze("require \"json\"\nJSON::Fragment[\"{}\"].zzz\n")

    expect(result.diagnostics.select(&:error?).map(&:message)).to eq(["undefined method `zzz' for JSON::Fragment"])
  end

  # A supplement that loaded here would declare a class holding `[]` alone, and report every other method on it.
  it "declares nothing without the json library, or on an rbs line that declares no JSON::Fragment" do
    expect(Rigor::Environment::RbsLoader.new(libraries: []).class_known?("JSON::Fragment")).to be(false)
    expect(Rigor::Environment::RbsLoader.new(libraries: %w[json]).class_known?("JSON::Fragment")).to be(declared)
  end

  # What a later rbs release, or a project `sig/` written for Steep, may declare.
  it "answers from a project's own declaration of the method" do
    Dir.mktmpdir("rigor-json-fragment-") do |sig_dir|
      File.write(File.join(sig_dir, "direct.rbs"), "class JSON::Fragment\n  def self.[]: () -> Integer\nend\n")
      loader = Rigor::Environment::RbsLoader.new(libraries: %w[json], signature_paths: [sig_dir])
      definition = loader.singleton_definition("JSON::Fragment")

      expect(definition).not_to be_nil, "JSON::Fragment did not build"
      files = definition.methods[:[]].defs.map { |d| File.basename(d.member.location.buffer.name.to_s) }.uniq
      expect(files).to eq(["direct.rbs"])
    end
  end
end
