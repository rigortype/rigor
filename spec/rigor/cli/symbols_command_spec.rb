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
      "lib/c.rb" => <<~RUBY,
        class Post
          def save_with_log; end
          def save; end
          alias save_without_log save
          alias save save_with_log

          def q1; end
          def p2; end
          alias_method :q1, :p2

          def p1; end
          alias p1 p2
        end
      RUBY
      "lib/d.rb" => <<~RUBY,
        class Omit < Post
          def outer
            def nested_omit; end
          end

          delegate :delegated_omit, to: :outer
          attr :attr_omit
          autoload :AutoOmit, "auto"

          class << self
            OMIT_META = 1
          end
        end

        module OmitSelf
          extend self

          def mixed_omit; end
        end

        OmitStruct = Struct.new(:member_omit)
        def String.shout_omit; end
        String.class_eval { def evaled_omit; end }
        a, Omit::MULTI_OMIT = 1, 2
        begin; rescue => Omit::CAUGHT_OMIT; end

        module Refining
          refine String do
            def refined_omit; end
          end
        end
      RUBY
      "lib/e.rb" => <<~RUBY,
        ORD_KIND = 1
        ORD_DUP = 1; ORD_DUP = 2

        module A
        end

        module OrdWrap
          module A::Ordered
          end
        end
        module A::Ordered
        end
        module OrdWrap
          module A::Ordered
          end
        end
      RUBY
      "lib/f.rb" => "class ORD_KIND\nend\n",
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

    it "keeps the line of a def whose name an alias or alias_method later takes" do
      expect(rows("Post#")).to eq(
        [["method", "Post#p1", "lib/c.rb", 11], ["method", "Post#p2", "lib/c.rb", 8],
         ["method", "Post#q1", "lib/c.rb", 7], ["method", "Post#save", "lib/c.rb", 3],
         ["method", "Post#save_with_log", "lib/c.rb", 2], ["method", "Post#save_without_log", "lib/c.rb", nil]]
      )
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
      expect(run("compact_one")[1]).to include("method Compact::Header#compact_one  #{unread}")
    end
  end

  # Each kind of declaration the `not listed:` line names.
  describe "what is not listed" do
    it "lists none of the kinds the statement names" do
      names = all_names.map(&:name)
      expect(names).to include("Omit#outer", "OmitSelf#mixed_omit", "OmitStruct#member_omit")
      expect(names.grep(/nested_omit|delegated_omit|attr_omit|AutoOmit|OMIT_META|shout_omit|evaled_omit/)).to eq([])
      expect(names.grep(/MULTI_OMIT|CAUGHT_OMIT|refined_omit|OmitStruct#member_omit=|OmitSelf\.|Omit#save/)).to eq([])
    end

    it "states them in both formats" do
      statement = [
        "names only RBS or a gem declares",
        "names built at run time (define_method or attr_* with a computed name, const_set)",
        "names some other calls make (delegate, attr, autoload, Struct member writers)",
        "files outside paths:, files exclude: drops and files that cannot be read",
        "top-level methods, defs in a def or a refine block, and methods of an object or of a class no project " \
        "file declares",
        "inherited, included or extended methods under the receiving name (a subclass's, or M.x after extend self)",
        "classes and constants written in class << self",
        "constants written by path in a multiple assignment or rescue =>, or through a computed base (klass::X = 1)",
        "names the symbol grammar cannot spell or that are not UTF-8"
      ]
      expect(run("nothing_here")[1].lines.last).to eq("not listed: #{statement.join('; ')}\n")
      expect(document("nothing_here").last.fetch("not_seen")).to eq(statement)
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

    # `references` answers a method name, or refuses it with one of the reasons a call on the class would give: a name
    # no `def` defines, an operator, or a class whose ancestry the tables cannot read to the end.
    it "takes every printed method name back to references" do
      names = all_names.select { |row| row.kind == :method }.map(&:name).uniq
      project = Rigor::Navigation::Project.new(configuration: Rigor::Configuration.load(nil))
      refusals = %i[definer.unowned no_target surface.incomplete-hierarchy]
      broken = names.filter_map do |name|
        answer = project.references(Rigor::Navigation::Target.parse(name))
        next if answer.status == :ok || (answer.status == :refused && refusals.include?(answer.reason))

        [name, answer.status, answer.reason]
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

    it "prints a row once, and orders one name by kind, then path, then line" do
      expect(rows("ORD_DUP")).to eq([["constant", "ORD_DUP", "lib/e.rb", 2]])
      expect(rows("ORD_KIND")).to eq(
        [["class", "ORD_KIND", "lib/f.rb", 1], ["constant", "ORD_KIND", "lib/e.rb", 1]]
      )
      expect(rows("A::Ordered").map(&:last)).to eq([8, 11, 14])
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
         "method Issue#close!  lib/a.rb (no line: made by a call or an alias (attr_*, define_method and the like), " \
         "not by a def it can place)",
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
      expect(document("Issue#shut").last.fetch("symbols").first.fetch("note")).to start_with("no line: made by")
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
