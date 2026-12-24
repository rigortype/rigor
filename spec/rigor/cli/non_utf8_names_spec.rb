# frozen_string_literal: true

require "json"
require "stringio"
require "tmpdir"

require "rigor/cli"

# Issue #4222 — a name from a file that is not UTF-8 aborted `sig-gen` and every JSON renderer.
RSpec.describe "commands over names that are not UTF-8 text" do
  def run(source, *argv, files: {})
    Dir.mktmpdir do |dir|
      files.merge("a.rb" => source, ".rigor.yml" => "paths: [\".\"]\n").each do |path, text|
        File.binwrite(File.join(dir, path), text)
      end
      Dir.chdir(dir) do
        out = StringIO.new
        err = StringIO.new
        Rigor::CLI.new([*argv, "a.rb", *files.keys.grep(/\.rb\z/)], out: out, err: err).run
        [out.string, err.string]
      end
    end
  end

  def us_ascii(body) = "# coding: us-ascii\n#{body}"

  let(:duplicate_key) { us_ascii(%q({ :"a\xB1" => 1, :"a\xB1" => 2 })) }
  let(:binary_method) { "# coding: binary\nclass Q\n  def caf\xE9 = 1\n  def ok = 1\nend\n".b }

  describe "rigor check" do
    it "writes the message as UTF-8 JSON, with the byte escaped" do
      out, = run(duplicate_key, "check", "--no-cache", "--format=json")
      messages = JSON.parse(out).fetch("diagnostics").map { |row| row.fetch("message") }

      expect(messages).to include(start_with('duplicate hash key `:a\xB1'))
    end

    %w[sarif gitlab checkstyle junit github teamcity].each do |format|
      it "writes the message in the #{format} format" do
        out, = run(duplicate_key, "check", "--no-cache", "--format=#{format}")

        expect(out).to be_valid_encoding
        expect(out).to include("a#{'\\' if %w[sarif gitlab].include?(format)}\\xB1")
      end
    end
  end

  it "prints an effects row for the name and for its siblings" do
    out, = run(binary_method, "effects", "--full", "--format=json")

    expect(JSON.parse(out).fetch("methods").keys).to contain_exactly('Q#caf\xE9', "Q#ok")
  end

  it "reads the other members into the lens document" do
    source = us_ascii("class Q\n  attr_accessor :\"a\\xB1\"\n  D = Data.define(:\"d\\xB1\")\n  def ok = 1\nend\n")
    out, = run(source, "lens", "--format=json")

    expect(JSON.parse(out).to_s).to include('"ok"')
  end

  describe "rigor sig-gen" do
    it "skips a method whose name an .rbs file cannot hold and emits the others" do
      out, = run(binary_method, "sig-gen", "--format=json")
      rows = JSON.parse(out).fetch("candidates")

      expect(rows.map { |row| row.values_at("method", "rbs", "skip_reason") })
        .to contain_exactly(['caf\xE9', nil, "sig.skipped.non-utf8-name"], ["ok", "def ok: () -> 1", nil])
    end

    it "keeps a Struct's other members, with a constructor that takes any arguments" do
      out, err = run(us_ascii("S = Struct.new(:\"a\\xB1\", :b)\n"), "sig-gen", "--print")

      expect(out).to include("class S < ::Struct[untyped]", "def b: () -> untyped",
                             "def self.new: (*untyped, **untyped) -> instance")
      expect(out).not_to include("\\xB1")
      expect(err).to include("sig.skipped.non-utf8-name: 2")
    end

    it "writes no class shell that would make the file invalid UTF-8" do
      out, = run("# coding: iso-8859-1\nclass Caf\xE9\n  def a = 1\nend\nclass Q\n  def ok = 1\nend\n".b,
                 "sig-gen", "--print")

      expect(out).not_to include("Caf")
      expect(out).to include("class Q", "def ok: () -> 1")
    end

    it "reads a require of a name with invalid bytes" do
      source = us_ascii("require_relative \"A\\xB1\"\nrequire_relative \"b\"\nclass Q\n  def ok = 1\nend\n")
      out, = run(source, "sig-gen", "--print", files: { "b.rb" => "class B\n  def b = 2\nend\n" })

      expect(out).to include("def ok: () -> 1", "def b: () -> 2")
    end

    it "reads an abstract-style raise whose message has invalid bytes" do
      source = "class Q\n  def ok = 1\n  def bad = raise(\"\\xff\")\nend\n"
      out, = run(source, "sig-gen", "--print")

      expect(out).to include("def ok: () -> 1", "def bad: () -> bot")
    end
  end
end
