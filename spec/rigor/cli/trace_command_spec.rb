# frozen_string_literal: true

require "json"
require "stringio"
require "tmpdir"

require "rigor/cli/trace_command"

RSpec.describe Rigor::CLI::TraceCommand do
  def run_cli(*argv)
    out = StringIO.new
    err = StringIO.new
    status = Rigor::CLI.start(argv, out: out, err: err)

    [status, out.string, err.string]
  end

  def with_demo_file
    Dir.mktmpdir do |dir|
      path = File.join(dir, "demo.rb")
      File.write(path, "a = 1\nb = a + (rand == 0 ? 1 : 2)\nc = b - a\n")
      yield path
    end
  end

  it "replays bind/union/dispatch frames sequentially on a non-TTY" do
    with_demo_file do |path|
      status, out, err = run_cli("trace", path)

      expect(status).to eq(0)
      expect(err).to eq("")
      expect(out).to include("bind     a ← 1")
      expect(out).to include("dispatch 1 #+(1 | 2)  →  2 | 3")
      expect(out).to include("union")
      expect(out).to include("┬─ scope ")
      expect(out).to include("· bind ")
    end
  end

  it "replays a file holding an invalid UTF-8 byte in a comment and after __END__" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "demo.rb")
      File.binwrite(path, "# caf\xFF\na = 1\n__END__\n\xFF\xFE\n")

      status, out, err = run_cli("trace", path)

      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out).to include("bind     a ← 1")
    end
  end

  it "parses a Shift_JIS magic-comment file from its original bytes" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "demo.rb")
      File.binwrite(path, "# -*- coding: shift_jis -*-\ns = \"\x83\x5C\"\nt = 1\n")

      status, _out, err = run_cli("trace", path)

      expect(err).to eq("")
      expect(status).to eq(0)
    end
  end

  # Prism's columns are byte columns, so the text the renderer slices must keep every byte in place: a multi-byte
  # invalid run (`\xE3\x81`, a truncated character) is scrubbed to one `?` per byte, not one `?` per run. The run is
  # in a binary-encoded literal, which every Prism accepts; Prism 2.2 rejects it in a UTF-8 regexp, as Onigmo does.
  it "highlights the right range after a multi-byte invalid run earlier on the line" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "demo.rb")
      File.binwrite(path, "# encoding: binary\nr = \"caf\xE3\x81\"; yy = 1 + 2\n")

      status, out, err = run_cli("trace", path)

      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out).to include("\e[7m1 + 2\e[0m")
    end
  end

  it "dumps the filtered event stream as JSON" do
    with_demo_file do |path|
      status, out, = run_cli("trace", "--format", "json", path)

      expect(status).to eq(0)
      events = JSON.parse(out)
      kinds = events.map { |e| e.fetch("kind") }.uniq
      expect(kinds).to contain_exactly("bind", "union", "dispatch")
      bind = events.find { |e| e["kind"] == "bind" }
      expect(bind["data"]).to eq("name" => "a", "type" => "1")
    end
  end

  it "includes enter/result frames under --verbose" do
    with_demo_file do |path|
      status, out, = run_cli("trace", "--format", "json", "--verbose", path)

      expect(status).to eq(0)
      kinds = JSON.parse(out).map { |e| e.fetch("kind") }.uniq
      expect(kinds).to include("enter", "result")
    end
  end

  it "filters frames to one line with --line" do
    with_demo_file do |path|
      status, out, = run_cli("trace", "--format", "json", "--line", "3", path)

      expect(status).to eq(0)
      lines = JSON.parse(out).map { |e| e.dig("location", "start_line") }.uniq
      expect(lines).to eq([3])
    end
  end

  it "replays a file containing multibyte characters (Prism offsets are bytes)" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "multibyte.rb")
      # An em dash before the code shifts every later byte offset off its character index; a multibyte literal exercises
      # the highlight slicing itself.
      File.write(path, "# コメント — note\na = \"あ\"\nb = a + \"い\"\n")

      status, out, err = run_cli("trace", path)

      expect(status).to eq(0)
      expect(err).to eq("")
      expect(out).to include("bind     a ← ")
    end
  end

  it "fails with a message when the file does not exist" do
    status, _out, err = run_cli("trace", "no_such_file.rb")

    expect(status).to eq(1)
    expect(err).to include("trace: file not found")
  end

  it "prints usage without a FILE argument" do
    status, _out, err = run_cli("trace")

    expect(status).to eq(Rigor::CLI::EXIT_USAGE)
    expect(err).to include("Usage: rigor trace")
  end
end
