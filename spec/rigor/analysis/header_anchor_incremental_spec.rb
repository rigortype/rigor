# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "stringio"
require "tmpdir"

# Issue #3538 (ADR-134 slice F4) — `class Outer::Leaf` written inside `module Wrap` reopens `::Outer::Leaf` unless
# a `Wrap::Outer` exists, and the cross-file fold decides which from every declared name of the project. A file that
# starts or stops declaring `Wrap::Outer` (or `Outer`) so re-keys the header's class in every project table, and it
# names none of those keys: the header's file is unchanged and no edge runs from a reader of `Outer::Leaf` to the
# edited file. The snapshot carries the fold's header anchors, and a recheck whose fold settles other ones
# re-analyses the project.
#
# The oracle is a cold, cache-less run of the same tree; the driver is a fresh `IncrementalSession` per process, as
# in `pre_eval_publication_incremental_spec.rb`.
# The trees the examples edit. In each, `lib/leaf.rb` holds the compact header and `lib/user.rb` reads its class.
# The header's body keeps its per-node `self` whichever class the fold settles (#3618), so the reader's dump is the
# answer an edit moves.
module AnchorTrees
  BARE_WRAP = "module Wrap\nend\n"
  WRAP_OUTER = "module Wrap\n  class Outer\n  end\nend\n"
  OUTER = "class Outer\n  def helper = 1\nend\n"
  LEAF = "module Wrap\n  class Outer::Leaf\n    Rigor::Testing.dump_type(self)\n    def run = 2\n  end\nend\n"
  USER = "class User\n  def go\n    Rigor::Testing.dump_type(Outer::Leaf.new.run)\n  end\nend\n"
  ISSUE = { "lib/wrap.rb" => BARE_WRAP, "lib/outer.rb" => OUTER, "lib/leaf.rb" => LEAF, "lib/user.rb" => USER }.freeze
  REOPENED = [%w[leaf.rb singleton(Wrap::Outer::Leaf)], %w[user.rb 2]].freeze
  NESTED = [%w[leaf.rb singleton(Wrap::Outer::Leaf)], ["user.rb", "Dynamic[top]"]].freeze
  ANCHORED = { "Wrap::Outer::Leaf" => "Outer::Leaf" }.freeze

  DEEP_LEAF = "module Wrap\n  class A::B::C\n    Rigor::Testing.dump_type(self)\n    def run = 2\n  end\nend\n"
  DEEP_USER = "class User\n  def go\n    Rigor::Testing.dump_type(A::B::C.new.run)\n  end\nend\n"
  DEEP = { "lib/wrap.rb" => BARE_WRAP, "lib/a.rb" => "module A\n  module B\n  end\nend\n",
           "lib/leaf.rb" => DEEP_LEAF, "lib/user.rb" => DEEP_USER }.freeze

  MOD_LEAF = "module Wrap\n  module Outer::Leaf\n    Rigor::Testing.dump_type(self)\n    def self.run = 2\n  end\nend\n"
  MOD_USER = "class User\n  def go\n    Rigor::Testing.dump_type(Outer::Leaf.run)\n  end\nend\n"
end

