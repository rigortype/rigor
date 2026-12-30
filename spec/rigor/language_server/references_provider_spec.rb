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

  # The answer with the cursor on the `nth` occurrence (0-based) of `needle` in the open document `name`.
  def references_at(name, needle, nth)
    text = buffer_table[uri(name)].bytes
    offset = (0..nth).inject(-1) { |from, _| text.index(needle, from + 1) }
    before = text.byteslice(0, offset)
    Rigor::LanguageServer::RequestScope.run(context.configuration) do
      provider.provide(uri: uri(name), line: before.count("\n"), character: before[/[^\n]*\z/].size,
                       notify: ->(*note) { notes << note })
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

  it "answers null for a call it cannot stand on, logging the reason and showing it" do
    write("lib/item.rb" => item, "lib/use.rb" => "def show(x) = x.label\n")

    expect(references("lib/use.rb", "label")).to be_nil
    expect(log).to eq(["references: null (site.untyped-receiver) for #{uri('lib/use.rb')}"])
    expect(shown).to eq(["Rigor: no references here (site.untyped-receiver)."])
  end

  it "shows each family's message once per world, however the requests alternate" do
    write("lib/item.rb" => item, "lib/other.rb" => "class Other\n  def label = 1\nend\n",
          "lib/use.rb" => "Item.new.label\nOther.new.label\ndef show(x) = x.label\n")
    open_document("lib/use.rb")

    [0, 1, 0].each { |nth| references_at("lib/use.rb", "label", nth) }
    expect(shown.size).to eq(2)
  end

  it "shows the message once per family and world, though what it counts moves in a file no world token covers" do
    write("lib/item.rb" => item, "lib/use.rb" => "Item.new.label\ndef show(x) = x.label\n")
    references("lib/use.rb", "label")

    FileUtils.mkdir_p(File.join(dir, "exe"))
    File.write(File.join(dir, "exe/tool"), "#!/usr/bin/env ruby\ndef run(y) = y.label\n")
    references("lib/use.rb", "label")
    expect([shown.size, logged.size]).to eq([1, 2])
  end

  it "says when the typing deadline left files untyped" do
    stub_const("#{described_class}::TYPING_DEADLINE", 0.0)
    write("lib/item.rb" => item, "lib/a.rb" => "Item.new.label\n", "lib/b.rb" => "Item.new.label\n")

    expect(references("lib/a.rb", "label")).to eq(["lib/a.rb:0:9"])
    expect(shown.first).to include("1 unresolved site is not shown (the 0.0 s typing deadline left 1 file untyped)")
  end

  it "counts the typing deadline from the request's start, and always types the cursor's file" do
    stub_const("#{described_class}::TYPING_DEADLINE", 0.3)
    write("lib/item.rb" => item, "lib/a.rb" => "Item.new.label\n", "lib/b.rb" => "Item.new.label\n")
    allow(Rigor::References::OccurrenceScan).to receive(:new).and_wrap_original do |original, *args, **options|
      original.call(*args, **options).tap { sleep 0.4 }
    end

    expect(references("lib/b.rb", "label")).to eq(["lib/b.rb:0:9"])
  end

  # Issue #3723 — a cold world builds its RBS environment inside the first request; the build is not typing time.
  it "does not count the environment's build against the typing deadline" do
    stub_const("#{described_class}::TYPING_DEADLINE", 1.0)
    write("lib/item.rb" => item, "lib/a.rb" => "Item.new.label\n", "lib/b.rb" => "Item.new.label\n")
    built = false
    allow(context).to receive(:environment).and_wrap_original do |original|
      original.call.tap { sleep 1.5 unless built }.tap { built = true }
    end

    expect(references("lib/b.rb", "label")).to eq(["lib/a.rb:0:9", "lib/b.rb:0:9"])
  end

  # A line that starts with `&&` continues the one before it from Ruby 4.0 on and is a syntax error before, and a file
  # that does not parse may mix any module in: the kept scan of one grammar must not answer for the other.
  it "reads the kept mixin scans for the target Ruby the configuration now names" do
    mixing = "ok = y\n  && x.include(3)\n"
    write("lib/item.rb" => item, "lib/use.rb" => "Item.new.label\n", "other/mix.rb" => mixing)
    opened = []
    allow(Rigor::References::MixinScan).to receive(:scan).and_wrap_original do |original, bytes, **options|
      original.call(bytes, **options).tap { |found| opened << found.anywhere if bytes == mixing }
    end

    %w[4.0 3.4].each do |version|
      File.write(File.join(dir, ".rigor.yml"), "target_ruby: '#{version}'\npaths:\n  - lib\n")
      configuration = Rigor::Configuration.load(File.join(dir, ".rigor.yml"))
      Rigor::LanguageServer::RequestScope.run(configuration) { context.catch_up(configuration) }
      expect(references("lib/use.rb", "label")).to eq(["lib/use.rb:0:9"])
    end
    expect(opened).to eq([[], [0]])
  end

  # Issue #3723 — a cold mixin memo scans every Ruby file once; that scan is the context's build, not typing time.
  it "does not count a cold mixin scan against the typing deadline" do
    stub_const("#{described_class}::TYPING_DEADLINE", 1.0)
    write("lib/item.rb" => item, "lib/a.rb" => "Item.new.label\n", "lib/b.rb" => "Item.new.label\n")
    slow = true
    allow(Rigor::References::MixinScan).to receive(:scan).and_wrap_original do |original, *args, **options|
      sleep 1.5 if slow
      slow = false
      original.call(*args, **options)
    end

    expect(references("lib/b.rb", "label")).to eq(["lib/a.rb:0:9", "lib/b.rb:0:9"])
  end

  # Issue #3723 — the first typing builds the RBS definitions it reads, once per loader; those builds are not typing
  # time either. The stub stands for one slow first build inside the cursor's file, typed first.
  it "does not count a first-time definition build during typing against the typing deadline" do
    stub_const("#{described_class}::TYPING_DEADLINE", 1.0)
    write("lib/item.rb" => item, "lib/a.rb" => "Item.new.label\n", "lib/b.rb" => "Item.new.label\n")
    slow = true
    allow(Rigor::Inference::ScopeIndexer).to receive(:index).and_wrap_original do |original, *args, **options|
      loader = options.fetch(:default_scope).environment.rbs_loader
      loader.send(:measure_definition_build) { sleep 1.5 } if slow
      slow = false
      original.call(*args, **options)
    end

    expect(references("lib/a.rb", "label")).to eq(["lib/a.rb:0:9", "lib/b.rb:0:9"])
  end

  it "answers null for a cursor on no method name, and for a buffer that does not parse" do
    write("lib/item.rb" => item, "lib/bad.rb" => "def broken(\n")

    expect([references("lib/item.rb", "Item"), references("lib/bad.rb", "broken")]).to eq([nil, nil])
    expect(log).to eq(["references: null (no_target) for #{uri('lib/item.rb')}",
                       "references: null (syntax_error) for #{uri('lib/bad.rb')}"])
  end
end
