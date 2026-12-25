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

  # CRuby raises NoMethodError for both.
  it "still reports an unknown method of the class object and of an instance from new" do
    skip "rbs #{RBS::VERSION} declares no JSON::Fragment" unless declared

    source = <<~RUBY
      JSON::Fragment.zzz
      f = JSON::Fragment.new("{}")
      f.zzz
    RUBY

    expect(errors(source)).to eq([[2, "call.undefined-method"], [4, "call.undefined-method"]])
  end

  # Known limits, not the wanted answers: CRuby raises ArgumentError, ArgumentError, TypeError and NoMethodError.
  # No longer reported: a wrong argument count, a `nil` argument and an unknown method on the result of `[]`.
  it "does not check the arguments or the result of the class's []" do
    source = <<~RUBY
      JSON::Fragment["a", "b"]
      JSON::Fragment[]
      JSON::Fragment[nil]
      JSON::Fragment["{}"].zzz
    RUBY

    expect(errors(source)).to eq([])
  end

  # Rigor checks a source `[]` against the RBS signature it finds on the class or a base (#1834). Every program
  # below runs on CRuby; the comments are its output.
  describe "a project's own [] under the open signature" do
    def reports(source, sig: nil)
      result = analyze("require \"json\"\n#{source}", sig: sig ? { "a.rbs" => sig } : {})
      result.diagnostics.select(&:error?).map { |d| [d.line, d.qualified_rule, d.message] }
    end

    it "accepts a reopened class with two parameters, called with nil" do
      source = <<~RUBY
        class JSON::Fragment
          def self.[](o, pretty = false) = new(pretty ? JSON.pretty_generate(o) : JSON.generate(o))
        end
        puts JSON::Fragment[[1], true].json   # "[\\n  1\\n]"
        puts JSON::Fragment[nil].json         # null
      RUBY

      expect(reports(source)).to eq([])
    end

    it "accepts a subclass whose [] returns an Array" do
      source = <<~RUBY
        class K < JSON::Fragment
          def self.[](a) = [a]
        end
        puts K["x"].push(1).inspect   # ["x", 1]
        puts K["x"].first.upcase      # X
      RUBY

      expect(reports(source, sig: "class K < JSON::Fragment\nend\n")).to eq([])
    end

    it "accepts a subclass with a two-argument initialize" do
      source = <<~'RUBY'
        class E < JSON::Fragment
          def initialize(key, val) = super("{\"#{key}\":#{val}}")
        end
        puts E["a", 1].json   # {"a":1}
      RUBY
      sig = <<~RBS
        class E < JSON::Fragment
          def self.new: (String key, Integer val) -> instance
          def initialize: (String key, Integer val) -> void
        end
      RBS

      expect(reports(source, sig: sig)).to eq([])
    end

    it "accepts a project that declares [] on Struct" do
      source = <<~'RUBY'
        class E < JSON::Fragment
          def initialize(key, val) = super("{\"#{key}\":#{val}}")
          def meta = json * 2
        end
        puts E["a", 1].meta                 # {"a":1}{"a":1}
        puts JSON::Fragment["{}"].json      # {}
      RUBY
      sig = <<~RBS
        class Struct[Elem]
          def self.[]: (*untyped) -> instance
        end
        class E < JSON::Fragment
          def self.new: (String key, Integer val) -> instance
          def initialize: (String key, Integer val) -> void
        end
      RBS

      expect(reports(source, sig: sig)).to eq([])
    end

    it "accepts a method on the result that only the subclass's sig/ declares" do
      source = <<~RUBY
        class F < JSON::Fragment
          %w[meta].each { |n| define_method(n) { json * 2 } }
        end
        puts F["{}"].meta   # {}{}
      RUBY

      expect(reports(source, sig: "class F < JSON::Fragment\n  def meta: () -> String\nend\n")).to eq([])
    end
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
