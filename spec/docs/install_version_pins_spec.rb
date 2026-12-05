# frozen_string_literal: true

# The install recipes name a Rigor version (ADR-27 WD6, #3632). A literal version goes stale at the next
# release, so this gate holds every one of them to `Rigor::VERSION`: release prep bumps the version and
# this spec then lists the recipes to bump with it.
require "spec_helper"
require "rigor/version"

RSpec.describe "install recipe version pins" do
  let(:root) { File.expand_path("../..", __dir__) }
  let(:templates) { Dir.glob("docs/manual/ci-templates/*.yml", base: root).sort }
  let(:files) do
    %w[
      README.md
      docs/install.md
      docs/UPGRADE.md
      docs/handbook/01-getting-started.md
      docs/manual/01-installation.md
      docs/manual/11-ci.md
      docs/manual/14-rails-quickstart.md
      docs/manual/19-effect-labels.md
      docs/manual/ci-templates/README.md
    ] + templates
  end
  # A version after one of the spellings that selects a release; `<LATEST>` and `X.Y.Z` stay placeholders.
  let(:exact) do
    spellings = [
      "gem:rigortype@", 'gem install rigortype (?:-v|--version)[ =]?"?', 'ghcr\.io/rigortype/rigor:',
      "github:rigortype/rigor/v"
    ]
    /(?:#{spellings.join('|')})(\d+(?:\.\d+)+)/
  end
  let(:constraint) { /gem "rigortype", "~> (\d+\.\d+)"/ }

  define_method(:offenses) do |pattern, expected|
    files.flat_map do |file|
      File.foreach(File.join(root, file)).with_index(1).flat_map do |line, number|
        line.scan(pattern).flatten.reject { |found| found == expected }.map { |found| "#{file}:#{number} #{found}" }
      end
    end
  end

  it "reads the recipes it claims to" do
    text = files.map { |file| File.read(File.join(root, file)) }.join
    expect(text.scan(exact).size).to be >= 10
    expect(text.scan(constraint).size).to be >= 3
    expect(templates.size).to be >= 4
  end

  it "names the current version in every exact pin" do
    expect(offenses(exact, Rigor::VERSION)).to be_empty
  end

  it "names the current minor line in every pinned-bundle constraint" do
    expect(offenses(constraint, Rigor::VERSION.split(".").first(2).join("."))).to be_empty
  end

  it "leaves no recipe line installing an unnamed version" do
    bare = files.flat_map do |file|
      File.foreach(File.join(root, file)).with_index(1).filter_map do |line, number|
        "#{file}:#{number}" if line.match?(/\A\s*(?:- )?(?:run: )?gem install rigortype\s*(?:#.*)?\z/)
      end
    end
    expect(bare).to be_empty
  end
end
