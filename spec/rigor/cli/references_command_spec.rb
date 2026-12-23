# frozen_string_literal: true

require "fileutils"
require "json"
require "stringio"
require "tmpdir"

require "rigor/cli"
require "rigor/language_server"
require "rigor/cli/references_command"

# ADR-142 S2 (issue #4179) — `rigor references`; contract `docs/internal-spec/navigation.md`.
RSpec.describe Rigor::CLI::ReferencesCommand do
  around do |example|
    Dir.mktmpdir("rigor-references") do |dir|
      Dir.chdir(dir) { example.run }
    end
  end

  before do
    files.merge(".rigor.yml" => "paths:\n  - lib\n").each { |path, source| write(path, source) }
  end

  let(:files) do
    {
      "lib/a.rb" => <<~RUBY,
        class Base
          def inherited = 1
          def over = 2
          def both = 3
        end

        module Mix
          def mixed = 4
        end

        class Sub < Base
          include Mix
          attr_reader :own
          define_method(:dyn) { 1 }
          define_method(:both) { 2 }

          def over = super
        end

        class Owner
          attr_reader :attr
        end

        module Util
          module_function

          def helper = 5
        end
      RUBY
      "lib/use.rb" => <<~RUBY,
        class Use
          def run
            Sub.new.inherited
            Sub.new.mixed
            Owner.new.attr
            Sub.new.dyn
            Util.helper
          end
        end
      RUBY
      "lib/object.rb" => <<~RUBY
        class Object
          def on_object = 1
        end

        def top_level = 2
      RUBY
    }
  end

  def write(path, source)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, source)
  end

  def run(*argv)
    out = StringIO.new
    err = StringIO.new
    status = Rigor::CLI.new(["references", *argv], out: out, err: err).run
    [status, out.string, err.string]
  end

  def document(*argv)
    status, out, = run("--format=json", *argv)
    [status, JSON.parse(out)]
  end

  # `["lib/a.rb:2:7", ...]` of the rows of the groups the block accepts.
  def places(document, &)
    document.fetch("groups").select(&)
            .flat_map { |group| group.fetch("rows") }.map { |row| "#{row['path']}:#{row['line']}:#{row['column']}" }
  end

  def bound_places(document) = places(document) { |group| group["verdict"] == "bound" }

  def line_of(path, needle, nth = 0)
    File.readlines(path).each_with_index.filter_map { |text, index| [index + 1, text] if text.include?(needle) }
        .fetch(nth)
  end

  def position(path, needle, nth = 0)
    line, text = line_of(path, needle, nth)
    "#{path}:#{line}:#{text.index(needle) + 1}"
  end

  # What `textDocument/references` answers on the disk bytes at `target`, definitions included and no deadline, as
  # `path:line:column`.
  def editor_places(target)
    path, line, column = target.split(":")
    configuration = Rigor::Configuration.load(".rigor.yml")
    buffer_table = Rigor::LanguageServer::BufferTable.new
    uri = "file://#{File.realpath(path)}"
    buffer_table.open(uri: uri, bytes: File.read(path), version: 1)
    provider = Rigor::LanguageServer::ReferencesProvider.new(
      buffer_table: buffer_table,
      project_context: Rigor::LanguageServer::ProjectContext.new(configuration: configuration), log: ->(_) {}
    )
    stub_const("Rigor::LanguageServer::ReferencesProvider::TYPING_DEADLINE", nil)
    locations = Rigor::LanguageServer::RequestScope.run(configuration) do
      provider.provide(uri: uri, line: Integer(line) - 1, character: Integer(column) - 1, include_declaration: true)
    end
    locations.map do |location|
      start = location.fetch(:range).fetch(:start)
      "#{location.fetch(:uri).delete_prefix("file://#{File.realpath(Dir.pwd)}/")}:#{start[:line] + 1}:" \
        "#{start[:character] + 1}"
    end
  end

  describe "a method symbol" do
    it "seeds an inherited method from the definer the lookup reaches, as a cursor on the def does" do
      status, answer = document("Sub#inherited")
      _, at_def = document(position("lib/a.rb", "inherited"))

      expect([status, answer["family"]]).to eq([0, ["Base#inherited"]])
      expect(bound_places(answer)).to eq(["lib/a.rb:2:7", "lib/use.rb:3:13"])
      expect(answer["groups"]).to eq(at_def["groups"])
    end

    it "takes the first definer of the chain, an override ahead of the method it overrides" do
      _, answer = document("Sub#over")

      expect(answer["family"]).to eq(["Base#over", "Sub#over"])
      expect(bound_places(answer)).to include("lib/a.rb:17:7", "lib/a.rb:17:14")
    end

    it "answers a module function from its singleton side, both sides in the family" do
      _, answer = document("Util.helper")

      expect(answer["family"]).to eq(["Util#helper", "Util.helper"])
      expect(bound_places(answer)).to eq(["lib/a.rb:27:7", "lib/use.rb:7:10"])
    end

    it "answers an attr_reader name with the rows the editor binds for a call to it" do
      status, answer = document("Owner#attr")

      expect(status).to eq(0)
      expect(bound_places(answer)).to eq(editor_places(position("lib/use.rb", "attr")))
      expect(bound_places(answer)).to eq(["lib/use.rb:5:15"])
    end

    it "prints the unresolved count beside a bound count of zero" do
      _, text, = run("Owner#attr")

      expect(text).to match(/^bound definitions: 0 \(\d+ unresolved\)$/)
    end

    it "refuses a define_method name with definer.unowned" do
      status, out, err = run("Sub#dyn")

      expect([status, out, err]).to eq([1, "", "rigor references: definer.unowned\n"])
    end

    it "does not seed from the def a define_method overrides" do
      expect(run("Sub#both")).to eq([1, "", "rigor references: definer.unowned\n"])
    end

    it "answers a method of a `class Object` body through the implicit tail, and refuses a top-level def" do
      expect(document("Sub#on_object").last["family"]).to eq(["Object#on_object"])
      expect(run("Sub#top_level")).to eq([1, "", "rigor references: definer.unowned\n"])
      expect(run(position("lib/object.rb", "top_level")).values_at(0, 2))
        .to eq([1, "rigor references: definer.unowned\n"])
    end

    it "refuses a name no table holds, an operator, and a method of a constant no class declares" do
      write("lib/value.rb", "LIMIT = 5\n")

      expect(run("Sub#nope")).to eq([1, "", "rigor references: site.unresolved-class\n"])
      expect(run("Sub#==")).to eq([1, "", "rigor references: no_target\n"])
      expect(run("LIMIT#succ")).to eq([1, "", "rigor references: opaque_receiver\n"])
      expect(run("Nowhere#x")).to eq([1, "", "rigor references: unknown_symbol\n"])
    end

    it "answers a method of a module that extends itself, asked on the singleton side" do
      write("lib/extended.rb", "module Own\n  extend self\n  def itself_too = 1\nend\nOwn.itself_too\n")

      _, answer = document("Own.itself_too")

      expect(bound_places(answer)).to eq(["lib/extended.rb:3:7", "lib/extended.rb:5:5"])
    end

    it "seeds a name no def defines over the class's project descendants, as a call does" do
      write("lib/kids.rb", "class Kid < Owner\n  attr_reader :attr\nend\nKid.new.attr\n")

      _, answer = document("Owner#attr")

      expect(answer["family"]).to eq(["Kid#attr", "Owner#attr"])
      expect(bound_places(answer)).to include("lib/kids.rb:4:9")
    end

    it "refuses a module's name that its includers define apart" do
      write("lib/apart.rb", <<~RUBY)
        module Apart
          def other = 1
        end

        class Left
          include Apart
          attr_reader :side
        end

        class Right
          include Apart
          attr_reader :side
        end
      RUBY

      expect(run("Apart#side")).to eq([1, "", "rigor references: site.split-receiver\n"])
    end

    it "lists the candidates of an ambiguous class name and exits 2" do
      write("lib/nested.rb", "module One\n  class Widget\n    def spin = 1\n  end\nend\n")

      status, answer = document("Widget#spin")

      expect([status, answer["status"], answer["candidates"]]).to eq([2, "ambiguous", ["One::Widget#spin"]])
      expect(run("Widget#spin").values_at(1)).to eq(["One::Widget#spin\n"])
    end
  end

  describe "a position" do
    it "refuses a call on an untyped receiver with the editor's reason" do
      write("lib/opaque.rb", "def show(x) = x.inherited\n")

      expect(run(position("lib/opaque.rb", "inherited")))
        .to eq([1, "", "rigor references: site.untyped-receiver\n"])
    end

    it "refuses a place that names no method, and one in a file that does not parse" do
      write("lib/bad.rb", "def broken(\n")

      expect(run("lib/a.rb:1:1")).to eq([1, "", "rigor references: no_target\n"])
      expect(run("lib/bad.rb:1:5")).to eq([1, "", "rigor references: syntax_error\n"])
    end

    it "refuses a file outside the project root" do
      Dir.mktmpdir("rigor-outside") do |other|
        File.write(File.join(other, "o.rb"), "def x = 1\n")

        expect(run("#{other}/o.rb:1:5")).to eq([1, "", "rigor references: outside_project\n"])
      end
    end

    it "is a usage error outside its file" do
      expect(run("lib/a.rb:99:1").first).to eq(64)
    end
  end

  # ADR-142 rule 1: for the same bytes on disk, the `bound` rows are what the editor answers with no deadline.
  describe "the editor's answer" do
    it "is the bound rows, over the references witnesses" do
      %w[Base#inherited Sub#over Util.helper Mix#mixed].each do |symbol|
        _, answer = document(symbol)
        target = answer.fetch("groups").first.fetch("rows").first
        at = "#{target['path']}:#{target['line']}:#{target['column']}"

        expect([symbol, bound_places(answer)]).to eq([symbol, editor_places(at)])
      end
    end
  end

  describe "the groups" do
    let(:files) do
      {
        "lib/item.rb" => <<~RUBY,
          class Item
            def label = "label" # label:
          end

          class Other
            def label = 1
          end

          class Maker
            def build(name)
              public_send(:"label-\#{name}")
              send(:label)
              label = 1
              label + 1
            end

            def show(x) = x.label
          end

          Item.new.label
          Other.new.label
        RUBY
        "notes.txt" => "Call label here.\n",
        "lib/blob.dat" => "label\x00\x01",
        "lib/sealed.rb" => "label\n",
        "lib/more.rb" => "Item.new.label\n"
      }
    end

    before { File.chmod(0o000, "lib/sealed.rb") }

    after { File.chmod(0o644, "lib/sealed.rb") }

    def answer_at(*) = document(*, "Item#label")

    # Asked from the def, whose file is typed whatever the deadline, so one other file's call is left out.
    it "counts every row of the ledger under one verdict, and the scan's files beside them" do
      _, answer = document("--verdict=inert", "--deadline=0", position("lib/item.rb", "label"))
      counts = answer.fetch("counts")
      context = ledger_result

      expect(answer.fetch("groups").sum { |group| group["total"] }).to eq(context.rows.size)
      expect(counts.values_at("total")).to eq([context.rows.size])
      expect(counts.values_at("bound_definitions", "bound_calls", "unresolved", "foreign", "inert", "other_name")
                   .sum).to eq(context.rows.size)
      expect(counts.values_at("bound_definitions", "bound_calls", "foreign", "inert", "other_name"))
        .to all(be_positive)
      expect(answer.fetch("files")).to eq(
        "unclassified" => context.scan.files_of(:text).sort, "unreadable" => context.scan.unreadable,
        "binary" => context.scan.binary
      )
      expect(answer["files"].values).to all(have_attributes(size: 1))
      expect(answer["groups"].filter_map { |group| group["reason"] })
        .to include("pattern.constructs-name", "world.incomplete")
    end

    # The ledger the command builds, read from the provider it goes through.
    def ledger_result
      configuration = Rigor::Configuration.load(".rigor.yml")
      provider = Rigor::LanguageServer::ReferencesProvider.new(
        buffer_table: Rigor::LanguageServer::BufferTable.new,
        project_context: Rigor::LanguageServer::ProjectContext.new(configuration: configuration)
      )
      Rigor::LanguageServer::RequestScope.run(configuration) do
        provider.ledger_for_method(class_name: "Item", name: "label", side: :instance).ledger
      end
    end

    it "lists a decided verdict's rows only on request" do
      _, plain = answer_at
      _, listed = answer_at("--verdict=other_name")

      expect(places(plain) { |group| group["verdict"] == "other_name" }).to eq([])
      expect(places(listed) { |group| group["verdict"] == "other_name" }).not_to be_empty
      expect(places(listed) { |group| group["verdict"] == "inert" }).to eq([])
      _, text, = run("Item#label")
      expect(text).to include("(--verdict other_name lists them)")
    end

    it "reads rows a --deadline skipped as world.incomplete" do
      _, answer = answer_at("--deadline=0")
      _, unbounded = answer_at

      expect(answer["deadline"]).to eq(0.0)
      expect(answer["groups"].find { |group| group["reason"] == "world.incomplete" }["total"]).to be_positive
      expect(unbounded["groups"].map { |group| group["reason"] }).not_to include("world.incomplete")
    end

    it "prints a bound count beside the unresolved one, each header and the file lists" do
      status, out, err = run("Item#label")

      expect([status, err]).to eq([0, ""])
      expect(out.lines.first(3).join).to eq(<<~TEXT)
        references to `label` of Item#label
        3 bound (definitions: 1, calls: 2), 5 unresolved, 2 foreign, 1 inert, 2 other_name: 13 rows
        bound definitions: 1 (5 unresolved)
      TEXT
      expect(out).to include("bound calls: 2 (5 unresolved)\n", "unresolved site.untyped-receiver: 1\n",
                             "unclassified files: 1\n  notes.txt\n", "unreadable files: 1\n  lib/sealed.rb\n",
                             "binary files skipped: 1\n  lib/blob.dat\n", "not seen: names built at run time")
      expect(out).to include(%(lib/item.rb\n  2:7 def label = "label" # label:\n))
      expect(out.lines.grep(/\A *\^/)).to eq([])
    end
  end

  describe "an empty ledger" do
    let(:files) do
      { "lib/report.rb" => <<~RUBY }
        class Report
          def export_csv = 1

          def export(kind) = public_send("export_\#{kind}")
        end
      RUBY
    end

    it "holds no row but the def, and still says what it cannot see" do
      status, answer = document("Report#export_csv")
      _, text, = run("Report#export_csv")

      expect([status, answer["counts"]["total"], bound_places(answer)]).to eq([0, 1, ["lib/report.rb:2:7"]])
      expect(answer["not_seen"].join).to include("names built at run time", "callers outside the corpus",
                                                 "git-ignored files")
      expect(text).to include("not seen: names built at run time")
    end
  end

  describe "mentions" do
    let(:symbols) { (1..8).map { |n| "H#{n} = :helper\n" }.join }
    let(:files) do
      { "lib/h.rb" => "class H\n  def helper = 1\nend\n", "lib/mentions.rb" => symbols }
    end

    def mention_group(answer) = answer["groups"].find { |group| group["reason"] == "mention.symbol" }

    it "lists all of them where they are the only evidence, past the default limit too" do
      stub_const("Rigor::Navigation::Listing::DEFAULT_LIMIT", 2)

      _, answer = document("H#helper")

      expect(mention_group(answer).values_at("total", "rows").then { |total, rows| [total, rows.size] }).to eq([8, 8])
      expect(answer["page"]).to eq("limit" => nil, "offset" => 0, "listed" => 9, "printed" => 9)
    end

    it "lists the first five and the total where a call row is bound or unresolved" do
      write("lib/call.rb", "def show(x) = x.helper\n")

      _, answer = document("H#helper")
      _, all = document("H#helper", "--mentions")
      _, text, = run("H#helper")

      expect([mention_group(answer)["total"], mention_group(answer)["rows"].size]).to eq([8, 5])
      expect(mention_group(all)["rows"].size).to eq(8)
      expect(text).to include("unresolved mention.symbol: 8, capped at 5 (--mentions lifts the cap)\n")
    end

    it "words a capped group's header for a page that shows none of it" do
      write("lib/call.rb", "def show(x) = x.helper\n")
      write("lib/prose.rb", "# a helper\n")

      _, text, = run("H#helper", "--offset=100", "--verdict=inert")

      expect(text).to include("unresolved mention.symbol: 8, capped at 5 (--mentions lifts the cap)\n",
                              "inert: 1\n", "not seen: names built at run time")
    end

    it "counts a super as a call" do
      write("lib/sub.rb", "class Sub < H\n  def helper = super\nend\n")

      _, answer = document("H#helper")

      expect(mention_group(answer)["rows"].size).to eq(5)
    end

    it "does not count a foreign call as evidence" do
      write("lib/other.rb", "class Other\n  def helper = 2\nend\nOther.new.helper\n")

      _, answer = document("H#helper")

      expect([answer["counts"]["foreign"], mention_group(answer)["rows"].size]).to eq([2, 8])
    end

    it "pages the listed rows across groups and keeps each header's total" do
      write("lib/call.rb", "def show(x) = x.helper\n")

      _, page = document("H#helper", "--limit=3", "--offset=1")
      _, text, = run("H#helper", "--limit=3", "--offset=1")

      expect(page["groups"].map { |group| group["rows"].size }).to eq([0, 0, 1, 2, 0, 0, 0])
      expect(page["page"]).to eq("limit" => 3, "offset" => 1, "listed" => 7, "printed" => 3)
      expect(mention_group(page)["total"]).to eq(8)
      expect(text).to include("rows printed: 2-4 of 7 (--limit, --offset)\n")
      expect(run("H#helper", "--offset=50")[1]).to include("rows printed: none of 7")
    end

    it "cuts at the default limit where the answer has other evidence" do
      stub_const("Rigor::Navigation::Listing::DEFAULT_LIMIT", 2)
      write("lib/call.rb", "def show(x) = x.helper\n")

      _, answer = document("H#helper")

      expect(answer["page"].values_at("limit", "printed")).to eq([2, 2])
    end
  end

  describe "a source line" do
    let(:files) do
      { "lib/l.rb" => "class L\n  def wide = 1\n\tdef other = [#{'1, ' * 80}wide]\nend\n" }
    end

    it "is cut at the excerpt width and printed without its indentation, on one line" do
      _, answer = document("L#wide")
      row = answer["groups"].flat_map { |group| group["rows"] }.last
      _, text, = run("L#wide")

      expect([row["source"].length <= 160, row["source_truncated"]]).to eq([true, true])
      expect(row["source"]).to include("wide")
      expect(text).to include("  3:#{row['column']} #{row['source']} …\n")
    end

    it "prints the line's text straight after the column" do
      _, text, = run("L#wide")

      expect(text).to include("lib/l.rb\n  2:7 def wide = 1\n")
    end
  end

  describe "rows" do
    let(:files) do
      { "lib/s.rb" => "class A\n  def run = 1\nend\nclass B < A\n  def run = super\nend\nB.new.run\n" }
    end

    it "are sorted by place, a super ahead of a later call" do
      _, answer = document("B#run")

      expect(places(answer) { |group| group["kind"] == "calls" }).to eq(["lib/s.rb:5:13", "lib/s.rb:7:7"])
    end

    it "carry paths relative to the working directory" do
      Dir.chdir("lib") do
        _, answer = document("--config=../.rigor.yml", "B#run")

        expect(bound_places(answer)).to include("s.rb:7:7")
      end
    end
  end

  describe "what the ledger cannot see" do
    let(:files) do
      { "lib/o.rb" => "class Order\n  def initialize(total) = @total = total\nend\nOrder.new(1)\n" }
    end

    it "names calls that do not spell the name, where Foo.new leaves initialize no row" do
      _, answer = document("Order#initialize")
      _, text, = run("Order#initialize")

      expect(answer["counts"].values_at("bound_calls", "unresolved")).to eq([0, 0])
      expect(answer["not_seen"]).to include(a_string_starting_with("calls that do not spell the name (Foo.new"))
      expect(text).to include("calls that do not spell the name (Foo.new for initialize")
    end
  end

  describe "usage" do
    it "exits 64 for a class symbol and for a bad flag value, printing the usage" do
      [["Sub"], ["--limit=0", "Sub#over"], ["--offset=-1", "Sub#over"], ["--deadline=-1", "Sub#over"],
       ["--verdict=bound", "Sub#over"], [], ["a", "b"]].each do |argv|
        status, out, err = run(*argv)

        expect([argv, status, out]).to eq([argv, 64, ""])
        expect(err).to include("Usage: rigor references")
      end
    end

    it "writes the envelope on a refusal" do
      status, answer = document("Sub#dyn")

      expect(status).to eq(1)
      expect(answer.values_at("command", "status", "reason", "name", "counts", "groups", "page"))
        .to eq(["references", "refused", "definer.unowned", nil, nil, [], nil])
      expect(answer["not_seen"].size).to eq(4)
      expect(answer["files"]).to eq("unclassified" => [], "unreadable" => [], "binary" => [])
    end
  end

  describe "flag values past what a page or a document holds" do
    it "exits 64 with the usage line" do
      huge = "99999999999999999999"
      { "--limit=#{huge}" => "--limit is too large", "--offset=#{huge}" => "--offset is too large",
        "--deadline=1e999" => "--deadline must be a finite number of seconds" }.each do |flag, message|
        status, out, err = run(flag, "--format=json", "Sub#over")

        expect([flag, status, out]).to eq([flag, 64, ""])
        expect(err).to include("rigor references: #{message}\n", "Usage: rigor references")
      end
    end
  end

  it "asks a symbol of the configuration --config names" do
    write("other/w.rb", "class Elsewhere\n  def only = 1\nend\n")
    write("other.yml", "paths:\n  - other\n")

    expect(run("Elsewhere#only").first).to eq(1)
    expect(document("--config=other.yml", "Elsewhere#only").first).to eq(0)
  end
end
