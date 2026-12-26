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

  # A project subclass whose superclass, in its signature, is a skeleton class. `Base` stands between for the last
  # example of what stays checked.
  let(:subclass_sig) do
    { "reader.rbs" => <<~RBS }
      class MyReader < Gem::Package::TarReader
        def label: (Integer) -> String
      end
      class MyEntry < Gem::Package::TarReader::Entry
      end
      class MyPkg < Gem::Package
      end
      class Base < Gem::Package::TarReader
        def title: () -> String
      end
      class Titled < Base
      end
      class Source
        def pick: (bool) -> (MyReader | MyEntry)
      end
    RBS
  end

  let(:subclasses) do
    <<~RUBY
      require "rubygems/package"
      require "stringio"
      class MyReader < Gem::Package::TarReader
        def label(number) = number.to_s
      end
      class MyEntry < Gem::Package::TarReader::Entry; end
      class MyPkg < Gem::Package; end
      class Base < Gem::Package::TarReader
        def title = "base"
      end
      class Titled < Base; end
      class Source
        def pick(first)
          return MyReader.new(StringIO.new(+"")) if first

          MyEntry.new(Gem::Package::TarHeader.new(name: "a", size: 0, prefix: "", mode: 0), StringIO.new)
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

  # A type probe: modern Ruby raises `NoMethodError` on both `open` calls and on `sleep`, a private `Kernel` method
  # with a `bot` overload that an explicit receiver does not reach either.
  it "reads Gem::Package.open and its block parameter as unknown, not as Kernel#open" do
    skip_unless_declared

    source = <<~RUBY
      require "rubygems/package"
      require "rigor/testing"
      include Rigor::Testing
      Gem::Package.open($stdin) { |pkg| dump_type(pkg) }
      dump_type(Gem::Package.open($stdin))
      dump_type(Gem::Package.sleep(1))
      dump_type(Integer.format("%d", 2))
    RUBY

    # The last line pins that a class outside the list keeps the answer it had.
    expect(messages(source))
      .to eq(["dump_type: Dynamic[top]", "dump_type: Dynamic[top]", "dump_type: Dynamic[top]", "dump_type: String",
              *control_messages])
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

  # Called, `helper` answers "1", "1" and a Binding, then raises. An implicit-receiver or `self.` call reaches the
  # private Kernel methods, but the class may define the name itself, so of their signatures only `raise`'s is kept.
  # The literal `format` is folded before any signature is read, and `private` is `Module`'s, not `Kernel`'s.
  it "keeps of the private Kernel methods an implicit receiver reaches only those that answer bot" do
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

        def self.hide = dump_type(private)
      end
    RUBY

    expect(messages(source)).to eq(
      ['dump_type: "1"', 'dump_type: "1"', "dump_type: Dynamic[top]", "dump_type: bot", "dump_type: nil",
       *control_messages]
    )
  end

  # Ruby prints "a.txt" four times: `open` is `Entry.open`, which RBS leaves out, not `Kernel#open`.
  it "judges no call in a block of an implicit or self open inside a reopened skeleton class" do
    source = <<~RUBY
      require "rubygems/package"
      require "stringio"
      class Gem::Package::TarReader::Entry
        def self.name_of(header, io)
          open(header, io) { |entry| entry.full_name }
        end

        def self.name_of_self(header, io)
          self.open(header, io) { |entry| entry.full_name }
        end

        class << self
          def name_of_singleton(header, io) = open(header, io) { |entry| entry.full_name }
        end
      end
      header = Gem::Package::TarHeader.new(name: "a.txt", size: 2, prefix: "", mode: 0o644)
      puts Gem::Package::TarReader::Entry.name_of(header, StringIO.new("hi"))
      puts Gem::Package::TarReader::Entry.name_of_self(header, StringIO.new("hi"))
      puts Gem::Package::TarReader::Entry.name_of_singleton(header, StringIO.new("hi"))
      puts Gem::Package::TarReader::Entry.open(Gem::Package::TarHeader.new(name: "a.txt", size: 2, prefix: "", mode: 0o644),
                                               StringIO.new("hi")) { |entry| entry.full_name }
    RUBY

    expect(messages(source)).to eq(control_messages)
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

  # Ruby prints [], "x.gem", "a.txt", "a.txt" and 0: the calls reach Enumerable's `select`, the `gem` reader,
  # `Entry.open` and each arm's `rewind`, none of which is the `Kernel` method or missing.
  it "judges no inherited call on a class whose signature has a skeleton superclass" do
    skip_unless_declared

    source = subclasses + <<~RUBY
      header = Gem::Package::TarHeader.new(name: "a.txt", size: 2, prefix: "", mode: 0o644)
      MyReader.new(StringIO.new(+"")).each { |e| e.full_name }
      p MyReader.new(StringIO.new(+"")).select { |e| e.file? }
      puts MyPkg.new("x.gem").gem.path
      puts MyEntry.open(header, StringIO.new("hi")) { |e| e.full_name }
      puts MyEntry.open(header, StringIO.new("hi")).full_name
      p Source.new.pick(true).rewind
    RUBY

    expect(messages(source, sig: subclass_sig)).to eq(control_messages)
  end

  # A type probe for the implicit receiver inside the subclass: `binding` may be overridden above it.
  it "reads an implicit Kernel call inside such a subclass as unknown" do
    skip_unless_declared

    source = subclasses + <<~RUBY
      require "rigor/testing"
      include Rigor::Testing
      class MyReader
        def helper = dump_type(binding)
      end
    RUBY

    expect(messages(source, sig: subclass_sig)).to eq(["dump_type: Dynamic[top]", *control_messages])
  end

  # Ruby raises `ArgumentError` on the call. `name` is `Module`'s, and the unknown surface may override it, so its
  # arity is not judged.
  it "judges no arity of a signature such a subclass inherits from above every class" do
    skip_unless_declared

    source = "#{subclasses}MyReader.name(1)\n"

    expect(messages(source, sig: subclass_sig)).to eq(control_messages)
  end

  # Ruby raises on the first of the last three lines; each breaks a signature the project's own classes declare.
  it "still checks what a skeleton subclass's own signatures declare" do
    skip_unless_declared

    source = subclasses + <<~RUBY
      reader = MyReader.new(StringIO.new(+""))
      reader.label
      reader.label("x")
      Titled.new(StringIO.new(+"")).title(1)
    RUBY

    expect(messages(source, sig: subclass_sig)).to eq(
      ["wrong number of arguments to `label' on MyReader (given 0, expected 1)",
       "argument type mismatch at `label' on MyReader: expected Integer, got \"x\"",
       "wrong number of arguments to `title' on Titled (given 1, expected 0)",
       *control_messages]
    )
  end

  # A class rbs completes no longer belongs on the list: its row would hide true reports. When this fails, read
  # what rbs now declares and reconsider the row in `data/builtins/skeleton_classes.yml`.
  it "lists only classes rbs still declares no more than a constructor of" do
    skip_unless_declared

    loader = Rigor::Environment::RbsLoader.default
    declared = %w[Gem::Package Gem::Package::TarHeader Gem::Package::TarReader Gem::Package::TarReader::Entry]
               .to_h do |name|
      definitions = [loader.instance_definition(name), loader.singleton_definition(name)]
      [name, definitions.sum { |d| d.methods.count { |_, m| m.defined_in.to_s == "::#{name}" } }]
    end

    expect(declared).to eq(
      "Gem::Package" => 0, "Gem::Package::TarHeader" => 2, "Gem::Package::TarReader" => 1,
      "Gem::Package::TarReader::Entry" => 2
    ), "rbs #{RBS::VERSION} declares more of a listed class; reconsider its row in skeleton_classes.yml"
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

  it "names the class in either spelling, and no class outside the list" do
    expect(%w[Gem::Package ::Gem::Package::TarReader Gem::Package::TarWriter Gem String]
      .map { described_class.include?(it) }).to eq([true, true, false, false, false])
  end
end
