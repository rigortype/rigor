# frozen_string_literal: true

require "spec_helper"
require "timeout"
require "tmpdir"
require "fileutils"
require "rigor/environment/required_features"

RSpec.describe Rigor::Environment::RequiredFeatures do
  def scan_source(source)
    Dir.mktmpdir("rigor-required-features-") do |dir|
      path = File.join(dir, "a.rb")
      File.binwrite(path, source)
      described_class.scan([path])
    end
  end

  # Issue #3472 — under `rigor mcp`'s regular-files restriction the sig scan refuses a FIFO signature
  # file (it runs before the environment build's own refusal) and the source scan skips a FIFO source,
  # instead of either blocking on the read.
  it "refuses a FIFO signature file under the regular-files restriction instead of blocking on it" do
    Dir.mktmpdir do |dir|
      fifo = File.join(dir, "held.rbs")
      File.mkfifo(fifo)

      message = Timeout.timeout(10) do
        Rigor::Configuration::Loader.regular_files_only do
          described_class.sig_names([dir])
          nil
        rescue Rigor::ConfigurationError => e
          e.message
        end
      end
      expect(message).to eq("signature path is not a regular file: #{fifo} (rigor mcp reads only regular files)")
    end
  end

  it "skips a FIFO source under the regular-files restriction instead of blocking on it" do
    Dir.mktmpdir do |dir|
      fifo = File.join(dir, "held.rb")
      File.mkfifo(fifo)

      scanned = Timeout.timeout(10) do
        Rigor::Configuration::Loader.regular_files_only { described_class.scan([fifo]) }
      end
      expect(scanned).to be_empty
    end
  end

  it "finds a require call naming the feature, however the call is placed" do
    [
      %(require "prime"\n),
      %(require 'prime'\n),
      %(x = 1; require("prime")\n),
      %(\xEF\xBB\xBFrequire "prime"\n).b,
      %(begin require "prime"; rescue LoadError; end\n),
      %(Kernel.require "prime"\n),
      %(::Kernel.require "prime"\n),
      %(load_it = -> { require "prime" }\n),
      %(items.each { require("prime") }\n)
    ].each { |source| expect(scan_source(source)).to eq(%w[prime]), source.inspect }
  end

  # Only a whole-line comment is read as a comment: a `#` later on a line may be inside `?#`, `%q(#)`, a regexp
  # or a continued string, and reading it as a comment would drop a real require. A trailing comment therefore
  # counts, as do a heredoc and an `=begin` block — the lenient direction, which only loads the gem's own
  # signatures. `require(` with the name on the next line and `send(:require, "prime")` are not matched.
  it "ignores a require on a whole-line comment only" do
    expect(scan_source(%(# require "prime"\n))).to be_empty
    expect(scan_source(%(  # require "prime"\n))).to be_empty
    [
      %(p 1 # then require "prime"\n),
      %(x = "#"; require "prime"\n),
      %(x = ?#; require "prime"\n),
      %(x = %q(#); require "prime"\n),
      %(x = %w[a#b]; require "prime"\n),
      %(x = /#/; require "prime"\n),
      %(doc = <<~TXT\n  require "prime"\nTXT\n),
      %(=begin\nrequire "prime"\n=end\n)
    ].each { |source| expect(scan_source(source)).to eq(%w[prime]), source.inspect }
  end

  it "ignores another receiver's require, require_relative, a longer feature name and a computed name" do
    expect(scan_source(%(loader.require "prime"\n))).to be_empty
    expect(scan_source(%(require_relative "prime"\n))).to be_empty
    expect(scan_source(%(require "prime_helper"\nrequire "primes"\n))).to be_empty
    expect(scan_source(%(require name\n))).to be_empty
  end

  it "skips an unreadable path" do
    expect(described_class.scan(["/nonexistent/rigor/a.rb"])).to be_empty
  end

  it "reads a given source in place of the file" do
    Dir.mktmpdir("rigor-required-features-") do |dir|
      path = File.join(dir, "a.rb")
      File.write(path, "require 'prime'\n")

      expect(described_class.scan([path], sources: { path => "p 1\n" })).to be_empty
      expect(described_class.scan([], sources: { path => "require 'prime'\n" })).to eq(%w[prime])
    end
  end

  it "replaces a file with a source keyed by a relative path" do
    Dir.mktmpdir("rigor-required-features-") do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p("lib")
        File.write("lib/a.rb", "require 'prime'\n")

        expect(described_class.scan([File.expand_path("lib/a.rb")], sources: { "lib/a.rb" => "p 1\n" })).to be_empty
        expect(described_class.scan(["lib/a.rb"], sources: { "./lib/a.rb" => "p 1\n" })).to be_empty
      end
    end
  end

  it "re-reads a file whose stat moved" do
    Dir.mktmpdir("rigor-required-features-") do |dir|
      path = File.join(dir, "a.rb")
      File.write(path, "p 1\n")
      expect(described_class.scan([path])).to be_empty

      File.write(path, "require 'prime'\np 1\n")
      expect(described_class.scan([path])).to eq(%w[prime])
    end
  end

  # Two same-size writes within one second leave one stat tuple on a filesystem that keeps whole seconds (#1586);
  # the stat the scan reads is held at the first one.
  it "reads a file with a whole-second mtime again under an unmoved stat" do
    Dir.mktmpdir("rigor-required-features-") do |dir|
      path = File.join(dir, "a.rb")
      File.write(path, "require 'prim'\n ")
      whole = Time.at(Time.now.to_i - 60)
      File.utime(whole, whole, path)
      unmoved = File.stat(path)
      allow(File).to receive(:stat).and_call_original
      allow(File).to receive(:stat).with(path).and_return(unmoved)
      expect(described_class.scan([path])).to be_empty

      File.write(path, "require 'prime'\n")
      expect(described_class.scan([path])).to eq(%w[prime])
    end
  end

  it "trusts no stat under digest validation" do
    Dir.mktmpdir("rigor-required-features-") do |dir|
      path = File.join(dir, "a.rb")
      File.write(path, "require 'prim'\n ")
      fractional = Time.at(Time.now.to_i - 60, 123_456_789, :nsec)
      File.utime(fractional, fractional, path)
      unmoved = File.stat(path)
      allow(File).to receive(:stat).and_call_original
      allow(File).to receive(:stat).with(path).and_return(unmoved)
      expect(described_class.scan([path])).to be_empty

      File.write(path, "require 'prime'\n")
      Rigor::Cache::FileDigest.with_run(strict: true) do
        expect(described_class.scan([path])).to eq(%w[prime])
      end
    end
  end

  it "keeps its memo to the files the latest scan was asked about" do
    Dir.mktmpdir("rigor-required-features-") do |dir|
      paths = %w[a b c].map { |name| File.join(dir, "#{name}.rb").tap { |path| File.write(path, "p 1\n") } }
      described_class.scan(paths)
      described_class.scan(paths.first(1))

      expected = paths.first(1).map { |path| File.expand_path(path) }
      expect(described_class.instance_variable_get(:@memo).keys).to eq(expected)
    end
  end

  it "scans the configured paths whichever files a run names" do
    Dir.mktmpdir("rigor-required-features-") do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p("lib")
        File.write("lib/setup.rb", "require 'prime'\n")
        File.write("lib/use.rb", "p 12\n")
        config = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib]))

        expect(described_class.for_configuration(config, ["lib/use.rb"])).to eq(%w[prime])
      end
    end
  end

  it "turns features and a configured library into library tokens" do
    expect(described_class.tokens(%w[prime], [])).to eq(["rigor-vendored:prime"])
    expect(described_class.tokens([], %w[prime json])).to eq(["rigor-vendored:prime"])
    expect(described_class.active_dirs(%w[json rigor-vendored:prime])).to eq(%w[prime])
  end

  # Issue #2174 — a feature Ruby ships is found too, but only the listed ones become library tokens.
  describe "opened roots (#4166)" do
    let(:own_roots) { Rigor::Environment::OwnRoots }

    def opened(source) = described_class.scan_source(source).first

    it "finds a source that opens a bundled library's namespace, in each spelling" do
      ["class Prism\n", "  module ::Prism\n", "class Prism < Base\n", "Prism = Class.new\n", "Prism ||= Module.new\n"]
        .each { |source| expect(opened(source)).to eq(%w[rigor-own-root:prism]), source }
    end

    it "ignores a source that only uses the namespace or a longer name" do
      ["class Prism::Mine < Prism::Visitor\n", "module Prismatic\n", "# class Prism\n", "Prism == other\n",
       "Prism => x\n", "class Mine < Prism::Visitor\n"].each { |source| expect(opened(source)).to be_empty, source }
    end

    it "turns an opened root into a token of its own, which is no gated vendored directory" do
      features = %w[prime rigor-own-root:prism]

      expect(described_class.relevant(features + %w[json], [])).to eq(features)
      expect(described_class.tokens(features, [])).to eq(["rigor-vendored:prime"])
      expect(own_roots.tokens(features)).to eq(["rigor-vendored:rigor-own-root:prism"])
      expect(own_roots.libraries(%w[json rigor-vendored:prime rigor-vendored:rigor-own-root:prism]))
        .to eq(%w[prism])
    end
  end

  describe "shipped features" do
    it "finds a shipped feature and ignores one on a whole-line comment" do
      expect(described_class.features_of(%(require "matrix"\n))).to eq(%w[matrix])
      expect(described_class.features_of(%(# require "matrix"\n))).to be_empty
      expect(described_class.features_of(%(require "not_a_ruby_library"\n))).to be_empty
    end

    it "makes a token of a listed feature only" do
      expect(described_class.tokens(%w[matrix prime], [])).to eq(["rigor-vendored:prime"])
    end

    it "reads the names a header spells, rooted or inside an rbs-inline comment block" do
      expect(described_class.declared_names("class ::Matrix\nend\n")).to eq(%w[Matrix])
      expect(described_class.declared_names("# @rbs!\n#   class Matrix\n#   end\n")).to eq(%w[Matrix])
      expect(described_class.declared_names("module Net::SMTP\nend\n")).to eq(%w[Net SMTP])
    end

    it "keeps a shipped feature only when its library declares a name the project declares" do
      expect(described_class.relevant(%w[json matrix prime], %w[Foo])).to eq(%w[prime])
      expect(described_class.relevant(%w[json matrix prime], %w[Matrix])).to eq(%w[matrix prime])
    end
  end
end
