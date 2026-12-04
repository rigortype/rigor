# frozen_string_literal: true

require "stringio"

require "rigor/cli"
require "rigor/cli/plugin_command"

# `rigor plugin` (singular) exposes the plugin source Rigor bundles under `plugins/` and `examples/` so authors (and the
# `rigor-plugin-author` skill) can read a real, working plugin as a worked example. The examples here exercise the real
# on-disk tree so the contract the skill + AI agents depend on is verified end-to-end.
RSpec.describe Rigor::CLI::PluginCommand do
  def run(argv)
    out = StringIO.new
    err = StringIO.new
    status = described_class.new(argv: argv.dup, out: out, err: err).run
    [status, out.string, err.string]
  end

  describe "the default and --list" do
    it "lists production and example plugins with absolute directory paths" do
      status, out, err = run([])
      expect(status).to eq(0)
      expect(err).to eq("")
      expect(out).to include("rigor-activerecord")
      expect(out).to include("rigor-activesupport-core-ext")
      expect(out).to include("Production plugins")
      expect(out).to include("Example plugins")
      out.each_line do |line|
        next unless line.start_with?("  rigor-")

        path = line.split("  ").reject(&:empty?).last.strip
        expect(File.directory?(path)).to be(true), "expected #{path.inspect} to be a directory"
      end
    end

    it "gives --list the same listing as no argument" do
      expect(run(["--list"])).to eq(run([]))
    end

    it "mentions the engine source root and the Docker path caveat" do
      _status, out, = run(["--list"])
      expect(out).to include("Engine source root:")
      expect(out).to include("lib/rigor/plugin.rb")
      expect(out).to match(/container/i)
    end
  end

  describe "--path" do
    it "prints the absolute plugin directory on a single line" do
      status, out, = run(%w[--path rigor-activerecord])
      expect(status).to eq(0)
      lines = out.strip.split("\n")
      expect(lines.size).to eq(1)
      expect(lines.first).to end_with("plugins/rigor-activerecord")
      expect(File.directory?(lines.first)).to be(true)
    end

    it "resolves a name given without the rigor- prefix" do
      status, out, = run(%w[--path activerecord])
      expect(status).to eq(0)
      expect(out.strip).to end_with("plugins/rigor-activerecord")
    end

    it "exits 1 on an unknown plugin name" do
      status, _out, err = run(%w[--path no-such-plugin])
      expect(status).to eq(1)
      expect(err).to include("Unknown plugin: no-such-plugin")
    end

    it "is a usage error with the usage when no name is given" do
      status, out, err = run(["--path"])
      expect([status, out]).to eq([Rigor::CLI::EXIT_USAGE, ""])
      expect(err).to include("missing argument: --path").and include("Usage: rigor plugin")
    end

    it "is a usage error with the usage for an unknown option" do
      status, _out, err = run(["--bogus"])
      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err).to include("invalid option: --bogus").and include("Usage: rigor plugin")
    end
  end

  describe "<name>" do
    it "prints a header followed by the plugin's main lib source" do
      status, out, err = run(%w[rigor-activerecord])
      expect(status).to eq(0)
      expect(err).to eq("")
      expect(out).to start_with("# Rigor plugin: rigor-activerecord")
      expect(out).to include("# Directory:")
      expect(out).to include("# Sig:")
      expect(out).to match(/Rigor::Plugin|require|module/)
    end

    it "exits 1 on an unknown plugin name, with no did-you-mean for plugin names" do
      status, _out, err = run(%w[no-such-plugin])
      expect(status).to eq(1)
      expect(err).to include("Unknown plugin: no-such-plugin")
    end
  end

  describe "--root" do
    it "prints the gem root and key subdirectories" do
      status, out, = run(["--root"])
      expect(status).to eq(0)
      expect(out).to include("rigortype gem root:")
      expect(out).to include("plugins (production plugins)")
      expect(out).to include("public plugin API")
    end
  end

  # ADR-126 WD4: the pre-ADR-126 verbs were deprecated in v0.4.7 and removed in v0.5.0 (#3501). Each is now read as a
  # plugin name, so it reports an unknown plugin and points at the `--list` spelling.
  describe "the removed verbs" do
    [%w[list], %w[path rigor-activerecord], %w[print rigor-activerecord], %w[root]].each do |argv|
      it "reads `#{argv.join(' ')}` as an unknown plugin name" do
        status, out, err = run(argv)

        expect([status, out]).to eq([1, ""])
        expect(err).to eq("Unknown plugin: #{argv.first}\nRun `rigor plugin --list` to see the bundled plugins.\n")
      end
    end

    # Guard: no build left prints the verb spelling, so this survives removing any line of the removal.
    it "prints the new spellings in the listing and the body header" do
      expect(run(["--list"])[1]).to include("(use `rigor plugin <name>` to inline a body).")
      expect(run(["--root"])[1]).to include("(use `rigor plugin <name>` to inline a body).")
      expect(run(%w[rigor-activerecord])[1]).to include("# `rigor plugin rigor-activesupport-core-ext`).")
    end
  end

  describe "help" do
    it "writes usage to stdout and exits 0 for help, -h and --help" do
      %w[help -h --help].each do |flag|
        status, out, = run([flag])
        expect(status).to eq(0)
        expect(out).to start_with("Usage: rigor plugin")
        expect(out).to include("--path <name>")
      end
    end
  end

  describe "#option_parser" do
    it "describes the switches the command parses" do
      flags = described_class.new(argv: []).option_parser.top.list.filter_map { |sw| sw.long.first }
      expect(flags).to eq(%w[--path --list --root])
    end
  end
end