RSpec.describe "the fold's header anchors — incremental (#3538)" do
  def rows(list)
    list.map { |d| [File.basename(d.path), d.line, d.rule, d.message] }.sort
  end

  def cold_run(config)
    rows(guarded_run(Rigor::Analysis::Runner.new(configuration: config, cache_store: nil)).diagnostics)
  end

  # One `rigor check --incremental` process. Returns `[rows, warm, re-analysed basenames or nil when not warm]`.
  def process_run(config, workers: 0)
    roots = config.paths
    session = Rigor::Analysis::IncrementalSession.new(configuration: config, paths: roots, workers: workers)
    fingerprint = Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: config, roots: roots)
    diagnostics, warm = guarded_run_incremental(session, snapshot: snapshot, fingerprint: fingerprint)
    [rows(diagnostics), warm, session.last_recheck&.affected&.map { |path| File.basename(path) }&.sort]
  end

  # Writes each `relative => body` of `tree`; a nil body deletes the file.
  def write_tree(tree)
    tree.each do |relative, body|
      path = File.join(tmp, relative)
      next FileUtils.rm_f(path) if body.nil?

      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, body)
    end
  end

  def config_for(pre_eval = [])
    Rigor::Configuration.new("paths" => [File.join(tmp, "lib")], "pre_eval" => pre_eval)
  end

  def dumped(result)
    result.select { |row| row[2] == "dump.type" }.map { |row| [row[0], row[3].delete_prefix("dump_type: ")] }
  end

  def anchors_in_snapshot(config)
    fingerprint = Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: config, roots: config.paths)
    snapshot.load(fingerprint: fingerprint).header_anchors
  end

  let(:tmp) { File.realpath(Dir.mktmpdir("rigor-header-anchors-")) }
  let(:snapshot) { Rigor::Cache::IncrementalSnapshot.new(root: File.join(tmp, ".cache")) }

  # The run reads `Gemfile.lock` and `sig/` off the working directory; the fixture has neither.
  around { |example| Dir.chdir(tmp) { example.run } }

  after { FileUtils.remove_entry(tmp) }

  # `[label, the tree before, the edit, the dumps before, the dumps after, the anchors after]`. In every row the
  # header's file and its reader are unchanged, and the reader holds an answer the edit moves.
  trees = AnchorTrees
  [
    ["a file starts declaring the namespace the header resolves through (the issue)",
     trees::ISSUE, { "lib/wrap.rb" => trees::WRAP_OUTER }, trees::REOPENED, trees::NESTED, {}],
    ["the only declaration of that namespace is taken out of its file",
     trees::ISSUE.merge("lib/wrap.rb" => trees::WRAP_OUTER), { "lib/wrap.rb" => trees::BARE_WRAP },
     trees::NESTED, trees::REOPENED, trees::ANCHORED],
    ["a new file declares that namespace",
     trees::ISSUE, { "lib/extra.rb" => trees::WRAP_OUTER }, trees::REOPENED, trees::NESTED, {}],
    ["the file that alone declares that namespace is deleted",
     trees::ISSUE.merge("lib/extra.rb" => trees::WRAP_OUTER), { "lib/extra.rb" => nil },
     trees::NESTED, trees::REOPENED, trees::ANCHORED],
    ["the top-level class the header falls through to stops being declared",
     trees::ISSUE, { "lib/outer.rb" => "class Other\nend\n" }, trees::REOPENED, trees::NESTED, {}],
    ["a three-segment header, and its leading namespace appears",
     trees::DEEP, { "lib/wrap.rb" => "module Wrap\n  module A\n  end\nend\n" },
     [%w[leaf.rb singleton(Wrap::A::B::C)], %w[user.rb 2]],
     [%w[leaf.rb singleton(Wrap::A::B::C)], ["user.rb", "Dynamic[top]"]], {}],
    ["a compact `module` header",
     trees::ISSUE.merge("lib/leaf.rb" => trees::MOD_LEAF, "lib/user.rb" => trees::MOD_USER),
     { "lib/wrap.rb" => trees::WRAP_OUTER }, trees::REOPENED, trees::NESTED, {}]
  ].each do |label, before, change, dumps_before, dumps_after, anchors_after|
    [0, 2].each do |workers|
      it "answers as a cold run when #{label} (workers: #{workers})" do
        skip "fork is unavailable on this platform" if workers.positive? && !Process.respond_to?(:fork)
        write_tree(before)
        config = config_for
        first, = process_run(config, workers: workers)
        expect(dumped(first)).to eq(dumps_before)

        write_tree(change)
        second, = process_run(config, workers: workers)
        expect(second).to eq(cold_run(config))
        expect(dumped(second)).to eq(dumps_after)
        expect(anchors_in_snapshot(config)).to eq(anchors_after)

        # The anchors the second run stored are the ones it folded: an unchanged tree re-analyses nothing.
        third, warm, analysed = process_run(config, workers: workers)
        expect([third, warm, analysed]).to eq([second, true, []])
      end
    end
  end

  # The declaration moves from one file to another, so the project declares `Wrap::Outer` before and after and no
  # anchor moves. A guard for the comparison being of the fold's rows and not of the files that feed them.
  it "keeps the narrowed run when the namespace's declaration moves between files (guard)" do
    write_tree(AnchorTrees::ISSUE.merge("lib/wrap.rb" => AnchorTrees::WRAP_OUTER,
                                        "lib/extra.rb" => "module Extra\nend\n"))
    config = config_for
    first, = process_run(config)
    expect(dumped(first)).to eq(AnchorTrees::NESTED)

    write_tree("lib/wrap.rb" => AnchorTrees::BARE_WRAP, "lib/extra.rb" => AnchorTrees::WRAP_OUTER)
    second, warm, analysed = process_run(config)
    expect(second).to eq(cold_run(config))
    expect(dumped(second)).to eq(AnchorTrees::NESTED)
    expect(warm).to be(true)
    expect(analysed).not_to include("leaf.rb")
  end

  it "keeps the narrowed run for an edit that moves no anchor in a project that has one" do
    write_tree(AnchorTrees::ISSUE)
    config = config_for
    process_run(config)
    expect(anchors_in_snapshot(config)).to eq(AnchorTrees::ANCHORED)

    write_tree("lib/user.rb" => AnchorTrees::USER.sub("Outer::Leaf.new.run", "Outer::Leaf.new.run.succ"))
    second, warm, analysed = process_run(config)
    expect(second).to eq(cold_run(config))
    expect(dumped(second)).to eq([%w[leaf.rb singleton(Wrap::Outer::Leaf)], %w[user.rb 3]])
    expect([warm, analysed]).to eq([true, ["user.rb"]])
  end

  # A `pre_eval:` file is not one of the files the fold reads, so the namespace it declares re-anchors nothing, cold
  # or warm; the snapshot fingerprint digests its bytes, so the edit starts cold.
  it "answers as a cold run when a `pre_eval:` file outside the paths starts declaring the namespace" do
    write_tree(AnchorTrees::ISSUE.merge("config/pre.rb" => "PRE = 1\n"))
    config = config_for([File.join(tmp, "config/pre.rb")])
    first, = process_run(config)
    expect(dumped(first)).to eq(AnchorTrees::REOPENED)

    write_tree("config/pre.rb" => "PRE = 1\n#{AnchorTrees::WRAP_OUTER}")
    second, warm = process_run(config)
    expect(second).to eq(cold_run(config))
    expect(warm).to be(false)
  end

  it "answers as a cold run when a `pre_eval:` file inside the paths starts declaring the namespace" do
    write_tree(AnchorTrees::ISSUE.merge("lib/pre.rb" => "PRE = 1\n"))
    config = config_for([File.join(tmp, "lib/pre.rb")])
    first, = process_run(config)
    expect(dumped(first)).to eq(AnchorTrees::REOPENED)

    write_tree("lib/pre.rb" => "PRE = 1\n#{AnchorTrees::WRAP_OUTER}")
    second, = process_run(config)
    expect(second).to eq(cold_run(config))
    expect(dumped(second)).to eq(AnchorTrees::NESTED)
  end

  it "re-analyses the project when the snapshot holds no anchors" do
    write_tree(AnchorTrees::ISSUE)
    config = config_for
    process_run(config)
    fingerprint = Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: config, roots: config.paths)
    snapshot.save(fingerprint: fingerprint,
                  payload: snapshot.load(fingerprint: fingerprint).with(header_anchors: nil))

    write_tree("lib/other.rb" => "class Other\nend\n")
    second, warm = process_run(config)
    expect(warm).to be(false)
    expect(second).to eq(cold_run(config))
    expect(anchors_in_snapshot(config)).to eq(AnchorTrees::ANCHORED)
  end

  # A snapshot of the schema before this one carries no anchors, and its cached answers were typed without the
  # comparison: it must not be served. Written here by a run under the previous schema number.
  it "starts cold from a snapshot written under the previous schema" do
    write_tree(AnchorTrees::ISSUE)
    config = config_for
    current = Rigor::Cache::IncrementalSnapshot::SCHEMA
    stub_const("Rigor::Cache::IncrementalSnapshot::SCHEMA", 55)
    process_run(config)
    expect(process_run(config)[1]).to be(true)

    stub_const("Rigor::Cache::IncrementalSnapshot::SCHEMA", current)
    second, warm = process_run(config)
    expect(warm).to be(false)
    expect(second).to eq(cold_run(config))
  end

  # The issue's own steps, through the command: `.rigor.yml`, the default snapshot under `.rigor/`, relative paths.
  it "prints what --no-cache prints for the issue's edit through `rigor check --incremental`" do
    write_tree(AnchorTrees::ISSUE.merge(".rigor.yml" => "paths:\n  - lib\n"))
    check = lambda do |*flags|
      out = StringIO.new
      status = Rigor::CLI.start(["check", "--workers=0", "--no-stats", *flags], out: out, err: StringIO.new)
      [status, out.string]
    end
    expect(check.call("--incremental").last).to include("lib/user.rb:3:20: info: dump_type: 2")

    write_tree("lib/wrap.rb" => AnchorTrees::WRAP_OUTER)
    warm = check.call("--incremental")
    expect(warm).to eq(check.call("--no-cache"))
    expect(warm.last).to include("lib/user.rb:3:20: info: dump_type: Dynamic[top]")
  end
end
