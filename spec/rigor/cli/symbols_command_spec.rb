# frozen_string_literal: true

require "fileutils"
require "json"
require "stringio"
require "tmpdir"

require "rigor/cli"
require "rigor/language_server"
require "rigor/cli/symbols_command"
require "rigor/navigation"

# ADR-142 S3 (issue #4180) — `rigor symbols`; contract `docs/internal-spec/navigation.md`.
RSpec.describe Rigor::CLI::SymbolsCommand do
  around do |example|
    Dir.mktmpdir("rigor-symbols") do |dir|
      Dir.chdir(dir) { example.run }
    end
  end

  before do
    files.merge(".rigor.yml" => "paths:\n  - lib\nexclude:\n  - lib/skip/**\n")
         .each { |path, source| write(path, source) }
  end

  let(:files) do
    {
      "lib/a.rb" => <<~RUBY,
        class Issue
          attr_reader :closer
          attr_accessor :closed_on
          CLOSED = "closed".freeze

          def closed? = true
          def closed_on = @closed_on
          def self.close_all; end

          class << self
            def closest; end
          end

          def ==(other) = true
          def [](key) = nil
          def []=(key, value); end
          def title=(value); end
          def save! = nil
          alias shut closed?
          define_method(:close!) { }
          define_method("un spellable") { }
        end

        module Closing
          module_function

          def close(x) = x
        end

        module A
        end

        module One
          class A::Nest
            CC = 1
          end
        end

        class Compact::Header
          def compact_one; end
        end

        Clos = Struct.new(:clos_member)
        Built = Class.new do
          def closes_built; end
        end
        Mixed = Module.new do
          def closes_mixed; end
        end
        CLOSE_A, CLOSE_B = 1, 2
        CLOSE_MEMO ||= 3

        def clos_top_level; end

        class Ext
          def self.clos_ext; end
        end

        def Unknown.clos_unknown; end

        klass = Ext
        klass::CLOS_DYNAMIC = 1

        Class.new do
          def clos_anonymous; end
        end
      RUBY
      "lib/b.rb" => <<~RUBY,
        class Issue
          attr_reader :closed?

          def closer; end
          def closed_on; end
        end

        module Closing
          def self.reopened; end
        end

        module Hooked
          extend ActiveSupport::Concern

          included do
            def from_block; end
          end

          def helper_copy; end
          module_function :helper_copy

          def twice; end
          def twice; end
        end

        module Two
          class A::Reopened
            def renamed_method; end
          end

          module A::Widened; end
        end

        Unknown.class_eval do
          def clos_evaluated; end
        end
      RUBY
      "lib/latin.rb" => "# encoding: iso-8859-1\nclass Latin\n  def clos_plain; end\n  def caf\xe9; end\nend\n".b,
      "lib/skip/s.rb" => "class ClosSkipped; end\n",
      "spec/out.rb" => "class ClosOutside; end\n"
    }
  end

  def write(path, source)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, source)
  end

  def run(*argv)
    out = StringIO.new
    err = StringIO.new
    status = Rigor::CLI.new(["symbols", *argv], out: out, err: err).run
    [status, out.string, err.string]
  end

  def document(*argv)
    status, out, = run("--format=json", *argv)
    [status, JSON.parse(out)]
  end

  def rows(*argv)
    document(*argv).last.fetch("symbols").map { |row| row.values_at("kind", "name", "path", "line") }
  end

  def all_names
    project = Rigor::Navigation::Project.new(configuration: Rigor::Configuration.load(nil))
    project.symbols("", page: { limit: 1000 }).listing.rows
  end

  describe "what is listed" do
    it "lists each definition site of a matching method, reopenings and both sides included" do
      expect(rows("closed_on")).to eq(
        [["method", "Issue#closed_on", "lib/a.rb", 7], ["method", "Issue#closed_on", "lib/b.rb", 5],
         ["method", "Issue#closed_on=", "lib/a.rb", nil]]
      )
    end

    it "prints a def's line beside an attr_* of the name, and a row without a line for the attr_*'s own file" do
      expect(rows("Issue#closer")).to eq(
        [["method", "Issue#closer", "lib/a.rb", nil], ["method", "Issue#closer", "lib/b.rb", 4]]
      )
      expect(rows("Issue#closed?")).to eq(
        [["method", "Issue#closed?", "lib/a.rb", 6], ["method", "Issue#closed?", "lib/b.rb", nil]]
      )
    end

    it "lists a name alias, define_method or a Struct member makes without a line" do
      expect(rows("Issue#shut")).to eq([["method", "Issue#shut", "lib/a.rb", nil]])
      expect(rows("Issue#close!")).to eq([["method", "Issue#close!", "lib/a.rb", nil]])
      expect(rows("Clos#")).to eq([["method", "Clos#clos_member", "lib/a.rb", nil]])
    end

    it "lists self., class << self and module_function methods under their sides" do
      expect(rows("close_all")).to eq([["method", "Issue.close_all", "lib/a.rb", 8]])
      expect(rows("closest")).to eq([["method", "Issue.closest", "lib/a.rb", 11]])
      expect(rows("closing#close")).to eq([["method", "Closing#close", "lib/a.rb", 27]])
      expect(rows("closing.")).to eq(
        [["method", "Closing.close", "lib/a.rb", 27], ["method", "Closing.reopened", "lib/b.rb", 9]]
      )
    end

    it "says which side a method is on in the document" do
      sides = document("closing").last.fetch("symbols").map { |row| row.values_at("name", "side") }
      expect(sides).to eq(
        [["Closing", nil], ["Closing", nil], ["Closing#close", "instance"], ["Closing.close", "singleton"],
         ["Closing.reopened", "singleton"]]
      )
    end

    it "lists every def of one name in one file, a def in a concern block and a module_function copy" do
      expect(rows("twice")).to eq(
        [["method", "Hooked#twice", "lib/b.rb", 22], ["method", "Hooked#twice", "lib/b.rb", 23]]
      )
      expect(rows("from_block")).to eq([["method", "Hooked#from_block", "lib/b.rb", 16]])
      expect(rows("helper_copy")).to eq(
        [["method", "Hooked#helper_copy", "lib/b.rb", 19], ["method", "Hooked.helper_copy", "lib/b.rb", 19]]
      )
    end

    it "names a method under a re-anchored compact header as Ruby does" do
      expect(rows("renamed_method")).to eq([["method", "A::Reopened#renamed_method", "lib/b.rb", 28]])
      expect(rows("Widened")).to eq([["module", "A::Widened", "lib/b.rb", 31]])
    end

    it "lists classes and modules with their kind, a class created by a constant write under its header" do
      expect(rows("Closing")).to start_with(["module", "Closing", "lib/a.rb", 24], ["module", "Closing", "lib/b.rb", 8])
      expect(rows("Built").first).to eq(["class", "Built", "lib/a.rb", 44])
      expect(rows("Mixed").first).to eq(["module", "Mixed", "lib/a.rb", 47])
      expect(rows("Clos").first).to eq(["class", "Clos", "lib/a.rb", 43])
      expect(rows("Compact::Header").first).to eq(["class", "Compact::Header", "lib/a.rb", 39])
    end

    it "lists value constants, multiple assignment and ||= writes with their lines" do
      expect(rows("CLOSE")).to include(
        ["constant", "CLOSE_A", "lib/a.rb", 50], ["constant", "CLOSE_B", "lib/a.rb", 50],
        ["constant", "CLOSE_MEMO", "lib/a.rb", 51], ["constant", "Issue::CLOSED", "lib/a.rb", 4]
      )
    end

    it "names a constant under a re-anchored compact header as Ruby does" do
      expect(rows("::Nest")).to eq(
        [["class", "A::Nest", "lib/a.rb", 34], ["constant", "A::Nest::CC", "lib/a.rb", 35]]
      )
    end

    it "lists no name the grammar or the resolver would not take back" do
      names = all_names.map(&:name)
      expect(names).to include("Latin#clos_plain", "Ext.clos_ext")
      expect(names.grep(/spellable|clos_top_level|anonymous|clos_unknown|clos_evaluated|DYNAMIC/)).to eq([])
      expect(names.reject(&:ascii_only?)).to eq([])
      expect(names.map(&:valid_encoding?)).to all(be(true))
    end

    it "reads only the configured files" do
      expect(rows("ClosSkipped")).to eq([])
      expect(rows("ClosOutside")).to eq([])
    end

    it "lists a declaration it cannot read without a line, and says so" do
      allow(Rigor::Reflection::DefinitionSites).to receive(:for_fold).and_wrap_original do |original, fold, **|
        original.call(fold, source: ->(_) {})
      end
      unread = "lib/a.rb (no line: the declaration could not be read)"
      expect(run("Compact::Header")[1]).to include("constant Compact::Header  #{unread}")
      expect(run("CLOSE_A")[1]).to include("constant CLOSE_A  #{unread}")
      expect(run("compact_one")[1]).to include("method Compact::Header#compact_one  lib/a.rb (no line: not a def")
    end
  end

  describe "round trip" do
    # Each printed name is asked back of the resolver and of `rigor definition`, which answers or refuses it, never
    # as unknown or ambiguous.
    it "takes every printed name back exactly" do
      names = all_names.map(&:name).uniq
      expect(names.size).to be > 25
      project = Rigor::Navigation::Project.new(configuration: Rigor::Configuration.load(nil))
      broken = names.reject do |name|
        answer = project.definition(Rigor::Navigation::Target.parse(name))
        answer.status == :ok || (answer.status == :refused && answer.reason != :unknown_symbol)
      end
      expect(broken).to eq([])
    end
  end

  describe "matching and order" do
    it "matches the qualified name as printed, case-insensitively, # and . literally" do
      expect(rows("iSSuE#CLOS").map { |row| row[1] }.uniq).to eq(
        ["Issue#close!", "Issue#closed?", "Issue#closed_on", "Issue#closed_on=", "Issue#closer"]
      )
      expect(rows("Issue.clos").map { |row| row[1] }.uniq).to eq(["Issue.close_all", "Issue.closest"])
    end

    it "puts a name equal to the query first, then orders by name, kind, path and line" do
      names = rows("clos").map { |row| row[1] }
      expect(names.first).to eq("Clos")
      expect(names.drop(1)).to eq(names.drop(1).sort)
      expect(rows("Closing").map { |row| row.values_at(1, 2) }.first(2))
        .to eq([["Closing", "lib/a.rb"], ["Closing", "lib/b.rb"]])
    end
  end

  describe "output" do
    it "prints one line per row, the line-less row saying why, and what is not listed" do
      status, out, err = run("Issue#close")
      expect([status, err]).to eq([0, ""])
      expect(out.lines(chomp: true).first(3)).to eq(
        ["8 declarations matching \"Issue#close\"",
         "method Issue#close!  lib/a.rb (no line: not a def (attr_*, define_method, alias, a Struct or Data member))",
         "method Issue#closed?  lib/a.rb:6"]
      )
      expect(out.lines.last).to start_with("not listed: names only RBS or a gem declares")
    end

    it "says a single declaration in the singular" do
      expect(run("close_all")[1]).to start_with("1 declaration matching \"close_all\"\n")
    end

    it "answers no match with exit 0 and says it is not proof, with what is not listed" do
      status, out, = run("nothing_here")
      expect(status).to eq(0)
      expect(out.lines.first).to eq("no declaration matches \"nothing_here\": not proof that no such name exists\n")
      expect(out).to include("names built at run time", "files outside paths:")
    end

    it "writes the navigation/v0 document" do
      status, doc = document("close_all")
      expect(status).to eq(0)
      expect(doc).to include("schema" => "navigation/v0", "revision" => 1, "command" => "symbols",
                             "status" => "ok", "reason" => nil, "candidates" => [])
      expect(doc.fetch("target")).to eq(
        "argument" => "close_all", "kind" => "query", "path" => nil, "line" => nil, "column" => nil,
        "class" => nil, "method" => nil, "scope" => nil
      )
      expect(doc.fetch("symbols")).to eq(
        [{ "kind" => "method", "name" => "Issue.close_all", "side" => "singleton", "path" => "lib/a.rb",
           "line" => 8, "note" => nil }]
      )
      expect(doc.fetch("page")).to eq("limit" => 200, "offset" => 0, "listed" => 1, "printed" => 1)
      expect(doc.fetch("not_seen")).to include(a_string_including("run time"))
    end

    it "notes a line-less row in the document, and states what is not seen on an empty one" do
      expect(document("Issue#shut").last.fetch("symbols").first.fetch("note")).to start_with("no line: not a def")
      expect(document("nothing_here").last.fetch("not_seen")).not_to be_empty
    end

    it "prints paths relative to the working directory" do
      Dir.chdir("lib") do
        expect(rows("--config=../.rigor.yml", "close_all")).to eq([["method", "Issue.close_all", "a.rb", 8]])
      end
    end
  end

  describe "paging" do
    it "pages the rows and says which of how many it printed" do
      _, out, = run("--limit=2", "--offset=1", "Issue#close")
      expect(out).to include("8 declarations matching", "rows printed: 2-3 of 8 (--limit, --offset)")
      expect(out.lines.grep(/\Amethod/).size).to eq(2)
      expect(document("--limit=2", "Issue#close").last.fetch("page"))
        .to eq("limit" => 2, "offset" => 0, "listed" => 8, "printed" => 2)
    end

    it "says none were printed past the end, and nothing where the page holds all" do
      expect(run("--offset=9", "Issue#close")[1]).to include("rows printed: none of 8")
      expect(run("Issue#close")[1]).not_to include("rows printed")
    end

    it "cuts at 200 rows by default" do
      write("lib/many.rb", "class Many\n#{(1..201).map { |i| "  def row#{i}; end\n" }.join}end\n")
      expect(run("Many#row")[1]).to include("201 declarations", "rows printed: 1-200 of 201")
    end
  end

  describe "usage" do
    it "exits 64 for a bad page flag, naming it" do
      { "--limit=0" => "--limit must be at least 1", "--limit=-1" => "--limit must be at least 1",
        "--limit=x" => "invalid argument", "--offset=-1" => "--offset must not be negative",
        "--offset=x" => "invalid argument", "--limit=#{2**70}" => "--limit is too large",
        "--offset=#{2**70}" => "--offset is too large" }.each do |flag, message|
        status, out, err = run(flag, "clos")
        expect([status, out]).to eq([64, ""]), flag
        expect(err).to include(message, "Usage: rigor symbols")
      end
    end

    it "exits 64 for no query, two, an empty one, one that is not UTF-8 and an unknown flag" do
      { [] => "expected one QUERY, got 0", %w[a b] => "expected one QUERY, got 2", [""] => "QUERY must not be empty",
        ["\xff".b] => "not valid UTF-8", ["--overrides", "a"] => "invalid option" }.each do |argv, message|
        status, out, err = run(*argv)
        expect([status, out]).to eq([64, ""])
        expect(err).to include(message)
      end
    end

    it "takes a query written in a binary string as UTF-8" do
      write("lib/n.rb", "class Café\nend\n")
      expect(rows("caf\u00e9".b)).to eq([["class", "Café", "lib/n.rb", 1]])
    end

    it "asks the configuration --config names" do
      write("other.yml", "paths:\n  - spec\n")
      expect(rows("--config=other.yml", "Clos")).to eq([["class", "ClosOutside", "spec/out.rb", 1]])
    end
  end

  # ADR-142 WD1: the command reads the discovery fold only. It builds no environment or project scan, without which
  # there is no scope to type in, and evaluates nothing.
  describe "typing" do
    it "types nothing" do
      contexts = []
      allow(Rigor::LanguageServer::ProjectContext).to receive(:new).and_wrap_original do |original, **kwargs|
        original.call(**kwargs).tap do |context|
          allow(context).to receive(:environment).and_call_original
          allow(context).to receive(:project_scan).and_call_original
          contexts << context
        end
      end
      evaluators = [Rigor::Inference::StatementEvaluator, Rigor::Inference::ExpressionTyper]
      evaluators.each { |evaluator| allow(evaluator).to receive(:new).and_call_original }

      expect(run("clos").first).to eq(0)

      expect(contexts.size).to eq(1)
      expect(contexts.first).not_to have_received(:environment)
      expect(contexts.first).not_to have_received(:project_scan)
      evaluators.each { |evaluator| expect(evaluator).not_to have_received(:new) }
    end
  end
end
