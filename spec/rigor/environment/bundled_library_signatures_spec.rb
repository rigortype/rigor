# frozen_string_literal: true

# Issue #4166 — Ruby's default `prism` gem has no `sig/`, so a standalone install loaded no Prism RBS: calls on Prism
# objects went unchecked, and the `RBS::*` classes that name `Prism::Comment` failed to build. The bundle this suite
# runs on has a `prism` with a `sig/`, so the examples hide it.
require "spec_helper"
require "fileutils"
require "tmpdir"

# `:fresh_rbs_env` because each example builds under another stub, which the suite's environment memo does not key on.
RSpec.describe Rigor::Environment::BundledLibrarySignatures, :fresh_rbs_env do
  def without_prism_sig
    allow(RBS::EnvironmentLoader).to receive(:gem_sig_path).and_call_original
    allow(RBS::EnvironmentLoader).to receive(:gem_sig_path).with("prism", anything).and_return(nil)
  end

  def environment(signature_paths: [], virtual_rbs: [])
    Rigor::Environment::RbsLoader.build_env_for(
      libraries: Rigor::Environment::DEFAULT_LIBRARIES, signature_paths: signature_paths, virtual_rbs: virtual_rbs
    )
  end

  # The `[line, rule]` of each finding on `files` (path => content), checked as a project.
  def findings(files)
    Dir.mktmpdir do |dir|
      files.each do |path, content|
        FileUtils.mkdir_p(File.dirname(File.join(dir, path)))
        File.write(File.join(dir, path), content)
      end
      Dir.chdir(dir) do
        configuration = Rigor::Configuration.new("paths" => ["."], "signature_paths" => ["sig"])
        result = guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil))
        result.diagnostics.map { |row| [row.line, row.rule] }
      end
    end
  end

  def prism_buffers(env)
    env.class_decls.select { |name, _| name.to_s.start_with?("::Prism") }.values
       .flat_map { |entry| entry.each_decl.map { |decl| decl.location.buffer.name.to_s } }.uniq
  end

  def copy_of(line)
    Dir.children(File.join(described_class::ROOT, line, "prism")).first
  end

  it "picks the copy of the running prism's release line" do
    basenames = %w[1.0.0 1.8.2 1.9.0 2.0.0 2.3.0].map do |version|
      described_class.root_for("prism", version).basename.to_s
    end

    expect(basenames).to eq(%w[prism-1.8 prism-1.8 prism-1.9 prism-2 prism-2])
  end

  { "1.8.2" => "prism-1.8", "1.9.0" => "prism-1.9", "2.0.0" => "prism-2" }.each do |version, line|
    it "builds every Prism class, and the RBS classes that name one, from the copy on prism #{version}" do
      without_prism_sig
      stub_const("Prism::VERSION", version)
      env = environment
      names = env.class_decls.keys.map { |name| name.to_s.delete_prefix("::") }.grep(/\A(?:Prism|RBS)(?:::|\z)/)
      loader = Rigor::Environment::RbsLoader.new(libraries: Rigor::Environment::DEFAULT_LIBRARIES, signature_paths: [])

      expect(names).to include("Prism::ParseResult", "Prism::CallNode", "RBS::AST::Ruby::CommentBlock")
      undefined = names.reject { |name| loader.instance_definition(name) && loader.singleton_definition(name) }
      expect(undefined).to be_empty
      expect(loader.definition_build_failures).to be_empty
      expect(prism_buffers(env)).to include(a_string_including("/library_sigs/#{line}/"))
    end
  end

  it "reads the gem's own sig where the gem ships one" do
    skip "this prism ships no sig/" unless RBS::EnvironmentLoader.gem_sig_path("prism", nil)

    expect(prism_buffers(environment)).to all(satisfy { |path| !path.include?("/library_sigs/") })
  end

  it "reports a misspelled method on a Prism object when the gem has no sig" do
    without_prism_sig
    source = <<~RUBY
      require "prism"
      result = Prism.parse("1")
      result.success?
      result.sucess?
    RUBY

    expect(findings("a.rb" => source)).to eq([[4, "call.undefined-method"]])
  end

  # Prism 1.9 removed `lex_ripper`; Ruby's default gem is 1.8.
  it "knows a method that only the running release line has" do
    without_prism_sig
    source = <<~RUBY
      require "prism"
      Prism.lex_ripper("1 + 1")
      Prism.lex_riper("1 + 1")
    RUBY

    { "1.8.2" => [[3, "call.undefined-method"]],
      "1.9.0" => [[2, "call.undefined-method"], [3, "call.undefined-method"]] }.each do |version, expected|
      stub_const("Prism::VERSION", version)
      expect(findings("a.rb" => source)).to eq(expected)
    end
  end

  # On rbs 3.x a constant both sides declare costs the whole environment, `String` included.
  it "stands the copy down when the project's sig/ declares something under the namespace" do
    without_prism_sig
    files = { "sig/prism.rbs" => "module Prism\n  VERSION: String\nend\n",
              "a.rb" => "require \"prism\"\nputs Prism::VERSION\n\"ruby\".lenght\n" }

    expect(findings(files)).to eq([[3, "call.undefined-method"]])
  end

  def copy_loaded?(**inputs)
    prism_buffers(environment(**inputs)).grep(%r{/library_sigs/}).any?
  end

  { "a method" => "module Prism\n  def self.parse: (String) -> Integer\nend",
    "a nested class's attribute" => "class Prism::CallNode\n  attr_reader name: String\nend",
    "a constant" => "Prism::VERSION: String",
    "another superclass" => "class Prism::CallNode < String\nend",
    "a module as a class" => "class Prism\nend",
    "type parameters" => "class ::Prism::CallNode[T]\nend",
    "a module as an alias" => "module Other\nend\nmodule Prism = Other",
    "a class as an alias" => "module Prism\n  class CallNode = String\nend" }.each do |label, declaration|
    it "stands the copy down to a signature that declares #{label} of the copy again" do
      without_prism_sig

      expect(copy_loaded?(virtual_rbs: [["inline.rb", declaration]])).to be(false)
    end
  end

  { "a method" => "module Prism\n  class CallNode < Prism::Node\n    def my_label: () -> String\n  end\nend",
    "an overload" => "module Prism\n  def self.parse: (Integer) -> Integer | ...\nend",
    "a class" => "class Prism::Extra\nend",
    "nothing, and only names it" => "class Mine < Prism::Visitor\nend",
    "a nested namespace of that name" => "module App\n  module Prism\n    VERSION: String\n  end\nend" }
    .each do |label, declaration|
    it "keeps the copy beside a signature that adds #{label}" do
      without_prism_sig
      env = environment(virtual_rbs: [["inline.rb", declaration]])
      builder = RBS::DefinitionBuilder.new(env: env)

      expect(prism_buffers(env)).to include(%r{/library_sigs/})
      %w[::Prism ::Prism::CallNode].each do |name|
        expect(builder.build_singleton(RBS::TypeName.parse(name))).not_to be_nil
      end
    end
  end

  # A plugin's deferred file stands down to the copy, not the other way round.
  it "keeps the copy beside a deferred plugin signature that declares a constant of the copy" do
    without_prism_sig
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "plugin.rbs"), "module Prism\n  VERSION: Integer\nend\n")
      env = Rigor::Environment::RbsLoader.build_env_for(
        libraries: Rigor::Environment::DEFAULT_LIBRARIES, signature_paths: [dir], deferred_signature_paths: [dir]
      )

      expect(prism_buffers(env)).to include(%r{/library_sigs/})
    end
  end

  it "counts a covered library as loadable for the configuration audit" do
    without_prism_sig

    expect(Rigor::LibraryProbe.predicate.call("prism")).to be(true)
  end

  # The audit runs before `rbs` is loaded, and then asks the file system.
  it "counts a covered library as loadable before rbs is loaded" do
    hide_const("RBS::EnvironmentLoader")
    allow(Rigor::LibraryProbe).to receive(:gem_sig_dir?).and_return(false)
    probe = Rigor::LibraryProbe.predicate

    expect([probe.call("prism"), probe.call("nosuchlib")]).to eq([true, false])
  end

  # Refresh the copy when this fails (`data/library_sigs/README.md`).
  it "holds the locked prism's own files" do
    _, sig = RBS::EnvironmentLoader.gem_sig_path("prism", nil)
    skip "this prism ships no sig/" if sig.nil?
    root = described_class.root_for("prism", Prism::VERSION)
    line = root.basename.to_s
    locked = Bundler.locked_gems.specs.find { |spec| spec.name == "prism" }.version.to_s
    skip "not running the locked prism" unless locked == Prism::VERSION

    files = ->(dir) { Dir.glob("**/*.rbs", base: dir).sort.to_h { |path| [path, File.read(File.join(dir, path))] } }

    expect(copy_of(line)).to eq(locked)
    expect(files.call(File.join(root, "prism", locked)) == files.call(sig.to_s)).to be(true)
  end

  it "ships the copies and their license in the gem" do
    files = Gem::Specification.load(File.expand_path("../../../rigortype.gemspec", __dir__)).files

    described_class::LINES.fetch("prism").each_value do |line|
      expect(files).to include("data/library_sigs/#{line}/LICENSE.upstream")
      expect(files.grep(%r{\Adata/library_sigs/#{line}/prism/.+\.rbs\z})).not_to be_empty
    end
  end
end
