# frozen_string_literal: true

# The Nix package lists its documents by hand (`flake.nix`), beside `rigortype.gemspec`'s `spec.files`. A page the
# gem ships and the flake omits is one `rigor docs` offers and cannot print on the Nix channel (#3632). The manual
# and handbook enter the flake as whole trees; every other packaged document is named.
require "spec_helper"

RSpec.describe "documents in the Nix package" do
  let(:root) { File.expand_path("../..", __dir__) }
  let(:flake) { File.read(File.join(root, "flake.nix"), encoding: "utf-8") }
  let(:named) do
    Gem::Specification.load(File.join(root, "rigortype.gemspec")).files
                      .grep(%r{\Adocs/}).grep_v(%r{\Adocs/(manual|handbook)/})
  end

  it "reads a non-empty list" do
    expect(named).to include("docs/install.md", "docs/llms.txt")
  end

  it "names every packaged document the gem names" do
    expect(named.reject { |file| flake.match?(%r{^\s*\./#{Regexp.escape(file)}$}) }).to be_empty
  end
end
