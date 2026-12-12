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
