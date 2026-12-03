# frozen_string_literal: true

# Issue #3538 (ADR-134 slice F4) — a file's declaration table names its classes as the cross-file fold names them.
#
# `class Outer::Leaf` inside `module Wrap` reopens `::Outer::Leaf` when the project declares `Outer` and no
# `Wrap::Outer` (#722 residue 2). The fold settles that and publishes one row per header it re-anchored
# (`Scope::DiscoveryIndex#header_anchors`). The per-file build reads the row in place of adjudicating the header
# against the class names its scope carries.
#
# The anchors do not decide what `self` is in the header's body. The fold reads project source alone, and a
# `Wrap::Outer` that exists only in a signature, in a file outside `paths:` or through `const_set` exists at
# runtime: a body evaluated as `Outer::Leaf` there reported on a correct program. The body keeps its per-node
# `self` until the adjudication resolves the namespace through RBS and the environment (#3618).

require "spec_helper"
require "fileutils"
require "prism"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/configuration"
require "rigor/inference/project_seed_tables"

RSpec.describe "a compact header the fold re-anchored (#3538)" do
  def write_project(files)
    files.map do |name, source|
      File.join("lib", name).tap do |path|
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, source)
      end
    end
  end

  around do |example|
    Dir.mktmpdir("rigor-compact-anchor-") { |dir| Dir.chdir(dir) { example.run } }
  end

  def diagnostics_for(files, signature: nil, extra: {})
    write_project(files)
    extra.each do |path, source|
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, source)
    end
    if signature
      FileUtils.mkdir_p("sig")
      File.write(File.join("sig", "wrap.rbs"), signature)
    end
    configuration = Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib], "workers" => 0)
    )
    guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[lib]).diagnostics
  end

  let(:outer) { "class Outer\n  class Leaf\n    def name = :sym\n  end\nend\n" }
  let(:leaf) do
    <<~RUBY
      module Wrap
        class Outer::Leaf
          Rigor::Testing.dump_type(self)
          def run = 2
          def go
            Rigor::Testing.dump_type(self)
            name.upcase + run.to_s
          end
        end
      end
    RUBY
  end

  def dumps_of(diagnostics)
    diagnostics.select { |d| d.qualified_rule == "dump.type" }.map { |d| d.message.delete_prefix("dump_type: ") }
  end

  def findings_of(diagnostics)
    diagnostics.reject { |d| d.qualified_rule == "dump.type" }.map { |d| [d.qualified_rule, d.message] }
  end

  # Flip this when #3618 resolves the namespace through RBS and the environment: the body is then `Outer::Leaf`.
  it "keeps the per-node `self` in the body of a header the fold re-anchored" do
    diagnostics = diagnostics_for({ "outer.rb" => outer, "leaf.rb" => leaf })

    expect(dumps_of(diagnostics)).to eq(["singleton(Wrap::Outer::Leaf)", "Wrap::Outer::Leaf"])
    expect(findings_of(diagnostics)).to eq([])
  end

  # The three ways a `Wrap::Outer` exists at runtime that the fold does not read. Ruby opens `Wrap::Outer::Leaf`
  # in each, whose `name` is a String, so `name.upcase + run.to_s` is correct; evaluated as `Outer::Leaf`, whose
  # `name` is a Symbol, it reported `undefined method '+'`.
  describe "a namespace the fold does not read" do
    let(:vendored) { "module Wrap\n  class Outer\n    class Leaf\n      def name = \"gem\"\n    end\n  end\nend\n" }

    it "reports nothing when a file outside the paths declares it" do
      diagnostics = diagnostics_for({ "outer.rb" => outer, "leaf.rb" => leaf },
                                    extra: { "vendor_lib/wrap_outer.rb" => vendored })

      expect(findings_of(diagnostics)).to eq([])
    end

    it "reports nothing when a signature declares it" do
      signature = "module Wrap\n  class Outer\n    class Leaf\n      def name: () -> String\n    end\n  end\nend\n"

      expect(findings_of(diagnostics_for({ "outer.rb" => outer, "leaf.rb" => leaf }, signature: signature)))
        .to eq([])
    end

    it "reports nothing when `const_set` creates it" do
      wrap = "module Wrap\n  const_set(:Outer, Class.new { const_set(:Leaf, Class.new { def name = \"gem\" }) })\nend\n"

      expect(findings_of(diagnostics_for({ "outer.rb" => outer, "wrap.rb" => wrap, "leaf.rb" => leaf }))).to eq([])
    end
  end

  # ADR-134 I4, for the names: the classes a per-file index gives the file's own headers are the ones the fold
  # filed the file under. In the last project the class names a per-file scope carries would settle the header
  # another way than the fold did: `X`'s header is itself re-anchored to `Wrap::Outer`, which the fold's raw
  # declared set does not hold and the settled class table does. The example pins the agreement, not the name.
  describe "name agreement with the fold" do
    def fold_names(index, path)
      index.fetch(:def_index).fetch(:class_sources).select { |_name, paths| paths.include?(path) }.keys.sort
    end

    def file_names(index, path)
      scope = Rigor::Scope.empty.with_source_path(path)
      seeded = scope.with_discovery(scope.discovery.with(**Rigor::Inference::ProjectSeedTables.from_index(index)))
      root = Prism.parse_file(path).value
      Rigor::Inference::ScopeIndexer.index(root, default_scope: seeded)[root]
                                    .declared_types.values.map(&:class_name).uniq.sort
    end

    {
      "a re-anchored header" => { "outer.rb" => "class Outer; end\n" },
      "a header whose namespace the nesting declares" =>
        { "outer.rb" => "class Outer; end\n", "wrap.rb" => "module Wrap; class Outer; end; end\n" },
      "a header with no top-level class to fall through to" => {},
      "a namespace only another file's compact name implies" =>
        { "outer.rb" => "class Outer; end\n", "other.rb" => "class Wrap::Outer::Other; end\n" },
      "a namespace another re-anchored header names" =>
        { "outer.rb" => "class Outer; end\n", "x.rb" => "module X\n  class Wrap::Outer; end\nend\n" }
    }.each do |label, others|
      it "holds for #{label}" do
        header = "module Wrap\n  class Outer::Leaf\n    class Inner; end\n  end\n  class Plain; end\nend\n"
        paths = write_project(others.merge("leaf.rb" => header))
        index = Rigor::Inference::ScopeIndexer.discovered_project_index_for_paths(paths)

        expect(file_names(index, paths.last)).to eq(fold_names(index, paths.last))
        expect(file_names(index, paths.last)).to include("Wrap::Plain")
      end
    end
  end
end
