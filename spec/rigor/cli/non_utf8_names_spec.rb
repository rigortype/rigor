# frozen_string_literal: true

require "fileutils"
require "json"
require "stringio"
require "tmpdir"

require "rigor/cli"

# Issue #4222 — a name from a file that is not UTF-8 aborted `sig-gen` and every JSON renderer.
RSpec.describe "commands over names that are not UTF-8 text" do
  def in_project(source, files: {}, &)
    Dir.mktmpdir do |dir|
      { ".rigor.yml" => "paths: [\".\"]\n" }.merge(files, "a.rb" => source).each do |path, text|
        FileUtils.mkdir_p(File.dirname(File.join(dir, path)))
        File.binwrite(File.join(dir, path), text)
      end
      Dir.chdir(dir, &)
    end
  end

  def invoke(*argv)
    out = StringIO.new
    err = StringIO.new
    Rigor::CLI.new(argv, out: out, err: err).run
    [out.string, err.string]
  end

  def run(source, *argv, files: {})
    in_project(source, files: files) { invoke(*argv, "a.rb", *files.keys.grep(/\.rb\z/)) }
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

    it "writes the message in the text format" do
      out, = run("# coding: iso-8859-1\nx = 1\nx.caf\xE9\n".b, "check", "--no-cache")

      expect(out).to include("undefined method `café' for 1")
    end

    %w[sarif gitlab checkstyle junit github teamcity].each do |format|
      it "writes the message in the #{format} format" do
        out, = run(duplicate_key, "check", "--no-cache", "--format=#{format}")

        expect(out).to be_valid_encoding
        expect(out).to include("a#{'\\' if %w[sarif gitlab].include?(format)}\\xB1")
      end
    end
  end

  it "types an escaped-byte Symbol as a Symbol, and an escaped one by its value" do
    out, = run(us_ascii("a = :\"y\\xB1\"\nb = :\"y\\n\".to_s.bytesize\n"), "annotate", "--no-color", "--no-bat")

    expect(out).to match(/xB1"\s+#=> Symbol$/)
    expect(out).to match(/bytesize\s+#=> 2$/)
  end

  it "finds an escaped Symbol key by the same Symbol" do
    source = <<~'RUBY'
      LABELS = { "tab\tsep": "b" }
      LABELS[:"tab\tsep"].upcase
      def kw(**o) = o
      kw("a\nb": 1)[:"a\nb"] + 1
      { "caf\u00e9": 1 }[:café] + 1
    RUBY
    out, = run(source, "check", "--no-cache")

    expect(out).to eq("No diagnostics\n")
  end

  it "prints the method and its class in the triage report" do
    out, = run("# coding: iso-8859-1\nx = 1\nx.caf\xE9\n".b, "triage")

    expect(out).to include("Integer#café")
  end

  it "writes an effects snapshot that the next run finds unchanged" do
    config = "paths: [\".\"]\neffects:\n  snapshot:\n    path: effects.yml\n"
    source = "# coding: binary\nclass Q\n  def caf\xE9 = puts(1)\nend\n".b
    in_project(source) do
      File.write(".rigor.yml", config)
      invoke("effects", "update")

      expect(File.read("effects.yml", encoding: "UTF-8")).to include('"Q#caf\\\\xE9":')
      expect(invoke("effects", "check").join).not_to match(/added|removed/)
    end
  end

  # Every renderer of project names goes through JsonText, whichever command it serves. The files named here print
  # Rigor's own catalogue, or frame a protocol message that has its own fallback.
  it "renders no project text with a bare JSON call" do
    root = File.expand_path("../../../lib/rigor", __dir__)
    files = Dir[File.join(root, "{cli,sig_gen,lens}", "**", "*.rb")].select do |path|
      File.binread(path).match?(/JSON\.(?:pretty_)?generate|\.to_json/n)
    end

    expect(files.map { |path| File.basename(path) })
      .to contain_exactly("explain_command.rb", "show_bleedingedge_command.rb", "lsp_command.rb")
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

    it "writes neither the class nor its shell, and the written file is read back" do
      source = "# coding: iso-8859-1\nclass Caf\xE9 < Hash\n  class In\n    def i = 1\n  end\nend\n" \
               "Th\xE9 = Struct.new(:a)\nclass Sub < Caf\xE9\n  def s = 1\nend\nclass Q\n  def ok = 1\nend\n".b
      in_project(source) do
        invoke("sig-gen", "--write", "a.rb")
        written = File.read(File.join("sig", "a.rbs"), encoding: "UTF-8")

        expect(written).to eq("class Q\n  def ok: () -> 1\nend\n")
        expect(invoke("sig-gen", "--check", "a.rb").join).not_to include("REFUSED")
      end
    end

    # Issue #4232 — the literal was written with bytes that name another value in the UTF-8 file.
    it "writes a signature that `check` accepts for a method returning such text" do
      source = "# coding: iso-8859-1\nclass Q\n  def lit = \"caf\xE9\"\n  def sym = :caf\xE9\n  " \
               "def pair = [1, \"\xE9\"]\n  def rec = { caf\xE9: 1 }\n  def ok = \"ok\"\nend\n".b
      in_project(source) do
        invoke("sig-gen", "--write", "a.rb")

        expect(File.read(File.join("sig", "a.rbs"), encoding: "UTF-8")).to eq(<<~RBS)
          class Q
            def lit: () -> String
            def sym: () -> Symbol
            def pair: () -> [1, String]
            def rec: () -> Hash[Symbol, 1]
            def ok: () -> "ok"
          end
        RBS
        expect(invoke("check", "--no-cache", "a.rb").first).to eq("No diagnostics\n")
      end
    end

    it "keeps a wider return the author declared for such text" do
      source = "# coding: iso-8859-1\nclass Q\n  def obj = \"caf\xE9\"\n  def sym = :caf\xE9\nend\n".b
      sig = "class Q\n  def obj: () -> Object\n  def sym: () -> Object\nend\n"
      out, = run(source, "sig-gen", "--diff", files: { "sig/a.rbs" => sig })

      expect(out).to start_with("No candidates")
    end

    it "prints a class whose superclass has such a name as UTF-8" do
      source = "# coding: binary\nclass Caf\xE9 < Gem::Nope\n  def a = 1\nend\n" \
               "class Mid < Caf\xE9\n  def m = 1\nend\nclass Low < Mid\n  def l = 1\nend\n".b
      out, err = run(source, "sig-gen", "--print")

      expect(out).to be_valid_encoding
      expect(err).to include('Caf\xE9 < Gem::Nope')
      expect(out).not_to include("class")
    end

    it "keeps the call's other keywords beside an escaped-byte key" do
      spec = us_ascii("Q.new.opt(a: :x)\nQ.new.opt(:\"k\\xB1\" => 1, a: 2)\n")
      source = "class Q\n  def opt(a:, **rest) = 2\nend\n"
      out, = run(source, "sig-gen", "--print", "--params=observed", files: { "spec/q_spec.rb" => spec })

      expect(out).to include("def opt: (a: (Integer | Symbol), **untyped) -> 2")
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
