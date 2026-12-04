# frozen_string_literal: true

require "open3"
require "prism"
require "rbconfig"

# Issue #3566 (ADR-136 WD6) — the byte count and the walk share no code, and the ledger loads on the CLI path.
#
# Byte coverage is a check only while the count it compares against is independent of the walk: a shared helper
# would let one bug hide from both. And the CLI never loads `lib/rigor.rb`, so each file must require what it uses.
RSpec.describe "Rigor::References require hygiene" do
  let(:lib) { File.expand_path("../../../lib", __dir__) }

  def loaded_after(require_path)
    script = "before = $LOADED_FEATURES.dup; require #{require_path.dump}; " \
             "puts(($LOADED_FEATURES - before).map { |f| File.basename(f) }.sort); " \
             "puts(defined?(Prism) ? 'Prism loaded' : 'no Prism')"
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", script, stdin_data: "")
    raise "#{require_path} failed to load: #{err}" unless status.success?

    out.lines.map(&:chomp)
  end

  it "loads the boundary scan alone: no parser and no file of the walk" do
    expect(loaded_after("rigor/references/boundary_scan")).to eq(["boundary_scan.rb", "no Prism"])
  end

  # A constant in code, not a mention in a comment, is what would share code.
  def constants_named(path, name)
    found = []
    visit = lambda do |node|
      found << node if (node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)) && node.name == name
      node.compact_child_nodes.each { |child| visit.call(child) }
    end
    visit.call(Prism.parse_file(path).value)
    found
  end

  it "keeps the walk off the boundary scan" do
    walk_files = Dir.glob(File.join(lib, "rigor/references/shape_walk{.rb,/**/*.rb}"))
    scan_file = File.join(lib, "rigor/references/occurrence_scan.rb")

    expect([walk_files.size, constants_named(scan_file, :BoundaryScan).size]).to all(be >= 2)
    expect(walk_files.select { |path| constants_named(path, :BoundaryScan).any? }).to be_empty
  end

  it "loads the whole ledger without `require \"rigor\"`" do
    expect(loaded_after("rigor/references")).to include("occurrence_scan.rb", "shape_walk.rb", "corpus.rb",
                                                        "Prism loaded")
  end
end
