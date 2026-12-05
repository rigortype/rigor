# frozen_string_literal: true

require "prism"
require "rigor"

# #409 — with effects on by default every file reaches the effect scan, and a file nested deeper than a recursive
# walk can follow (a long `if` / `elsif` chain, a deeply nested expression) raised `SystemStackError` out of the
# collector and aborted the run. The outer walk is iterative; a unit body too deep for the per-unit scans is that
# file's failed collection, as an analysis crash on the same file is that file's row (#2455).
RSpec.describe "effect collection over deeply nested source" do
  def elsif_chain(arms)
    source = +"x = 1\nif x == 0\n  0\n"
    (1...arms).each { |i| source << "elsif x == #{i}\n  #{i}\n" }
    source << "end\n"
  end

  it "scans a 20,000-arm if / elsif chain at the top level without raising" do
    root = Prism.parse(elsif_chain(20_000)).value
    collection = Rigor::Effects::Scanner.scan(root: root, path: "chain.rb", calls: {}.compare_by_identity)

    expect(collection).to be_a(Rigor::Effects::FileCollection)
  end

  it "contains a method body too deep for the per-unit scan as that file's failed collection" do
    source = "def deep\n  #{elsif_chain(20_000).gsub("\n", "\n  ")}\nend\n"
    root = Prism.parse(source).value

    collection = Rigor::Effects::Collector.collect_for("deep.rb") { Rigor::Effects::Collector.record_root(root) }

    expect(collection).to be_failed
  end
end
