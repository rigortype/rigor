# frozen_string_literal: true

require "fileutils"
require "json"
require "stringio"
require "tmpdir"

require "rigor/language_server"

# Issue #2545 — `suppression.unused` is decided inside per-file analysis, so every run shape that serves or recomputes a
# file's rows must give the cold sequential answer: a worker pool, a warm result cache, an incremental recheck after an
# edit, a baselined run and the language server's publish. These are guards: the rule has no shape-specific code, and
# each example fails only if a shape stops carrying the per-file rows it already carries for every other rule.
RSpec.describe "suppression.unused across run shapes" do
  def run_cli(*argv)
    out = StringIO.new
    err = StringIO.new
    status = Rigor::CLI.start(argv, out: out, err: err)
    [status, out.string, err.string]
  end

  around do |example|
    Dir.mktmpdir("rigor-suppression-unused-") do |dir|
      Dir.chdir(File.realpath(dir)) do
        File.write(".rigor.yml", "paths:\n  - lib\n")
        FileUtils.mkdir_p("lib")
        # `b.rb` defines `B#foo` with no parameters, so the first marker suppresses a wrong arity and the second is
        # idle. Emptying `b.rb` leaves `B` unknown and idles the first, which an incremental recheck must notice.
        File.write("lib/b.rb", "class B\n  def foo = 1\nend\n")
        File.write("lib/a.rb", <<~RUBY)
          B.new.foo(1) # rigor:disable call.wrong-arity
          B.new.foo # rigor:disable call.wrong-arity
        RUBY
        File.write("lib/c.rb", "1 + 2 # rigor:disable call.wrong-arity, flow\n")
        File.write("lib/d.rb", "# rigor:disable-file flow.dead-assignment\nx = 1\n")
        example.run
      end
    end
  end

  def unused_rows(*extra)
    status, out, err = run_cli("check", "--format", "json", "--no-stats", *extra)
    raise "rigor check failed (#{status}): #{err}" unless [0, 1].include?(status)

    JSON.parse(out).fetch("diagnostics").select { |row| row["rule"] == "suppression.unused" }
        .map { |row| [File.basename(row["path"]), row["line"], row["column"]] }.sort
  end

  let(:expected) { [["a.rb", 2, 11], ["c.rb", 1, 7], ["d.rb", 1, 1]] }

  it "reports the same rows with and without a worker pool" do
    expect(unused_rows("--no-cache", "--workers", "0")).to eq(expected)
    expect(unused_rows("--no-cache", "--workers", "2")).to eq(expected)
  end

  it "reports the same rows from a warm result cache as from a cold run" do
    expect(unused_rows).to eq(expected)
    expect(unused_rows).to eq(expected)
  end

  it "keeps every incremental recheck equal to a full run when edits replay" do
    status, out, err = run_cli("check", "--verify-incremental", "--verify-incremental-edits", "4", "--no-stats")

    expect(err).to eq("")
    expect(out).to include("--verify-incremental OK")
    expect(status).to eq(0)
  end

  it "still credits a marker whose diagnostic the baseline also lists" do
    File.write("lib/a.rb", "B.new.foo(1) # rigor:disable call.wrong-arity\nB.new.foo(1)\n")
    run_cli("baseline", "generate", "--output", "baseline.yml")
    File.write(".rigor.yml", "paths:\n  - lib\nbaseline: baseline.yml\n")

    expect(unused_rows("--no-cache").map(&:first)).not_to include("a.rb")
  end

  it "publishes the same row over the language server for an open buffer" do
    writer = Class.new do
      attr_reader :payloads

      def initialize = (@payloads = [])
      def write(payload) = @payloads << payload
    end.new
    buffer_table = Rigor::LanguageServer::BufferTable.new
    context = Rigor::LanguageServer::ProjectContext.new(configuration: Rigor::Configuration.load(".rigor.yml"))
    publisher = Rigor::LanguageServer::DiagnosticPublisher.new(
      writer: writer, buffer_table: buffer_table, project_context: context
    )
    uri = "file://#{File.join(Dir.pwd, 'lib/c.rb')}"
    buffer_table.open(uri: uri, bytes: File.read("lib/c.rb"), version: 1)

    publisher.publish_for(uri)

    rows = writer.payloads.last.dig(:params, :diagnostics).select { |row| row[:code] == "suppression.unused" }
    expect(rows.map { |row| row.dig(:range, :start).values_at(:line, :character) }).to eq([[0, 6]])
  end
end
