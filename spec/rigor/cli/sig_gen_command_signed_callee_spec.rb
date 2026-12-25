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

  def written(files)
    files.each do |path, body|
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, body)
    end
    rigor("sig-gen", "--write", "lib")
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
      class Q
        def use = [uni(true)]
        def through_identity = [same(1)]
        def same(x) = x

        private

        def uni(f) = f ? :a : nil
      end
    RUBY

    expect(rbs).to include("def use: () -> [:a]", "def through_identity: () -> [1]")
    expect(return_mismatches).to eq([])
  end
end
