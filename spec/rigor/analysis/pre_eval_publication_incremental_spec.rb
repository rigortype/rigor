# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "stringio"
require "tmpdir"

# Issue #3535 (ADR-134 slice F2) — a `pre_eval:` constant is typed against the project's own definitions, so its
# published type moves with an edit to a file the `pre_eval:` list does not name. The snapshot fingerprint digests
# the listed files' bytes only; the snapshot therefore carries the publication (`{name => exact type key}`) and a
# recheck diffs it against the one it types, re-checking the `constant:` readers of every name that moved.
#
# The oracle is a cold, cache-less run of the same tree; the driver is a fresh `IncrementalSession` per process,
# as in `pre_eval_incremental_spec.rb`.
RSpec.describe "pre_eval constant publication — incremental carried part" do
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

  def write(relative, body)
    path = File.join(tmp, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, body)
    path
  end

  def config_for(pre_eval)
    Rigor::Configuration.new("paths" => [File.join(tmp, "lib")], "pre_eval" => pre_eval)
  end

  def dumped(result)
    result.select { |row| row[2] == "dump.type" }.map { |row| [row[0], row[3]] }
  end

  let(:tmp) { File.realpath(Dir.mktmpdir("rigor-pre-eval-publication-")) }
  let(:snapshot) { Rigor::Cache::IncrementalSnapshot.new(root: File.join(tmp, ".cache")) }
  let(:builder_int) { "class Builder\n  def self.limit\n    10\n  end\nend\n" }
  let(:builder_str) { "class Builder\n  def self.limit\n    \"10\"\n  end\nend\n" }
  let(:user) { "class User\n  def go\n    Rigor::Testing.dump_type(LIMIT)\n    LIMIT + 1\n  end\nend\n" }

  # The run reads `Gemfile.lock` and `sig/` off the working directory; the fixture has neither.
  around { |example| Dir.chdir(tmp) { example.run } }

  after { FileUtils.remove_entry(tmp) }

  def write_issue_fixture
    write("lib/user.rb", user)
    write("lib/builder.rb", builder_int)
    config_for([write("config/pre.rb", "LIMIT = Builder.limit\n")])
  end

  it "re-checks the reader when the method the constant is typed through changes its return (the issue)" do
    config = write_issue_fixture
    first, warm = process_run(config)
    expect(warm).to be(false)
    expect(dumped(first)).to eq([["user.rb", "dump_type: Integer"]])

    write("lib/builder.rb", builder_str)
    second, warm, analysed = process_run(config)
    expect(second).to eq(cold_run(config))
    expect(dumped(second)).to eq([["user.rb", "dump_type: String"]])
    expect(warm).to be(true)
    expect(analysed).to eq(%w[builder.rb user.rb])

    # The publication the second run stored is the one it typed: an unchanged tree re-analyses nothing.
    third, warm, analysed = process_run(config)
    expect(third).to eq(second)
    expect(warm).to be(true)
    expect(analysed).to eq([])
  end

  # The issue's own steps, through the command: `.rigor.yml`, the default snapshot under `.rigor/`, relative paths.
  it "prints what --no-cache prints for the issue's edit through `rigor check --incremental`" do
    write_issue_fixture
    write(".rigor.yml", "paths:\n  - lib\npre_eval:\n  - config/pre.rb\n")
    check = lambda do |*flags|
      out = StringIO.new
      status = Rigor::CLI.start(["check", "--workers=0", "--no-stats", *flags], out: out, err: StringIO.new)
      [status, out.string]
    end
    expect(check.call("--incremental").last).to include("lib/user.rb:3:20: info: dump_type: Integer")

    write("lib/builder.rb", builder_str)
    warm = check.call("--incremental")
    expect(warm).to eq(check.call("--no-cache"))
    expect(warm.last).to include("lib/user.rb:3:20: info: dump_type: String")
  end

  it "gives the same answer with a worker pool" do
    config = write_issue_fixture
    process_run(config, workers: 2)
    write("lib/builder.rb", builder_str)
    pooled, warm, analysed = process_run(config, workers: 2)
    expect(pooled).to eq(cold_run(config))
    expect(dumped(pooled)).to eq([["user.rb", "dump_type: String"]])
    expect(warm).to be(true)
    expect(analysed).to eq(%w[builder.rb user.rb])
  end

  it "serves the reader when the method's body is edited and the published type is the same" do
    config = write_issue_fixture
    process_run(config)
    write("lib/builder.rb", "class Builder\n  def self.limit\n    5 + 6\n  end\nend\n")
    second, warm, analysed = process_run(config)
    expect(second).to eq(cold_run(config))
    expect(dumped(second)).to eq([["user.rb", "dump_type: Integer"]])
    expect(warm).to be(true)
    expect(analysed).to eq(%w[builder.rb])
  end

  it "re-checks a file that reads the constant only through another file's method" do
    config = write_issue_fixture
    # Two callers: the second one's answer for `User#go` comes from the return memo the first one filled.
    write("lib/caller.rb", "Rigor::Testing.dump_type(User.new.go)\n")
    write("lib/caller2.rb", "Rigor::Testing.dump_type(User.new.go)\n")
    first, = process_run(config)
    expect(dumped(first)).to include(["caller.rb", "dump_type: Integer"], ["caller2.rb", "dump_type: Integer"])

    write("lib/builder.rb", builder_str)
    second, warm, analysed = process_run(config)
    expect(second).to eq(cold_run(config))
    expect(dumped(second).map(&:last)).not_to include("dump_type: Integer")
    expect(warm).to be(true)
    expect(analysed).to eq(%w[builder.rb caller.rb caller2.rb user.rb])
  end

  # A constant written from another constant of the same listed file is not published today (it reads
  # `Dynamic[top]` cold), so this pins only that the warm run agrees with the cold one on both readers.
  it "agrees with a cold run on a pre_eval constant written from another pre_eval constant" do
    write("lib/user.rb", user)
    write("lib/second.rb", "Rigor::Testing.dump_type(SECOND)\n")
    write("lib/builder.rb", builder_int)
    config = config_for([write("config/pre.rb", "LIMIT = Builder.limit\nSECOND = LIMIT\n")])
    first, = process_run(config)
    expect(dumped(first)).to eq([["second.rb", "dump_type: Dynamic[top]"], ["user.rb", "dump_type: Integer"]])

    write("lib/builder.rb", builder_str)
    second, warm, = process_run(config)
    expect(second).to eq(cold_run(config))
    expect(dumped(second)).to eq([["second.rb", "dump_type: Dynamic[top]"], ["user.rb", "dump_type: String"]])
    expect(warm).to be(true)
  end

  it "re-checks the reader of a pre_eval constant that reads a constant lib defines" do
    write("lib/user.rb", user)
    write("lib/settings.rb", "module Settings\n  DEFAULT = 10\nend\n")
    config = config_for([write("config/pre.rb", "LIMIT = Settings::DEFAULT\n")])
    first, = process_run(config)
    expect(dumped(first)).to eq([["user.rb", "dump_type: Integer"]])

    write("lib/settings.rb", "module Settings\n  DEFAULT = \"ten\"\nend\n")
    second, = process_run(config)
    expect(second).to eq(cold_run(config))
    expect(second).not_to eq(first)
  end

  it "re-checks the reader when the method is deleted and the constant stops being published" do
    config = write_issue_fixture
    process_run(config)
    write("lib/builder.rb", "class Builder\nend\n")
    second, warm, analysed = process_run(config)
    expect(second).to eq(cold_run(config))
    expect(dumped(second)).not_to include(["user.rb", "dump_type: Integer"])
    expect(warm).to be(true)
    expect(analysed).to include("user.rb")
  end

  # The publication names a constant by its qualified name; a reader's edge is keyed on the last segment alone,
  # whichever spelling it read the constant by.
  it "re-checks the readers of a namespaced constant, by its qualified name and from inside the namespace" do
    write("lib/builder.rb", builder_int)
    write("lib/ra.rb", "Rigor::Testing.dump_type(A::LIMIT)\n")
    write("lib/rb.rb", "Rigor::Testing.dump_type(B::LIMIT)\n")
    write("lib/rc.rb", "module A\n  class In\n    def f\n      Rigor::Testing.dump_type(LIMIT)\n    end\n  end\nend\n")
    pre = "module A\n  LIMIT = Builder.limit\nend\n\nmodule B\n  LIMIT = 1\nend\n"
    config = config_for([write("config/pre.rb", pre)])
    first, = process_run(config)
    expect(dumped(first)).to eq([%w[ra.rb Integer], %w[rb.rb Integer], %w[rc.rb Integer]].map do |file, type|
      [file, "dump_type: #{type}"]
    end)

    write("lib/builder.rb", builder_str)
    second, warm, = process_run(config)
    expect(second).to eq(cold_run(config))
    expect(dumped(second)).to eq([%w[ra.rb String], %w[rb.rb Integer], %w[rc.rb String]].map do |file, type|
      [file, "dump_type: #{type}"]
    end)
    expect(warm).to be(true)
  end

  it "re-checks the reader when the method appears and the constant starts being published" do
    write("lib/user.rb", user)
    write("lib/builder.rb", "class Builder\nend\n")
    config = config_for([write("config/pre.rb", "LIMIT = Builder.limit\n")])
    first, = process_run(config)
    expect(dumped(first)).not_to include(["user.rb", "dump_type: Integer"])

    write("lib/builder.rb", builder_int)
    second, warm, = process_run(config)
    expect(second).to eq(cold_run(config))
    expect(dumped(second)).to eq([["user.rb", "dump_type: Integer"]])
    expect(warm).to be(true)
  end

  it "runs cold when the pre_eval: list changes" do
    config = write_issue_fixture
    process_run(config)
    other = write("config/other.rb", "LIMIT = \"x\"\n")
    relisted = config_for([other])
    second, warm = process_run(relisted)
    expect(warm).to be(false)
    expect(second).to eq(cold_run(relisted))
    expect(dumped(second)).to eq([["user.rb", "dump_type: String"]])
  end

  it "re-checks the reader on every run while the published type has no key" do
    allow(Rigor::Cache::ValueDigest).to receive(:exact_digest).and_raise(Rigor::Cache::ValueDigest::Uncanonicalisable)
    config = write_issue_fixture
    process_run(config)
    write("lib/other.rb", "class Other\nend\n")
    second, warm, analysed = process_run(config)
    expect(second).to eq(cold_run(config))
    expect(warm).to be(true)
    expect(analysed).to eq(%w[other.rb user.rb])
  end

  it "re-analyses the project when the snapshot holds no publication" do
    config = write_issue_fixture
    process_run(config)
    fingerprint = Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: config, roots: config.paths)
    payload = snapshot.load(fingerprint: fingerprint)
    expect(payload.pre_eval_publication.keys).to eq(["LIMIT"])
    snapshot.save(fingerprint: fingerprint, payload: payload.with(pre_eval_publication: nil))

    write("lib/other.rb", "class Other\nend\n")
    second, warm = process_run(config)
    expect(warm).to be(false)
    expect(second).to eq(cold_run(config))
    expect(snapshot.load(fingerprint: fingerprint).pre_eval_publication.keys).to eq(["LIMIT"])
  end
end
