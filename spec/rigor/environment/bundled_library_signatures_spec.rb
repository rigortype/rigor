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
    entries = env.class_decls.select { |name, _| name.to_s.start_with?("::Prism") }.values
    # rbs 3.x has no `each_decl`.
    decls = entries.flat_map { |entry| entry.respond_to?(:each_decl) ? entry.each_decl.to_a : entry.decls.map(&:decl) }
    decls.map { |decl| decl.location.buffer.name.to_s }.uniq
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

      expect(names).to include("Prism::ParseResult", "Prism::CallNode")
      # An RBS class that names a Prism one. rbs 3.x has none.
      rbs4 = Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.0")
      expect(names).to include("RBS::AST::Ruby::CommentBlock") if rbs4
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

  # Each declares something at or below `Prism`, so the copy is no part of what the project wrote.
  { "a method of the copy" => "module Prism\n  def self.parse: (String) -> Integer\nend",
    "a method the copy lacks" => "module Prism\n  class CallNode < Node\n    def mine: () -> String\n  end\nend",
    "a class the copy lacks" => "class Prism::Extra\nend",
    "a constant" => "Prism::VERSION: String",
    "a type alias" => "module Prism\n  type mine = Integer\nend",
    "the namespace as a class" => "class ::Prism\nend",
    "the namespace as an alias" => "module Other\nend\nmodule Prism = Other" }.each do |label, declaration|
    it "stands the copy down to a signature that declares #{label}" do
      without_prism_sig

      expect(copy_loaded?(virtual_rbs: [["inline.rb", declaration]])).to be(false)
    end
  end

  { "only names the namespace" => "class Mine < Prism::Visitor\nend",
    "declares a nested namespace of that name" => "module App\n  module Prism\n    VERSION: String\n  end\nend" }
    .each do |label, declaration|
    it "keeps the copy beside a signature that #{label}" do
      without_prism_sig

      expect(copy_loaded?(virtual_rbs: [["inline.rb", declaration]])).to be(true)
    end
  end

  # Beside the copy, `Token.new` took the four parameters of the library's class.
  it "leaves a project's own signed Prism classes as the project wrote them" do
    without_prism_sig
    sig = "module Prism\n  class Token\n    def kind: () -> Symbol\n  end\nend\n"
    source = "tok = Prism::Token.new(:kw, \"def\")\ntok.kind\n\"ruby\".lenght\n"

    expect(findings("sig/prism.rbs" => sig, "a.rb" => source)).to eq([[3, "call.undefined-method"]])
  end

  describe "a project whose source opens the namespace" do
    { "class" => "class Prism\n  def self.parse(text, lang) = text + lang\nend\n",
      "module" => "module Prism\n  def self.parse(text, lang) = text + lang\nend\n",
      "assigned class" => "Prism = Class.new do\n  def self.parse(text, lang) = text + lang\nend\n" }
      .each do |label, source|
      it "is not checked against the copy, for a #{label} in another file" do
        without_prism_sig
        calls = "Prism.parse(\"a\", \"b\").upcase\n\"ruby\".lenght\n"

        expect(findings("own.rb" => source, "use.rb" => calls)).to eq([[2, "call.undefined-method"]])
      end
    end

    it "keeps the copy for a class under the library's namespace" do
      without_prism_sig
      source = "require \"prism\"\nclass Prism::Mine < Prism::Visitor\nend\nPrism.pares(\"1\")\n"

      expect(findings("a.rb" => source)).to eq([[4, "call.undefined-method"]])
    end
  end

  # Prism 1.9 added `Node#find`. The project runs the prism it locks, not the one Rigor runs on.
  it "does not check a project that locks another line against this line's copy" do
    without_prism_sig
    stub_const("Prism::VERSION", "1.8.2")
    source = "require \"prism\"\nPrism.parse(\"1\").value.find { true }\n\"ruby\".lenght\n"
    lock = lambda do |version|
      "GEM\n  remote: https://rubygems.org/\n  specs:\n    prism (#{version})\n\n" \
        "PLATFORMS\n  ruby\n\nDEPENDENCIES\n  prism\n"
    end

    expect(findings("a.rb" => source, "Gemfile.lock" => lock["1.9.0"])).to eq([[3, "call.undefined-method"]])
    expect(findings("a.rb" => source, "Gemfile.lock" => lock["1.8.1"]).map(&:first)).to eq([2, 3])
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
