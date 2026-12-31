# frozen_string_literal: true

# Runs `tool/scaffold_builtin_catalog.rb` against copies of the shipped files it edits. It inserts rows by
# matching those files' text, so a reformatting of one of them used to make it skip a row and still report
# success (#4468).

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

  def scaffold(*)
    script = File.join(root, "tool/scaffold_builtin_catalog.rb")
    Open3.capture2e(RbConfig.ruby, script, "widget", "Widget", *, stdin_data: "")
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

  # The array literal rows of `NAME = Ractor.make_shareable([...])`, as source.
  def table_rows(name)
    nodes = [Prism.parse(scaffolded(dispatcher)).value]
    while (node = nodes.shift)
      if node.is_a?(Prism::ConstantWriteNode) && node.name == name
        return node.value.arguments.arguments.first.elements.map(&:slice)
      end

      nodes.concat(node.compact_child_nodes)
    end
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

  it "adds the integration example at the top level of the outer describe" do
    scaffold

    body = Prism.parse(scaffolded(integration_spec)).value.statements.body.last.block.body.body.last
    expect(body.name).to eq(:describe)
    expect(body.slice).to start_with('describe "fixtures/widget_catalog.rb')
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

  it "aborts with nothing written when a table it edits has moved" do
    path = File.join(root, dispatcher)
    File.write(path, File.read(path).sub("CATALOG_BY_CLASS = Ractor.make_shareable(", "CATALOG_BY_CLASS = shareable("))
    before = snapshot
    output, status = scaffold

    expect(status).not_to be_success
    expect(output).to include("cannot find where to add the CATALOG_BY_CLASS row")
    expect(snapshot).to eq(before)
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
