# frozen_string_literal: true

# Issue #3538 (ADR-134 slice F4) — a file names its own classes as the cross-file fold names them.
#
# `class Outer::Leaf` inside `module Wrap` reopens `::Outer::Leaf` when the project declares `Outer` and no
# `Wrap::Outer` (#722 residue 2). The fold settles that and publishes one row per header it re-anchored
# (`Scope::DiscoveryIndex#header_anchors`). The per-file build reads the row in place of adjudicating the header
# against the class names its scope carries, and the evaluator opens the header's body as the class the row names:
# `self` there was `Wrap::Outer::Leaf`, a class no project table holds.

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

  def dumps_for(files)
    write_project(files)
    configuration = Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib], "workers" => 0)
    )
    diagnostics = guarded_run(
      Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[lib]
    ).diagnostics
    diagnostics.select { |d| d.qualified_rule == "dump.type" }
               .sort_by { |d| [d.path, d.line] }.map { |d| d.message.delete_prefix("dump_type: ") }
  end

  around do |example|
    Dir.mktmpdir("rigor-compact-anchor-") { |dir| Dir.chdir(dir) { example.run } }
  end

  let(:outer) { "class Outer\n  def helper = 1\n  class Leaf\n    SHARED = :shared\n  end\nend\n" }
  let(:leaf) do
    <<~RUBY
      module Wrap
        HELP = :help
        class Outer::Leaf
          Rigor::Testing.dump_type(self)
          COMPUTED = [1, 2].map { |x| x + 1 }
          def initialize
            @name = "n"
          end
          def self.bump = (@@count = 1)
          def run = 2
          def again
            Rigor::Testing.dump_type(self)
            Rigor::Testing.dump_type(run)
            Rigor::Testing.dump_type(COMPUTED)
            Rigor::Testing.dump_type(@name)
            Rigor::Testing.dump_type(@@count)
            Rigor::Testing.dump_type(HELP)
          end
          class Inner
            Rigor::Testing.dump_type(self)
            def shared = Rigor::Testing.dump_type(SHARED)
          end
        end
      end
    RUBY
  end

  it "names `self` in the body, in a def and in a nested class as the class Ruby reopens" do
    expect(dumps_for("outer.rb" => outer, "leaf.rb" => leaf))
      .to eq(["singleton(Outer::Leaf)", "Outer::Leaf", "2", "[2, 3]", '"n"', "1", ":help",
              "singleton(Outer::Leaf::Inner)", ":shared"])
  end

  # The nesting's own namespace is declared, so the fold settles no row and the header keeps its per-node name.
  it "keeps the nested name when the project declares the namespace in the nesting" do
    wrap = "module Wrap\n  class Outer\n  end\nend\n"

    expect(dumps_for("outer.rb" => outer, "wrap.rb" => wrap, "leaf.rb" => leaf))
      .to eq(["singleton(Wrap::Outer::Leaf)", "Wrap::Outer::Leaf", "2", "[2, 3]", '"n"', "1", ":help",
              "singleton(Wrap::Outer::Leaf::Inner)", "Dynamic[top]"])
  end

  it "keeps the nested name when the project declares no top-level class to fall through to" do
    expect(dumps_for("leaf.rb" => leaf).first).to eq("singleton(Wrap::Outer::Leaf)")
  end

  # One file opens the class by both spellings, so the per-file ivar table holds an entry under each name.
  it "joins the ivars of a class the file opens by its own name and by the re-anchored header" do
    both = <<~RUBY
      class Outer::Leaf
        def initialize
          @direct = 1
        end
      end
      module Wrap
        class Outer::Leaf
          def setup
            @anchored = :a
          end
          def read
            Rigor::Testing.dump_type(@direct)
            Rigor::Testing.dump_type(@anchored)
          end
        end
      end
    RUBY

    expect(dumps_for("outer.rb" => "class Outer\nend\n", "leaf.rb" => both)).to eq(["1", ":a?"])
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
