# frozen_string_literal: true

# Runs `tool/scaffold_builtin_catalog.rb` against copies of the shipped files it edits. It inserts rows by
# finding its place in those files, so a reformatting of one of them used to make it skip a row and still
# report success (#4468).

require "spec_helper"
require "fileutils"
require "open3"
require "prism"
require "rbconfig"
require "tmpdir"

RSpec.describe "tool/scaffold_builtin_catalog.rb" do
  let(:repo_root) { File.expand_path("../..", __dir__) }
  let(:root) { Dir.mktmpdir("scaffold-builtin-catalog") }
  let(:extractor) { "tool/extract_builtin_catalog.rb" }
  let(:dispatcher) { "lib/rigor/inference/method_dispatcher/constant_folding.rb" }
  let(:integration_spec) { "spec/integration/type_construction_spec.rb" }
  let(:edited) { [extractor, dispatcher, integration_spec] }

  before do
    ["tool/scaffold_builtin_catalog.rb", *edited].each do |path|
      FileUtils.mkdir_p(File.dirname(File.join(root, path)))
      FileUtils.cp(File.join(repo_root, path), File.join(root, path))
    end
    FileUtils.mkdir_p(File.join(root, "references/ruby"))
    FileUtils.touch(File.join(root, "references/ruby/widget.c"))
  end

  after { FileUtils.remove_entry(root, true) }

  def scaffold(*, topic: "widget", class_name: "Widget")
    script = File.join(root, "tool/scaffold_builtin_catalog.rb")
    Open3.capture2e(RbConfig.ruby, script, topic, class_name, "--c-path", "references/ruby/widget.c", *,
                    stdin_data: "")
  end

  def scaffolded(path) = File.read(File.join(root, path))

  def snapshot
    files = Dir.glob("**/*", base: root).select { |path| File.file?(File.join(root, path)) }
    files.to_h { |path| [path, scaffolded(path)] }
  end

  # The lines a run added to an edited file, stripped.
  def added_lines(path)
    scaffolded(path).lines.map(&:strip) - File.readlines(File.join(repo_root, path)).map(&:strip)
  end

  # The rows of the table assigned to constant `name` in the file at `path`, as source.
  def table_rows(name, path = dispatcher)
    nodes = [Prism.parse(scaffolded(path)).value]
    while (node = nodes.shift)
      if node.is_a?(Prism::ConstantWriteNode) && node.name == name
        value = node.value
        value = value.arguments&.arguments&.first || value.receiver while value.is_a?(Prism::CallNode)
        return value.elements.map(&:slice)
      end

      nodes.concat(node.compact_child_nodes)
    end
  end

  # Rewrites a scratch copy, failing when `from` is not in it.
  def rewrite(path, from, to)
    body = scaffolded(path)
    raise "#{from.inspect} is not in #{path}" unless body.include?(from)

    File.write(File.join(root, path), body.sub(from) { to })
  end

  it "routes a class catalog through CATALOG_BY_CLASS" do
    modules = table_rows(:MODULE_CATALOGS)
    classes = table_rows(:CATALOG_BY_CLASS)
    output, status = scaffold

    expect(status).to be_success, output
    expect(table_rows(:CATALOG_BY_CLASS)).to eq(classes + ['[::Widget, [Builtins::WIDGET_CATALOG, "Widget"]]'])
    expect(table_rows(:MODULE_CATALOGS)).to eq(modules)
    expect(added_lines(dispatcher)).to include('require_relative "../builtins/widget_catalog"')
  end

  it "routes a module catalog through MODULE_CATALOGS and writes no fixture" do
    modules = table_rows(:MODULE_CATALOGS)
    classes = table_rows(:CATALOG_BY_CLASS)
    output, status = scaffold("--module")

    expect(status).to be_success, output
    expect(table_rows(:MODULE_CATALOGS)).to eq(modules + ['[::Widget, Builtins::WIDGET_CATALOG, "Widget"]'])
    expect(table_rows(:CATALOG_BY_CLASS)).to eq(classes)
    expect(added_lines(dispatcher)).to include('require_relative "../builtins/widget_catalog"')
    expect(File).not_to exist(File.join(root, "spec/integration/fixtures/widget_catalog.rb"))
  end

  it "registers the topic and its class global in the extractor" do
    scaffold("--rb-global", "rb_cWidget")

    expect(added_lines(extractor)).to include(
      '"rb_cWidget" => "Widget"', '"widget" => {', 'init_function: "Init_Widget",',
      'output_path: "data/builtins/ruby_core/widget.yml"'
    )
  end

  it "registers a topic whose name is a key elsewhere in the extractor" do
    scaffold(topic: "module", class_name: "Module")

    expect(table_rows(:TOPICS, extractor).last).to start_with('"module" => {')
  end

  {
    "a comment" => " # note", "a trailing comma" => ",", "a comment line" => "\n        # note"
  }.each do |label, suffix|
    it "keeps to the table named when its last row is followed by #{label}" do
      module_row = '[Enumerable, Builtins::ENUMERABLE_CATALOG, "Enumerable"]'
      global_row = '"rb_eException" => "Exception"'
      rewrite(dispatcher, module_row, module_row + suffix)
      rewrite(extractor, global_row, global_row + suffix)
      classes = table_rows(:CATALOG_BY_CLASS)
      scaffold("--module", "--rb-global", "rb_mWidget")

      expect(table_rows(:MODULE_CATALOGS).last(2)).to eq([module_row, '[::Widget, Builtins::WIDGET_CATALOG, "Widget"]'])
      expect(table_rows(:CATALOG_BY_CLASS)).to eq(classes)
      expect(table_rows(:BASE_CLASS_VARS, extractor).last(2)).to eq([global_row, '"rb_mWidget" => "Widget"'])
      expect([dispatcher, extractor].map { |path| Prism.parse_success?(scaffolded(path)) }).to all(be(true))
    end
  end

  it "adds a second catalog after one whose topic has a digit" do
    scaffold(topic: "sha2", class_name: "SHA2")
    output, status = scaffold

    expect(status).to be_success, output
    expect(table_rows(:CATALOG_BY_CLASS).last(2)).to eq(
      ['[::SHA2, [Builtins::SHA2_CATALOG, "SHA2"]]', '[::Widget, [Builtins::WIDGET_CATALOG, "Widget"]]']
    )
  end

  it "adds the integration example at the top level of the outer describe" do
    scaffold

    body = Prism.parse(scaffolded(integration_spec)).value.statements.body.last.block.body.body.last
    expect(body.name).to eq(:describe)
    expect(body.slice).to start_with('describe "fixtures/widget_catalog.rb')
    expect(body.location.start_column).to eq(2)
  end

  it "writes a loader for the topic's catalog file" do
    scaffold

    expect(scaffolded("lib/rigor/inference/builtins/widget_catalog.rb"))
      .to match(/WIDGET_CATALOG = MethodCatalog\.for_topic\(\s*"widget",/)
  end

  it "leaves every Ruby file it writes parseable" do
    before = snapshot
    scaffold("--rb-global", "rb_cWidget")
    written = snapshot.reject { |path, body| before[path] == body }

    expect(written.keys).to match_array(
      edited + ["lib/rigor/inference/builtins/widget_catalog.rb", "spec/integration/fixtures/widget_catalog.rb"]
    )
    expect(written.reject { |_, body| Prism.parse_success?(body) }.keys).to be_empty
  end

  [
    ["the CATALOG_BY_CLASS row", :dispatcher, "CATALOG_BY_CLASS = ", "CATALOGS = "],
    ["the require_relative line", :dispatcher, %r{^require_relative "\.\./builtins.*_catalog"$}, "# moved"],
    ["the BASE_CLASS_VARS row", :extractor, "BASE_CLASS_VARS = ", "CLASS_VARS = "],
    ["the TOPICS row", :extractor, "TOPICS = ", "TOPIC_TABLE = "]
  ].each do |what, file, from, to|
    it "aborts with nothing written when it cannot place #{what}" do
      path = File.join(root, public_send(file))
      File.write(path, File.read(path).gsub(from, to))
      before = snapshot
      output, status = scaffold("--rb-global", "rb_cWidget")

      expect(status).not_to be_success
      expect(output).to include("cannot find where to add #{what}")
      expect(snapshot).to eq(before)
    end
  end

  it "aborts with nothing written when the table is on one line" do
    body = scaffolded(dispatcher)
    table = body[/MODULE_CATALOGS = Ractor\.make_shareable\(\[.*?\n *\]\)/m]
    rewrite(dispatcher, table, table.gsub(/\s+/, " "))
    before = snapshot
    output, status = scaffold("--module")

    expect(status).not_to be_success
    expect(output).to include("cannot find where to add the MODULE_CATALOGS row")
    expect(snapshot).to eq(before)
  end

  it "keeps one row for a class global that is already registered" do
    rows = table_rows(:BASE_CLASS_VARS, extractor)
    scaffold("--rb-global", "rb_eException")

    expect(table_rows(:BASE_CLASS_VARS, extractor)).to eq(rows)
  end

  it "writes nothing under --dry-run" do
    before = snapshot
    output, status = scaffold("--dry-run")

    expect(status).to be_success, output
    expect(snapshot).to eq(before)
  end

  it "prints a checklist that follows the current landing flow" do
    outputs = [scaffold("--dry-run"), scaffold("--module", "--dry-run")].map(&:first)

    expect(outputs).to all(include("push a Draft PR").and(include("changelog.d/added/")))
    expect(outputs.grep(/Unreleased|CHANGELOG\.md|make verify(?!-)/)).to be_empty
  end
end
