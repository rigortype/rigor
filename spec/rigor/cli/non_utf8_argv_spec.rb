# frozen_string_literal: true

require "stringio"
require "tmpdir"

require "rigor/cli"

# #3470 — an argument that is not valid in its encoding made OptionParser raise `ArgumentError` from `Regexp#===`
# before any command ran, so every `rigor` command crashed with a backtrace. `CLI#run` re-tags such an argument as
# binary, which keeps its bytes and lets OptionParser match it; it is never refused, so a path that the base analysed
# (a file named in the locale's own encoding, or after `--`) still is.
RSpec.describe "non-UTF-8 argv" do
  def run_cli(*argv, stdin: "")
    out = StringIO.new
    err = StringIO.new
    original_stdin = $stdin
    $stdin = StringIO.new(stdin)
    status = Rigor::CLI.start(argv, out: out, err: err)

    [status, out.string, err.string]
  ensure
    $stdin = original_stdin
  end

  def invalid_utf8(text)
    String.new(text, encoding: Encoding::UTF_8)
  end

  it "does not raise for an invalid positional argument, and prints no backtrace" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        status, _out, err = run_cli("version", invalid_utf8("\xFFx"))

        expect(status).to eq(0)
        expect(err).to eq("")
      end
    end
  end

  it "treats an invalid positional path as a missing path, not as a crash" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        _status, _out, err = run_cli("check", "--no-cache", "--no-stats", "--no-ci-detect", invalid_utf8("\xFFx"))

        expect(err).not_to match(/ArgumentError|from |invalid byte sequence/)
      end
    end
  end

  it "gives the config usage error for an invalid --config= value" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        status, out, err = run_cli("annotate", "--config=#{invalid_utf8("\xFFx")}", "ok.rb")

        expect(status).to eq(Rigor::CLI::EXIT_USAGE)
        expect(out).to eq("")
        expect(err.b).to start_with("rigor: config file not found:".b)
        expect(err.b).not_to match(/ArgumentError|from /)
      end
    end
  end

  it "does not raise after `--` for an invalid argument" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        status, _out, err = run_cli("version", "--", invalid_utf8("\xFFx"))

        expect(status).to eq(0)
        expect(err).to eq("")
      end
    end
  end

  it "analyses a real file whose name is valid in its own EUC-JP encoding" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        name = "日本.rb".encode(Encoding::EUC_JP)
        File.write(name, "x = 1\n")

        status, _out, err = run_cli("check", "--no-cache", "--no-stats", "--no-ci-detect", name)

        expect(status).not_to eq(Rigor::CLI::EXIT_USAGE)
        expect(err).not_to match(/not valid|ArgumentError|from /)
      end
    end
  end

  it "analyses the same EUC-JP file after `--`" do
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        name = "日本.rb".encode(Encoding::EUC_JP)
        File.write(name, "x = 1\n")

        status, _out, err = run_cli("check", "--no-cache", "--no-stats", "--no-ci-detect", "--", name)

        expect(status).not_to eq(Rigor::CLI::EXIT_USAGE)
        expect(err).not_to match(/not valid|ArgumentError|from /)
      end
    end
  end

  Rigor::CLI::HANDLERS.each_key do |command|
    it "does not raise for `rigor #{command}` with an invalid argument" do
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do
          expect { run_cli(command, invalid_utf8("\xFFx"), stdin: "") }.not_to raise_error
        end
      end
    end
  end

  it "accepts a valid non-ASCII UTF-8 argument unchanged" do
    status, out, err = run_cli("version", "日本.rb")

    expect(status).to eq(0)
    expect(out).to start_with("rigor ")
    expect(err).to eq("")
  end

  it "accepts ASCII-only arguments in a binary encoding, as under LC_ALL=C" do
    status, out, err = run_cli("version", "plain.rb".b)

    expect(status).to eq(0)
    expect(out).to start_with("rigor ")
    expect(err).to eq("")
  end
end
