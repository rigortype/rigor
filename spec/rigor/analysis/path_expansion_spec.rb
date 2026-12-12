# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/analysis/path_expansion"
require "rigor/configuration"

# Issue #3472 — under `rigor mcp`'s regular-files restriction a FIFO named `*.rb` inside a source
# directory is dropped at expansion, so no downstream reader (the discovery index, the parser, the
# cache digest, the required-features scan) ever opens it. Outside the restriction the glob stands.
RSpec.describe Rigor::Analysis::PathExpansion do
  def write_rb(dir, name)
    path = File.join(dir, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "x = 1\n")
    path
  end

  describe ".directory_files" do
    it "drops a FIFO *.rb under the regular-files restriction, and keeps it outside" do
      Dir.mktmpdir("rigor-path-expansion-") do |dir|
        regular = write_rb(dir, "lib/a.rb")
        fifo = File.join(dir, "lib", "held.rb")
        File.mkfifo(fifo)

        restricted = Rigor::Configuration::Loader.regular_files_only do
          described_class.directory_files(File.join(dir, "lib"), [])
        end
        expect(restricted).to eq([regular])
        expect(described_class.directory_files(File.join(dir, "lib"), [])).to include(fifo)
      end
    end
  end

  # Issue #3486 — under a non-UTF-8 locale argv is tagged with the locale encoding while the names on
  # disk are UTF-8 bytes; expansion re-tags valid-UTF-8 bytes so the existing file is found.
  describe "locale-tagged paths" do
    def sjis_tagged(path)
      path.dup.force_encoding("Windows-31J")
    end

    it "finds a UTF-8-named file given a Windows-31J-tagged path in ruby_files and unusable" do
      Dir.mktmpdir("rigor-path-expansion-") do |dir|
        path = write_rb(dir, "日本.rb")

        expect(described_class.ruby_files([sjis_tagged(path)], [])).to eq([path])
        expect(described_class.unusable([sjis_tagged(path)])).to eq([])
        expect(described_class.unusable([sjis_tagged(File.join(dir, "missing.rb"))]))
          .to eq([[File.join(dir, "missing.rb"), "no such file or directory"]])
      end
    end

    it "finds UTF-8-named files under a Windows-31J-tagged directory in directory_files" do
      Dir.mktmpdir("rigor-path-expansion-") do |dir|
        path = write_rb(dir, "lib/日本.rb")

        expect(described_class.directory_files(sjis_tagged(File.join(dir, "lib")), [])).to eq([path])
      end
    end

    it "keeps a path whose bytes are not valid UTF-8 tagged as given" do
      bytes = "lib/\x82\xa0.rb".dup.force_encoding("Windows-31J")

      expect(described_class.normalize_path_encoding(bytes).encoding).to eq(Encoding.find("Windows-31J"))
    end

    it "never mutates (or thaws) its argument" do
      tagged = sjis_tagged("lib/日本.rb").freeze

      normalized = described_class.normalize_path_encoding(tagged)

      expect(normalized.encoding).to eq(Encoding::UTF_8)
      expect(tagged.encoding).to eq(Encoding.find("Windows-31J"))
      expect(tagged).to be_frozen
    end

    it "finds a UTF-8-named file given a Windows-31J-tagged configured path" do
      Dir.mktmpdir("rigor-path-expansion-") do |dir|
        path = write_rb(dir, "lib/日本.rb")
        configuration = Rigor::Configuration.new("paths" => [sjis_tagged(path)])

        expect(described_class.configured_files(configuration)).to eq([path])
      end
    end

    # Review of #3486 — the exclude base arrives locale-tagged (config dir / cwd) while glob
    # results are UTF-8; comparing them raised Encoding::CompatibilityError and crashed the run.
    it "applies excludes when the base is Windows-31J-tagged and the files are UTF-8" do
      Dir.mktmpdir("rigor-path-expansion-") do |dir|
        base = File.join(dir, "日本")
        file = write_rb(base, "lib/a.rb")
        excluded = write_rb(base, "vendor/b.rb")

        result = described_class.reject_excluded([file, excluded], ["vendor/**"], base: sjis_tagged(base))

        expect(result).to eq([file])
      end
    end
  end

  describe ".configured_files" do
    it "drops an existing non-regular entry under the restriction, and keeps a missing one verbatim" do
      Dir.mktmpdir("rigor-path-expansion-") do |dir|
        regular = write_rb(dir, "lib/a.rb")
        fifo = File.join(dir, "held.rb")
        File.mkfifo(fifo)
        missing = File.join(dir, "missing.rb")
        configuration = Rigor::Configuration.new("paths" => [File.join(dir, "lib"), fifo, missing])

        restricted = Rigor::Configuration::Loader.regular_files_only do
          described_class.configured_files(configuration)
        end
        expect(restricted).to eq([regular, missing])
        expect(described_class.configured_files(configuration)).to include(fifo)
      end
    end
  end
end
