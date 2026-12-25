# frozen_string_literal: true

# The diff and adjudication logic of `tool/engine_diag_diff.rb` (ADR-119 WD2). Unit test over rows, plus the
# corpus configuration read and a real two-arm engine run over a corpus with an active baseline.

require "fileutils"
require "spec_helper"
require "tmpdir"

require_relative "../../tool/engine_diag_diff"

RSpec.describe "tool/engine_diag_diff.rb" do
  def row(line, rule: "call.wrong-arity", path: "a.rb", message: "m")
    [path, line, 1, rule, message]
  end

  def adjudication(*entries)
    Dir.mktmpdir do |dir|
      file = File.join(dir, "adj.yml")
      File.write(file, YAML.dump(entries))
      EngineDiagDiff.load_adjudication(file)
    end
  end

  describe ".diff" do
    it "reports the rows only one side has, counting duplicates" do
      result = EngineDiagDiff.diff([row(1), row(2), row(2)], [row(2), row(3)])
      expect(result).to eq(added: [row(3)], removed: [row(1), row(2)])
    end

    it "is empty for equal sides" do
      expect(EngineDiagDiff.diff([row(1)], [row(1)])).to eq(added: [], removed: [])
    end
  end

  describe ".filter" do
    it "keeps one rule, or all when none is named" do
      rows = [row(1), row(2, rule: "call.undefined-method")]
      expect(EngineDiagDiff.filter(rows, "call.wrong-arity")).to eq([row(1)])
      expect(EngineDiagDiff.filter(rows, nil)).to eq(rows)
    end
  end

  describe ".rows" do
    it "drops the ./ prefix a . target prints, so floors key like any corpus-relative spelling" do
      document = { "diagnostics" => [
        { "path" => "./app/foo.rb", "line" => 1, "column" => 1, "rule" => "call.wrong-arity", "message" => "m" }
      ] }
      rows = EngineDiagDiff.rows(document)
      expect(rows).to eq([["app/foo.rb", 1, 1, "call.wrong-arity", "m"]])
      result = EngineDiagDiff.report(base_rows: rows, head_rows: rows, rule: "call.wrong-arity", entries: [],
                                     base_sha: "abc1234def5678", floors: [["app/", 1]])
      expect(result[:ok]).to be(true)
    end

    # Issue #3342 — a stood-down plugin signature names its file under the engine checkout, so the same
    # row reads `…/base/plugins/…` on one side and `…/head/plugins/…` on the other.
    it "rewrites its own engine directory in messages, so the same stood-down row diffs empty" do
      message = lambda do |engine_dir|
        "`#{engine_dir}/plugins/rigor-foo/sig/foo.rbs` (a signature file a plugin contributes) declares " \
          "`Foo` with no type parameters, but `#{engine_dir}/rbs/foo.rbs` already declares it with no " \
          "type parameters."
      end
      diag = lambda do |engine_dir|
        { "path" => ".rigor.yml", "line" => 1, "column" => 1,
          "rule" => "rbs.coverage.plugin-signature-stood-down", "message" => message.call(engine_dir) }
      end
      base_rows = EngineDiagDiff.rows({ "diagnostics" => [diag.call("/tmp/xxx/base")] }, "/tmp/xxx/base")
      head_rows = EngineDiagDiff.rows({ "diagnostics" => [diag.call("/tmp/xxx/head")] }, "/tmp/xxx/head")
      expect(base_rows).to eq(head_rows)
      expect(base_rows.first.last).to include("`<engine>/plugins/rigor-foo/sig/foo.rbs`")
      expect(EngineDiagDiff.diff(base_rows, head_rows)).to eq(added: [], removed: [])
    end
  end

  describe "a corpus with an active baseline" do
    it "compares the suppressed diagnostic in both real engine children" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "lib"))
        File.write(File.join(dir, "lib", "a.rb"), "1.no_such_method\n")
        File.write(File.join(dir, ".rigor.yml"), "baseline: .rigor-baseline.yml\n")
        File.write(File.join(dir, ".rigor-baseline.yml"), <<~YAML)
          version: 1
          ignored:
            - file: lib/a.rb
              rule: call.undefined-method
              count: 1
        YAML
        out, err, status = Open3.capture3(RbConfig.ruby, File.join(EngineDiagDiff::ROOT, "exe/rigor"),
                                          "check", "--no-cache", "--no-stats", "--format", "json", "lib", chdir: dir)
        expect(status.exitstatus).to eq(0), err
        expect(JSON.parse(out).fetch("diagnostics")).to eq([])

        summary = File.join(dir, "summary.md")
        argv = [RbConfig.ruby, File.join(EngineDiagDiff::ROOT, "tool/engine_diag_diff.rb"),
                "--base", "HEAD", "--head", "HEAD", "--corpus-dir", dir, "--target", "lib",
                "--rule", "call.undefined-method", "--require-base-rows", "1", "--require-rows-in", "lib/:1"]
        out, err, status = Open3.capture3(*argv, "--require-files", "1", "--summary", summary)
        expect(status.exitstatus).to eq(0), "#{out}\n#{err}"
        expect(out).to include("Base 1 row(s), head 1: 0 removed, 0 added.")
        expect(File.read(summary)).to include("Reach before --rule filtering: base 1 row(s), head 1.")

        out, _, status = Open3.capture3(*argv, "--require-files", "2")
        expect([status.exitstatus, out]).to match([1, /the base found 1 file.*the head found 1 file/m])
      end
    end
  end

  describe ".load_adjudication" do
    it "reads an empty list and no file as nothing adjudicated" do
      expect(adjudication).to eq([])
      expect(EngineDiagDiff.load_adjudication(nil)).to eq([])
    end

    it "rejects an unknown verdict, a missing reason and a missing key" do
      good = { "base" => "abc1234", "path" => "a.rb", "line" => 1, "column" => 1, "message" => "m",
               "verdict" => "tp-lost", "reason" => "r" }
      expect { adjudication(good.merge("verdict" => "fine")) }.to raise_error(ArgumentError, /verdict/)
      expect { adjudication(good.merge("reason" => " ")) }.to raise_error(ArgumentError, /reason/)
      expect { adjudication(good.except("line")) }.to raise_error(ArgumentError, /missing line/)
      expect { adjudication(good.except("base")) }.to raise_error(ArgumentError, /missing base/)
    end
  end

  describe ".parse_floor" do
    it "splits PATH:N at the last colon" do
      expect(EngineDiagDiff.parse_floor("spec/survivors/:5")).to eq(["spec/survivors/", 5])
      expect { EngineDiagDiff.parse_floor("spec/survivors") }.to raise_error(ArgumentError, /PATH:N/)
    end
  end

  describe ".resolve_targets" do
    let(:configured) { { "config" => "/c/.rigor.yml", "paths" => ["/c/app", "/c/lib"] } }
    let(:silent) { { "config" => nil, "paths" => [] } }

    it "measures an explicit --target as given, without reading the corpus configuration" do
      expect(EngineDiagDiff.resolve_targets(["lib"], nil)).to eq(targets: ["lib"], source: :explicit)
    end

    it "measures the corpus configuration's paths: when no --target is given" do
      expect(EngineDiagDiff.resolve_targets([], configured))
        .to eq(targets: ["/c/app", "/c/lib"], source: "/c/.rigor.yml")
    end

    it "falls back to lib, and says so, when the configuration names no paths:" do
      expect(EngineDiagDiff.resolve_targets([], silent)).to eq(targets: ["lib"], source: :fallback)
    end

    it "falls back to lib when paths: is declared but empty" do
      expect(EngineDiagDiff.resolve_targets([], configured.merge("paths" => [])))
        .to eq(targets: ["lib"], source: :fallback)
    end

    it "names the source of each target list in its first output line" do
      expect(EngineDiagDiff.describe_targets(targets: ["lib"], source: :explicit))
        .to eq("Measuring targets: lib (--target)")
      expect(EngineDiagDiff.describe_targets(targets: ["lib"], source: :fallback)).to include("falling back to lib")
      expect(EngineDiagDiff.describe_targets(targets: %w[app lib], source: "/c/.rigor.yml"))
        .to eq("Measuring targets: app, lib (no --target; the corpus configuration /c/.rigor.yml paths:)")
    end
  end

  describe "reading the corpus configuration, and a run with no --target" do
    # A tmp corpus with app/ and lib/, and an `outside` sibling of it; `config` is written as .rigor.yml when given.
    def with_corpus(config)
      Dir.mktmpdir do |base|
        corpus = File.join(base, "corpus")
        %w[app lib].each { |dir| FileUtils.mkdir_p(File.join(corpus, dir)) }
        FileUtils.mkdir_p(File.join(base, "outside"))
        File.write(File.join(corpus, ".rigor.yml"), config) if config
        yield base, corpus
      end
    end

    # The materialise step copies this checkout's lib into each engine directory; `plant` replaces the head copy's
    # configuration reader, so a read with the wrong engine gives a different answer.
    def stub_engine_copies(plant: nil)
      allow(EngineAllocAB).to receive(:materialise) do |_rev, dir, paths|
        FileUtils.mkdir_p(dir)
        FileUtils.cp_r(File.join(EngineDiagDiff::ROOT, "lib"), dir) if paths
        File.write(File.join(dir, "lib", "rigor", "configuration.rb"), plant) if plant && dir.end_with?("/head")
      end
    end

    let(:planted_configuration) do
      <<~RUBY
        module Rigor
          class Configuration
            Planted = Struct.new(:paths)
            def self.discover
              ".rigor.yml"
            end
            def self.load_with_includes(_path)
              { "paths" => ["planted"] }
            end
            def self.load(_path)
              Planted.new([File.join(Dir.pwd, "planted")])
            end
          end
        end
      RUBY
    end

    def run_with_no_target(base, corpus)
      summary = File.join(base, "summary.md")
      allow(EngineDiagDiff).to receive(:run_child).and_return({ "rows" => [], "files" => 0 })
      options = EngineDiagDiff.parse_options(["--base", "HEAD", "--head", "HEAD", "--corpus-dir", corpus,
                                              "--summary", summary])
      [options, summary]
    end

    it "reads paths: with the engine's loader: corpus-relative inside the corpus, absolute outside it" do
      with_corpus(nil) do |base, corpus|
        File.write(File.join(corpus, ".rigor.yml"), "paths:\n  - app\n  - #{corpus}/lib\n  - ../outside\n")
        result = EngineDiagDiff.run_corpus_paths(EngineDiagDiff::ROOT, File.realpath(corpus))
        expect(result).to eq("config" => ".rigor.yml",
                             "paths" => ["app", "lib", File.realpath(File.join(base, "outside"))])
      end
    end

    it "keeps a symlinked entry's own name, whether it points inside the corpus or outside it" do
      with_corpus("paths:\n  - sym_in\n  - sym_out\n") do |base, corpus|
        FileUtils.mkdir_p(File.join(corpus, "src", "inside"))
        FileUtils.mkdir_p(File.join(base, "ext"))
        File.symlink("src/inside", File.join(corpus, "sym_in"))
        File.symlink("../ext", File.join(corpus, "sym_out"))
        result = EngineDiagDiff.run_corpus_paths(EngineDiagDiff::ROOT, File.realpath(corpus))
        expect(result.fetch("paths")).to eq(%w[sym_in sym_out])
      end
    end

    it "relativises an entry spelled through a symlink to the corpus root, so the root's real path still matches" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "real", "corpus", "lib"))
        link = File.join(dir, "link")
        File.symlink(File.join(dir, "real"), link)
        File.write(File.join(dir, "real", "corpus", ".rigor.yml"), "paths:\n  - #{link}/corpus/lib\n")
        result = EngineDiagDiff.run_corpus_paths(EngineDiagDiff::ROOT, File.join(link, "corpus"))
        expect(result.fetch("paths")).to eq(["lib"])
      end
    end

    it "names the corpus root itself ., so paths: [.] measures the corpus relatively" do
      with_corpus("paths:\n  - .\n") do |_base, corpus|
        result = EngineDiagDiff.run_corpus_paths(EngineDiagDiff::ROOT, File.realpath(corpus))
        expect(result).to eq("config" => ".rigor.yml", "paths" => ["."])
      end
    end

    it "names the corpus root ., however the entry spells it through a symlinked ancestor" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "real", "corpus", "lib"))
        link = File.join(dir, "link")
        File.symlink(File.join(dir, "real"), link)
        File.write(File.join(dir, "real", "corpus", ".rigor.yml"), "paths:\n  - #{link}/corpus\n")
        result = EngineDiagDiff.run_corpus_paths(EngineDiagDiff::ROOT, File.join(link, "corpus"))
        expect(result.fetch("paths")).to eq(["."])
      end
    end

    it "names no paths when there is no configuration file, or paths: is null" do
      with_corpus(nil) do |_base, corpus|
        expect(EngineDiagDiff.run_corpus_paths(EngineDiagDiff::ROOT, File.realpath(corpus)))
          .to eq("config" => nil, "paths" => [])
      end
      with_corpus("paths:\n") do |_base, corpus|
        expect(EngineDiagDiff.run_corpus_paths(EngineDiagDiff::ROOT, File.realpath(corpus)))
          .to eq("config" => ".rigor.yml", "paths" => [])
      end
    end

    it "falls back to lib, and says so, for a configuration that exists but names no paths:" do
      with_corpus("plugins: []\n") do |base, corpus|
        expect(EngineDiagDiff.run_corpus_paths(EngineDiagDiff::ROOT, File.realpath(corpus)))
          .to eq("config" => ".rigor.yml", "paths" => [])
        stub_engine_copies
        options, = run_with_no_target(base, corpus)
        expect { EngineDiagDiff.run(options) }
          .to output(
            /\AMeasuring targets: lib \(no --target, .*falling back to lib\)$/
          )
          .to_stdout
        expect(EngineDiagDiff).to have_received(:run_child).with(anything, anything, ["lib"]).twice
      end
    end

    it "reads the configuration with the head engine, so a difference planted in that copy shows" do
      with_corpus("paths:\n  - app\n") do |base, corpus|
        stub_engine_copies(plant: planted_configuration)
        options, = run_with_no_target(base, corpus)
        expect { EngineDiagDiff.run(options) }.to output(/\AMeasuring targets: planted \(no --target; /).to_stdout
        expect(EngineDiagDiff).to have_received(:run_child).with(anything, anything, ["planted"]).twice
      end
    end

    it "measures the configured paths, prints them first, and writes them into the summary" do
      with_corpus("paths:\n  - app\n") do |base, corpus|
        stub_engine_copies
        options, summary = run_with_no_target(base, corpus)

        expect { EngineDiagDiff.run(options) }
          .to output(/\AMeasuring targets: app \(no --target; the corpus configuration \.rigor\.yml paths:\)$/)
          .to_stdout
        expect(EngineDiagDiff).to have_received(:run_child).with(anything, anything, ["app"]).twice
        expect(File.read(summary)).to start_with("Measuring targets: app (no --target;")
      end
    end
  end

  describe ".report" do
    let(:entry) do
      { "base" => "abc1234def", "path" => "a.rb", "line" => 1, "column" => 1, "message" => "m",
        "verdict" => "fp-silenced", "reason" => "r" }
    end

    def report(base, head, entries: [], **)
      EngineDiagDiff.report(base_rows: base, head_rows: head, rule: "call.wrong-arity", entries: entries,
                            base_sha: "abc1234def5678", **)
    end

    it "passes an unchanged corpus" do
      expect(report([row(1)], [row(1)])).to include(ok: true)
    end

    it "reports reach before rule filtering, separately from the compared rows" do
      base = [row(1), row(2, rule: "call.undefined-method")]
      head = [*base, row(3, rule: "call.undefined-method")]
      result = report(base, head)
      expect(result[:ok]).to be(true)
      expect(result[:text]).to include("Reach before --rule filtering: base 2 row(s), head 3.",
                                       "Base 1 row(s), head 1: 0 removed, 0 added.")
      unfiltered = EngineDiagDiff.report(base_rows: base, head_rows: head, rule: nil, entries: [], base_sha: "abc")
      expect(unfiltered[:text]).not_to include("Reach before --rule filtering")
    end

    it "warns on empty reach without changing the verdict or mistaking a rule filter for empty reach" do
      result = report([], [])
      expect(result[:ok]).to be(true)
      expect(result[:text]).to include("the base yielded no diagnostic rows before --rule filtering",
                                       "the head yielded no diagnostic rows before --rule filtering")
      other = row(1, rule: "call.undefined-method")
      expect(report([other], [other])[:text]).not_to include("**WARNING:**")
    end

    it "fails a removed row nobody adjudicated, and passes it once adjudicated" do
      failing = report([row(1)], [])
      expect(failing[:ok]).to be(false)
      expect(failing[:text]).to include("Removed, NOT adjudicated", "a.rb:1:1")

      passing = report([row(1)], [], entries: [entry])
      expect(passing[:ok]).to be(true)
      expect(passing[:text]).to include("1 fp-silenced, 0 tp-lost")
    end

    it "fails an added row nobody named, and passes it once a named-mechanism entry lists it" do
      failing = report([row(1)], [row(1), row(2)])
      expect(failing[:ok]).to be(false)
      expect(failing[:text]).to include("Added, NOT adjudicated", "a.rb:2:1")

      named = entry.merge("line" => 2, "verdict" => "named-mechanism")
      passing = report([row(1)], [row(1), row(2)], entries: [named])
      expect(passing[:ok]).to be(true)
      expect(passing[:text]).to include("Added, adjudicated", "1 named-mechanism")
    end

    it "does not take a removal verdict for an added row, nor the reverse" do
      expect(report([row(1)], [row(1), row(2)], entries: [entry.merge("line" => 2)])[:ok]).to be(false)
      expect(report([row(1)], [], entries: [entry.merge("verdict" => "named-mechanism")])[:ok]).to be(false)
    end

    it "fails an adjudication entry that matches no removed or added row" do
      stale = report([row(1)], [row(1)], entries: [entry])
      expect(stale[:ok]).to be(false)
      expect(stale[:text]).to include("Stale adjudication entries", "match no removed or added row")
    end

    it "ignores rows of other rules" do
      other = row(1, rule: "call.undefined-method")
      expect(report([other], [])).to include(ok: true)
    end

    it "counts a per-path floor over only the rows under that path" do
      rows = [row(1, path: "fx/survivors/a.rb"), row(2, path: "fx/silenced.rb"), row(3, path: "fx/silenced.rb")]
      expect(report(rows, rows, floors: [["fx/survivors/", 1]])[:ok]).to be(true)
      failing = report(rows, rows, floors: [["fx/survivors/", 2]])
      expect(failing[:ok]).to be(false)
      expect(failing[:text]).to include("1 call.wrong-arity row(s) under fx/survivors/")
    end

    it "holds a per-path floor in the head too, so a survivor cannot be silenced" do
      rows = [row(1, path: "fx/survivors/a.rb"), row(2, path: "fx/survivors/b.rb")]
      failing = report(rows, [rows.first], floors: [["fx/survivors/", 2]])
      expect(failing[:ok]).to be(false)
      expect(failing[:text]).to include("the head has 1 call.wrong-arity row(s) under fx/survivors/")
    end

    it "fails an adjudication entry under a floored path, whatever its verdict or base" do
      rows = [row(1, path: "fx/survivors/a.rb")]
      lost = entry.merge("path" => "fx/survivors/a.rb", "verdict" => "tp-lost")
      result = report(rows, [], entries: [lost], floors: [["fx/survivors/", 1]])
      expect(result[:ok]).to be(false)
      expect(result[:text]).to include("under a floored path")
      other_base = lost.merge("base" => "9999999")
      expect(report(rows, rows, entries: [other_base], floors: [["fx/survivors/", 1]])[:ok]).to be(false)
    end

    it "ignores, without failing, an entry written against another base" do
      other = entry.merge("base" => "9999999")
      result = report([row(1)], [row(1)], entries: [other])
      expect(result[:ok]).to be(true)
      expect(result[:text]).to include("Adjudication entries ignored (other base)")
    end

    it "does not let an entry for another base adjudicate a difference" do
      expect(report([row(1)], [], entries: [entry.merge("base" => "9999999")])[:ok]).to be(false)
    end

    it "takes an abbreviated base only from seven characters" do
      expect(report([row(1)], [], entries: [entry.merge("base" => "abc1234")])[:ok]).to be(true)
      expect(report([row(1)], [], entries: [entry.merge("base" => "abc12")])[:ok]).to be(false)
    end

    it "prints the merge base to use" do
      expect(report([row(1)], [row(1)])[:text]).to include("`abc1234def5678`")
    end

    it "fails when the base has fewer rows than required, so an empty corpus cannot pass" do
      expect(report([], [], require_base_rows: 3)[:ok]).to be(false)
      expect(report([row(1), row(2), row(3)], [row(1), row(2), row(3)], require_base_rows: 3)[:ok]).to be(true)
    end
  end

  describe ".advisory_report" do
    def advisory_report(base, head, **)
      EngineDiagDiff.advisory_report(base_rows: base, head_rows: head, rule: nil, base_sha: "abc1234def5678", **)
    end

    it "lists added and removed rows, warns with the counts, and passes" do
      result = advisory_report([row(1), row(2)], [row(2), row(3), row(4)])
      expect(result[:ok]).to be(true)
      expect(result[:text]).to include("1 removed, 2 added", "- a.rb:1:1 [call.wrong-arity] m",
                                       "- a.rb:3:1 [call.wrong-arity] m")
      expect(result[:text]).not_to include("a.rb:2:1", "FAILED")
      expect(result[:warning]).to start_with("::warning title=Mastodon diagnostics::This PR adds 2 and removes 1 ")
    end

    it "sees a row that replaces another, which leaves the count as it was" do
      expect(advisory_report([row(1)], [row(2)])[:warning]).to include("adds 1 and removes 1")
    end

    it "does not warn when nothing changed" do
      expect(advisory_report([row(1)], [row(1)])).to include(ok: true, warning: nil)
    end

    it "fails an unmet floor, so a corpus that reports nothing cannot pass" do
      result = advisory_report([], [], require_base_rows: 1)
      expect(result[:ok]).to be(false)
      expect(result[:text]).to include("**FAILED:** the base has 0 diagnostic row(s)")
    end

    it "caps a long section and says how many rows it left out" do
      text = advisory_report([row(0)], (0..(EngineDiagDiff::ADVISORY_ROW_LIMIT + 2)).map { |line| row(line) })[:text]
      expect(text.lines.count { |line| line.start_with?("- a.rb") }).to eq(EngineDiagDiff::ADVISORY_ROW_LIMIT)
      expect(text).to include("… and 2 more")
    end
  end

  describe "--advisory" do
    it "runs neither engine when the engine trees are identical, and says so in the summary" do
      Dir.mktmpdir do |dir|
        summary = File.join(dir, "summary.md")
        allow(EngineDiagDiff).to receive(:run_child)
        options = EngineDiagDiff.parse_options(["--advisory", "--base", "HEAD", "--head", "HEAD", "--summary", summary])
        status = nil
        expect { status = EngineDiagDiff.run(options) }.to output(/engine is unchanged/).to_stdout
        expect([status, File.read(summary)]).to match([0, /engine is unchanged/])
        expect(EngineDiagDiff).not_to have_received(:run_child)
      end
    end

    # `run` with both engines stubbed: the exit status, what it printed, and the summary it wrote.
    def run_stubbed(*extra, base: [row(1)], head: [row(2)], files: [5, 5])
      allow(EngineAllocAB).to receive_messages(materialise: nil, git: "abc1234def5678\n")
      allow(EngineDiagDiff).to receive(:same_engine?).and_return(false)
      allow(EngineDiagDiff).to receive(:run_child)
        .and_return({ "rows" => base, "files" => files[0] }, { "rows" => head, "files" => files[1] })
      Dir.mktmpdir do |dir|
        summary = File.join(dir, "summary.md")
        argv = ["--base", "b", "--head", "h", "--corpus-dir", dir, "--target", "app", "--summary", summary, *extra]
        out = StringIO.new
        allow($stdout).to receive(:write) { |*text| out.write(*text) }
        [EngineDiagDiff.run(EngineDiagDiff.parse_options(argv)), out.string, File.read(summary)]
      end
    end

    it "exits 0 on a difference that fails without it, and prints the annotation the landing script holds on" do
      status, printed, = run_stubbed("--advisory")
      expect(status).to eq(0)
      expect(printed.lines).to include(start_with("::warning title=Mastodon diagnostics::This PR adds 1 and removes 1"))
      expect(run_stubbed.first).to eq(1)
    end

    it "fails either engine that found fewer files than required, whatever rows it reports" do
      [[4, 5], [5, 4]].zip(%w[base head]) do |files, side|
        status, printed, summary = run_stubbed("--advisory", "--require-files", "5", head: [row(1)], files: files)
        expect(status).to eq(1)
        expect([printed, summary]).to all(include("**FAILED:** the #{side} found 4 file(s) to analyse"))
      end
      expect(run_stubbed("--advisory", "--require-files", "5").first).to eq(0)
    end

    it "holds the row floors it is given, with and without --advisory" do
      [["--advisory"], []].product([%w[--require-base-rows 2], %w[--require-rows-in b.rb:1]]) do |mode, floor|
        expect(run_stubbed(*mode, *floor, head: [row(1)]).first).to eq(1)
      end
    end

    it "prints every row to the log and caps the summary" do
      rows = (1..(EngineDiagDiff::ADVISORY_ROW_LIMIT + 3)).map { |line| row(line) }
      _, printed, summary = run_stubbed("--advisory", base: [], head: rows)
      expect(printed.scan(/^- a\.rb/).size).to eq(rows.size)
      expect(summary).to include("… and 3 more")
    end

    it "refuses an adjudication file, which it would ignore" do
      expect { EngineDiagDiff.parse_options(%w[--advisory --base b --head h --adjudication f.yml]) }
        .to raise_error(SystemExit).and output(/takes no --adjudication/).to_stderr
    end
  end

  describe ".same_engine?" do
    it "is false for a change under any engine path, and true for one outside them" do
      Dir.mktmpdir do |dir|
        git = lambda do |*args|
          out, status = Open3.capture2("git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.com",
                                       "-c", "commit.gpgsign=false", *args)
          raise "git #{args.first} failed" unless status.success?

          out.strip
        end
        git.call("init", "-q")
        stub_const("EngineDiagDiff::ROOT", dir)
        commits = %w[docs lib data plugins docs].each_with_index.map do |path, index|
          FileUtils.mkdir_p(File.join(dir, path))
          File.write(File.join(dir, path, "f"), index.to_s)
          git.call("add", ".")
          git.call("commit", "-q", "--no-verify", "-m", path)
          git.call("rev-parse", "HEAD")
        end
        expect(commits.each_cons(2).map { |base, head| EngineDiagDiff.same_engine?(base, head) })
          .to eq([false, false, false, true])
        expect(EngineDiagDiff.same_engine?(commits.first, "nosuchrev")).to be(false)
      end
    end
  end
end
