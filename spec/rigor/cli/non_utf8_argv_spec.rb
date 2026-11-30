# frozen_string_literal: true

require "stringio"

require "rigor/cli"

# #3470 — an argument that is not valid in its encoding made OptionParser raise `ArgumentError` from `Regexp#===`
# before any command ran, so every `rigor` command crashed with a backtrace. `CLI#run` now refuses such an argument
# once, for every command, as the same `rigor:` usage error the other bad inputs get.
RSpec.describe "non-UTF-8 argv" do
  def run_cli(*argv)
    out = StringIO.new
    err = StringIO.new
    status = Rigor::CLI.start(argv, out: out, err: err)

    [status, out.string, err.string]
  end

  def invalid_utf8(text)
    String.new(text, encoding: Encoding::UTF_8)
  end

  it "refuses an invalid positional path with a usage error naming it, and no backtrace" do
    status, out, err = run_cli("annotate", invalid_utf8("\xFFx"))

    expect(status).to eq(Rigor::CLI::EXIT_USAGE)
    expect(out).to eq("")
    expect(err).to eq(%(rigor: argument is not valid UTF-8: "\\xFFx"\n))
  end

  it "refuses an invalid --config= value the same way, before OptionParser reads it" do
    status, out, err = run_cli("annotate", "--config=#{invalid_utf8("\xFFx")}", "ok.rb")

    expect(status).to eq(Rigor::CLI::EXIT_USAGE)
    expect(out).to eq("")
    expect(err).to eq(%(rigor: argument is not valid UTF-8: "--config=\\xFFx"\n))
  end

  Rigor::CLI::HANDLERS.each_key do |command|
    it "refuses an invalid argument for `rigor #{command}` before the command runs" do
      status, out, err = run_cli(command, invalid_utf8("\xFFx"))

      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(out).to eq("")
      expect(err).to start_with("rigor: argument is not valid UTF-8:")
      expect(err).not_to match(/from |ArgumentError/)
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
