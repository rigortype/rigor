# frozen_string_literal: true

require "fileutils"
require "json"
require "stringio"
require "tmpdir"

require "rigor/analysis/worker_session"
require "rigor/configuration"

# Issue #3520 — `call.self-undefined-method` reads the unresolved implicit-self calls recorded during the typing pass.
# The pool worker must record them under the same gate as the sequential runner, so a `--workers N` run reports what
# `--workers 0` reports, and a run where the rule is off installs no recorder in either path.
RSpec.describe "call.self-undefined-method across run shapes" do
  def run_cli(*argv)
    out = StringIO.new
    err = StringIO.new
    status = Rigor::CLI.start(argv, out: out, err: err)
    [status, out.string, err.string]
  end

  def write_config(extra = "")
    File.write(".rigor.yml", "paths:\n  - lib\n#{extra}")
  end

  around do |example|
    Dir.mktmpdir("rigor-self-undefined-") do |dir|
      Dir.chdir(File.realpath(dir)) do
        FileUtils.mkdir_p("lib")
        File.write("lib/a.rb", "class Foo\n  def bar\n    baz\n  end\nend\n")
        # `Qux#helper` is defined in a sibling file: neither path may report the call to it.
        File.write("lib/b.rb", "class Qux\n  def go\n    helper\n  end\nend\n")
        File.write("lib/c.rb", "class Qux\n  def helper = 1\nend\n")
        # Issue #3528 — typing `Go#go` infers `Zz#m`'s body in the sibling file and records its
        # miss into a1.rb's accumulator. The row belongs to z9.rb; a1.rb must stay silent.
        File.write("lib/a1.rb", "class Go\n  def go\n    Zz.new.m\n  end\nend\n")
        File.write("lib/z9.rb", "class Zz\n  def m\n    missing_z\n  end\nend\n")
        example.run
      end
    end
  end

  def self_undefined_rows(*extra)
    status, out, err = run_cli("check", "--format", "json", "--no-stats", "--no-cache", *extra)
    raise "rigor check failed (#{status}): #{err}" unless [0, 1].include?(status)

    JSON.parse(out).fetch("diagnostics").select { |row| row["rule"] == "call.self-undefined-method" }
        .map { |row| [File.basename(row["path"]), row["line"], row["column"], row["severity"]] }.sort
  end

  it "reports the same rows with and without a worker pool when the rule is opted in" do
    write_config("severity_overrides:\n  call.self-undefined-method: warning\n")

    expect(self_undefined_rows("--workers", "0")).to eq([["a.rb", 3, 5, "warning"], ["z9.rb", 3, 5, "warning"]])
    expect(self_undefined_rows("--workers", "2")).to eq([["a.rb", 3, 5, "warning"], ["z9.rb", 3, 5, "warning"]])
  end

  describe "the pool worker's recorder" do
    def session_for(extra)
      write_config(extra)
      Rigor::Analysis::WorkerSession.new(configuration: Rigor::Configuration.load(".rigor.yml"), cache_store: nil)
    end

    it "is installed once per analysed file when the rule is opted in, and the rows stay with their file" do
      session = session_for("severity_overrides:\n  call.self-undefined-method: warning\n")
      allow(Rigor::Analysis::SelfCallResolutionRecorder).to receive(:record_for).and_call_original

      first = guarded_session_analyze(session, File.expand_path("lib/a.rb"))
      second = guarded_session_analyze(session, File.expand_path("lib/c.rb"))

      expect(Rigor::Analysis::SelfCallResolutionRecorder).to have_received(:record_for).twice
      expect(first.map(&:rule)).to include("call.self-undefined-method")
      expect(second.map(&:rule)).not_to include("call.self-undefined-method")
    end

    [
      ["the default profile", ""],
      ["the rule in `disable:`",
       "severity_overrides:\n  call.self-undefined-method: warning\ndisable:\n  - call.self-undefined-method\n"],
      ["its `call` group in `disable:`",
       "severity_overrides:\n  call.self-undefined-method: warning\ndisable:\n  - call\n"]
    ].each do |label, extra|
      it "is never installed under #{label}" do
        session = session_for(extra)
        allow(Rigor::Analysis::SelfCallResolutionRecorder).to receive(:record_for).and_call_original

        rows = guarded_session_analyze(session, File.expand_path("lib/a.rb"))

        expect(Rigor::Analysis::SelfCallResolutionRecorder).not_to have_received(:record_for)
        expect(rows.map(&:rule)).not_to include("call.self-undefined-method")
      end
    end
  end

  describe "the activation gate the runner and the worker share" do
    def active?(hash)
      Rigor::Analysis::CheckRules::SelfUndefinedMethod.active?(Rigor::Configuration.new(hash))
    end

    let(:opted_in) { { "severity_overrides" => { "call.self-undefined-method" => "warning" } } }

    it "is on for an explicit override or a `call` family override, and off by default" do
      expect(active?(opted_in)).to be(true)
      expect(active?("severity_overrides" => { "call" => "warning" })).to be(true)
      expect(active?({})).to be(false)
    end

    # No shipped bleeding-edge feature turns the rule on, so a double carries the overlay to show the gate reads it.
    it "is on when the bleeding-edge overlay resolves the rule to a firing severity" do
      base = Rigor::Configuration.new({})
      configuration = instance_double(
        Rigor::Configuration,
        disabled_rules: base.disabled_rules, severity_profile: base.severity_profile,
        severity_overrides: base.severity_overrides,
        bleeding_edge_severity_overrides: { "call.self-undefined-method" => :warning }
      )

      expect(Rigor::Analysis::CheckRules::SelfUndefinedMethod.active?(configuration)).to be(true)
    end

    it "is off when the rule or its group is disabled" do
      expect(active?(opted_in.merge("disable" => ["call.self-undefined-method"]))).to be(false)
      expect(active?(opted_in.merge("disable" => ["call"]))).to be(false)
    end
  end
end
