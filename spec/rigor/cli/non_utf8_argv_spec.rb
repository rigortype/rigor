# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "stringio"
require "tmpdir"

require "rigor/cli"

# #3470 — an argument that is not valid in its encoding made OptionParser raise `ArgumentError` from `Regexp#===`
# before any command ran, so every `rigor` command crashed with a backtrace. `CLI#run` normalises each argument once:
# bytes that are valid UTF-8 are read as UTF-8, anything else is kept as binary, and it is never refused.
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

  # The UTF-8 bytes of 日本.rb tagged EUC-JP: invalid in EUC-JP (what `LC_ALL=ja_JP.eucJP` hands rigor), but valid
  # UTF-8, and the name the file carries on disk.
  def eucjp_tagged_name
    String.new("日本.rb".b, encoding: Encoding::EUC_JP)
  end

  def within_tmpdir(&)
    Dir.mktmpdir { |dir| Dir.chdir(dir, &) }
  end

  it "does not raise for an invalid positional argument, and prints no backtrace" do
    within_tmpdir do
      status, _out, err = run_cli("version", invalid_utf8("\xFFx"))

      expect(status).to eq(0)
      expect(err).to eq("")
    end
  end

  it "treats an invalid positional path as a missing path, not as a crash" do
    within_tmpdir do
      _status, _out, err = run_cli("check", "--no-cache", "--no-stats", "--no-ci-detect", invalid_utf8("\xFFx"))

      expect(err.b).not_to match(/ArgumentError|from |invalid byte sequence/)
    end
  end

  it "gives the config usage error for an invalid --config= value" do
    within_tmpdir do
      status, out, err = run_cli("annotate", "--config=#{invalid_utf8("\xFFx")}", "ok.rb")

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(out).to eq("")
      expect(err.b).to start_with("rigor: config file not found:".b)
      expect(err.b).not_to match(/ArgumentError|from /)
    end
  end

  it "does not raise after `--` for an invalid argument" do
    within_tmpdir do
      status, _out, err = run_cli("version", "--", invalid_utf8("\xFFx"))

      expect(status).to eq(0)
      expect(err).to eq("")
    end
  end

  it "analyses a file named in UTF-8 when its argument is tagged EUC-JP (LC_ALL=ja_JP.eucJP)" do
    within_tmpdir do
      File.write("日本.rb", "nil.foo\n")
      expect(eucjp_tagged_name.valid_encoding?).to be(false)

      status, out, err = run_cli("check", "--format", "json", "--no-cache", "--no-stats", "--no-ci-detect",
                                 eucjp_tagged_name)

      expect(status).not_to eq(Rigor::CLI::EXIT_USAGE)
      expect(err.b).not_to match(/ArgumentError|not valid|from /)
      expect { JSON.parse(out) }.not_to raise_error
    end
  end

  it "analyses the same EUC-JP-tagged file after `--`" do
    within_tmpdir do
      File.write("日本.rb", "nil.foo\n")

      status, out, err = run_cli("check", "--format", "json", "--no-cache", "--no-stats", "--no-ci-detect", "--",
                                 eucjp_tagged_name)

      expect(status).not_to eq(Rigor::CLI::EXIT_USAGE)
      expect(err.b).not_to match(/ArgumentError|not valid|from /)
      expect { JSON.parse(out) }.not_to raise_error
    end
  end

  it "analyses the EUC-JP-tagged file with the default text output" do
    within_tmpdir do
      File.write("日本.rb", "nil.foo\n")

      status, _out, err = run_cli("check", "--no-stats", "--no-ci-detect", eucjp_tagged_name)

      expect(status).not_to eq(Rigor::CLI::EXIT_USAGE)
      expect(err.b).not_to match(/ArgumentError|not valid|from /)
    end
  end

  it "renders a binary (ASCII-8BIT) non-ASCII path as JSON, as under LC_ALL=C" do
    within_tmpdir do
      File.write("日本.rb", "nil.foo\n")

      status, out, err = run_cli("check", "--format", "json", "--no-cache", "--no-stats", "--no-ci-detect",
                                 File.expand_path("日本.rb").b)

      expect(status).not_to eq(Rigor::CLI::EXIT_USAGE)
      expect(err.b).not_to match(/ArgumentError|from /)
      expect { JSON.parse(out) }.not_to raise_error
    end
  end

  # The cache key is built in a child process under LC_ALL=C: an in-process run does not reach the cache-key path
  # the same way, and the child is how a shell user gets the ASCII-8BIT argv this example is about.
  it "runs the default cached check on a binary (ASCII-8BIT) non-ASCII path, as under LC_ALL=C" do
    within_tmpdir do
      File.write("日本.rb", "nil.foo\n")
      repo = File.expand_path("../../..", __dir__)

      _out, err, status = Open3.capture3({ "LC_ALL" => "C", "BUNDLE_GEMFILE" => File.join(repo, "Gemfile") },
                                         RbConfig.ruby, "-rbundler/setup", File.join(repo, "exe/rigor"),
                                         "check", "--no-stats", "--no-ci-detect", File.expand_path("日本.rb").b,
                                         stdin_data: "")

      expect(status.exitstatus).not_to eq(Rigor::CLI::EXIT_USAGE)
      expect(err.b).not_to match(/ArgumentError|from /)
    end
  end

  Rigor::CLI::HANDLERS.each_key do |command|
    it "does not raise for `rigor #{command}` with an invalid argument" do
      within_tmpdir do
        expect { run_cli(command, invalid_utf8("\xFFx")) }.not_to raise_error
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
