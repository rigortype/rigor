# frozen_string_literal: true

require "stringio"

require "rigor/cli"
require "rigor/cli/docs_command"

# `rigor docs` serves the docs bundled with the gem OFFLINE (ADR-74). These examples exercise the real on-disk `docs/`
# tree so the contract an installed Rigor + the SKILL-driven UX depend on is verified end-to-end. The grammar mirrors
# `rigor skill`: the positional slot is a doc name; alternative outputs are flags (`--list` / `--path`).
RSpec.describe Rigor::CLI::DocsCommand do
  def run(argv)
    out = StringIO.new
    err = StringIO.new
    status = described_class.new(argv: argv.dup, out: out, err: err).run
    [status, out.string, err.string]
  end

  describe "index (no argument)" do
    it "prints the bundled llms.txt doc index" do
      status, out, = run([])
      expect(status).to eq(0)
      # ASCII-only assertions: the index is read with the external encoding, so a non-ASCII substring (an em-dash) would
      # clash.
      expect(out).to include("offline doc index")
      expect(out).to include("rigor docs <name>")
    end
  end

  describe "--list" do
    it "lists every bundled doc with an existing absolute path" do
      status, out, = run(["--list"])
      expect(status).to eq(0)
      expect(out).to include("install")
      expect(out).to include("manual/02-cli-reference")
      expect(out).to include("handbook/03-narrowing")
      out.each_line do |line|
        path = line.split("  ", 2).last.strip
        expect(File.file?(path)).to be(true), "expected #{path.inspect} to exist"
      end
    end

    it "filters to a single category" do
      status, out, = run(%w[--list handbook])
      expect(status).to eq(0)
      expect(out).to include("handbook/03-narrowing")
      expect(out).not_to include("manual/02-cli-reference")
    end

    it "errors on an unknown category" do
      status, _out, err = run(%w[--list bogus])
      expect(status).to eq(1)
      expect(err).to include("Unknown category: bogus")
      expect(err).to include("manual")
      expect(err).to include("handbook")
    end
  end

  describe "<name> (bare = print)" do
    it "prints the install guide with a provenance header" do
      status, out, = run(["install"])
      expect(status).to eq(0)
      expect(out).to start_with("<!-- rigor docs install ")
      expect(out).to include("Install Rigor")
    end

    it "serves the upgrade page under its lower-case name" do
      status, out, = run(["upgrade"])
      expect(status).to eq(0)
      expect(out).to start_with("<!-- rigor docs UPGRADE ")
      expect(out).to include("# Upgrading Rigor")
    end

    it "routes a repository-root document the upgrade page links" do
      status, _out, err = run(["CHANGELOG.md"])
      expect(status).to eq(1)
      expect(err).to include("`CHANGELOG.md` is not packaged")
      expect(err).not_to include("Unknown doc")
    end

    it "serves a packaged page asked for by its file name" do
      {
        "UPGRADE.md" => "UPGRADE", "install.md" => "install", "docs/UPGRADE.md" => "UPGRADE",
        "manual/02-cli-reference.md" => "02-cli-reference", "cli-reference.md" => "02-cli-reference",
        "docs/install" => "install", "docs/manual/02-cli-reference" => "02-cli-reference"
      }.each do |asked, page|
        status, out, err = run([asked])
        expect([asked, status, err]).to eq([asked, 0, ""])
        expect(out).to start_with("<!-- rigor docs #{page} ")
      end
    end

    it "does not claim an unpackaged root file for a name no document has" do
      %w[INSTALL.md README.md NOPE.md docs/README.md docs/manual/nope.md].each do |asked|
        status, _out, err = run([asked])
        expect(status).to eq(1)
        expect(err).to include("Unknown doc: #{asked}")
        expect(err).not_to include("not packaged")
      end
    end

    it "still routes a repository directory under the packaged tree" do
      _status, _out, err = run(["docs/manual/ci-templates"])
      expect(err).to include("it is `docs/manual/ci-templates` in the Rigor repository")
    end

    it "routes every bare key to a document the repository has" do
      root = File.expand_path("../../..", __dir__)
      described_class.const_get(:BARE_KEYS).each do |key|
        path = Rigor::CLI::DocLinks.repository_path(key)
        expect(File.file?(File.join(root, path))).to be(true), "#{key} names #{path}"
        status, _out, err = run([key])
        expect([status, err]).to match([1, include("it is `#{path}` in the Rigor repository")])
      end
    end

    it "accepts a chapter by its prefixed and stripped name" do
      _s1, prefixed, = run(["02-cli-reference"])
      _s2, stripped, = run(["cli-reference"])
      expect(prefixed).to include("CLI command reference")
      # The numeric-prefixed and stripped names resolve to the same page.
      expect(stripped).to eq(prefixed)
    end

    it "serves a handbook chapter by its category-qualified path" do
      status, out, = run(["handbook/03-narrowing"])
      expect(status).to eq(0)
      expect(out).to start_with("<!-- rigor docs 03-narrowing ")
    end

    it "errors with the qualified candidates on an ambiguous short name" do
      # `plugins` is a chapter slug in BOTH manual and handbook.
      status, _out, err = run(["plugins"])
      expect(status).to eq(1)
      expect(err).to include("Ambiguous doc name: plugins")
      expect(err).to include("manual/07-plugins")
      expect(err).to include("handbook/09-plugins")
    end

    it "resolves the new improvement-loop chapter" do
      status, out, = run(["17-driving-improvement"])
      expect(status).to eq(0)
      expect(out).to include("rigor-next-steps")
    end

    it "exits 1 with the available list on an unknown doc name" do
      status, _out, err = run(["no-such-doc"])
      expect(status).to eq(1)
      expect(err).to include("Unknown doc: no-such-doc")
      expect(err).to include("install")
    end
  end

  describe "--path <name>" do
    it "prints the absolute path on a single line" do
      status, out, = run(%w[--path editor-integration])
      expect(status).to eq(0)
      lines = out.strip.split("\n")
      expect(lines.size).to eq(1)
      expect(lines.first).to end_with("docs/manual/09-editor-integration.md")
      expect(File.file?(lines.first)).to be(true)
    end

    it "is a usage error when no name is given" do
      status, _out, err = run(["--path"])
      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err).to include("requires a doc name")
    end
  end

  describe "removed verb forms (dropped in v0.3.0)" do
    # The positional slot is a doc NAME, so a removed verb is now just an unknown name — no rewrite, no warning.
    it "treats `list` as a doc name" do
      status, _out, err = run(["list"])
      expect(status).to eq(1)
      expect(err).to include("Unknown doc: list")
    end

    it "treats `path` as a doc name" do
      status, _out, err = run(%w[path editor-integration])
      expect(status).to eq(1)
      expect(err).to include("Unknown doc: path")
    end
  end

  describe "help" do
    it "writes usage to stdout and exits 0" do
      status, out, = run(["help"])
      expect(status).to eq(0)
      expect(out).to include("Usage: rigor docs")
      expect(out).to include("--list")
    end
  end

  # #1860: under a C/POSIX locale the process default external encoding is US-ASCII. The bundled pages are UTF-8 and
  # carry non-ASCII text (em-dashes), so the body must be read as UTF-8 explicitly. Without that, `DocLinks.rewrite`
  # raises `ArgumentError: invalid byte sequence in US-ASCII`.
  describe "under a US-ASCII default external encoding (#1860)" do
    around do |example|
      previous = Encoding.default_external
      begin
        Encoding.default_external = Encoding::US_ASCII
        example.run
      ensure
        Encoding.default_external = previous
      end
    end

    it "prints a page with non-ASCII text and exits 0" do
      expect(Encoding.default_external).to eq(Encoding::US_ASCII)

      page = File.expand_path("../../../docs/handbook/01-getting-started.md", __dir__)
      page_text = File.read(page, encoding: Encoding::UTF_8)
      non_ascii_line = page_text.lines.find { |line| line.match?(/[^\x00-\x7F]/) }
      expect(non_ascii_line).not_to be_nil

      status, out, err = run(["handbook/01-getting-started"])
      expect(err).to eq("")
      expect(status).to eq(0)
      expect(out).to include(non_ascii_line.chomp)
    end
  end
end
