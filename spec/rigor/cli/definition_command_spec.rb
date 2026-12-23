# frozen_string_literal: true

require "fileutils"
require "json"
require "stringio"
require "tmpdir"

require "rigor/cli"
require "rigor/language_server"
require "rigor/cli/definition_command"

# ADR-142 S1 (issue #4178) — `rigor definition`; contract `docs/internal-spec/navigation.md`.
RSpec.describe Rigor::CLI::DefinitionCommand do
  around do |example|
    Dir.mktmpdir("rigor-definition") do |dir|
      Dir.chdir(dir) { example.run }
    end
  end

  before do
    files.each { |path, source| write(path, source) }
  end

  # The project's directory as the command reads it, symlinks resolved.
  let(:root) { File.realpath(Dir.pwd) }

  let(:files) do
    {
      "lib/a.rb" => <<~RUBY,
        class Base
          def inherited = 1
          def over = 2
        end

        module Mix
          def mixed_in = 3
        end

        class Sub < Base
          include Mix
          attr_reader :own

          def self.singleton = 4
          def over = 5
          def reopened = 6
        end
      RUBY
      "lib/b.rb" => <<~RUBY,
        class Sub
          def reopened = 7
        end

        module Util
          module_function

          def helper = 8
        end

        module One
          class Widget
          end
        end

        module Two
          class Gadget
            def spin = 9
          end
        end

        module Three
          class Gadget
          end
        end
      RUBY
      "lib/plain.rb" => <<~RUBY,
        class Plain
          def near = 1
        end

        class Kid < Plain
        end

        class Owner
          attr_reader :own
        end

        class Caller
          def call(base)
            base.over
          end

          def names
            x = "日本語"; Kid.new.near; x.to_s
          end

          def reader
            Owner.new.own
          end

          def opaque(thing)
            thing.near
          end
        end
      RUBY
      "sig/caller.rbs" => <<~RBS
        class Caller
          def call: (Base base) -> void
        end
      RBS
    }
  end

  def write(path, source)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, source)
  end

  def run(*argv)
    out = StringIO.new
    err = StringIO.new
    status = described_class.new(argv: argv, out: out, err: err).run
    [status, out.string, err.string]
  end

  def document(*argv)
    status, out, = run("--format=json", *argv)
    [status, JSON.parse(out)]
  end

  # `[path, line, column]` of every site of a JSON answer.
  def sites(*argv)
    status, doc = document(*argv)
    expect(status).to eq(0), "#{argv.join(' ')}: #{doc['status']} #{doc['reason']}"
    doc.fetch("sites").map { |site| site.values_at("path", "line", "column") }
  end

  # The place `skip` bytes into the first `needle` of `path`, as the command reads it (1-based line, 1-based byte
  # column).
  def position(path, needle, skip = 0)
    File.readlines(path).each_with_index do |line, index|
      at = line.b.index(needle.b)
      return "#{path}:#{index + 1}:#{at + skip + 1}" if at
    end
    raise "no #{needle.inspect} in #{path}"
  end

  describe "a symbol" do
    it "answers an inherited method with the ancestor's definition" do
      expect(sites("Sub#inherited")).to eq([["lib/a.rb", 2, 7]])
    end

    it "answers a mixed-in method with the module's definition" do
      expect(sites("Sub#mixed_in")).to eq([["lib/a.rb", 7, 7]])
    end

    it "answers every file that reopens the method" do
      expect(sites("Sub#reopened")).to eq([["lib/a.rb", 16, 7], ["lib/b.rb", 2, 7]])
    end

    it "answers a singleton method, and a module_function's" do
      expect(sites("Sub.singleton")).to eq([["lib/a.rb", 14, 12]])
      expect(sites("Util.helper")).to eq([["lib/b.rb", 8, 7]])
    end

    it "answers every header of a class, a superclass clause first" do
      expect(sites("Sub")).to eq([["lib/a.rb", 10, 7], ["lib/b.rb", 1, 7]])
      expect(sites("::Sub")).to eq(sites("Sub"))
    end

    it "refuses a name no def defines, with no partial site" do
      status, doc = document("Sub#own")

      expect(status).to eq(1)
      expect(doc.values_at("status", "reason", "sites")).to eq(["refused", "site_unrecoverable", []])
    end

    it "writes the refusal's reason on stderr, and nothing on stdout as text" do
      status, out, err = run("Sub#own")

      expect([status, out]).to eq([1, ""])
      expect(err).to include("rigor definition: site_unrecoverable")
    end

    it "refuses a name no class of the project answers as unknown_symbol" do
      status, doc = document("Nope#x")

      expect([status, doc["reason"]]).to eq([1, "unknown_symbol"])
    end

    it "exits 2 with the one suffix match as a candidate, and does not take it" do
      status, doc = document("Widget")

      expect(status).to eq(2)
      expect(doc.values_at("status", "candidates", "sites")).to eq(["ambiguous", ["One::Widget"], []])
    end

    it "exits 2 with every suffix match, spelled with the method asked for" do
      status, out, err = run("Gadget#spin")

      expect(status).to eq(2)
      expect(out).to eq("Three::Gadget#spin\nTwo::Gadget#spin\n")
      expect(err).to include("ambiguous")
    end

    it "refuses a constant that holds a value, and names a module as it names a class" do
      write("lib/v.rb", "module Three\n  LIMIT = 5\nend\n")

      expect(document("Three::LIMIT").last["reason"]).to eq("site_unrecoverable")
      expect(document("Three").last.values_at("status", "reason")).to eq(["ok", nil])
    end

    it "takes an exact name over its suffix matches" do
      write("lib/d.rb", "class Widget\nend\n")

      expect(sites("Widget")).to eq([["lib/d.rb", 1, 7]])
      expect(sites("One::Widget")).to eq([["lib/b.rb", 12, 9]])
    end
  end

  describe "usage" do
    it "exits 64 on Foo::bar, with the singleton spelling" do
      status, out, err = run("Foo::bar")

      expect([status, out]).to eq([64, ""])
      expect(err).to include("write Foo.bar")
    end

    it "exits 64 without one target, on an unreadable target and on a place the file does not have" do
      expect(run.first).to eq(64)
      expect(run("Sub", "Base").first).to eq(64)
      expect(run("sub#x").first).to eq(64)
      expect(run("lib/a.rb:2").first).to eq(64)
      expect(run("lib/none.rb:1:1")[2]).to include("no such file")
      expect(run("lib/a.rb:99:1")[2]).to include("line 99")
      expect(run("lib/a.rb:1:40")[2]).to include("past the end of line 1")
    end

    it "takes --config" do
      write("other.yml", "paths:\n  - lib/b.rb\n")

      expect(run("--config=other.yml", "Sub#reopened")[1]).to include("lib/b.rb:2:7")
      expect(run("--config=other.yml", "Base")[2]).to include("unknown_symbol")
    end
  end

  describe "a position" do
    it "answers what the symbol form answers for a public method on an exact receiver" do
      at = position("lib/plain.rb", "Kid.new.near", 8)

      expect(sites(at)).to eq([["lib/plain.rb", 2, 7]])
      expect(sites(at)).to eq(sites("Kid#near"))
    end

    it "counts the column in bytes, as type-of does, past a multi-byte string" do
      at = position("lib/plain.rb", "Kid.new.near", 8)
      line, column = at.split(":").last(2).map(&:to_i)
      text = File.readlines("lib/plain.rb")[line - 1]

      # The byte column is 6 past the character column, so a command that passed it on as characters would look
      # elsewhere on the line.
      expect(column - (text.index("Kid.new.near") + 8 + 1)).to eq(6)
      expect(sites(at)).to eq([["lib/plain.rb", 2, 7]])
    end

    it "answers what textDocument/definition answers for the same bytes" do
      %w[over near].each do |name|
        at = name == "over" ? position("lib/plain.rb", "base.over", 5) : position("lib/plain.rb", "Kid.new.near", 8)
        line, column = at.split(":").last(2).map(&:to_i)
        expect(sites(at)).to eq(editor_sites("lib/plain.rb", line, column))
      end
    end

    def editor_sites(path, line, column)
      absolute = File.join(root, path)
      bytes = File.read(absolute)
      table = Rigor::LanguageServer::BufferTable.new
      uri = "file://#{absolute}"
      table.open(uri: uri, bytes: bytes, version: 1)
      context = Rigor::LanguageServer::ProjectContext.new(configuration: Rigor::Configuration.load(nil))
      provider = Rigor::LanguageServer::DefinitionProvider.new(buffer_table: table, project_context: context)
      index = Rigor::LanguageServer::LineIndex.new(bytes)
      character = index.character(line - 1, column - 1)
      found = Rigor::LanguageServer::RequestScope.run(context.configuration) do
        provider.provide(uri: uri, line: line - 1, character: character)
      end
      found.map { |location| site_of_location(location) }
    end

    def site_of_location(location)
      target = Rigor::LanguageServer::Uri.to_path(location[:uri])
      start = location[:range][:start]
      column = Rigor::LanguageServer::LineIndex.new(File.read(target)).byte_column(start[:line], start[:character])
      [target.delete_prefix("#{root}/"), start[:line] + 1, column + 1]
    end

    it "answers a local's declaration" do
      write("lib/local.rb", "value = 1\nputs value\n")

      expect(sites("lib/local.rb:2:6")).to eq([["lib/local.rb", 1, 1]])
    end

    it "reports the editor's refusal reason and exits 1" do
      status, doc = document(position("lib/plain.rb", "thing.near", 6))

      expect([status, doc["reason"]]).to eq([1, "opaque_receiver"])
    end

    it "refuses a call of an attr_reader as the symbol form does" do
      status, doc = document(position("lib/plain.rb", "Owner.new.own", 10))

      expect([status, doc["reason"]]).to eq([1, "site_unrecoverable"])
      expect(document("Owner#own").last["reason"]).to eq("site_unrecoverable")
    end

    it "reads the file afresh on each run" do
      write("lib/plain.rb", "class Plain\n\n  def near = 1\nend\n")

      expect(sites("Plain#near")).to eq([["lib/plain.rb", 3, 7]])
      write("lib/plain.rb", "class Plain\n  def near = 1\nend\n")
      expect(sites("Plain#near")).to eq([["lib/plain.rb", 2, 7]])
      expect(sites("lib/plain.rb:2:7")).to eq([["lib/plain.rb", 2, 7]])
    end
  end

  describe "--overrides" do
    it "adds the definitions in project descendants, as a call on a Base-typed parameter does" do
      at = position("lib/plain.rb", "base.over", 5)

      expect(sites("Base#over")).to eq([["lib/a.rb", 3, 7]])
      expect(sites("--overrides", "Base#over")).to eq([["lib/a.rb", 3, 7], ["lib/a.rb", 15, 7]])
      expect(sites(at)).to eq(sites("--overrides", "Base#over"))
      expect(sites("--overrides", at)).to eq(sites(at))
      expect(document("--overrides", "Base#over").last["includers_open"]).to be(false)
    end

    it "labels a module whose includer set is open, and answers its definitions" do
      write("lib/open.rb", "def widen(thing) = thing.extend(Mix)\n")

      status, out, = run("--overrides", "Mix#mixed_in")

      expect(status).to eq(0)
      expect(out).to include("lib/a.rb:7:7", "includer set open")
      expect(document("--overrides", "Mix#mixed_in").last["includers_open"]).to be(true)
    end

    it "leaves a module with no unplaceable mixin unlabelled" do
      expect(document("--overrides", "Mix#mixed_in").last["includers_open"]).to be(false)
      expect(run("--overrides", "Mix#mixed_in")[1]).not_to include("includer set open")
    end
  end

  describe "output" do
    it "prints each site, its source line and a caret under the name" do
      expect(run("Sub#inherited")[1]).to eq("lib/a.rb:2:7\n      def inherited = 1\n          ^\n")
    end

    it "cuts a long source line around the name" do
      write("lib/long.rb", "class Long\n  #{' ' * 300}def far = '#{'x' * 300}'\nend\n")

      _, doc = document("Long#far")
      source = doc.fetch("sites").first.fetch("source")

      expect(source.length).to eq(160)
      expect(source).to include("def far")
      expect(doc.fetch("sites").first["source_truncated"]).to be(true)
      text = run("Long#far")[1].lines
      expect(text[2].index("^")).to eq(text[1].index("far"))
    end

    it "writes one navigation/v0 document with every field present" do
      _, doc = document("Sub#inherited")

      expect(doc.keys).to eq(%w[schema revision command target overrides status reason includers_open candidates sites])
      expect(doc.values_at("schema", "revision", "command", "status")).to eq(["navigation/v0", 1, "definition", "ok"])
      expect(doc["target"]).to eq("argument" => "Sub#inherited", "kind" => "symbol", "path" => nil, "line" => nil,
                                  "column" => nil, "class" => "Sub", "method" => "inherited", "scope" => "instance")
      expect(doc["sites"]).to eq([{ "path" => "lib/a.rb", "line" => 2, "column" => 7, "mechanism" => "def",
                                    "source" => "  def inherited = 1", "source_truncated" => false }])
    end

    it "records a position target as parsed" do
      _, doc = document("lib/a.rb:2:7")

      expect(doc["target"].values_at("kind", "path", "line", "column", "class")).to eq(
        ["position", "lib/a.rb", 2, 7, nil]
      )
    end
  end
end
