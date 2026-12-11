# frozen_string_literal: true

require "fileutils"
require "json"
require "stringio"
require "tmpdir"

RSpec.describe Rigor::CLI, :neutral_cwd do
  def run_cli(*argv)
    out = StringIO.new
    err = StringIO.new
    status = described_class.start(argv, out: out, err: err)

    [status, out.string, err.string]
  end

  it "prints the version" do
    status, out, err = run_cli("version")

    expect(status).to eq(0)
    expect(out).to eq("rigor #{Rigor::VERSION}\n")
    expect(err).to eq("")
  end

  it "lists type-of in the help text" do
    status, out, _err = run_cli("help")

    expect(status).to eq(0)
    expect(out).to include("type-of")
  end

  # `baseline` and `unused` were both dispatchable, documented in the manual, and absent from this
  # list — nothing compared the two, so `rigor help` answered for 23 of the 25 verbs.
  it "documents every dispatchable verb in the help text" do
    _status, out, _err = run_cli("help")

    undocumented = described_class::Catalogue.names.reject do |verb|
      out.lines.any? { |line| line.match?(/\A {2}#{Regexp.escape(verb)}\s/) }
    end

    expect(undocumented).to be_empty
  end

  # Issue #3712 — a discovery pre-pass failure surfaces as a run-level internal-error row and a
  # non-zero exit under `--fail-on=error`, not a silently degraded index.
  it "exits non-zero under --fail-on=error when discovery fails" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "a.rb"), "class A\n  def b = 1\nend\n")
      File.write(File.join(dir, ".rigor.yml"), "paths: [.]\n")
      allow(Rigor::Inference::ScopeIndexer).to receive(:discovered_project_index_for_paths)
        .and_raise(TypeError, "discovery boom")

      status, out, _err = Dir.chdir(dir) { run_cli("check", "--fail-on=error", "--no-stats", ".") }

      expect(status).to eq(1)
      expect(out).to include("internal analyzer error")
      expect(out).to include("discovery boom")
    end
  end

  # `run` shifts the verb off `@argv` before dispatch, so a handler that slices again drops its
  # first real argument — and, with no arguments at all, hands `nil` to a command that iterates it.
  describe "playground argument forwarding" do
    let(:playground_command) do
      Class.new do
        class << self
          attr_accessor :received
        end

        def initialize(argv, _out, _err)
          self.class.received = argv
        end

        def run = 0
      end
    end

    def run_playground(*argv)
      cli = described_class.new(["playground", *argv], out: StringIO.new, err: StringIO.new)
      allow(cli).to receive(:require).with("rigor/playground").and_return(true)
      stub_const("Rigor::CLI::PlaygroundCommand", playground_command)
      cli.run
      playground_command.received
    end

    it "forwards every argument" do
      expect(run_playground("--port=4000", "--no-open")).to eq(["--port=4000", "--no-open"])
    end

    it "forwards an empty list rather than nil when invoked bare" do
      expect(run_playground).to eq([])
    end
  end

  it "reports unknown commands as usage errors" do
    status, _out, err = run_cli("nope")

    expect(status).to eq(Rigor::CLI::EXIT_USAGE)
    expect(err).to include("Unknown command: nope")
  end

  # The deadline makes the decision command-independent — a run that finishes inside the window never
  # pays JIT compile — so dispatch arms it for EVERY command. `rigor effects` cold over Mastodon ran
  # its whole 21 s interpreted while the same analysis under `check` (which armed the deadline) took
  # 14.8 s; pinning the arm at the dispatch seam is what keeps the next command from repeating that.
  describe "deferred YJIT" do
    before { require "rigor/runtime/jit" }

    describe "the arm at the dispatch seam" do
      before { allow(Rigor::Runtime::Jit).to receive(:enable_after) }

      it "arms the deadline for a dispatched command" do
        run_cli("effects", "--help")

        expect(Rigor::Runtime::Jit).to have_received(:enable_after)
          .with(Rigor::Runtime::Jit.deadline_seconds)
      end

      it "leaves the trivial built-ins unarmed" do
        run_cli("version")

        expect(Rigor::Runtime::Jit).not_to have_received(:enable_after)
      end
    end

    # The other half of the arm, and the half that is a SUITE invariant rather than a product one: because dispatch
    # arms unconditionally, an unpinned suite leaves one real sleeper thread behind per in-process CLI invocation, and
    # a sleeper waking inside `jit_spec`'s process-wide `RubyVM::YJIT` stub inflated its single-call assertion to three
    # on CI. `spec_helper` pins `RIGOR_DISABLE_YJIT=1` so the arm allocates nothing; this example is what fails if that
    # pin is dropped, instead of the flake coming back somewhere unrelated. `jit_spec` clears the switch per example,
    # so the real thread behaviour is still covered there.
    it "spawns no real deadline thread, because the suite pins the opt-out" do
      expect(Rigor::Runtime::Jit).to be_disabled
      expect(Rigor::Runtime::Jit.enable_after(0.01)).to be_nil
    end
  end

  # #433 — a mistake in `.rigor.yml` used to abort with an uncaught exception and a ~30-frame backtrace
  # naming a file inside `lib/rigor/`, which reads as a crash rather than as "fix this key". The message
  # was always right; only its delivery was not. These examples assert what the user SEES — the rendered
  # line — because the exception class is an implementation detail of where the check happens to live.
  describe "a configuration mistake" do
    # Every example writes its own `.rigor.yml` over one trivial file, so the run reaches configuration
    # handling and nothing else.
    def in_project(config, &)
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "a.rb"), "class A\n  def b = 1\nend\n")
        File.write(File.join(dir, ".rigor.yml"), config)
        Dir.chdir(dir, &)
      end
    end

    # `EntryPoints` is a process-global registry, and these examples care about exactly what it holds.
    around do |example|
      Rigor::Effects::EntryPoints.reset!
      example.run
      Rigor::Effects::EntryPoints.reset!
    end

    it "renders an unregistered reach: preset as one rigor: line naming the presets this project has" do
      Rigor::Effects::EntryPoints.register("rails-controllers", ["app/controllers/**/*.rb"])
      Rigor::Effects::EntryPoints.register("rails-mailers", ["app/mailers/**/*.rb"])

      status, _out, err = in_project("paths: [.]\neffects:\n  snapshot:\n    reach: [rails]\n") do
        run_cli("effects", "update")
      end

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err.lines.size).to eq(1)
      expect(err).to start_with("rigor: ")
      expect(err).to include('effects.snapshot.reach names no registered entry-point preset: "rails"',
                             "presets registered in this project: rails-controllers, rails-mailers")
      expect(err).not_to include("lib/rigor/")
    end

    it "tells a project with no preset-registering plugin how a preset comes to exist" do
      status, _out, err = in_project("paths: [.]\neffects:\n  snapshot:\n    reach: [rails]\n") do
        run_cli("effects", "update")
      end

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err).to include("no plugin in this project registers an entry-point preset",
                             "listing that plugin under `plugins:`")
    end

    it "renders a malformed effects.attribution: key as one rigor: line naming the key" do
      config = "paths: [.]\neffects:\n  attribution:\n    \"Net::HTTP get\": [io.network.http]\n"
      status, _out, err = in_project(config) { run_cli("effects", "update") }

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err.lines.size).to eq(1)
      expect(err).to eq("rigor: effects.attribution key is not a method key " \
                        "(`Owner#method` / `Owner.method`): \"Net::HTTP get\"\n")
    end

    # The two the issue named are not special: every tier-2 value `Configuration` cannot proceed on now
    # arrives the same way, on every command that loads a configuration.
    it "renders the sibling effects: keys and a non-effects key the same way" do
      cases = {
        "paths: [.]\neffects:\n  tolerated: [\"not a label\"]\n" =>
          "rigor: effects.tolerated is not a well-formed effect label: \"not a label\"\n",
        "paths: [.]\neffects:\n  labels: [\"Bad Label\"]\n" =>
          "rigor: effects.labels is not a well-formed effect label: \"Bad Label\"\n",
        "paths: [.]\neffects:\n  envelopes:\n    - match: \"*.rb\"\n" =>
          "rigor: effects.envelopes[0] has no `effect:` bound (write `effect: []` for the empty envelope)\n",
        "paths: [.]\ntarget_ruby: nope\n" =>
          "rigor: target_ruby must be a version (e.g. \"3.4\", \"4.0\", \"3.4.0\") or \"latest\", got \"nope\"\n"
      }

      cases.each do |config, expected|
        status, _out, err = in_project(config) { run_cli("check", ".") }

        expect(status).to eq(Rigor::CLI::EXIT_USAGE)
        expect(err).to eq(expected)
      end
    end

    # A typo in the file the user is about to be told to fix used to escape as a `Psych::SyntaxError`
    # backtrace naming a file inside Ruby's stdlib, which points nowhere useful at all.
    it "renders a syntax error in .rigor.yml at the position that caused it" do
      status, _out, err = in_project("paths: [.\neffects: {}\n") { run_cli("check", ".") }

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err.lines.size).to eq(1)
      expect(err).to start_with("rigor: ")
      expect(err).to match(/\.rigor\.yml:\d+:\d+: not valid YAML: /)
      expect(err).not_to include("psych")
    end

    # Issue #1895 — a `dependencies.source_inference:` entry that is not a mapping (a bare gem name, a number, an
    # empty item) used to escape as an uncaught `ArgumentError` backtrace.
    it "renders a non-mapping dependencies.source_inference entry as one rigor: line" do
      { "no-such-gem-xyz" => '"no-such-gem-xyz"', "42" => "42", "~" => "nil" }.each do |entry, shown|
        config = "paths: [.]\ndependencies:\n  source_inference: [#{entry}]\n"
        status, _out, err = in_project(config) { run_cli("check", ".") }

        expect(status).to eq(Rigor::CLI::EXIT_USAGE)
        expect(err).to eq("rigor: dependencies.source_inference[] entry must be a Hash, got #{shown}\n")
      end
    end

    # A `mode:` or `budget_overrun_strategy:` that is not a String used to escape as a `NoMethodError` from `#to_sym`.
    it "renders a non-String dependencies mode and budget_overrun_strategy as one rigor: line" do
      {
        "  source_inference: [{ gem: x, mode: 5 }]\n" =>
          "rigor: dependencies.source_inference[].mode must be one of [:disabled, :when_missing, :full], got 5\n",
        "  source_inference: [{ gem: x, mode: [a] }]\n" =>
          "rigor: dependencies.source_inference[].mode must be one of [:disabled, :when_missing, :full], " \
          "got [\"a\"]\n",
        "  budget_overrun_strategy: 5\n" =>
          "rigor: dependencies.budget_overrun_strategy must be one of " \
          "#{Rigor::Configuration::Dependencies::VALID_BUDGET_OVERRUN_STRATEGIES.inspect}, got 5\n"
      }.each do |entry, expected|
        status, _out, err = in_project("paths: [.]\ndependencies:\n#{entry}") { run_cli("check", ".") }

        expect(status).to eq(Rigor::CLI::EXIT_USAGE)
        expect(err).to eq(expected)
      end
    end
  end

  # ADR-46 — the incremental-analysis acceptance gate.
  describe "check --verify-incremental" do
    it "reports OK and exits 0 when incremental matches a full run" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, ".rigor.yml"), "severity_profile: balanced\n")
        # One file carries a diagnostic so the merge moves real data; the other is plain, so the cache-serving path is
        # exercised too.
        File.write(File.join(dir, "a.rb"), <<~RUBY)
          class Base
            def greet
              "hi"
            end
          end

          class Sub < Base
            private

            def greet
              "hello"
            end
          end
        RUBY
        File.write(File.join(dir, "b.rb"), "class Plain\n  def ok\n    1\n  end\nend\n")

        status, out, _err = run_cli(
          "check", "--verify-incremental", "--no-stats",
          "--config", File.join(dir, ".rigor.yml"), dir
        )

        expect(status).to eq(0)
        expect(out).to include("--verify-incremental OK")
      end
    end

    # Issue #799 — the replica normalises rows by position, and only one side of the comparison reads the
    # RBS environment back out of the ADR-54 cache. An unsatisfied `conforms-to` is the row positioned at
    # the `%a{...}` the author wrote, so while the cache dropped an annotation's position this failed on
    # every project carrying one: identical message, identical file, one row at `6:1` and one at `1:1`.
    it "reports OK when the only diagnostic is positioned at a signature file's conforms-to directive" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "sig"))
        File.write(File.join(dir, ".rigor.yml"), "signature_paths:\n  - #{File.join(dir, 'sig')}\n")
        File.write(File.join(dir, "sig", "widget.rbs"), <<~RBS)
          interface _Drawable
            def draw: () -> String
          end

          %a{rigor:v1:conforms-to _Drawable}
          class Widget
            def name: () -> String
          end
        RBS
        File.write(File.join(dir, "widget.rb"), "class Widget\n  def name\n    \"widget\"\n  end\nend\n")

        # Warm `.rigor/cache` first: the environment has to come BACK out of the store for this to be the
        # comparison the issue reports, and a store memoises what it computed for the rest of its own life.
        run_cli("check", "--no-stats", "--config", File.join(dir, ".rigor.yml"), dir)

        status, out, _err = run_cli(
          "check", "--verify-incremental", "--no-stats",
          "--config", File.join(dir, ".rigor.yml"), dir
        )

        expect(out).to include("--verify-incremental OK")
        expect(status).to eq(0)
      end
    end
  end

  # Issue #1542 — the gate compared the two runs as sorted sets, so a recheck that listed the same rows in a different
  # order passed. The order is compared too and reported as its own failure. The reordering is injected by wrapping
  # the incremental result: a real recheck lists its rows in the full run's order today.
  describe "check --verify-incremental diagnostic order" do
    # Two files, each with diagnostics: the gate's even-index subset re-analyzes the first and serves the second from
    # the cache, so the comparison covers both the subset path and the cache-served path.
    def write_multi_diagnostic_project(dir)
      File.write(File.join(dir, ".rigor.yml"), "severity_profile: balanced\n")
      File.write(File.join(dir, "a.rb"), "x = \"hello\"\nx.no_such_method_here\nx.also_missing_here\n")
      File.write(File.join(dir, "b.rb"), "y = 2\ny.other_missing_here\n")
    end

    # Every session the gate builds answers `reanalyze_subset` through the block, which sees the rows the real
    # recheck produced and returns the rows the gate is to compare.
    def wrap_reanalyze_subset(&transform)
      allow(Rigor::Analysis::IncrementalSession).to receive(:new).and_wrap_original do |original, *args, **kwargs|
        original.call(*args, **kwargs).tap do |session|
          allow(session).to receive(:reanalyze_subset).and_wrap_original do |method, *method_args|
            transform.call(method.call(*method_args))
          end
        end
      end
    end

    it "reports OK when the incremental and full runs agree on both set and order" do
      Dir.mktmpdir do |dir|
        write_multi_diagnostic_project(dir)

        status, out, err = run_cli(
          "check", "--verify-incremental", "--no-stats",
          "--config", File.join(dir, ".rigor.yml"), dir
        )

        expect(err).not_to include("different order")
        expect(out).to include("--verify-incremental OK")
        expect(out).to include("1/2 files re-analyzed, rest from cache")
        expect(status).to eq(0)
      end
    end

    it "keeps the set-mismatch failure when the incremental run is missing a diagnostic" do
      Dir.mktmpdir do |dir|
        write_multi_diagnostic_project(dir)
        wrap_reanalyze_subset { |diagnostics| diagnostics.drop(1) }

        status, _out, err = run_cli(
          "check", "--verify-incremental", "--no-stats",
          "--config", File.join(dir, ".rigor.yml"), dir
        )

        expect(status).to eq(1)
        expect(err).to include("--verify-incremental FAILED — incremental and full diagnostics differ.")
        expect(err).not_to include("different order")
      end
    end

    it "fails with the order message when the incremental run lists the same diagnostics in another order" do
      Dir.mktmpdir do |dir|
        write_multi_diagnostic_project(dir)
        wrap_reanalyze_subset(&:reverse)

        status, _out, err = run_cli(
          "check", "--verify-incremental", "--no-stats",
          "--config", File.join(dir, ".rigor.yml"), dir
        )

        expect(status).to eq(1)
        expect(err).to include("--verify-incremental FAILED — same set, different order.")
        expect(err).to include("first divergence at index 0")
        expect(err).not_to include("incremental and full diagnostics differ")
      end
    end

    # A duplicated row is a multiplicity difference: the set report, with the extra copy on the incremental side, never
    # a 0/0 report and never the order report.
    it "reports a duplicated row as a set mismatch with its multiplicity" do
      Dir.mktmpdir do |dir|
        write_multi_diagnostic_project(dir)
        wrap_reanalyze_subset { |diagnostics| diagnostics + diagnostics.first(1) }

        status, _out, err = run_cli(
          "check", "--verify-incremental", "--no-stats",
          "--config", File.join(dir, ".rigor.yml"), dir
        )

        expect(status).to eq(1)
        expect(err).to include("--verify-incremental FAILED — incremental and full diagnostics differ.")
        expect(err).to include("incremental-only: 1, full-only: 0")
        expect(err).not_to include("different order")
      end
    end

    # Rows that tie on path, line, column, rule and message but differ in severity are not the same row: the set
    # report names one row on each side rather than printing 0/0.
    it "reports a tie that differs in severity as a set mismatch, not a 0/0 one" do
      Dir.mktmpdir do |dir|
        write_multi_diagnostic_project(dir)
        wrap_reanalyze_subset do |diagnostics|
          first = diagnostics.first.to_h
          severity = first["severity"] == "info" ? "warning" : "info"
          tied = Object.new
          tied.define_singleton_method(:to_h) { first.merge("severity" => severity) }
          [tied, *diagnostics.drop(1)]
        end

        status, _out, err = run_cli(
          "check", "--verify-incremental", "--no-stats",
          "--config", File.join(dir, ".rigor.yml"), dir
        )

        expect(status).to eq(1)
        expect(err).to include("--verify-incremental FAILED — incremental and full diagnostics differ.")
        expect(err).to include("incremental-only: 1, full-only: 1")
        expect(err).not_to include("different order")
      end
    end

    # #1977 — a root's path-error row (`not a Ruby file`, `no such file or directory`) is one of the rows compared,
    # so an incremental side that drops it fails the gate. The gate replays no edit (#1967), so it agrees on a tree
    # whose root changed kind after a cached run; the warm-against-cold specs in `incremental_run_slot_spec.rb`
    # pin that.
    context "with an analysis root that is not a Ruby file" do
      def run_with_file_root(dir)
        write_multi_diagnostic_project(dir)
        File.write(File.join(dir, "x"), "")
        run_cli("check", "--verify-incremental", "--no-stats", "--config", File.join(dir, ".rigor.yml"),
                dir, File.join(dir, "x"))
      end

      def path_error?(row) = row.to_h["message"].to_s.start_with?("not a Ruby file")

      it "counts the root's path-error row among the rows that agree" do
        Dir.mktmpdir do |dir|
          rows = nil
          wrap_reanalyze_subset { |diagnostics| rows = diagnostics }
          status, out, = run_with_file_root(dir)

          expect(rows.count { |row| path_error?(row) }).to eq(1)
          expect(out).to include("--verify-incremental OK")
          expect(status).to eq(0)
        end
      end

      it "fails when the incremental side is missing the root's path-error row" do
        Dir.mktmpdir do |dir|
          wrap_reanalyze_subset { |diagnostics| diagnostics.reject { |row| path_error?(row) } }
          status, _out, err = run_with_file_root(dir)

          expect(status).to eq(1)
          expect(err).to include("--verify-incremental FAILED — incremental and full diagnostics differ.")
          expect(err).to include("incremental-only: 0, full-only: 1")
          expect(err).to include("not a Ruby file")
        end
      end
    end
  end

  describe "check --incremental" do
    it "is cold on the first run and warm on the second, with identical diagnostics" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, ".rigor.yml"),
                   "severity_profile: balanced\ncache_path: #{File.join(dir, '.cache')}\n")
        File.write(File.join(dir, "a.rb"), <<~RUBY)
          class Base
            def greet
              "hi"
            end
          end

          class Sub < Base
            private

            def greet
              "hello"
            end
          end
        RUBY

        args = ["check", "--incremental", "--no-stats", "--config", File.join(dir, ".rigor.yml"), dir]
        status1, out1, err1 = run_cli(*args)
        status2, out2, err2 = run_cli(*args)

        expect([status1, status2]).to eq([0, 0]) # warnings-only run still succeeds
        expect(err1).to include("--incremental cold")
        expect(err2).to include("--incremental warm")
        # The diagnostic is reported identically cold and warm.
        expect(out1).to include("visibility of `greet'")
        expect(out2).to eq(out1)
      end
    end

    context "with --explain (#1533)" do
      def explain_project(dir)
        File.write(File.join(dir, ".rigor.yml"),
                   "severity_profile: balanced\ncache:\n  path: #{File.join(dir, '.cache')}\n")
        # `BEGIN { ... }` is a node the engine does not recognise: a stable explain-row trigger.
        File.write(File.join(dir, "a.rb"), "BEGIN { 1 }\n")
        ["check", "--no-stats", "--config", File.join(dir, ".rigor.yml"), dir]
      end

      it "prints the explain rows a plain --explain run prints" do
        Dir.mktmpdir do |dir|
          base = explain_project(dir)
          plain = run_cli(*base, "--explain")[1]
          expect(plain).to include("fail-soft fallback")

          _status, out, err = run_cli(*base, "--incremental", "--explain")
          expect(err).to include("--incremental cold")
          expect(out).to eq(plain)
          # Warm: the snapshot written WITH the flag serves the same rows again.
          _status, out, err = run_cli(*base, "--incremental", "--explain")
          expect(err).to include("--incremental warm")
          expect(out).to eq(plain)
        end
      end

      it "does not serve a snapshot primed without --explain to a run with it" do
        Dir.mktmpdir do |dir|
          base = explain_project(dir)
          _status, out, = run_cli(*base, "--incremental")
          expect(out).not_to include("fail-soft fallback")

          _status, out, err = run_cli(*base, "--incremental", "--explain")
          expect(err).to include("--incremental cold")
          expect(out).to include("fail-soft fallback")
        end
      end

      it "does not serve explain rows to a later run without the flag" do
        Dir.mktmpdir do |dir|
          base = explain_project(dir)
          run_cli(*base, "--incremental", "--explain")
          run_cli(*base, "--incremental", "--explain")

          _status, out, err = run_cli(*base, "--incremental")
          expect(err).to include("--incremental cold")
          expect(out).not_to include("fail-soft fallback")
          _status, out, err = run_cli(*base, "--incremental")
          expect(err).to include("--incremental warm")
          expect(out).not_to include("fail-soft fallback")
        end
      end

      # #1867 — one snapshot file per fingerprint mode, so an occasional --explain run does not evict the
      # warm plain snapshot (and the reverse).
      it "keeps the plain snapshot warm across an --explain run and an edit" do
        Dir.mktmpdir do |dir|
          base = explain_project(dir)
          run_cli(*base, "--incremental")
          expect(run_cli(*base, "--incremental")[2]).to include("--incremental warm")
          run_cli(*base, "--incremental", "--explain")
          File.write(File.join(dir, "a.rb"), "BEGIN { 2 }\n")

          _status, out, err = run_cli(*base, "--incremental")
          expect(err).to include("--incremental warm")
          expect(out).not_to include("fail-soft fallback")
        end
      end

      it "keeps each mode warm when the flag alternates, and re-analyses an edit under --explain" do
        Dir.mktmpdir do |dir|
          base = explain_project(dir)
          run_cli(*base, "--incremental")
          run_cli(*base, "--incremental", "--explain")
          # Each run follows an edit, so the run-result slot cannot serve it: the full path must read its snapshot.
          2.times do |round|
            File.write(File.join(dir, "a.rb"), "BEGIN { #{round + 10} }\n")
            expect(run_cli(*base, "--incremental")[2]).to include("--incremental warm")
            File.write(File.join(dir, "a.rb"), "BEGIN { #{round + 20} }\n")
            expect(run_cli(*base, "--incremental", "--explain")[2]).to include("--incremental warm")
          end
          File.write(File.join(dir, "a.rb"), "BEGIN { 2 }\nBEGIN { 3 }\n")
          _status, out, err = run_cli(*base, "--incremental", "--explain")
          expect(err).to include("--incremental warm")
          expect(out.scan("fail-soft fallback").size).to eq(2)
        end
      end

      it "writes the plain snapshot where it always has and the explain one beside it" do
        Dir.mktmpdir do |dir|
          base = explain_project(dir)
          run_cli(*base, "--incremental")
          run_cli(*base, "--incremental", "--explain")
          incremental = File.join(dir, ".cache", "incremental")
          expect(File).to exist(File.join(incremental, "snapshot.bin"))
          expect(File).to exist(File.join(incremental, Rigor::Cache::IncrementalSnapshot.file_name(explain: true)))
          expect(Dir.children(incremental).grep(/\Asnapshot.*\.bin\z/).size).to eq(2)
        end
      end
    end

    it "does not reuse the snapshot when only a bundler.lockfile: at a non-default path changes" do
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do
          File.write(".rigor.yml",
                     "severity_profile: balanced\ncache:\n  path: .cache\nbundler:\n  lockfile: deps/my.lock\n")
          FileUtils.mkdir_p("deps")
          File.write("deps/my.lock", "GEM\n  specs:\n")
          File.write("a.rb", "class A\n  def x = 1\nend\n")
          args = ["check", "--incremental", "--no-stats", "--config", ".rigor.yml", "."]

          expect(run_cli(*args)[2]).to include("--incremental cold")
          expect(run_cli(*args)[2]).to include("--incremental warm")

          File.write("deps/my.lock", "GEM\n  remote: https://rubygems.org/\n  specs:\n")
          expect(run_cli(*args)[2]).to include("--incremental cold")
        end
      end
    end

    it "--no-cache analyses every file and leaves the snapshot untouched, so a later plain run still reuses it" do
      Dir.mktmpdir do |dir|
        cache = File.join(dir, ".cache")
        File.write(File.join(dir, ".rigor.yml"), "severity_profile: balanced\ncache:\n  path: #{cache}\n")
        File.write(File.join(dir, "a.rb"), "class A\n  def x = 1\nend\n")
        base = ["check", "--incremental", "--no-stats", "--config", File.join(dir, ".rigor.yml"), dir]

        run_cli(*base)
        snapshot_files = Dir.glob(File.join(cache, "**", "*")).select { |f| File.file?(f) && f.include?("incremental") }
        expect(snapshot_files).not_to be_empty
        # Bytes, mtime and inode: a rewrite that keeps the content (or an atomic replace) must still show up.
        state = ->(files) { files.to_h { |f| [f, [File.binread(f), File.mtime(f), File.stat(f).ino]] } }
        before = state.call(snapshot_files)
        all_before = Dir.glob(File.join(cache, "**", "*"))
        sleep 0.05

        _status, _out, err = run_cli(*base, "--no-cache")
        expect(err).to include("--incremental cold")
        expect(err).not_to include("--incremental warm")
        expect(state.call(snapshot_files)).to eq(before)
        expect(Dir.glob(File.join(cache, "**", "*"))).to eq(all_before)

        _status, _out, err = run_cli(*base)
        expect(err).to include("--incremental warm")
      end
    end
  end

  describe "type-of" do
    let(:tmpdir) { Dir.mktmpdir }

    after { FileUtils.remove_entry(tmpdir) }

    def write_fixture(name, contents)
      path = File.join(tmpdir, name)
      File.write(path, contents)
      path
    end

    it "prints the inferred type for an integer literal in text format" do
      path = write_fixture("a.rb", "1 + 2\n")

      status, out, err = run_cli("type-of", "#{path}:1:1")

      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out).to include("node:    Prism::IntegerNode")
      expect(out).to include("type:    1")
      expect(out).to include("erased:  1")
    end

    # `Foo.instance` for the stdlib Singleton mixin: Ruby grows it through an `included` hook and the
    # upstream RBS leaves `Singleton::SingletonClassMethods` empty, so no other tier can answer it.
    it "types `.instance` on a class that includes the Singleton mixin" do
      path = write_fixture("registry.rb", <<~RUBY)
        require "singleton"

        class Registry
          include Singleton

          def label(key)
            key.to_s
          end
        end

        Registry.instance.label(:a)
      RUBY

      status, out, err = run_cli("type-of", "#{path}:11:10")

      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out).to include("type:    Registry")
    end

    # Issue #1883 — `type-of` builds the same `pre_eval:` patched registry `rigor check` types against.
    it "answers a pre_eval-patched method with the type `rigor check` reports" do
      write_fixture("patch.rb", "class Integer\n  def foo = 1\nend\n")
      probe = write_fixture("probe.rb", "rand(3).foo\n")
      config = write_fixture(".rigor.yml", "paths: [probe.rb]\npre_eval: [patch.rb]\n")

      Dir.chdir(tmpdir) do
        status, out, err = run_cli("type-of", "--config", config, "#{probe}:1:9")
        expect(err).to eq("")
        expect(status).to eq(0)
        expect(out).to include("type:    Dynamic[1]")

        File.write(probe, "require \"rigor/testing\"\ninclude Rigor::Testing\n\n" \
                          "assert_type(\"Dynamic[1]\", rand(3).foo)\n")
        check_status, check_out, = run_cli("check", "--no-stats", "--config", config, "probe.rb")
        expect(check_status).to eq(0)
        expect(check_out).not_to include("assert_type")
      end
    end

    # Issue #1895 — `type-scan`, `trace`, `annotate` and `sig-gen` build their environment with the same `pre_eval:`
    # registry, so each answers the patched `Integer#foo` as `rigor check` does: `Dynamic[1]`, and `String` once
    # `#to_s` is sent to it.
    it "types a pre_eval-patched method in every other probe command as `rigor check` does", :aggregate_failures do
      write_fixture("patch.rb", "class Integer\n  def foo = 1\nend\n")
      write_fixture("probe.rb", "class Probe\n  def bar\n    rand(3).foo\n  end\n\n  " \
                                "def baz\n    rand(3).foo.to_s\n  end\nend\n")
      write_fixture("oracle.rb", "require \"rigor/testing\"\ninclude Rigor::Testing\n\n" \
                                 "assert_type(\"Dynamic[1]\", rand(3).foo)\n" \
                                 "assert_type(\"String\", rand(3).foo.to_s)\n")
      write_fixture(".rigor.yml", "paths: [probe.rb]\npre_eval: [patch.rb]\n")

      Dir.chdir(tmpdir) do
        check_status, check_out, = run_cli("check", "--no-stats", "--no-cache", "oracle.rb")
        expect(check_status).to eq(0)
        expect(check_out).not_to include("assert_type")

        _, annotated, = run_cli("annotate", "probe.rb")
        expect(annotated).to match(/rand\(3\)\.foo\s+#=> Dynamic\[1\]/)

        _, traced, = run_cli("trace", "--format", "json", "probe.rb")
        foo = JSON.parse(traced).map { |frame| frame["data"] }.find { |data| data["method"] == "foo" }
        expect(foo).to include("type" => "Dynamic[1]", "resolved" => true)

        _, scanned, = run_cli("type-scan", "probe.rb")
        expect(scanned).to match(/unrecognized:\s+0 /)

        _, generated, = run_cli("sig-gen", "--print", "probe.rb")
        expect(generated).to include("def baz: () -> String")
      end
    end

    it "leaves `.instance` alone on a class that does not include the mixin" do
      path = write_fixture("plain.rb", "class Plain\nend\n\nPlain.instance\n")

      status, out, _err = run_cli("type-of", "#{path}:4:7")

      expect(status).to eq(0)
      expect(out).to include("Dynamic[top]")
    end

    # Throughput: one invocation used to rebuild the plugin-aware environment and reparse the file for a
    # single answer, so walking a method chain cost one process per position. On redmine, five positions went
    # from 10.34 s (five processes) to 2.08 s.
    it "answers several positions in one invocation" do
      path = write_fixture("multi.rb", "a = 1\nb = \"s\"\nc = :sym\n")

      status, out, err = run_cli("type-of", "#{path}:1:5", "#{path}:2:5", "#{path}:3:5")

      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out).to include("type:    1")
      expect(out).to include('type:    "s"')
      expect(out).to include("type:    :sym")
    end

    it "answers positions across several files in one invocation" do
      one = write_fixture("one.rb", "1\n")
      two = write_fixture("two.rb", ":two\n")

      status, out, _err = run_cli("type-of", "#{one}:1:1", "#{two}:1:1")

      expect(status).to eq(0)
      expect(out).to include("type:    1")
      expect(out).to include("type:    :two")
    end

    it "keeps positions in argument order while reusing each file's analysis" do
      one = write_fixture("one.rb", "1\n\"last\"\n")
      two = write_fixture("two.rb", ":two\n")

      status, out, err = run_cli("type-of", "#{one}:1:1", "#{two}:1:1", "#{one}:2:1")

      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out.scan(/^.+:\d+:\d+$/)).to eq(["#{one}:1:1", "#{two}:1:1", "#{one}:2:1"])
    end

    it "wraps a multi-position JSON payload in `results`, and keeps a single one flat" do
      path = write_fixture("multi.rb", "a = 1\nb = :s\n")

      _, multi, = run_cli("type-of", "--format=json", "#{path}:1:5", "#{path}:2:5")
      _, single, = run_cli("type-of", "--format=json", "#{path}:1:5")

      expect(JSON.parse(multi)["results"].map { |r| r["type"] }).to eq(%w[1 :s])
      expect(JSON.parse(single)).to include("type" => "1")
      expect(JSON.parse(single)).not_to have_key("results")
    end

    # The column is the most error-prone part of using this command by hand, so it is optional.
    it "enumerates every expression on the line when the column is omitted" do
      path = write_fixture("line.rb", "x = [1, 2].first\n")

      status, out, err = run_cli("type-of", "#{path}:1")

      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out).to include("#{path}:1")
      expect(out).to match(/\s+1\s+LocalVariableWriteNode/)
      expect(out).to include("CallNode")
      expect(out).to match(/ArrayNode|Tuple/)
    end

    it "renders each line enumeration as its own table alongside exact positions" do
      path = write_fixture("mixed.rb", "x = 1\ny = :two\n")

      status, out, err = run_cli("type-of", "#{path}:1", "#{path}:2:5", "#{path}:2")

      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out.scan(/^#{Regexp.escape(path)}:\d+(?::\d+)?$/)).to eq(
        ["#{path}:1", "#{path}:2:5", "#{path}:2"]
      )
    end

    it "enumerates expressions inside defined? without evaluating them" do
      path = write_fixture("defined.rb", "defined?(receiver.call)\n")

      status, out, err = run_cli("type-of", "#{path}:1")

      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out).to include("DefinedNode")
      expect(out).to include("CallNode")
    end

    it "marks a line enumeration that reaches the output cap" do
      path = write_fixture("long.rb", Array.new(41, "1").join("; "))

      status, out, err = run_cli("type-of", "#{path}:1")

      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out.scan("IntegerNode").size).to eq(40)
      expect(out).to include("additional expressions omitted")
    end

    it "reports line-enumeration truncation in JSON" do
      path = write_fixture("long.rb", Array.new(41, "1").join("; "))

      status, out, err = run_cli("type-of", "--format=json", "#{path}:1")

      expect(err.sub(Rigor::CLI::JsonDocument::NOTICE_PATTERN, "").strip).to eq("")
      expect(status).to eq(0)
      payload = JSON.parse(out)
      expect(payload.fetch("results").size).to eq(40)
      expect(payload.fetch("line_enumerations")).to eq(
        [{ "file" => path, "line" => 1, "shown" => 40, "total" => 41 }]
      )
    end

    it "reports a line with no expression on it" do
      path = write_fixture("blank.rb", "x = 1\n\n")

      status, _out, err = run_cli("type-of", "#{path}:2")

      expect(status).to eq(1)
      expect(err).to include("no expression found on")
    end

    it "accepts FILE LINE COL as separate arguments" do
      path = write_fixture("a.rb", "\"hi\"\n")

      status, out, err = run_cli("type-of", path, "1", "1")

      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out).to include("Prism::StringNode")
      expect(out).to include('erased:  "hi"')
    end

    it "emits a JSON payload when --format=json is supplied" do
      path = write_fixture("a.rb", ":sym\n")

      status, out, _err = run_cli("type-of", "--format=json", "#{path}:1:1")

      expect(status).to eq(0)
      payload = JSON.parse(out)
      expect(payload["node"]).to eq("Prism::SymbolNode")
      expect(payload["type"]).to eq(":sym")
      expect(payload["erased"]).to eq(":sym")
      expect(payload["line"]).to eq(1)
      expect(payload["column"]).to eq(1)
    end

    it "records fallbacks when --trace is supplied for unsupported nodes" do
      path = write_fixture("a.rb", "foo + bar\n")

      status, out, _err = run_cli("type-of", "--trace", "#{path}:1:1")

      expect(status).to eq(0)
      expect(out).to include("erased:  untyped")
      expect(out).to match(/fallbacks \(\d+\)/)
      expect(out).to include("Prism::CallNode (prism)")
    end

    it "includes a fallbacks array in JSON output when --trace is set" do
      path = write_fixture("a.rb", "foo + bar\n")

      _status, out, _err = run_cli("type-of", "--trace", "--format=json", "#{path}:1:1")

      payload = JSON.parse(out)
      expect(payload).to have_key("fallbacks")
      expect(payload["fallbacks"]).to be_an(Array)
      expect(payload["fallbacks"]).not_to be_empty
      expect(payload["fallbacks"].first).to include("node_class" => "Prism::CallNode", "family" => "prism")
    end

    it "omits the fallbacks key without --trace" do
      path = write_fixture("a.rb", "1\n")

      _status, out, _err = run_cli("type-of", "--format=json", "#{path}:1:1")

      payload = JSON.parse(out)
      expect(payload).not_to have_key("fallbacks")
    end

    it "reports an error and exits 1 when the file is missing" do
      status, _out, err = run_cli("type-of", "missing.rb:1:1")

      expect(status).to eq(1)
      expect(err).to include("file not found")
    end

    # ADR-93 / #162 — type-of must build the same plugin-aware environment `rigor check` analyses with, so a
    # type synthesized from an inline RBS annotation by the auto-wired `rigor-rbs-inline` plugin is observed by
    # the probe instead of the plugin-free `Dynamic[top]`. See `Rigor::CLI::ProbeEnvironment`.
    describe "plugin-synthesized RBS (rbs-inline auto-wire parity)" do
      # `foo`'s ONLY signature is the inline `#: () -> void`; `bar` / `baz` are un-annotated. Lines match the
      # #162 design-session repro: `a = foo` is line 14, `b = bar` is line 19.
      let(:void_source) do
        <<~RUBY
          class VoidRepro
            #: () -> void
            def foo; end

            def bar
              foo
            end

            def baz
              bar
            end

            def use_foo
              a = foo
              a
            end

            def use_bar
              b = bar
              b
            end

            def use_baz
              c = baz
              c
            end
          end
        RUBY
      end

      # The suite pins the auto-wire probe off and pervasively empties the plugin registry (see spec_helper), so
      # an auto-wire spec lifts the pin with `:rbs_inline_autowire` and re-registers the plugin class (whose
      # top-level `register` is a require-no-op after another spec's `unregister!`).
      context "with the rbs-inline plugin auto-wired", :rbs_inline_autowire do
        before do
          allow(Rigor::Configuration).to receive(:rbs_inline_library_resolvable?).and_return(true)
          require "rigor-rbs-inline"
          Rigor::Plugin.register(Rigor::Plugin::RbsInline) unless Rigor::Plugin.registered_for("rbs-inline")
        end

        it "resolves an inline-annotated method through the synthesized RBS under type-of" do
          path = write_fixture("void_repro.rb", void_source)
          config = write_fixture(".rigor.yml", %(target_ruby: "4.0"\n))

          _s, foo_out, _e = run_cli("type-of", "--format=json", "--config", config, "#{path}:14:8")
          _s, bar_out, _e = run_cli("type-of", "--format=json", "--config", config, "#{path}:19:8")

          # `a = foo`: foo's synthesized `-> void` recovers to `top` (was `Dynamic[top]` under the plugin-free env).
          expect(JSON.parse(foo_out)["type"]).to eq("top")
          # `b = bar`: bar is un-annotated. Its skeleton return carries the inferred-return mark (#823), so the
          # body types it — `foo`'s `void` reads as `top` — instead of an `untyped` shadow; the plugin-free run
          # below still reads `Dynamic[top]`, which is what shows the flip comes from the synthesis.
          expect(JSON.parse(bar_out)["type"]).to eq("top")
        end
      end

      it "degrades to the plugin-free type when the synthesizer is disabled (fail-soft)" do
        path = write_fixture("void_repro.rb", void_source)
        config = write_fixture(".rigor.yml", <<~YAML)
          plugins:
            - gem: rigor-rbs-inline
              enabled: false
        YAML

        status, out, err = run_cli("type-of", "--format=json", "--config", config, "#{path}:14:8")

        expect(err.sub(Rigor::CLI::JsonDocument::NOTICE_PATTERN, "").strip).to eq("")
        expect(status).to eq(0)
        # No synthesizer contributes, so `foo` reads exactly as it did before this parity fix — never a crash.
        expect(JSON.parse(out)["type"]).to eq("Dynamic[top]")
      end
    end

    describe "editor mode (--tmp-file / --instead-of)" do
      it "rejects --tmp-file alone" do
        status, _out, err = run_cli("type-of", "--tmp-file=/nonexistent", "lib/foo.rb:1:1")

        expect(status).to eq(Rigor::CLI::EXIT_USAGE)
        expect(err).to include("--tmp-file and --instead-of must appear together")
      end

      it "rejects a missing --tmp-file" do
        status, _out, err = run_cli(
          "type-of",
          "--tmp-file=#{File.join(tmpdir, 'ghost.rb')}",
          "--instead-of=lib/foo.rb",
          "lib/foo.rb:1:1"
        )

        expect(status).to eq(Rigor::CLI::EXIT_USAGE)
        expect(err).to include("no such file or not readable")
      end

      it "reads bytes from --tmp-file when probing the logical path" do
        # Logical path has a different value at (1,1) than the buffer. On disk: ":on_disk_sym"; in buffer: "42".
        logical = write_fixture("a.rb", ":on_disk_sym\n")
        buffer = write_fixture("buf.rb", "42\n")

        status, out, _err = run_cli(
          "type-of",
          "--tmp-file=#{buffer}",
          "--instead-of=#{logical}",
          "#{logical}:1:1"
        )

        expect(status).to eq(0)
        # The probe must reflect the BUFFER's bytes (42), not the on-disk symbol literal.
        expect(out).to include("Prism::IntegerNode")
        expect(out).to include("type:    42")
      end
    end

    it "reports parse errors and exits 1" do
      path = write_fixture("a.rb", "def\n")

      status, _out, err = run_cli("type-of", "#{path}:1:1")

      expect(status).to eq(1)
      expect(err).not_to be_empty
    end

    it "reports a usage error when the position has no colon form" do
      path = write_fixture("a.rb", "1\n")

      status, _out, err = run_cli("type-of", path)

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err).to include("FILE:LINE:COL")
    end

    it "reports a usage error when line/column are not integers" do
      path = write_fixture("a.rb", "1\n")

      status, _out, err = run_cli("type-of", "#{path}:abc:1")

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err).to include("must be integers")
    end

    it "reports a usage error when the position is out of range" do
      path = write_fixture("a.rb", "1\n")

      status, _out, err = run_cli("type-of", "#{path}:99:1")

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err).to include("past the end")
    end

    it "auto-loads sig/ from the project root for constant resolution" do
      Dir.chdir(tmpdir) do
        FileUtils.mkdir_p("sig")
        File.write("sig/cli_demo.rbs", <<~RBS)
          class CliRbsDemoFixture
            def name: () -> ::String
          end
        RBS
        File.write("source.rb", "CliRbsDemoFixture\n")

        status, out, err = run_cli("type-of", "source.rb:1:1")

        expect(err).to eq("")
        expect(status).to eq(0)
        # The constant reference evaluates to the class object itself, i.e. singleton(CliRbsDemoFixture). Phase 2b
        # enforces this distinction so subsequent class-method dispatch can hit singleton-side definitions.
        expect(out).to include("type:    singleton(CliRbsDemoFixture)")
      end
    end

    # v0.0.4: refinement-bearing types render in their kebab-case
    # canonical spelling (`non-empty-string`, `lowercase-string`,
    # …) rather than the raw operator form (`String - ""`,
    # `String & lowercase?`). RBS erasure folds the carrier back to
    # its base nominal so the round-trip to ordinary RBS stays
    # observable in the CLI output.
    # `write_refined_fixture` writes a sig + source pair that
    # tightens `Klass#method` via a `rigor:v1:return:` annotation.
    # The source binds the call to a local on line 1 and reads it
    # on line 2 so type-of can point at the local (whose type the
    # rvalue has already supplied) — pointing at the call directly
    # is fragile because the node-locator picks the innermost
    # enclosing node.
    def write_refined_fixture(klass:, method:, refinement:)
      FileUtils.mkdir_p("sig")
      File.write("sig/refined.rbs", <<~RBS)
        class #{klass}
          %a{rigor:v1:return: #{refinement}}
          def #{method}: () -> ::String
        end
      RBS
      File.write("source.rb", "result = #{klass}.new.#{method}\nresult\n")
    end

    it "renders Difference carriers in their kebab-case canonical name" do
      Dir.chdir(tmpdir) do
        write_refined_fixture(klass: "CliDifferenceDemo", method: "name", refinement: "non-empty-string")
        status, out, err = run_cli("type-of", "source.rb:2:1")

        expect(err).to eq("")
        expect(status).to eq(0)
        expect(out).to include("type:    non-empty-string")
        expect(out).to include("erased:  String")
      end
    end

    it "renders Refined carriers in their kebab-case canonical name" do
      Dir.chdir(tmpdir) do
        write_refined_fixture(klass: "CliRefinedDemo", method: "slug", refinement: "lowercase-string")
        status, out, err = run_cli("type-of", "source.rb:2:1")

        expect(err).to eq("")
        expect(status).to eq(0)
        expect(out).to include("type:    lowercase-string")
        expect(out).to include("erased:  String")
      end
    end

    it "carries the kebab-case name through --format=json" do
      Dir.chdir(tmpdir) do
        write_refined_fixture(klass: "CliRefinedJsonDemo", method: "code", refinement: "numeric-string")
        status, out, _err = run_cli("type-of", "--format=json", "source.rb:2:1")

        expect(status).to eq(0)
        payload = JSON.parse(out)
        expect(payload["type"]).to eq("numeric-string")
        expect(payload["erased"]).to eq("String")
      end
    end
  end

  # #493 — the contract the fix protects, asserted across the surface rather than only where the bug
  # was. `--format json` means stdout is a document; a command that also has something to say must say
  # it on stderr. A sweep found `check --cache-stats` to be the only violator, and this is what keeps
  # that true as commands gain side outputs.
  describe "machine-readable stdout is a document, whatever else the command reports" do
    let(:tmpdir) { Dir.mktmpdir }

    after { FileUtils.remove_entry(tmpdir) }

    def json_stdout(*argv)
      Dir.chdir(tmpdir) do
        File.write("a.rb", "class Demo\n  def run = 1\nend\n")
        _status, out, = run_cli(*argv, "--format", "json")
        out
      end
    end

    # `check --cache-stats` is the regression case; the rest are the neighbours a future side output
    # would most likely land in, so the sweep is pinned rather than remembered.
    {
      "check --cache-stats" => %w[check --cache-stats a.rb],
      "check --clear-cache" => %w[check --clear-cache a.rb],
      "check --explain" => %w[check --explain a.rb],
      "triage" => %w[triage a.rb],
      "type-scan" => %w[type-scan a.rb]
    }.each do |label, argv|
      it "keeps stdout parseable for `#{label}`" do
        out = json_stdout(*argv)

        expect(out).not_to be_empty
        expect { JSON.parse(out) }.not_to raise_error
      end
    end
  end

  describe "check --cache-stats / --clear-cache" do
    let(:tmpdir) { Dir.mktmpdir }

    after { FileUtils.remove_entry(tmpdir) }

    def write_check_fixture(name, contents)
      path = File.join(tmpdir, name)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, contents)
      path
    end

    # #493 — `--format` other than text is a machine contract, and a human-readable block appended to it
    # produces a document the consumer rejects. All seven non-text formats were corrupted; JSON, SARIF
    # and GitLab Code Quality failed to parse outright, and the XML pair grew prose after the closing
    # tag. The stats are not dropped — the user asked for them — they move to stderr, where this command
    # already puts everything it says about a run rather than about the code.
    %w[json sarif gitlab].each do |format|
      it "keeps stdout a parseable document under --format #{format} --cache-stats" do
        write_check_fixture("a.rb", "1\n")
        Dir.chdir(tmpdir) do
          _status, out, err = run_cli("check", "--cache-stats", "--format", format, "a.rb")

          expect { JSON.parse(out) }.not_to raise_error
          # Non-vacuity: the block the user asked for really was emitted, just not onto the contract.
          expect(err).to include("Cache (root:")
        end
      end
    end

    it "still prints the stats on stdout under the text format" do
      write_check_fixture("a.rb", "1\n")
      Dir.chdir(tmpdir) do
        _status, out, _err = run_cli("check", "--cache-stats", "a.rb")

        expect(out).to include("Cache (root:")
      end
    end

    it "prints '(empty)' under --cache-stats when no cache directory exists" do
      write_check_fixture("a.rb", "1\n")
      Dir.chdir(tmpdir) do
        # `--no-cache` keeps the run from writing anything: both the default stats summary (which forces
        # `class_decl_paths` to build the RBS env) and the ADR-45 whole-run result cache would warm `.rigor/cache` and
        # defeat the "no cache directory exists" assertion.
        status, out, _err = run_cli("check", "--cache-stats", "--no-cache", "a.rb")
        expect(status).to eq(0)
        expect(out).to include("Cache (root: .rigor/cache)")
        expect(out).to include("schema_version: absent")
        expect(out).to include("(empty)")
      end
    end

    it "lists per-producer entry counts under --cache-stats when the cache has entries" do
      write_check_fixture("a.rb", "1\n")
      Dir.chdir(tmpdir) do
        cache_root = File.join(tmpdir, ".rigor", "cache")
        store = Rigor::Cache::Store.new(root: cache_root)
        descriptor = Rigor::Cache::Descriptor.new
        store.fetch_or_compute(
          producer_id: "demo", generation_cap: :unbounded, params: {}, descriptor: descriptor
        ) { :seed }

        status, out, _err = run_cli("check", "--cache-stats", "a.rb")
        expect(status).to eq(0)
        expect(out).to include("Cache (root: .rigor/cache)")
        expect(out).to match(/schema_version: \d+/)
        expect(out).to include("demo: 1 entries")
      end
    end

    it "reports per-run hit/miss/write totals under --cache-stats" do
      write_check_fixture("a.rb", "1\n")
      Dir.chdir(tmpdir) do
        status, out, _err = run_cli("check", "--cache-stats", "a.rb")
        expect(status).to eq(0)
        expect(out).to match(/this run: \d+ hits?, \d+ (miss|misses), \d+ writes?/)
      end
    end

    it "skips the per-run section under --no-cache --cache-stats" do
      write_check_fixture("a.rb", "1\n")
      Dir.chdir(tmpdir) do
        status, out, _err = run_cli("check", "--no-cache", "--cache-stats", "a.rb")
        expect(status).to eq(0)
        expect(out).to include("Cache (root: .rigor/cache)")
        expect(out).not_to include("this run:")
      end
    end

    it "removes the cache directory under --clear-cache" do
      write_check_fixture("a.rb", "1\n")
      Dir.chdir(tmpdir) do
        cache_root = File.join(tmpdir, ".rigor", "cache")
        FileUtils.mkdir_p(cache_root)
        File.write(File.join(cache_root, "schema_version.txt"), "1\n")

        # `--no-cache` (see the sibling spec): otherwise the run re-warms the cache after the clear — both the stats
        # summary and the ADR-45 whole-run result cache write — re-creating the directory we're asserting got deleted.
        # `--clear-cache` still runs first.
        status, out, _err = run_cli("check", "--clear-cache", "--no-cache", "a.rb")
        expect(status).to eq(0)
        expect(out).to include("Cleared cache: .rigor/cache")
        expect(File.directory?(cache_root)).to be false
      end
    end

    it "reports 'Cache already empty' under --clear-cache when no cache exists" do
      write_check_fixture("a.rb", "1\n")
      Dir.chdir(tmpdir) do
        status, out, _err = run_cli("check", "--clear-cache", "a.rb")
        expect(status).to eq(0)
        expect(out).to include("Cache already empty: .rigor/cache")
      end
    end

    it "passes nil cache_store to the runner under --no-cache" do
      write_check_fixture("a.rb", "1\n")
      Dir.chdir(tmpdir) do
        captured = nil
        allow(Rigor::Analysis::Runner).to receive(:new).and_wrap_original do |original, **kwargs|
          captured = kwargs
          original.call(**kwargs)
        end
        status, _out, _err = run_cli("check", "--no-cache", "a.rb")
        expect(status).to eq(0)
        expect(captured).to include(cache_store: nil)
      end
    end

    it "passes a Cache::Store rooted at .rigor/cache to the runner by default" do
      write_check_fixture("a.rb", "1\n")
      Dir.chdir(tmpdir) do
        captured = nil
        allow(Rigor::Analysis::Runner).to receive(:new).and_wrap_original do |original, **kwargs|
          captured = kwargs
          original.call(**kwargs)
        end
        status, _out, _err = run_cli("check", "a.rb")
        expect(status).to eq(0)
        expect(captured.fetch(:cache_store)).to be_a(Rigor::Cache::Store)
        expect(captured.fetch(:cache_store).root).to eq(".rigor/cache")
      end
    end

    it "honours `cache.path:` from .rigor.yml when constructing the Cache::Store" do
      write_check_fixture("a.rb", "1\n")
      write_check_fixture(".rigor.yml", <<~YAML)
        paths:
          - a.rb
        cache:
          path: tmp/custom-cache
      YAML
      Dir.chdir(tmpdir) do
        captured = nil
        allow(Rigor::Analysis::Runner).to receive(:new).and_wrap_original do |original, **kwargs|
          captured = kwargs
          original.call(**kwargs)
        end
        status, out, _err = run_cli("check", "--cache-stats")
        expect(status).to eq(0)
        expect(captured.fetch(:cache_store).root).to eq("tmp/custom-cache")
        expect(out).to include("Cache (root: tmp/custom-cache)")
      end
    end
  end

  describe "check --treat-all-as-inline-rbs (ADR-32 WD10 carry-over)" do
    let(:tmpdir) { Dir.mktmpdir }
    let(:ascdesc_source) do
      <<~RUBY
        class AscDesc
          # @rbs asc_or_desc: :asc | :desc
          def ascdesc(asc_or_desc)
            asc_or_desc
          end
        end

        AscDesc.new.ascdesc(:bad)
      RUBY
    end

    after do
      FileUtils.remove_entry(tmpdir)
      Rigor::Plugin.unregister!
    end

    before do
      # Load the plugin gem into $LOAD_PATH and register it so the flag's injected entry can resolve through
      # `Plugin::Loader.require_gem!`.
      plugin_lib = File.expand_path("../../plugins/rigor-rbs-inline/lib", __dir__)
      $LOAD_PATH.unshift(plugin_lib) unless $LOAD_PATH.include?(plugin_lib)
      require "rigor-rbs-inline"
      # Explicitly re-register in case another spec in the same parallel-worker process already loaded the gem and then
      # called `Rigor::Plugin.unregister!` — `require` would be a no-op and the class would stay unregistered.
      Rigor::Plugin.register(Rigor::Plugin::RbsInline) unless Rigor::Plugin.registered_for("rbs-inline")
    end

    def write_check_fixture(name, contents)
      path = File.join(tmpdir, name)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, contents)
      path
    end

    it "force-loads rigor-rbs-inline with require_magic_comment: false" do
      write_check_fixture("demo.rb", ascdesc_source)
      Dir.chdir(tmpdir) do
        status, out, _err = run_cli("check", "--no-cache", "--no-stats",
                                    "--format=json", "--treat-all-as-inline-rbs", "demo.rb")
        expect(status).to eq(1)
        payload = JSON.parse(out)
        rules = payload.fetch("diagnostics").map { |d| d["rule"] }
        expect(rules).to include("call.argument-type-mismatch")
        messages = payload.fetch("diagnostics").map { |d| d["message"] }
        expect(messages).to include(a_string_matching(/:asc \| :desc/))
        expect(messages).to include(a_string_matching(/:bad/))
      end
    end

    it "loads the include-aware config and still injects rigor-rbs-inline when a .rigor.yml exists" do
      # Regression: `load_check_configuration` reached for `Configuration.load_with_includes`, which was
      # `private_class_method` — so the moment a config file was present (the ternary's truthy branch) the flag crashed
      # with `NoMethodError: private method 'load_with_includes'`. The no-config example above never exercises that
      # branch.
      write_check_fixture(".rigor.yml", <<~YAML)
        paths:
          - .
      YAML
      write_check_fixture("demo.rb", ascdesc_source)
      Dir.chdir(tmpdir) do
        status, out, err = run_cli("check", "--no-cache", "--no-stats",
                                   "--format=json", "--treat-all-as-inline-rbs", "demo.rb")
        expect(err).not_to include("NoMethodError")
        expect(status).to eq(1)
        payload = JSON.parse(out)
        rules = payload.fetch("diagnostics").map { |d| d["rule"] }
        expect(rules).to include("call.argument-type-mismatch")
      end
    end

    it "is a no-op without the flag (proves the flag changed behaviour)" do
      write_check_fixture("demo.rb", ascdesc_source)
      Dir.chdir(tmpdir) do
        status, out, _err = run_cli("check", "--no-cache", "--no-stats",
                                    "--format=json", "demo.rb")
        expect(status).to eq(0)
        payload = JSON.parse(out)
        rules = payload.fetch("diagnostics").map { |d| d["rule"] }
        expect(rules).not_to include("call.argument-type-mismatch")
      end
    end
  end

  describe "check --workers / RIGOR_RACTOR_WORKERS / parallel.workers: (ADR-15 Phase 4c)" do
    let(:tmpdir) { Dir.mktmpdir }

    after { FileUtils.remove_entry(tmpdir) }

    def write_workers_fixture(name, contents)
      path = File.join(tmpdir, name)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, contents)
      path
    end

    it "threads --workers=N through to Runner.new(workers:)" do
      write_workers_fixture("a.rb", "x = 1\n")
      Dir.chdir(tmpdir) do
        captured = nil
        allow(Rigor::Analysis::Runner).to receive(:new).and_wrap_original do |original, **kwargs|
          captured = kwargs
          original.call(**kwargs)
        end
        status, _out, _err = run_cli("check", "--workers=3", "--no-stats", "a.rb")
        expect(status).to eq(0)
        expect(captured.fetch(:workers)).to eq(3)
      end
    end

    it "falls back to RIGOR_RACTOR_WORKERS when --workers is absent" do
      write_workers_fixture("a.rb", "x = 1\n")
      Dir.chdir(tmpdir) do
        captured = nil
        allow(Rigor::Analysis::Runner).to receive(:new).and_wrap_original do |original, **kwargs|
          captured = kwargs
          original.call(**kwargs)
        end
        ENV["RIGOR_RACTOR_WORKERS"] = "2"
        begin
          status, _out, _err = run_cli("check", "--no-stats", "a.rb")
          expect(status).to eq(0)
          expect(captured.fetch(:workers)).to eq(2)
        ensure
          ENV.delete("RIGOR_RACTOR_WORKERS")
        end
      end
    end

    it "falls back to .rigor.yml `parallel.workers:` when --workers and env are absent" do
      write_workers_fixture("a.rb", "x = 1\n")
      write_workers_fixture(".rigor.yml", "paths: [a.rb]\nparallel:\n  workers: 5\n")
      Dir.chdir(tmpdir) do
        captured = nil
        allow(Rigor::Analysis::Runner).to receive(:new).and_wrap_original do |original, **kwargs|
          captured = kwargs
          original.call(**kwargs)
        end
        status, _out, _err = run_cli("check", "--no-stats")
        expect(status).to eq(0)
        expect(captured.fetch(:workers)).to eq(5)
      end
    end

    it "prefers --workers over both env and config" do
      write_workers_fixture("a.rb", "x = 1\n")
      write_workers_fixture(".rigor.yml", "paths: [a.rb]\nparallel:\n  workers: 5\n")
      Dir.chdir(tmpdir) do
        captured = nil
        allow(Rigor::Analysis::Runner).to receive(:new).and_wrap_original do |original, **kwargs|
          captured = kwargs
          original.call(**kwargs)
        end
        ENV["RIGOR_RACTOR_WORKERS"] = "2"
        begin
          status, _out, _err = run_cli("check", "--workers=7", "--no-stats", "a.rb")
          expect(status).to eq(0)
          expect(captured.fetch(:workers)).to eq(7)
        ensure
          ENV.delete("RIGOR_RACTOR_WORKERS")
        end
      end
    end

    it "defaults to 0 (sequential) when no override is configured" do
      write_workers_fixture("a.rb", "x = 1\n")
      Dir.chdir(tmpdir) do
        captured = nil
        allow(Rigor::Analysis::Runner).to receive(:new).and_wrap_original do |original, **kwargs|
          captured = kwargs
          original.call(**kwargs)
        end
        status, _out, _err = run_cli("check", "--no-stats", "a.rb")
        expect(status).to eq(0)
        expect(captured.fetch(:workers)).to eq(0)
      end
    end

    it "clamps a negative env override to 0" do
      write_workers_fixture("a.rb", "x = 1\n")
      Dir.chdir(tmpdir) do
        captured = nil
        allow(Rigor::Analysis::Runner).to receive(:new).and_wrap_original do |original, **kwargs|
          captured = kwargs
          original.call(**kwargs)
        end
        ENV["RIGOR_RACTOR_WORKERS"] = "-1"
        begin
          status, _out, _err = run_cli("check", "--no-stats", "a.rb")
          expect(status).to eq(0)
          expect(captured.fetch(:workers)).to eq(0)
        ensure
          ENV.delete("RIGOR_RACTOR_WORKERS")
        end
      end
    end
  end

  describe "check --stats / --no-stats" do
    let(:tmpdir) { Dir.mktmpdir }

    after { FileUtils.remove_entry(tmpdir) }

    def write_stats_fixture(name, contents)
      path = File.join(tmpdir, name)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, contents)
      path
    end

    it "prints the run summary on stderr by default (target files + RBS universe + memory)" do
      write_stats_fixture("a.rb", "x = 1\n")
      Dir.chdir(tmpdir) do
        status, out, err = run_cli("check", "a.rb")
        expect(status).to eq(0)
        expect(err).to include("Check targets")
        expect(err).to include("Ruby source files: 1")
        expect(err).to include("Type universe")
        expect(err).to include("RBS classes available:")
        expect(err).to include("Wall time:")
        expect(err).to include("Memory peak:")
        expect(out).not_to include("Check targets")
      end
    end

    it "suppresses the run summary under --no-stats" do
      write_stats_fixture("a.rb", "x = 1\n")
      Dir.chdir(tmpdir) do
        status, _out, err = run_cli("check", "--no-stats", "a.rb")
        expect(status).to eq(0)
        expect(err).not_to include("Check targets")
        expect(err).not_to include("Wall time:")
      end
    end

    it "still prints the run summary under --stats explicit form" do
      write_stats_fixture("a.rb", "x = 1\n")
      Dir.chdir(tmpdir) do
        status, _out, err = run_cli("check", "--stats", "a.rb")
        expect(status).to eq(0)
        expect(err).to include("Check targets")
      end
    end
  end

  describe "type-scan" do
    let(:tmpdir) { Dir.mktmpdir }

    after { FileUtils.remove_entry(tmpdir) }

    def write_fixture(name, contents)
      path = File.join(tmpdir, name)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, contents)
      path
    end

    it "reports a coverage summary in text format" do
      path = write_fixture("a.rb", "[1, 2]\nfoo()\n")

      status, out, err = run_cli("type-scan", path)

      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out).to include("Type-of scan: 1 file")
      expect(out).to include("AST nodes visited:")
      expect(out).to match(%r{Prism::CallNode\s+\d+/\d+})
      expect(out).to include("Unrecognized examples")
    end

    it "emits JSON when --format=json is supplied" do
      path = write_fixture("a.rb", "foo()\n")

      status, out, _err = run_cli("type-scan", "--format=json", path)

      expect(status).to eq(0)
      payload = JSON.parse(out)
      expect(payload["summary"]).to include("visited", "unrecognized", "unrecognized_ratio")
      expect(payload["by_class"]).to include("Prism::CallNode")
      expect(payload["events"]).to be_an(Array)
      expect(payload["events"].first).to include("file" => path, "node_class" => "Prism::CallNode")
    end

    it "exits 1 when the unrecognized ratio exceeds --threshold" do
      path = write_fixture("a.rb", "foo()\n")

      status, _out, _err = run_cli("type-scan", "--threshold=0.1", path)

      expect(status).to eq(1)
    end

    it "exits 0 when the unrecognized ratio is at or below --threshold" do
      path = write_fixture("a.rb", "foo()\n")

      status, _out, _err = run_cli("type-scan", "--threshold=0.99", path)

      expect(status).to eq(0)
    end

    # #502's third surface. Without the discovery seed a class declared in a SIBLING file reads
    # `Dynamic`, so the scan counted it unrecognised and reported the engine as blinder than it is —
    # the same undercount already fixed for `coverage` and `coverage --protection`.
    it "recognises a class constant declared in a sibling file" do
      write_fixture("account.rb", "class Account\nend\n")
      use = write_fixture("use.rb", "Account\n")

      status, out, _err = run_cli("type-scan", "--format=json", File.join(tmpdir, "account.rb"), use)

      expect(status).to eq(0)
      payload = JSON.parse(out)
      unrecognised_in_use = payload["events"].select { |e| e["file"] == use }
      expect(unrecognised_in_use).to be_empty
      expect(payload["by_class"].fetch("Prism::ConstantReadNode").fetch("unrecognized")).to eq(0)
    end

    it "recurses into directories and aggregates files" do
      write_fixture("nested/one.rb", "1\n")
      write_fixture("nested/two.rb", "foo()\n")

      status, out, _err = run_cli("type-scan", File.join(tmpdir, "nested"))

      expect(status).to eq(0)
      expect(out).to include("Type-of scan: 2 files")
    end

    it "hides 0% classes by default and shows them with --show-recognized" do
      path = write_fixture("a.rb", "1\n")

      _status, out_default, _err = run_cli("type-scan", path)
      _status, out_full, _err = run_cli("type-scan", "--show-recognized", path)

      expect(out_default).not_to include("Prism::IntegerNode")
      expect(out_full).to include("Prism::IntegerNode")
    end

    it "reports parse errors and exits 1" do
      path = write_fixture("a.rb", "def\n")

      status, out, _err = run_cli("type-scan", path)

      expect(status).to eq(1)
      expect(out).to include("Parse errors:")
    end

    it "rejects missing paths with a usage error" do
      status, _out, err = run_cli("type-scan", "/no/such/path.rb")

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err).to include("not a file or directory")
    end

    it "requires at least one path" do
      status, _out, err = run_cli("type-scan")

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err).to include("at least one path is required")
    end

    it "lists type-scan in the help text" do
      _status, out, _err = run_cli("help")

      expect(out).to include("type-scan")
    end

    it "auto-loads sig/ from the project root when scanning" do
      Dir.chdir(tmpdir) do
        FileUtils.mkdir_p("sig")
        File.write("sig/scan_demo.rbs", <<~RBS)
          class ScanRbsDemoFixture
          end
        RBS
        File.write("source.rb", "ScanRbsDemoFixture\n")

        status, out, _err = run_cli("type-scan", "source.rb")

        expect(status).to eq(0)
        # ScanRbsDemoFixture would be unrecognized without the project signature loader; with sig/ in scope it resolves
        # cleanly.
        expect(out).not_to match(%r{Prism::ConstantReadNode\s+\d+/\d+})
      end
    end
  end

  describe "diff (v0.1.2)" do
    let(:baseline_payload) do
      {
        "diagnostics" => [
          {
            "path" => "f.rb", "line" => 1, "column" => 1, "severity" => "error",
            "rule" => "call.undefined-method", "source_family" => "builtin", "message" => "no method foo"
          }
        ]
      }
    end

    let(:fresh_diag) do
      {
        "path" => "f.rb", "line" => 5, "column" => 1, "severity" => "error",
        "rule" => "call.undefined-method", "source_family" => "builtin", "message" => "no method bar"
      }
    end

    def write_json(dir, name, payload)
      path = File.join(dir, name)
      File.write(path, JSON.generate(payload))
      path
    end

    it "reports a new diagnostic that is not in the baseline" do
      Dir.mktmpdir do |dir|
        baseline_path = write_json(dir, "baseline.json", baseline_payload)
        current_path = write_json(dir, "current.json", baseline_payload["diagnostics"] + [fresh_diag])

        status, out, _err = run_cli("diff", "--current=#{current_path}", baseline_path)
        expect(status).to eq(1)
        expect(out).to include("+ NEW")
        expect(out).to include("no method bar")
        expect(out).to include("1 new, 0 fixed")
      end
    end

    it "reports a fixed diagnostic that is in the baseline but not the current" do
      Dir.mktmpdir do |dir|
        baseline_path = write_json(dir, "baseline.json", baseline_payload)
        current_path = write_json(dir, "current.json", [])

        status, out, _err = run_cli("diff", "--current=#{current_path}", baseline_path)
        expect(status).to eq(0)
        expect(out).to include("- FIXED")
        expect(out).to include("0 new, 1 fixed")
      end
    end

    it "exits 0 with no diff when baseline and current match" do
      Dir.mktmpdir do |dir|
        baseline_path = write_json(dir, "baseline.json", baseline_payload)
        current_path = write_json(dir, "current.json", baseline_payload["diagnostics"])

        status, out, _err = run_cli("diff", "--current=#{current_path}", baseline_path)
        expect(status).to eq(0)
        expect(out).to include("0 new, 0 fixed")
        expect(out).not_to include("+ NEW")
        expect(out).not_to include("- FIXED")
      end
    end

    it "renders JSON when --format=json" do
      Dir.mktmpdir do |dir|
        baseline_path = write_json(dir, "baseline.json", baseline_payload)
        current_path = write_json(dir, "current.json", baseline_payload["diagnostics"] + [fresh_diag])

        status, out, _err = run_cli("diff", "--format=json", "--current=#{current_path}", baseline_path)
        expect(status).to eq(1)
        payload = JSON.parse(out)
        expect(payload["new"].size).to eq(1)
        expect(payload["fixed"]).to be_empty
        expect(payload["baseline_count"]).to eq(1)
        expect(payload["current_count"]).to eq(2)
      end
    end

    it "accepts a baseline saved as a flat array (no `diagnostics:` wrapper)" do
      Dir.mktmpdir do |dir|
        baseline_path = write_json(dir, "baseline.json", baseline_payload["diagnostics"])
        current_path = write_json(dir, "current.json", baseline_payload["diagnostics"])

        status, out, _err = run_cli("diff", "--current=#{current_path}", baseline_path)
        expect(status).to eq(0)
        expect(out).to include("0 new, 0 fixed")
      end
    end

    it "errors when the baseline file is missing" do
      status, _out, err = run_cli("diff", "--current=/dev/null", "/no/such/baseline.json")
      expect(status).not_to eq(0)
      expect(err).to include("Baseline file not found")
    end

    it "errors when the baseline JSON is malformed" do
      Dir.mktmpdir do |dir|
        bad = File.join(dir, "bad.json")
        File.write(bad, "{ not json")
        current_path = write_json(dir, "current.json", [])

        status, _out, err = run_cli("diff", "--current=#{current_path}", bad)
        expect(status).not_to eq(0)
        expect(err).to include("Invalid JSON")
      end
    end

    it "exits with usage when no baseline argument is given" do
      status, _out, err = run_cli("diff")
      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err).to include("Usage: rigor diff")
    end

    it "lists diff in the help text" do
      _status, out, _err = run_cli("help")
      expect(out).to include("diff")
    end
  end

  describe "explain (v0.1.2)" do
    it "lists every rule with no argument" do
      status, out, err = run_cli("explain")

      expect(status).to eq(0)
      expect(err).to eq("")
      expect(out).to include("call.undefined-method")
      expect(out).to include("flow.unreachable-branch")
      expect(out).to include("def.ivar-write-mismatch")
      expect(out).to include("Run `rigor explain <rule>`")
    end

    it "prints the catalog entry for a canonical rule id" do
      status, out, _err = run_cli("explain", "call.undefined-method")

      expect(status).to eq(0)
      expect(out).to include("call.undefined-method")
      expect(out).to include("Method does not exist on the receiver's statically-known class.")
      expect(out).to include("Fires when:")
      expect(out).to include("Does not fire when:")
      expect(out).to include("Suppression:")
      expect(out).to include("Authored severity:")
      expect(out).to include("Severity by profile:")
      expect(out).to include("Evidence tier: high")
      expect(out).to include("Documentation: https://rigor.typedduck.fail/manual/04-diagnostics/")
      expect(out).to include("Since: rigor")
    end

    it "resolves a legacy alias to the canonical entry" do
      status, out, _err = run_cli("explain", "undefined-method")

      expect(status).to eq(0)
      expect(out).to include("call.undefined-method")
      expect(out).to include("Legacy aliases: undefined-method")
    end

    it "prints every rule under a family wildcard" do
      status, out, _err = run_cli("explain", "flow")

      expect(status).to eq(0)
      expect(out).to include("flow.always-raises")
      expect(out).to include("flow.unreachable-branch")
    end

    it "reports unknown rules as usage errors" do
      status, _out, err = run_cli("explain", "no.such-rule")

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err).to include("Unknown rule: no.such-rule")
    end

    it "renders JSON when --format=json is set" do
      status, out, _err = run_cli("explain", "--format=json", "call.undefined-method")

      expect(status).to eq(0)
      payload = JSON.parse(out)
      expect(payload).to be_an(Array)
      expect(payload.first).to include("id" => "call.undefined-method", "since" => "0.0.1",
                                       "evidence_tier" => "high")
      expect(payload.first["documentation_url"]).to end_with("#rule-call-undefined-method")
      expect(payload.first["fires_when"]).to be_an(Array)
    end

    it "lists explain in the help text" do
      _status, out, _err = run_cli("help")

      expect(out).to include("explain")
    end

    # ADR-108 WD4 — every `sig.skipped.*` id `rigor sig-gen` can print must be answerable by the command
    # whose job is answering ids. This is the gate: a new skip reason added to the generator without a
    # catalogue entry fails here rather than shipping an `Unknown rule` for an id Rigor itself emitted.
    describe "`sig.skipped.*` ids (ADR-108 WD4)" do
      it "explains every id the sig-gen classifier can produce" do
        Rigor::SigGen::Classification::SKIP_DIAGNOSTIC_IDS.each_value do |id|
          status, out, err = run_cli("explain", id)

          expect(status).to eq(0), "`rigor explain #{id}` exited #{status}: #{err}"
          expect(out).to include(id)
          expect(out).to include("What to do:")
        end
      end

      it "renders one JSON object, not a rule array, under --format=json" do
        status, out, _err = run_cli("explain", "--format=json", "sig.skipped.untyped-return")

        expect(status).to eq(0)
        payload = JSON.parse(out)
        expect(payload).to include("id" => "sig.skipped.untyped-return", "kind" => "sig_skip_reason")
        expect(payload["next_step"]).to be_a(String)
      end

      it "routes the reader away from writing the type by hand" do
        _status, out, _err = run_cli("explain", "sig.skipped.untyped-return")

        expect(out).to include("rigor annotate")
        expect(out).not_to include("Authored severity")
      end

      it "lists the skip reasons in the no-argument index" do
        _status, out, _err = run_cli("explain")

        expect(out).to include("`rigor sig-gen` skip reasons:")
        expect(out).to include("sig.skipped.user-authored")
      end

      # The control: adding a second catalogue must not make an unknown id resolvable, and must not
      # disturb the rule answers the command already gave.
      it "still reports an unknown sig.skipped id as a usage error" do
        status, _out, err = run_cli("explain", "sig.skipped.no-such-reason")

        expect(status).to eq(Rigor::CLI::EXIT_USAGE)
        expect(err).to include("Unknown rule: sig.skipped.no-such-reason")
      end

      it "still answers a diagnostic rule id from the rule catalog" do
        status, out, _err = run_cli("explain", "call.undefined-method")

        expect(status).to eq(0)
        expect(out).to include("Authored severity")
      end
    end
  end

  describe "sig-gen (ADR-14 slice 1)" do
    let(:tmpdir) { Dir.mktmpdir }

    after { FileUtils.remove_entry(tmpdir) }

    def write_fixture(name, contents)
      path = File.join(tmpdir, name)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, contents)
      path
    end

    # The output-validity guard, end to end. A method whose rendered RBS does not parse is skipped rather than
    # emitted, and the defect is reported on STDERR — never on stdout, which may be piped straight into a
    # `.rbs` file. Exit stays 0: the remaining signatures are valid and useful, so a single pathological method
    # must not deny the user everything else.
    it "reports an unrenderable method on stderr, keeps stdout clean, and still emits the rest" do
      path = write_fixture("lib/widget.rb", <<~RUBY)
        class Widget
          def n
            42
          end

          def s
            "x"
          end
        end
      RUBY
      allow_any_instance_of(Rigor::SigGen::Generator) # rubocop:disable RSpec/AnyInstance
        .to receive(:render_rbs_line).and_wrap_original do |original, *args|
          args.first.name == :n ? "def n: () -> { data-contrast: Integer }" : original.call(*args)
        end

      status, out, err = run_cli("sig-gen", path)

      expect(status).to eq(0)
      expect(err).to include("skipped 1 method(s) whose generated RBS does not parse")
      expect(err).to include("bug in Rigor's RBS rendering")
      expect(err).to include("Widget#n")
      # stdout stays a valid, usable sig — the other method is still there, the broken one is simply absent.
      expect(out).to include("def s:")
      expect(out).not_to include("data-contrast")
    end

    it "prints RBS skeletons for instance defs that have no existing RBS" do
      path = write_fixture("lib/widget.rb", <<~RUBY)
        class Widget
          def n
            42
          end
        end
      RUBY

      status, out, err = run_cli("sig-gen", path)

      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out).to include("class Widget")
      expect(out).to include("def n: () -> 42")
      expect(out).to include("[new]")
    end

    it "emits a JSON payload via --format=json" do
      path = write_fixture("lib/widget.rb", "class Widget\n  def s\n    \"hi\"\n  end\nend\n")

      status, out, _err = run_cli("sig-gen", "--format=json", path)
      payload = JSON.parse(out)

      expect(status).to eq(0)
      expect(payload["candidates"].first).to include(
        "class" => "Widget", "method" => "s", "kind" => "instance",
        "classification" => "new_method", "rbs" => %(def s: () -> "hi")
      )
    end

    it "lists every skipped method in the JSON payload with its skip_reason (#778)" do
      path = write_fixture("lib/widget.rb",
                           "class Widget\n  def s\n    \"hi\"\n  end\n\n  def id(x = 1)\n    x\n  end\nend\n")

      status, out, err = run_cli("sig-gen", "--format=json", path)
      payload = JSON.parse(out)

      expect(status).to eq(0)
      expect(err).to eq("")
      expect(payload["candidates"].map { |c| c.values_at("method", "classification", "skip_reason") })
        .to contain_exactly(["s", "new_method", nil], ["id", "skipped", "sig.skipped.untyped-return"])
    end

    it "summarises the skipped methods on stderr in text mode and keeps stdout paste-clean (#778)" do
      path = write_fixture("lib/widget.rb",
                           "class Widget\n  def s\n    \"hi\"\n  end\n\n  def id(x = 1)\n    x\n  end\nend\n")

      status, out, err = run_cli("sig-gen", path)

      expect(status).to eq(0)
      expect(out).to include(%(def s: () -> "hi"))
      expect(out).not_to include("skipped")
      expect(err).to eq(
        "rigor sig-gen: skipped 1 method(s) it could not type or would not overwrite " \
        "(sig.skipped.untyped-return: 1). Run with --format=json to see each one with its skip_reason.\n"
      )
    end

    it "rejects --params=observed-strict (reserved for the capability-role catalog)" do
      path = write_fixture("lib/widget.rb", "class Widget; def n; 1; end; end\n")

      status, _out, err = run_cli("sig-gen", "--params=observed-strict", path)

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err).to include("reserved")
    end

    it "rejects unknown --params policies" do
      path = write_fixture("lib/widget.rb", "class Widget; def n; 1; end; end\n")

      status, _out, err = run_cli("sig-gen", "--params=mystery", path)

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err).to include("unsupported --params=mystery")
    end

    it "renders a --diff block when --diff is set" do
      path = write_fixture("lib/widget.rb", <<~RUBY)
        class Widget
          def n
            42
          end
        end
      RUBY

      status, out, _err = run_cli("sig-gen", "--diff", path)

      expect(status).to eq(0)
      expect(out).to include("--- ")
      expect(out).to include("+ def n: () -> 42")
    end

    it "lists sig-gen in the help text" do
      _status, out, _err = run_cli("help")

      expect(out).to include("sig-gen")
    end

    # Issue #227: print mode hard-coded the `class` keyword, so a module holding an emittable method was printed as
    # a class — RBS::DuplicatedDeclarationError once the real `module` declaration is loaded alongside it.
    it "prints the source's own module / class keyword and a Data class's ancestry" do
      path = write_fixture("lib/shapes.rb", <<~RUBY)
        module Geometry
          Pair = Data.define(:left)

          def self.origin
            "0,0"
          end
        end
      RUBY

      status, out, err = run_cli("sig-gen", path)

      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out).to include("module Geometry")
      expect(out).to include("class Geometry::Pair < ::Data")
      expect(out).not_to include("class Geometry\n")
    end

    describe "--params=observed (slice 3)" do
      def write_observed_project
        config_path = File.join(tmpdir, ".rigor.yml")
        File.write(config_path, "paths:\n  - lib\nsignature_paths: []\n")
        write_fixture("lib/calc.rb", "class Calc\n  def greet(name)\n    \"hi\"\n  end\nend\n")
        write_fixture("spec/calc_spec.rb", "c = Calc.new\nc.greet(\"Alice\")\nc.greet(\"Bob\")\n")
        config_path
      end

      it "emits observed argument types via the default spec/ observe path" do
        config = write_observed_project

        Dir.chdir(tmpdir) do
          status, out, _err = run_cli("sig-gen", "--params=observed", "--config=#{config}")
          expect(status).to eq(0)
          expect(out).to include(%(def greet: (String) -> "hi"))
        end
      end

      it "honours an explicit --observe=PATH" do
        config = write_observed_project

        Dir.chdir(tmpdir) do
          _, out, = run_cli("sig-gen", "--params=observed", "--observe=spec", "--config=#{config}")
          expect(out).to include(%(def greet: (String) -> "hi"))
        end
      end

      it "falls back to untyped when no observations match the def's arity" do
        config_path = File.join(tmpdir, ".rigor.yml")
        File.write(config_path, "paths:\n  - lib\nsignature_paths: []\n")
        write_fixture("lib/calc.rb", "class Calc\n  def add(a, b)\n    \"x\"\n  end\nend\n")
        write_fixture("spec/calc_spec.rb", "c = Calc.new\nc.add(1)\n")

        Dir.chdir(tmpdir) do
          _, out, = run_cli("sig-gen", "--params=observed", "--config=#{config_path}")
          expect(out).to include(%(def add: (untyped, untyped) -> "x"))
        end
      end
    end

    describe "--write (slice 2)" do
      def write_config(rel: "lib", sig: "sig")
        config_path = File.join(tmpdir, ".rigor.yml")
        File.write(config_path, "paths:\n  - #{rel}\nsignature_paths:\n  - #{sig}\n")
        config_path
      end

      it "creates a new sig file mirroring the source layout" do
        write_fixture("lib/widget.rb", "class Widget\n  def n; 42; end\nend\n")
        config = write_config

        Dir.chdir(tmpdir) do
          status, out, _err = run_cli("sig-gen", "--write", "--config=#{config}")
          expect(status).to eq(0)
          expect(out).to include("created")
        end

        expect(File.read(File.join(tmpdir, "sig/widget.rbs"))).to include("def n: () -> 42")
      end

      it "merges new methods into an existing sig file without touching authored declarations" do
        write_fixture("lib/widget.rb", "class Widget\n  def n; 42; end\n  def s; \"hi\"; end\nend\n")
        write_fixture("sig/widget.rbs", "class Widget\n  # keep me\n  def n: () -> 42\nend\n")
        config = write_config

        Dir.chdir(tmpdir) { run_cli("sig-gen", "--write", "--config=#{config}") }
        output = File.read(File.join(tmpdir, "sig/widget.rbs"))

        expect(output).to include("# keep me", "def n: () -> 42", %(def s: () -> "hi"))
      end

      it "leaves user-authored tighter-return declarations alone without --overwrite" do
        write_fixture("lib/widget.rb", "class Widget\n  def n; 4.2; end\nend\n")
        write_fixture("sig/widget.rbs", "class Widget\n  def n: () -> Numeric\nend\n")
        config = write_config

        Dir.chdir(tmpdir) { run_cli("sig-gen", "--write", "--config=#{config}") }

        expect(File.read(File.join(tmpdir, "sig/widget.rbs"))).to include("def n: () -> Numeric")
      end

      # #778's acceptance loop: a sidecar for every parameter shape must leave the next `rigor check` clean on
      # callers using every call shape, and a second sig-gen run must find nothing left to emit (#735's lesson:
      # a `--write` that makes the next run worse is worse than no write).
      it "writes every parameter shape, and the next check over callers of every call shape stays clean" do
        write_fixture("lib/demo.rb", <<~'RUBY')
          module Demo
            def self.optional(text = "x")       = "<#{text}>"
            def self.keyword(name:)             = "<#{name}>"
            def self.keyword_default(name: "x") = "<#{name}>"
            def self.splat(*parts)              = "<#{parts.join}>"
          end
        RUBY
        write_fixture("lib/caller.rb", <<~RUBY)
          class Caller
            def run
              [Demo.optional, Demo.optional("y"), Demo.keyword(name: "n"), Demo.keyword_default,
               Demo.keyword_default(name: 1), Demo.splat, Demo.splat(1, 2, 3)].map(&:upcase)
            end
          end
        RUBY
        config = write_config

        Dir.chdir(tmpdir) do
          expect(run_cli("sig-gen", "--write", "--config=#{config}").first).to eq(0)
          check_status, check_out, = run_cli("check", "--no-cache", "lib", "--config=#{config}")
          expect(check_status).to eq(0)
          expect(check_out).to include("No diagnostics")
          expect(run_cli("sig-gen", "--config=#{config}")[1]).to eq("No candidates\n")
        end
      end

      it "rewrites tighter-return declarations under --overwrite" do
        write_fixture("lib/widget.rb", "class Widget\n  def n; 4.2; end\nend\n")
        write_fixture("sig/widget.rbs", "class Widget\n  def n: () -> Numeric\nend\n")
        config = write_config

        Dir.chdir(tmpdir) { run_cli("sig-gen", "--write", "--overwrite", "--config=#{config}") }
        output = File.read(File.join(tmpdir, "sig/widget.rbs"))

        expect(output).to include("def n: () -> Float")
        expect(output).not_to include("Numeric")
      end

      # #1975: an `alias` in `sig/` declares its new name. The alias target here does not resolve, so the
      # class's definitions cannot be built and the generator still proposes `f` / `s2`; the writer must see
      # that `sig/` already declares them.
      it "does not insert a def beside an alias that declares the name, instance or singleton" do
        write_fixture("lib/widget.rb", <<~RUBY)
          class Widget
            def f; 1; end
            def self.s2; 2; end
            def h; 3; end
          end
        RUBY
        write_fixture("sig/widget.rbs", "class Widget\n  alias f missing\n  alias self.s2 self.missing\nend\n")
        config = write_config

        Dir.chdir(tmpdir) do
          status, out, = run_cli("sig-gen", "--write", "--overwrite", "--config=#{config}")
          expect(status).to eq(0)
          expect(out).to include("skipped 2 user-authored", "skipped Widget#f (user-authored)",
                                 "skipped Widget.s2 (user-authored)")
        end
        output = File.read(File.join(tmpdir, "sig/widget.rbs"))

        expect(output).to include("alias f missing", "alias self.s2 self.missing", "def h: () -> 3")
        expect(output).not_to match(/def (self\.)?(f|s2):/)
      end

      context "with the rbs-inline plugin auto-wired (see the type-of context above)", :rbs_inline_autowire do
        before do
          allow(Rigor::Configuration).to receive(:rbs_inline_library_resolvable?).and_return(true)
          require "rigor-rbs-inline"
          Rigor::Plugin.register(Rigor::Plugin::RbsInline) unless Rigor::Plugin.registered_for("rbs-inline")
        end

        # #1975: an `alias` in `sig/` is declared, never a replacement target: an inline-declared `f` is an
        # `inline_overwrite` candidate, and `--overwrite` must not delete the alias to put its `def` in.
        it "keeps an alias in sig/ when an inline-declared method of that name is written with --overwrite" do
          write_fixture("lib/w.rb", "class W\n  #: () -> Integer\n  def f; 1; end\n  def g; \"s\"; end\nend\n")
          write_fixture("sig/w.rbs", "class W\n  def g: () -> String\n  alias f g\nend\n")
          config = write_config

          Dir.chdir(tmpdir) do
            status, out, = run_cli("sig-gen", "--write", "--overwrite", "--config=#{config}")
            expect(status).to eq(0)
            expect(out).to include("skipped W#f (user-authored)")
          end

          expect(File.read(File.join(tmpdir, "sig/w.rbs"))).to eq("class W\n  def g: () -> String\n  alias f g\nend\n")
        end
      end

      # #1975: `--diff` proposes a change that `--write --overwrite` declines as user-authored (a `def self?.f`
      # is not replaced by a plain `def f`), and the write names it rather than printing nothing.
      it "reports a proposal it skipped as user-authored when the target is otherwise unchanged" do
        write_fixture("lib/m.rb", "module M\n  def f; 1; end\nend\n")
        write_fixture("sig/m.rbs", "module M\n  def self?.f: () -> untyped\nend\n")
        config = write_config

        Dir.chdir(tmpdir) do
          _, diff, = run_cli("sig-gen", "--diff", "--config=#{config}")
          expect(diff).to include("- def self?.f: () -> untyped", "+ def f: () -> Integer")

          status, out, = run_cli("sig-gen", "--write", "--overwrite", "--config=#{config}")
          expect(status).to eq(0)
          expect(out).not_to include("No changes")
          expect(out).to include("unchanged", "skipped 1 user-authored",
                                 "skipped M#f (user-authored): def f: () -> Integer")

          _, json, = run_cli("sig-gen", "--write", "--overwrite", "--format=json", "--config=#{config}")
          skipped = JSON.parse(json).fetch("results").flat_map { |r| r.fetch("skipped") }
          expect(skipped.map { |c| [c.fetch("method"), c.fetch("write_skip_reason")] }).to eq([%w[f user_authored]])
        end
        expect(File.read(File.join(tmpdir, "sig/m.rbs"))).to include("def self?.f: () -> untyped")
      end

      it "reports a member declared under a second signature path instead of dropping it silently" do
        write_fixture("lib/m.rb", "module M\n  def x; 1; end\nend\n")
        write_fixture("sig/other.rbs", "module Other\nend\n")
        write_fixture("extra/m.rbs", "module M\n  def x: () -> untyped\nend\n")
        config = File.join(tmpdir, ".rigor.yml")
        File.write(config, "paths:\n  - lib\nsignature_paths:\n  - sig\n  - extra\n")

        Dir.chdir(tmpdir) do
          status, out, = run_cli("sig-gen", "--write", "--overwrite", "--config=#{config}")
          expect(status).to eq(0)
          expect(out).to include("(outside sig root)", "skipped M#x (outside-sig-root): def x: () -> Integer")

          _, json, = run_cli("sig-gen", "--write", "--overwrite", "--format=json", "--config=#{config}")
          rows = JSON.parse(json).fetch("results").select { |r| r.fetch("action") == "skipped_outside_sig_root" }
          expect(rows.flat_map { |r| r.fetch("skipped") }.map { |c| c.fetch("write_skip_reason") })
            .to eq(["outside_sig_root"])
        end
        expect(File.read(File.join(tmpdir, "extra/m.rbs"))).to include("def x: () -> untyped")
      end

      it "rejects --write, --print, --diff combined" do
        status, _out, err = run_cli("sig-gen", "--write", "--print")

        # Two different mode flags are a usage error, not last-one-wins: `--check --write` must not quietly write.
        expect(status).to eq(Rigor::CLI::EXIT_USAGE)
        expect(err).to include("mutually exclusive")
      end
    end
  end

  describe "lsp subcommand (slice 1 stub)" do
    it "is listed in `rigor help`" do
      _status, out, _err = run_cli("help")

      expect(out).to include("lsp")
      expect(out).to include("Language Server")
    end

    it "returns 0 when stdin closes cleanly with no LSP messages" do
      # `rigor lsp` blocks reading LSP frames from $stdin via the gem's Io::Reader. An empty stdin hits EOF at once, so
      # the loop exits with exit_code=0 (no shutdown → server.exit_code stays nil → CLI returns 0). The process's own
      # stdin is not used: under an agent harness or an editor it stays open, and the read never returns.
      original_stdin = $stdin
      $stdin = StringIO.new
      status, _out, _err = run_cli("lsp")

      expect(status).to eq(0)
    ensure
      $stdin = original_stdin
    end

    it "returns EXIT_USAGE for an unsupported transport" do
      status, _out, err = run_cli("lsp", "--transport=tcp")

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err).to include("unsupported transport")
    end
  end

  describe "check --tmp-file / --instead-of (editor mode)" do
    let(:tmpdir) { Dir.mktmpdir("rigor-cli-editor-mode-") }

    after { FileUtils.remove_entry(tmpdir) }

    it "rejects --tmp-file alone" do
      status, _out, err = run_cli("check", "--tmp-file=/nonexistent", "lib")

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err).to include("--tmp-file and --instead-of must appear together")
    end

    it "rejects --instead-of alone" do
      status, _out, err = run_cli("check", "--instead-of=lib/foo.rb", "lib")

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err).to include("--tmp-file and --instead-of must appear together")
    end

    it "rejects a --tmp-file path that doesn't exist" do
      status, _out, err = run_cli(
        "check", "--tmp-file=#{File.join(tmpdir, 'ghost.rb')}",
        "--instead-of=lib/foo.rb", "lib"
      )

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err).to include("no such file or not readable")
    end

    it "analyzes the buffer's bytes under the logical path, emits diagnostics under the logical path" do
      Dir.chdir(tmpdir) do
        FileUtils.mkdir_p("lib")
        # On disk: clean.
        File.write(File.join("lib", "foo.rb"), "x = 1\n")
        # Buffer: parse error.
        physical = File.join(tmpdir, "buffer.rb")
        File.write(physical, "def broken\n")

        status, out, _err = run_cli(
          "check", "--format=json",
          "--tmp-file=#{physical}",
          "--instead-of=lib/foo.rb",
          "--no-stats",
          "lib"
        )

        expect(status).to eq(1)
        diagnostics = JSON.parse(out).fetch("diagnostics")
        paths = diagnostics.map { |d| d.fetch("path") }
        expect(paths).to include("lib/foo.rb")
        expect(paths).not_to include(physical)
      end
    end
  end

  # ADR-51 — CI-native diagnostic output formats.
  describe "check --format=sarif|github|gitlab (ADR-51)" do
    let(:tmpdir) { Dir.mktmpdir }

    after { FileUtils.remove_entry(tmpdir) }

    # A single reliable `call.undefined-method` (rule-bearing) diagnostic at line 2, column 3.
    def run_format(format)
      Dir.chdir(tmpdir) do
        File.write("demo.rb", "x = \"hello\"\nx.no_such_method_here\n")
        run_cli("check", "--no-cache", "--no-stats", "--format=#{format}", "demo.rb")
      end
    end

    it "renders every declared format and raises when FORMATS and the dispatch drift apart" do
      require "rigor/cli/diagnostic_formats"
      result = Rigor::Analysis::Result.new(diagnostics: [], stats: nil)

      Rigor::CLI::DiagnosticFormats::FORMATS.each do |format|
        expect(Rigor::CLI::DiagnosticFormats.render(result, format)).to be_a(String)
      end
      expect do
        Rigor::CLI::DiagnosticFormats.render(result, "nope")
      end.to raise_error(ArgumentError, /unsupported format/)
    end

    it "emits a valid SARIF 2.1.0 document with the diagnostic as a result" do
      status, out, _err = run_format("sarif")

      expect(status).to eq(1)
      doc = JSON.parse(out)
      expect(doc["version"]).to eq("2.1.0")
      run = doc.fetch("runs").fetch(0)
      expect(run.dig("tool", "driver", "name")).to eq("Rigor")
      expect(run.dig("tool", "driver", "version")).to eq(Rigor::VERSION)
      expect(run.dig("tool", "driver", "rules")).to include("id" => "call.undefined-method")

      result = run.fetch("results").fetch(0)
      expect(result["ruleId"]).to eq("call.undefined-method")
      expect(result["level"]).to eq("error")
      region = result.dig("locations", 0, "physicalLocation", "region")
      expect(region).to eq("startLine" => 2, "startColumn" => 3)
      uri = result.dig("locations", 0, "physicalLocation", "artifactLocation", "uri")
      expect(uri).to eq("demo.rb")
    end

    it "emits a GitHub Actions workflow command per diagnostic" do
      status, out, _err = run_format("github")

      expect(status).to eq(1)
      expect(out).to include(
        "::error file=demo.rb,line=2,col=3,title=call.undefined-method::"
      )
      # Message data follows the `::`.
      expect(out).to match(/::error .+::undefined method/)
    end

    it "emits a GitLab Code Quality report entry per diagnostic" do
      status, out, _err = run_format("gitlab")

      expect(status).to eq(1)
      entries = JSON.parse(out)
      entry = entries.fetch(0)
      expect(entry["check_name"]).to eq("call.undefined-method")
      expect(entry["severity"]).to eq("major")
      expect(entry.dig("location", "path")).to eq("demo.rb")
      expect(entry.dig("location", "lines", "begin")).to eq(2)
      # Fingerprint is a stable hex digest, identical across two runs.
      expect(entry["fingerprint"]).to match(/\A[0-9a-f]{64}\z/)
      _s, second, = run_format("gitlab")
      expect(JSON.parse(second).fetch(0)["fingerprint"]).to eq(entry["fingerprint"])
    end

    it "emits a Checkstyle XML document grouped by file" do
      status, out, _err = run_format("checkstyle")

      expect(status).to eq(1)
      expect(out).to start_with('<?xml version="1.0" encoding="UTF-8"?>')
      expect(out).to include("<checkstyle>").and include("</checkstyle>")
      expect(out).to include('<file name="demo.rb">')
      expect(out).to include(
        '<error line="2" column="3" severity="error" '
      )
      expect(out).to include('source="call.undefined-method"')
      # XML special characters in the message are escaped.
      expect(out).to include("&quot;hello&quot;")
    end

    it "emits a JUnit testsuite with a failure per diagnostic" do
      status, out, _err = run_format("junit")

      expect(status).to eq(1)
      expect(out).to include('<testsuite name="rigor" tests="1" failures="1">')
      expect(out).to include('<testcase name="demo.rb:2:3" classname="call.undefined-method">')
      expect(out).to include('<failure type="error" message=')
      expect(out).to include("</testsuite>")
    end

    it "emits a clean JUnit suite with one passing case for a clean file" do
      Dir.chdir(tmpdir) do
        File.write("clean.rb", "x = 1\n")
        status, out, _err = run_cli("check", "--no-cache", "--no-stats", "--format=junit", "clean.rb")

        expect(status).to eq(0)
        expect(out).to include('<testsuite name="rigor" tests="1" failures="0">')
        expect(out).to include('<testcase name="rigor" />')
      end
    end

    it "emits an empty GitHub stream and exits 0 for a clean file" do
      Dir.chdir(tmpdir) do
        File.write("clean.rb", "x = 1\n")
        status, out, _err = run_cli("check", "--no-cache", "--no-stats", "--format=github", "clean.rb")

        expect(status).to eq(0)
        expect(out).to eq("")
      end
    end

    it "emits TeamCity inspection service messages" do
      status, out, _err = run_format("teamcity")

      expect(status).to eq(1)
      expect(out).to include("##teamcity[inspectionType id='rigor'")
      expect(out).to include("##teamcity[inspection typeId='rigor'")
      expect(out).to include("file='demo.rb'").and include("line='2'").and include("SEVERITY='ERROR'")
    end

    it "rejects an unsupported format as a usage error" do
      status, _out, err = run_format("csv")

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err).to include("invalid argument: --format=csv")
    end
  end

  # ADR-51 WD7 — CI auto-detection (first-class native / second-class reviewdog).
  describe "check CI auto-detection (ADR-51 WD7)" do
    let(:tmpdir) { Dir.mktmpdir }

    after { FileUtils.remove_entry(tmpdir) }

    # The suite forces RIGOR_CI_DETECT=0 (spec_helper) for determinism; each example opts back in and simulates one
    # platform, restoring all touched keys afterwards.
    #
    # All known CI provider variables are also saved and cleared so that running the suite under a real CI (e.g. GitHub
    # Actions) does not bleed its own GITHUB_ACTIONS=true into tests that simulate a different platform.
    def with_ci_env(vars)
      all_provider_vars = Rigor::CiDetector::PROVIDERS.map { |p| p[:var] }
      keys = (vars.keys + ["RIGOR_CI_DETECT"] + all_provider_vars).uniq
      saved = keys.to_h { |k| [k, ENV.fetch(k, nil)] }
      keys.each { |k| ENV.delete(k) }
      ENV["RIGOR_CI_DETECT"] = "1"
      vars.each { |k, v| ENV[k] = v }
      yield
    ensure
      saved.each { |k, v| v.nil? ? ENV.delete(k) : (ENV[k] = v) }
    end

    def run_check_in(vars, *extra)
      Dir.chdir(tmpdir) do
        File.write("demo.rb", "x = \"hello\"\nx.no_such_method_here\n")
        with_ci_env(vars) { run_cli("check", "--no-cache", "--no-stats", *extra, "demo.rb") }
      end
    end

    it "augments default text output with github annotations under GitHub Actions" do
      status, out, _err = run_check_in("GITHUB_ACTIONS" => "true")

      expect(status).to eq(1)
      # The human text line is still present...
      expect(out).to include("demo.rb:2:3: error:")
      # ...and the workflow-command annotation is appended.
      expect(out).to include("::error file=demo.rb,line=2,col=3,title=call.undefined-method::")
    end

    it "augments with teamcity service messages under TeamCity" do
      status, out, _err = run_check_in("TEAMCITY_VERSION" => "2024.03")

      expect(status).to eq(1)
      expect(out).to include("demo.rb:2:3: error:")
      expect(out).to include("##teamcity[inspection typeId='rigor'")
    end

    it "prints a reviewdog hint to stderr under a second-class CI (CircleCI)" do
      status, out, err = run_check_in("CIRCLECI" => "true")

      expect(status).to eq(1)
      expect(out).to include("demo.rb:2:3: error:")
      expect(out).not_to include("::error")
      expect(err).to include("CircleCI detected").and include("reviewdog")
    end

    it "prints a format hint to stderr under GitLab CI" do
      _status, out, err = run_check_in("GITLAB_CI" => "true")

      expect(out).not_to include("\"fingerprint\"") # not the gitlab JSON itself
      expect(err).to include("GitLab CI detected").and include("--format gitlab")
    end

    it "does not augment when --no-ci-detect is passed" do
      status, out, err = run_check_in({ "GITHUB_ACTIONS" => "true" }, "--no-ci-detect")

      expect(status).to eq(1)
      expect(out).not_to include("::error file=")
      expect(err).not_to include("detected")
    end

    it "does not augment when an explicit --format is chosen" do
      status, out, _err = run_check_in({ "GITHUB_ACTIONS" => "true" }, "--format=json")

      expect(status).to eq(1)
      # JSON only — no annotation lines mixed into the machine stream.
      expect(out).not_to include("::error file=")
      expect { JSON.parse(out) }.not_to raise_error
    end
  end

  describe "annotate" do
    let(:tmpdir) { Dir.mktmpdir }

    after { FileUtils.remove_entry(tmpdir) }

    def write_fixture(name, contents)
      path = File.join(tmpdir, name)
      File.write(path, contents)
      path
    end

    it "annotates each line with its last-expression type" do
      path = write_fixture("a.rb", "a = 1\nb = 2\nc = a + b\n")

      status, out, err = run_cli("annotate", "--no-color", path)

      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out).to include("a = 1").and include("#=> 1")
      expect(out).to include("#=> 2")
      expect(out).to include("#=> 3")
    end

    # A comment and the data after `__END__` are not validated by Ruby, so a byte that is invalid in UTF-8 reaches the
    # line-wise regexps (`ANNOTATION_PATTERN`); the command must still annotate the code around it.
    it "annotates a file holding an invalid UTF-8 byte in a comment and after __END__" do
      path = write_fixture("a.rb", "# caf\xFF\na = 1\n__END__\n\xFF\xFE\n".b)

      status, out, err = run_cli("annotate", "--no-color", path)

      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out).to include("a = 1").and include("#=> 1")
    end

    # The trail byte of `"\x83\x5C"` is a backslash; scrubbing the source before Prism would let it escape the closing
    # quote. Prism must read the original bytes, honouring the magic comment.
    it "parses a Shift_JIS magic-comment file from its original bytes" do
      path = write_fixture("a.rb", "# -*- coding: shift_jis -*-\ns = \"\x83\x5C\"\nt = 1\n".b)

      status, out, err = run_cli("annotate", "--no-color", path)

      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out).to include("t = 1").and include("#=> 1")
    end

    it "reports the last expression of a multi-statement line" do
      path = write_fixture("a.rb", "1; 2; 3\n")

      _status, out, _err = run_cli("annotate", "--no-color", path)

      expect(out).to include("1; 2; 3").and include("#=> 3")
      expect(out).not_to include("#=> 1")
    end

    it "folds an `if` whose condition is statically falsey" do
      path = write_fixture("a.rb", "if nil\n  :then\nelse\n  :else\nend\n")

      _status, out, _err = run_cli("annotate", "--no-color", path)

      lines = out.lines
      expect(lines[0]).to include("#=> nil")
      expect(lines[1]).to include("#=> :then")
      expect(lines[2]).not_to include("#=>") # the bare `else`
      expect(lines[4]).to include("end").and include("#=> :else")
    end

    it "unions both branches of a single-line ternary on a maybe predicate" do
      path = write_fixture("a.rb", "b = rand(10) == 0 ? 2 : 3\n")

      _status, out, _err = run_cli("annotate", "--no-color", path)

      expect(out.lines[0]).to include("#=> 2 | 3")
    end

    it "unions both branches of a single-line `if`/`else` on a maybe predicate" do
      path = write_fixture("a.rb", "c = if rand == 0 then :then else :else end\n")

      _status, out, _err = run_cli("annotate", "--no-color", path)

      expect(out.lines[0]).to include("#=> :else | :then")
    end

    it "annotates a multi-line hash literal once, on its closing line, leaving pair lines bare" do
      source = <<~RUBY
        h = {
          1 => 1,
          1 => 2,
          1.0 => 3,
          1.00 => 4,
        }
        p h
      RUBY
      path = write_fixture("a.rb", source)

      status, out, err = run_cli("annotate", "--no-color", path)

      expect(err).to eq("")
      expect(status).to eq(0)
      lines = out.lines
      # Interior pair lines are not expressions — no `Dynamic[top]` fill noise.
      (1..4).each { |i| expect(lines[i]).not_to include("#=>") }
      # The scalar-key HashShape folds the literal to a value-pinned shape with last-wins on duplicate keys
      # (`1 => 1, 1 => 2` → `1 => 2`; `1.0 => 3, 1.00 => 4` share the float key `1.0` → `1.0 => 4`).
      expect(lines[5]).to start_with("}").and include("#=> { 1 => 2, 1.0 => 4 }")
      expect(lines[6]).to include("p h").and include("#=>")

      # Re-annotating the annotated output is stable (the multi-line-literal shape included).
      second_path = write_fixture("b.rb", out)
      _status, second, _err = run_cli("annotate", "--no-color", second_path)
      expect(second).to eq(out)
    end

    it "annotates `while`-loop body lines with the converged post-fixpoint types" do
      source = <<~RUBY
        def factorial(n)
          result = 1
          i = 1
          while i <= n
            result *= i
            i += 1
          end
          result
        end
      RUBY
      path = write_fixture("a.rb", source)

      _status, out, _err = run_cli("annotate", "--no-color", path)

      lines = out.lines
      # The loop body must reflect the converged (widened) bindings — never the cap-N intermediate constants of the
      # ADR-56 fixpoint (`1 | 2`), nor the RHS literal of the operator-write (`1`).
      expect(lines[4]).to include("result *= i").and include("#=> Integer")
      expect(lines[5]).to include("i += 1").and include("#=> Integer")
      expect(lines[0]).to include("#=> Integer")
    end

    it "annotates a block-header `do |i|` line with the parameter's binding, not Dynamic[top]" do
      source = <<~RUBY
        r = 1
        1.upto(5) do |i|
          r *= i
        end
        h = { x: 1 }
        h.each do |k, v|
          k
        end
      RUBY
      path = write_fixture("a.rb", source)

      _status, out, _err = run_cli("annotate", "--no-color", path)

      lines = out.lines
      # The header line's widest node is the BlockParametersNode — a non-expression whose evaluation falls back to
      # `Dynamic[top]`. The annotation must instead show the bound parameter type(s).
      expect(lines[1]).to include("1.upto(5) do |i|").and include("#=> Integer[1..5]")
      expect(lines[5]).to include("each do |k, v|").and include("#=> [:x, 1]")
      expect(out).not_to include("Dynamic")
    end

    it "annotates a `for` loop's `end` line with the collection it answers, not Dynamic[top]" do
      path = write_fixture("a.rb", "for i in 1..3\n  puts i\nend\n")

      _status, out, _err = run_cli("annotate", "--no-color", path)

      lines = out.lines
      # Issue #1216 — `for` is `(1..3).each { … }`, which answers the range.
      expect(lines[2]).to include("end").and include("#=> 1..3")
      expect(out).not_to include("Dynamic")
    end

    it "annotates a `def` header line with the method's inferred return type" do
      path = write_fixture("a.rb", "def greet(name)\n  \"Hello, \" + name\nend\n")

      _status, out, _err = run_cli("annotate", "--no-color", path)

      lines = out.lines
      expect(lines[0]).to include("def greet(name)").and include("#=> String")
      # The default annotation for the parameter (`Dynamic[top]`) is replaced by the return-type override on the header
      # line.
      expect(lines[0]).not_to include("Dynamic")
    end

    it "unions explicit `return` with the trailing expression on the def header" do
      path = write_fixture("a.rb", "def f(x)\n  return :odd if x.odd?\n  :even\nend\n")

      _status, out, _err = run_cli("annotate", "--no-color", path)

      expect(out.lines[0]).to include("def f(x)").and include("#=> :even | :odd")
    end

    # Issue #3906 — an empty body returns nil, so the def header annotates nil like a literal nil body does.
    it "annotates an empty-body `def` header with nil" do
      path = write_fixture("a.rb", "def empty\nend\n")

      _status, out, _err = run_cli("annotate", "--no-color", path)

      expect(out.lines[0]).to include("def empty")
      expect(out.lines[0]).to include("#=> nil")
    end

    it "reads UTF-8 source even when `Encoding.default_external` is US-ASCII" do
      # Em-dash + Japanese — the multi-byte content that triggers `invalid byte sequence in US-ASCII` from `String#sub`
      # downstream when the file is read under a US-ASCII default external encoding (the Nix sandbox / minimal locale
      # shape).
      path = write_fixture("a.rb", "# Hello — こんにちは\n1\n")

      original = Encoding.default_external
      begin
        Encoding.default_external = Encoding::US_ASCII
        status, out, err = run_cli("annotate", "--no-color", path)
      ensure
        Encoding.default_external = original
      end

      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out).to include("こんにちは").and include("#=> 1")
    end

    it "is idempotent — re-annotating does not stack comments" do
      path = write_fixture("a.rb", "a = 1\n")

      _status, first, _err = run_cli("annotate", "--no-color", path)
      File.write(path, first)
      _status, second, _err = run_cli("annotate", "--no-color", path)

      expect(second).to eq(first)
      expect(second.scan("#=>").size).to eq(1)
    end

    it "strips a pre-v0.2.0 `#=> dump_type:` annotation when re-annotating" do
      path = write_fixture("a.rb", "a = 1  #=> dump_type: 1\n")

      _status, out, _err = run_cli("annotate", "--no-color", path)

      expect(out).not_to include("dump_type")
      expect(out.lines[0]).to include("a = 1").and include("#=> 1")
    end

    it "owns the `#=>` marker — a hand-written annotation is replaced, xmpfilter-style" do
      path = write_fixture("a.rb", "a = 1 #=> stale\n")

      _status, out, _err = run_cli("annotate", "--no-color", path)

      expect(out).not_to include("stale")
      expect(out.lines[0]).to include("#=> 1")
    end

    it "leaves a `#=>` inside a string literal alone" do
      path = write_fixture("a.rb", %(s = "#=> not an annotation"\n))

      _status, out, _err = run_cli("annotate", "--no-color", path)

      expect(out.lines[0]).to include(%("#=> not an annotation"))
    end

    describe "bat integration (https://github.com/sharkdp/bat)" do
      # Runs annotate with PATH pointing at `dir` (optionally holding a fake `bat`), with colour forced on.
      def run_annotate_with_path(dir, *argv)
        original = ENV.fetch("PATH", "")
        ENV["PATH"] = dir
        out = StringIO.new
        err = StringIO.new
        status = described_class.start(["annotate", "--color", *argv], out: out, err: err)
        [status, out.string, err.string]
      ensure
        ENV["PATH"] = original
      end

      def write_fake_bat(dir)
        path = File.join(dir, "bat")
        # `/bin/cat` because the test replaces PATH wholesale, so a bare `cat` would not resolve inside the fake script.
        File.write(path, "#!/bin/sh\necho BATMARK\n/bin/cat\n")
        File.chmod(0o755, path)
        path
      end

      it "pipes through bat when colour is on and bat is on PATH" do
        fixture = write_fixture("a.rb", "1\n")
        write_fake_bat(tmpdir)

        status, out, err = run_annotate_with_path(tmpdir, fixture)

        expect(err).to eq("")
        expect(status).to eq(0)
        expect(out).to include("BATMARK").and include("#=> 1")
      end

      it "skips bat under --no-bat and falls back to the built-in colorizer" do
        fixture = write_fixture("a.rb", "1\n")
        write_fake_bat(tmpdir)

        _status, out, _err = run_annotate_with_path(tmpdir, "--no-bat", fixture)

        expect(out).not_to include("BATMARK")
        expect(out).to include("\e[")
      end

      it "warns and falls back when --bat is forced but bat is absent" do
        fixture = write_fixture("a.rb", "1\n")

        status, out, err = run_annotate_with_path(tmpdir, "--bat", fixture)

        expect(status).to eq(0)
        expect(err).to include("no `bat` executable found")
        expect(out).to include("\e[")
      end

      it "falls back to the built-in colorizer when bat fails mid-run" do
        fixture = write_fixture("a.rb", "1\n")
        path = File.join(tmpdir, "bat")
        File.write(path, "#!/bin/sh\nexit 1\n")
        File.chmod(0o755, path)

        status, out, err = run_annotate_with_path(tmpdir, fixture)

        expect(err).to eq("")
        expect(status).to eq(0)
        expect(out).to include("\e[")
      end
    end

    it "emits ANSI colour escapes when --color is forced" do
      path = write_fixture("a.rb", "1\n")

      _status, out, _err = run_cli("annotate", "--color", path)

      expect(out).to include("\e[")
    end

    it "reports a missing file" do
      status, _out, err = run_cli("annotate", "--no-color", "no_such_file.rb")

      expect(status).to eq(1)
      expect(err).to include("file not found")
    end

    it "reports a syntax error in the input" do
      path = write_fixture("bad.rb", "def broken(\n")

      status, _out, err = run_cli("annotate", "--no-color", path)

      expect(status).to eq(1)
      expect(err).to include("bad.rb:")
    end

    describe "NO_COLOR support (https://no-color.org)" do
      # Runs `rigor annotate` against an out stream that reports itself as a tty, with `NO_COLOR` set to `value` (or
      # unset when `value` is `:unset`).
      def run_annotate_tty(*argv, no_color: :unset)
        out = StringIO.new
        out.define_singleton_method(:tty?) { true }
        original = ENV.fetch("NO_COLOR", :absent)
        no_color == :unset ? ENV.delete("NO_COLOR") : ENV["NO_COLOR"] = no_color
        status = described_class.start(["annotate", *argv], out: out, err: StringIO.new)
        [status, out.string]
      ensure
        original == :absent ? ENV.delete("NO_COLOR") : ENV["NO_COLOR"] = original
      end

      it "colours a tty when NO_COLOR is unset" do
        path = write_fixture("a.rb", "1\n")

        _status, out = run_annotate_tty(path, no_color: :unset)

        expect(out).to include("\e[")
      end

      it "suppresses colour when NO_COLOR is present and non-empty" do
        path = write_fixture("a.rb", "1\n")

        _status, out = run_annotate_tty(path, no_color: "1")

        expect(out).not_to include("\e[")
      end

      it "still colours when NO_COLOR is the empty string" do
        path = write_fixture("a.rb", "1\n")

        _status, out = run_annotate_tty(path, no_color: "")

        expect(out).to include("\e[")
      end

      it "lets an explicit --color override NO_COLOR" do
        path = write_fixture("a.rb", "1\n")

        _status, out = run_annotate_tty("--color", path, no_color: "1")

        expect(out).to include("\e[")
      end
    end
  end

  # #920 — the template once hand-listed 7 of `ALL_RULES`'s 31 entries under "The shipped rules are"; a rule
  # landing without a template update silently reintroduces that drift. Running `init` for real (not reading the
  # template constant) is the only way to catch the CLI's actual `rigor explain`-eligible id set going stale.
  describe "init" do
    # `rigor init` reads the working directory's Gemfile.lock for its plugin suggestions, so these run in a temporary
    # directory rather than the repository's own lockfile.
    around do |example|
      Dir.mktmpdir { |dir| Dir.chdir(dir) { example.run } }
    end

    it "lists every ALL_RULES id, and only ALL_RULES ids, as rule identifiers in the written config" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, ".rigor.yml")

        status, = run_cli("init", "--path=#{path}")
        expect(status).to eq(0)

        written = File.read(path)
        rule_block = written[/each one catches\):\n(.*?)\n\s*#\s*A bare family token/m, 1]
        listed_ids = rule_block.scan(/[a-z]+(?:\.[a-z][a-z0-9-]*)+/).uniq

        expect(listed_ids.sort).to eq(Rigor::Analysis::CheckRules::ALL_RULES.sort)
      end
    end

    it "still writes YAML that round-trips through Configuration.load" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, ".rigor.yml")

        status, = run_cli("init", "--path=#{path}")
        expect(status).to eq(0)

        expect { Rigor::Configuration.load(path) }.not_to raise_error
      end
    end

    # Issue #1692 — a written `target_ruby` states the runtime, so the starter leaves it commented out.
    it "writes target_ruby commented out, so the loaded config states no runtime" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, ".rigor.yml")
        run_cli("init", "--path=#{path}")

        expect(File.read(path)).to match(/^# target_ruby: "4\.0"$/)
        expect(Rigor::Configuration.load(path).target_ruby_explicit?).to be(false)
      end
    end
  end

  # Issue #609 — the reporter's `rigor triage --format json > triage.json` died on a `SystemStackError`
  # raised deep in the RBS ancestry walk, left a 0-byte report behind, and their CI step read the exit
  # status as a pass. `SystemStackError` is not a `StandardError`, so every per-file and per-plugin rescue
  # on the way out declines it by design; what was missing is a top-level answer that names the failure and
  # says the report is empty rather than clean.
  describe "a fatal analysis error" do
    before { require "rigor/cli/check_command" }

    it "exits with the internal-error status and names the failure" do
      allow(Rigor::CLI::CheckCommand).to receive(:new).and_raise(SystemStackError.new("stack level too deep"))

      status, out, err = run_cli("check", "lib")

      expect(status).to eq(Rigor::CLI::EXIT_INTERNAL_ERROR)
      expect(status).not_to eq(0)
      expect(err).to include("rigor: analysis aborted: SystemStackError: stack level too deep")
      expect(err).to include("EMPTY rather than clean")
      expect(out).to eq("")
    end

    it "answers the same way for `triage`" do
      require "rigor/cli/triage_command"
      allow(Rigor::CLI::TriageCommand).to receive(:new).and_raise(NoMemoryError.new("failed to allocate memory"))

      status, _out, err = run_cli("triage")

      expect(status).to eq(Rigor::CLI::EXIT_INTERNAL_ERROR)
      expect(err).to include("rigor: analysis aborted: NoMemoryError")
    end

    # The counterpart that keeps the rescue narrow: a Ctrl-C is the user's own answer, not a Rigor defect,
    # and must still reach the shell as one.
    it "does not swallow an interrupt" do
      allow(Rigor::CLI::CheckCommand).to receive(:new).and_raise(Interrupt)

      expect { run_cli("check", "lib") }.to raise_error(Interrupt)
    end

    # And the must-still-succeed side: a run that does NOT raise keeps its own exit status.
    it "leaves an ordinary run's exit status alone" do
      status, _out, _err = run_cli("version")

      expect(status).to eq(0)
    end
  end
end
