# frozen_string_literal: true

# `docs/compatibility.md` states the persistent cache's `schema_version.txt` marker with its numbers spelled out, and
# they drifted from the constants once (`.8.x` while `Descriptor::SCHEMA_VERSION` was 23, found on #4120's review).
# Every marker spelling in the page is held to `Cache::Store.schema_marker_value`, with the version part left as a
# placeholder.
require "spec_helper"
require "rigor/cache/store"

RSpec.describe "docs/compatibility.md cache marker" do
  let(:page) { File.read(File.expand_path("../../docs/compatibility.md", __dir__)) }
  let(:expected_suffix) do
    ".#{Rigor::Cache::Descriptor::SCHEMA_VERSION}.#{Rigor::Cache::Store::FORMAT_VERSION}"
  end

  it "states the marker's schema and format numbers as the constants hold them" do
    markers = page.scan(/<(?:version|Rigor::VERSION)>((?:\.\d+)+)/).flatten

    expect(markers).not_to be_empty
    expect(markers).to all(eq(expected_suffix))
  end

  it "builds the marker from the same three constants the spec reads" do
    expect(Rigor::Cache::Store.schema_marker_value).to eq("#{Rigor::Cache::Store::PAYLOAD_ABI_VERSION}#{expected_suffix}")
  end
end
