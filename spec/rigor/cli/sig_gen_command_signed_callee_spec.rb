# frozen_string_literal: true

require "fileutils"
require "json"
require "stringio"
require "tmpdir"

require "rigor/cli"

# #4247 — a method that calls another method of the project is written with the return `rigor check` infers once the
# callee has its signature, not with the fold of the call's own arguments.
RSpec.describe "rigor sig-gen --write beside a callee it signs" do
  let(:root) { Dir.mktmpdir }

  around { |example| Dir.chdir(root) { example.run } }

  before { File.write(".rigor.yml", "paths: [lib]\ncache:\n  path: .cache\n") }

  after { FileUtils.remove_entry(root) }

  def rigor(*argv)
    out = StringIO.new
    Rigor::CLI.new([*argv, "--config=.rigor.yml"], out: out, err: StringIO.new).run
    out.string
  end

  def written(files, *options)
    files.each do |path, body|
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, body)
    end
    rigor("sig-gen", "--write", *options, "lib")
    Dir.glob("sig/**/*.rbs").map { |path| File.read(path) }.join
  end

  def return_mismatches
    JSON.parse(rigor("check", "--no-cache", "--format=json", "lib")).fetch("diagnostics")
        .select { |row| row["rule"] == "def.return-type-mismatch" }.map { |row| row["message"] }
  end

  it "writes no return its own check rejects" do
    rbs = written("lib/a.rb" => <<~RUBY, "lib/b.rb" => <<~RUBY)
      class Q
        def uni(f) = f ? :a : nil
        def opt(f = true) = f ? 1 : "s"
        def key(f: true) = f ? 1 : "s"
        def bare = uni(true)
        def tuple = [uni(true)]
        def record = { k: uni(true) }
        def chained = [tuple, bare]
        def defaults = [opt, key]
        def fact(n) = n <= 1 ? 1 : n * fact(n - 1)
        def five = fact(5)
        def self.build(f) = f ? :b : nil
        def self.use = [build(true)]
      end
    RUBY
      class R
        def across = [Q.new.uni(true), Q.build(true)]
      end
    RUBY

    expect(rbs).to include("def tuple: () -> [:a | nil]", "def across: () -> [:a | nil, :b | nil]")
    expect(return_mismatches).to eq([])
  end

  it "keeps the fold through a callee it writes no signature for" do
    rbs = written("lib/a.rb" => <<~RUBY)
      def helper(f) = f ? :a : nil

      class P
        def shown = 1

        private

        def inherited(f) = f ? :a : nil
      end

      class Q < P
        def use = [uni(true)]
        def through_top_level = [helper(true)]
        def through_inherited = [inherited(true)]
        def through_identity = [same(1)]
        def same(x) = x
        def through_mix = [mix(false, :a)]
        def mix(f, x) = f ? 1 : x

        private

        def uni(f) = f ? :a : nil
      end
    RUBY
    expect(rbs).to include("def use: () -> [:a]", "def through_top_level: () -> [:a]",
                           "def through_inherited: () -> [:a]", "def through_identity: () -> [1]",
                           "def through_mix: () -> [:a]")
    expect(return_mismatches).to eq([])
  end

  it "reads the signature of a private callee where the run writes one" do
    rbs = written({ "lib/a.rb" => <<~RUBY }, "--include-private")
      class Q
        def use = [uni(true)]

        private

        def uni(f) = f ? :a : nil
      end
    RUBY

    expect(rbs).to include("def use: () -> [:a | nil]")
    expect(return_mismatches).to eq([])
  end

  it "keeps the fold where it accepts the callee's return" do
    rbs = written("lib/a.rb" => <<~RUBY)
      class Q
        def box(x) = [x, 1]
        def boxed = box(:a)
      end
    RUBY

    expect(rbs).to include("def boxed: () -> [:a, 1]")
    expect(return_mismatches).to eq([])
  end

  it "reads a singleton callee beside a private instance method of its name" do
    rbs = written("lib/a.rb" => <<~RUBY)
      class Q
        def self.build(f) = f ? :b : nil
        def self.use = [build(true)]

        private

        def build(f) = f
      end
    RUBY

    expect(rbs).to include("def self.use: () -> [:b | nil]")
    expect(return_mismatches).to eq([])
  end

  it "writes no return through a callee a project class overrides" do
    rbs = written("lib/a.rb" => <<~RUBY)
      class Tag
        def css(kind) = kind ? "tag" : nil
        def lit(f) = f ? :a : :b
        def row = css(true)
        def self.kind(f) = f ? :a : nil
        def self.kinds = kind(true)
      end

      class Special < Tag
        def css(kind) = 7
        def lit(f) = 8
        def self.kind(f) = 9
      end

      class Plain < Tag
        def inherited = lit(true)
        def explicit = Tag.new.css(true)
        def self.sibling = kind(true)
      end
    RUBY

    expect(rbs).to include("def css: ", "def self.kind: ")
    expect(rbs).not_to match(/def (?:row|self\.kinds|inherited|explicit|self\.sibling):/)
    expect(return_mismatches).to eq([])
  end

  it "writes no return through an overridden callee whose class its nesting does not name" do
    rbs = written("lib/a.rb" => <<~RUBY)
      module M
        Foo = Struct.new(:x) do
          def css(k) = k ? "tag" : nil
          def row = css(true)
        end
        Klass = Class.new do
          def css(k) = k ? "tag" : nil
          def krow = css(true)
        end
        class Special < Foo
          def css(k) = 7
        end
        class Special2 < Klass
          def css(k) = 7
        end
      end
    RUBY

    expect(rbs).to include("def css: ")
    expect(rbs).not_to match(/def (?:row|krow):/)
    expect(return_mismatches).to eq([])
  end

  it "writes no return through an overridden callee of an extended module" do
    rbs = written("lib/a.rb" => <<~RUBY)
      module Mix
        def mixed(f) = f ? :a : nil
      end

      class Plain
        extend Mix
        def self.extended = mixed(true)
      end

      class Sub < Plain
        def self.mixed(f) = 7
      end
    RUBY

    expect(rbs).to include("def mixed: ")
    expect(rbs).not_to include("def self.extended:")
    expect(return_mismatches).to eq([])
  end

  it "reads the signature of a callee in a `Struct.new` block" do
    rbs = written("lib/a.rb" => <<~RUBY)
      Top = Struct.new(:x) do
        def uni(f) = f ? :a : nil
        def use = [uni(true)]
      end

      module M
        Foo = Struct.new(:x) do
          def plain(f) = f ? :a : nil
          def nested = [plain(true)]
        end

        private

        def plain(f) = f
      end
    RUBY

    expect(rbs).to include("def use: () -> [:a | nil]", "def nested: () -> [:a | nil]")
    expect(return_mismatches).to eq([])
  end
end
