# frozen_string_literal: true

require "prism"
require "rigor/analysis/runner"
require "rigor/inference/protection_scanner"
require_relative "../../support/runner_helpers"

# Issue #4310 — rbs 4.3.0 declares `Gem::Package` and its Tar readers as skeletons, so the calls below read as
# undefined on correct code. A call the loaded RBS leaves out of a listed class answers `Dynamic[top]` and no rule
# judges it; what the RBS does declare keeps its declared answer. On rbs 3.x and 4.2, where the classes are
# undeclared, every example below passes unchanged except the ones skipped there.
RSpec.describe Rigor::Environment::SkeletonClasses do
  include RunnerHelpers

  # Each source carries this positive control, so a silent run is not a run that checked nothing.
  let(:control) do
    <<~RUBY
      "x".no_such_method
      [1].no_such_method
    RUBY
  end
  let(:control_messages) do
    ["undefined method `no_such_method' for \"x\"", "undefined method `no_such_method' for [1]"]
  end

  # Ruby prints the "modern rubygems" line: `Gem::Package.open` left RubyGems in 2.0, and yard keeps the old branch
  # behind this guard. `open` must not read as `Kernel#open`, whose block parameter is an `IO`.
  let(:legacy_open) do
    <<~RUBY
      require "rubygems/package"
      if Gem::VERSION >= "2.0.0"
        puts "modern rubygems \#{Gem::VERSION}"
      else
        Gem::Package.open($stdin) do |pkg|
          pkg.each { |entry| pkg.extract_entry("/tmp", entry) }
        end
      end
    RUBY
  end

  # For the examples that read a declared type or name a skeleton class in a signature: without the declaration (rbs
  # 3.x and 4.2) those read as any undeclared class does.
  def skip_unless_declared
    return if Rigor::Environment::RbsLoader.default.class_known?("Gem::Package")

    skip "rbs #{RBS::VERSION} declares no Gem::Package"
  end

  def messages(source, sig: {})
    analyze(source + control, sig: sig).diagnostics.map(&:message)
  end

  # Ruby prints "a.txt: hi" and ["a.txt"].
  it "judges no call the TarReader skeleton leaves out" do
    source = <<~RUBY
      require "rubygems/package"
      require "stringio"
      io = StringIO.new
      Gem::Package::TarWriter.new(io) do |tar|
        tar.add_file_simple("a.txt", 0o644, 2) { |f| f.write("hi") }
      end
      io.rewind
      reader = Gem::Package::TarReader.new(io)
      reader.each do |entry|
        puts "\#{entry.full_name}: \#{entry.read}"
      end
      reader.rewind
      p reader.map(&:full_name)
      reader.close
    RUBY

    expect(messages(source)).to eq(control_messages)
  end

  # Ruby prints "demo" and ["a.rb"].
  it "judges no call the Gem::Package skeleton leaves out, on the class object or an instance" do
    source = <<~RUBY
      require "rubygems/package"
      require "tmpdir"
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do
          File.write("a.rb", "A = 1")
          spec = Gem::Specification.new do |s|
            s.name = "demo"
            s.version = "0.0.1"
            s.summary = "demo"
            s.authors = ["x"]
            s.files = ["a.rb"]
          end
          file = Gem::Package.build(spec)
          pkg = Gem::Package.new(file)
          puts pkg.spec.name
          puts pkg.contents.inspect
        end
      end
    RUBY

    expect(messages(source)).to eq(control_messages)
  end

  it "judges no call in a block of Gem::Package.open" do
    expect(messages(legacy_open)).to eq(control_messages)
  end

  # A type probe: modern Ruby raises `NoMethodError` on both `open` calls, as on the last line.
  it "reads Gem::Package.open and its block parameter as unknown, not as Kernel#open" do
    skip_unless_declared

    source = <<~RUBY
      require "rubygems/package"
      require "rigor/testing"
      include Rigor::Testing
      Gem::Package.open($stdin) { |pkg| dump_type(pkg) }
      dump_type(Gem::Package.open($stdin))
      dump_type(Integer.format("%d", 2))
    RUBY

    # The last line pins that a class outside the list keeps the answer it had.
    expect(messages(source))
      .to eq(["dump_type: Dynamic[top]", "dump_type: Dynamic[top]", "dump_type: String", *control_messages])
  end

  # Ruby prints the "modern rubygems" line and [0, 0]: both arms of `source` answer `rewind`, and the guarded `open`
  # runs nowhere. Without the class-level rule `Kernel#open`'s arity and the union's missing `rewind` are judged.
  it "judges neither a union of skeleton classes nor the arity of a signature one only inherits" do
    source = <<~RUBY
      require "rubygems/package"
      require "stringio"
      header = Gem::Package::TarHeader.new(name: "a", size: 0, prefix: "", mode: 0o644)
      positions = []
      [true, false].each do |first|
        source = first ? Gem::Package::TarReader.new(StringIO.new(+"")) : Gem::Package::TarReader::Entry.new(header, StringIO.new)
        positions << source.rewind
      end
      p positions
      if Gem::VERSION < "2.0.0"
        Gem::Package.open { |pkg| pkg.each }
      else
        puts "modern rubygems"
      end
    RUBY

    expect(messages(source)).to eq(control_messages)
  end

  # Ruby prints "a", "" and true, then "a".
  it "judges no call the TarHeader and Entry skeletons leave out" do
    source = <<~RUBY
      require "rubygems/package"
      require "stringio"
      header = Gem::Package::TarHeader.new(name: "a", size: 0, prefix: "", mode: 0o644)
      entry = Gem::Package::TarReader::Entry.new(header, StringIO.new)
      puts entry.full_name
      p entry.read
      p Gem::Package::TarHeader.from(StringIO.new("\\0" * 512)).empty?
      puts header.name
    RUBY

    expect(messages(source)).to eq(control_messages)
  end

  # Called, `helper` answers "1", "1" and a Binding, then raises: an implicit-receiver or `self.` call reaches the
  # private Kernel methods, so they keep their declarations inside the class, `raise` its `bot`.
  it "keeps the private Kernel methods an implicit receiver reaches" do
    skip_unless_declared

    source = <<~RUBY
      require "rubygems/package"
      require "rigor/testing"
      include Rigor::Testing
      class Gem::Package
        def helper
          dump_type(format("%d", 1))
          dump_type(self.format("%d", 1))
          dump_type(self.binding)
          dump_type(raise("x"))
        end
      end
    RUBY

    expect(messages(source)).to eq(
      ['dump_type: "1"', 'dump_type: "1"', "dump_type: Binding", "dump_type: bot", *control_messages]
    )
  end

  # Ruby answers 42, 43 and 44.
  it "lets the project's own definitions on a skeleton class answer" do
    skip_unless_declared

    source = <<~RUBY
      require "rubygems/package"
      require "stringio"
      require "rigor/testing"
      include Rigor::Testing
      module ReaderHelper
        def mixed = 43
      end
      class Gem::Package::TarReader
        include ReaderHelper
        def answer = 42
        def self.count = 44
      end
      reader = Gem::Package::TarReader.new(StringIO.new)
      dump_type(reader.answer)
      dump_type(reader.mixed)
      dump_type(Gem::Package::TarReader.count)
    RUBY

    expect(messages(source)).to eq(["dump_type: 42", "dump_type: 43", "dump_type: 44", *control_messages])
  end

  # Ruby prints nothing: `MyReader` holds no entries.
  it "judges no inherited call on a class whose signature has a skeleton superclass" do
    skip_unless_declared

    source = <<~RUBY
      require "rubygems/package"
      require "stringio"
      class MyReader < Gem::Package::TarReader
      end
      MyReader.new(StringIO.new(+"")).each { |e| e.full_name }
    RUBY
    sig = { "reader.rbs" => "class MyReader < Gem::Package::TarReader\nend\n" }

    expect(messages(source, sig: sig)).to eq(control_messages)
  end

  it "keeps the declared answer of a method a skeleton class declares" do
    skip_unless_declared

    source = <<~RUBY
      require "rubygems/package"
      require "stringio"
      require "rigor/testing"
      include Rigor::Testing
      dump_type(Gem::Package::TarReader.new(StringIO.new))
      dump_type(Gem::Package.name)
    RUBY

    expect(messages(source))
      .to eq(["dump_type: Gem::Package::TarReader", "dump_type: String", *control_messages])
  end

  it "records why a skeleton class's undeclared call is unknown" do
    skip_unless_declared

    scanner = Rigor::Inference::ProtectionScanner.new(
      scope: Rigor::Scope.empty(environment: Rigor::Environment.default)
    )
    result = scanner.scan(Prism.parse("Gem::Package.build(nil).to_s\n").value)

    expect(result.sites.find { it.method_name == "to_s" }.dynamic_origin).to eq(:external_gem_without_rbs)
  end

  it "names the class in either spelling, and no class outside the list" do
    expect(%w[Gem::Package ::Gem::Package::TarReader Gem::Package::TarWriter Gem String]
      .map { described_class.include?(it) }).to eq([true, true, false, false, false])
  end
end
