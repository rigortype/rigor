# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"
require "rigor/language_server"
require "rigor/configuration"

# Issue #3567 (ADR-136 R3, WD10) — `textDocument/references`: the rows bound to the family of the definer under the
# cursor, partial and labelled.
RSpec.describe Rigor::LanguageServer::ReferencesProvider do
  let(:dir) { File.realpath(Dir.mktmpdir("rigor-references-provider-")) }
  let(:buffer_table) { Rigor::LanguageServer::BufferTable.new }
  let(:log) { [] }
  let(:notes) { [] }
  let(:context) do
    Rigor::LanguageServer::ProjectContext.new(configuration: Rigor::Configuration.load(File.join(dir, ".rigor.yml")))
  end
  let(:provider) do
    described_class.new(buffer_table: buffer_table, project_context: context, log: ->(line) { log << line })
  end
  let(:item) { "class Item\n  def label = \"item\"\nend\n" }

  after { FileUtils.rm_rf(dir) }

  def write(files)
    files.merge(".rigor.yml" => "paths:\n  - lib\n").each do |name, source|
      FileUtils.mkdir_p(File.dirname(File.join(dir, name)))
      File.write(File.join(dir, name), source)
    end
  end

  def uri(name) = "file://#{File.join(dir, name)}"

  def open_document(name, text = File.read(File.join(dir, name)))
    buffer_table.open(uri: uri(name), bytes: text, version: 1)
    text
  end

  # The answer with the cursor on the first occurrence of `needle` in `name`, as `["path:line:character", ...]`
  # (0-based, as the protocol counts), or nil.
  def references(name, needle, include_declaration: false)
    text = buffer_table[uri(name)]&.bytes || open_document(name)
    before = text.byteslice(0, text.index(needle))
    answer = Rigor::LanguageServer::RequestScope.run(context.configuration) do
      provider.provide(uri: uri(name), line: before.count("\n"), character: before[/[^\n]*\z/].size,
                       include_declaration: include_declaration, notify: ->(*note) { notes << note })
    end
    answer&.map do |location|
      start = location.fetch(:range).fetch(:start)
      "#{location.fetch(:uri).delete_prefix("file://#{dir}/")}:#{start.fetch(:line)}:#{start.fetch(:character)}"
    end
  end

  def shown = notes.filter_map { |method, params| params[:message] if method == "window/showMessage" }

  def logged = notes.filter_map { |method, params| params[:message] if method == "window/logMessage" }

  it "answers every call bound to the family, in every file of the corpus, from a def's name" do
    write("lib/item.rb" => item, "lib/use.rb" => "class Use\n  def run = Item.new.label\nend\n",
          "exe/tool" => "#!/usr/bin/env ruby\nputs Item.new.label\n")

    expect(references("lib/item.rb", "label")).to eq(["exe/tool:1:14", "lib/use.rb:1:21"])
    expect([log, notes]).to eq([[], []])
  end

  it "reads the request's own document as its buffer, unsaved edits included" do
    write("lib/item.rb" => item, "lib/use.rb" => "Item.new.label\n")
    open_document("lib/use.rb", "x = 1\nItem.new.label\n")

    expect(references("lib/use.rb", "label")).to eq(["lib/use.rb:1:9"])
  end

  it "adds the family's definers on includeDeclaration, and answers from a call's name" do
    write("lib/item.rb" => item, "lib/sub.rb" => "class Sub < Item\n  def label = super\nend\n",
          "lib/use.rb" => "Sub.new.label\n")

    expect(references("lib/use.rb", "label", include_declaration: true))
      .to eq(["lib/item.rb:1:6", "lib/sub.rb:1:6", "lib/sub.rb:1:14", "lib/use.rb:0:8"])
  end

  it "leaves an untyped receiver out, and says so once per symbol and world: counted shown, listed logged" do
    write("lib/item.rb" => item, "lib/use.rb" => "Item.new.label\ndef show(x) = x.label\n",
          "README.md" => "Call label to name it.\n")

    2.times { expect(references("lib/use.rb", "label")).to eq(["lib/use.rb:0:9"]) }
    expect(shown).to eq([
                          "Rigor: 1 reference to Item#label; 1 unresolved site is not shown (1 on an untyped " \
                          "receiver); 1 unclassified file mentions the name. The output log lists them."
                        ])
    expect(logged.size).to eq(2)
    expect(logged.first.lines.map(&:strip)).to eq(
      ["references to Item#label: 1 unresolved, 1 unclassified file(s)",
       "lib/use.rb:2:17 call site.untyped-receiver", "README.md (unclassified file)"]
    )
  end

  # ADR-136 M6, first half: a sibling's save moves the world token, so the next request reads the sibling as saved
  # and says what it leaves out again. Every position request revalidates the world (ADR-134 option A, #3661).
  it "reads a sibling's save on the next request, under a moved world token" do
    write("lib/item.rb" => item, "lib/use.rb" => "Item.new.label\ndef show(x) = x.label\n",
          "lib/other.rb" => "class Other; end\n")
    references("lib/use.rb", "label")
    token = Rigor::LanguageServer::RequestScope.run(context.configuration) { context.world_token }

    File.write(File.join(dir, "lib/other.rb"), "class Other\n  def run = Item.new.label\nend\n")

    expect(references("lib/use.rb", "label")).to eq(["lib/other.rb:1:21", "lib/use.rb:0:9"])
    expect(Rigor::LanguageServer::RequestScope.run(context.configuration) { context.world_token }).not_to eq(token)
    expect(shown.size).to eq(2)
  end

  it "reads an open document other than the request's that its file does not match as unsaved" do
    write("lib/item.rb" => item, "lib/use.rb" => "Item.new.label\n", "lib/other.rb" => "Item.new.label\n")
    open_document("lib/other.rb", "Item.new.label\n# edited\n")

    expect(references("lib/use.rb", "label")).to eq(["lib/use.rb:0:9"])
    expect(logged.first).to include("lib/other.rb:1:10 call world.unsaved")
  end

  it "answers null, logging the reason, for a call it cannot stand on" do
    write("lib/item.rb" => item, "lib/use.rb" => "def show(x) = x.label\n")

    expect(references("lib/use.rb", "label")).to be_nil
    expect(log).to eq(["references: null (site.untyped-receiver) for #{uri('lib/use.rb')}"])
  end

  it "answers null for a cursor on no method name, and for a buffer that does not parse" do
    write("lib/item.rb" => item, "lib/bad.rb" => "def broken(\n")

    expect([references("lib/item.rb", "Item"), references("lib/bad.rb", "broken")]).to eq([nil, nil])
    expect(log).to eq(["references: null (no_target) for #{uri('lib/item.rb')}",
                       "references: null (syntax_error) for #{uri('lib/bad.rb')}"])
  end
end
