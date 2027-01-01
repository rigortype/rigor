# frozen_string_literal: true

# Issue #4510 — a gem's signature that declares a method the rbs gem's core or stdlib declares on the same class
# used to fail the whole class's definition build. A collapsed class reads `Dynamic[top]` and draws nothing, so the
# examples pin the declarations that must bind.
require "spec_helper"
require "tmpdir"
require "fileutils"
require "rigor/cache/store"

RSpec.describe Rigor::Environment::LibrarySignaturePlan do
  # `Time.now` is core's and `Time.parse` is `stdlib/time`'s on every supported rbs.
  let(:gem_rbs) { <<~RBS }
    class Time
      def self.parse: (Integer serial) -> Symbol
      alias self.now self.at
      def gem_only: () -> Integer
      def year: () -> String
              | ...
    end
    class Process::Status
      attr_reader pid: String
    end
  RBS

  def write_sig(dir, rbs)
    sig = File.join(dir, "gem")
    FileUtils.mkdir_p(sig)
    File.write(File.join(sig, "gem.rbs"), rbs)
    sig
  end

  def loader_for(sig, library: true, cache_store: nil)
    Rigor::Environment::RbsLoader.new(
      libraries: Rigor::Environment::DEFAULT_LIBRARIES, signature_paths: [sig],
      library_signature_paths: library ? [sig] : [], cache_store: cache_store
    )
  end

  def types(loader, name, kind: :instance, class_name: "Time")
    method = loader.public_send(:"#{kind}_method", class_name: class_name, method_name: name)
    method&.method_types&.map(&:to_s)
  end

  def expect_composed(loader)
    parse = types(loader, :parse, kind: :singleton)
    expect(parse.first).to eq("(::Integer serial) -> ::Symbol")
    expect(parse.drop(1)).to include(a_string_matching(/String.*-> ::Time/))
  end

  def expect_both_bound(loader)
    expect_composed(loader)
    expect(types(loader, :now, kind: :singleton)).to all(start_with("(?in:"))
    expect(types(loader, :gem_only)).to eq(["() -> ::Integer"])
    expect(types(loader, :year)).to eq(["() -> ::String", "() -> ::Integer"])
    expect(types(loader, :pid, class_name: "Process::Status")).to eq(["() -> ::Integer"])
    expect(loader.definition_build_failures).to be_empty
  end

  it "composes a colliding def, leaves a colliding alias or attribute out, and keeps the rest" do
    Dir.mktmpdir { |dir| expect_both_bound(loader_for(write_sig(dir, gem_rbs))) }
  end

  it "answers the same on a cold and a warm cache" do
    Dir.mktmpdir do |dir|
      sig = write_sig(dir, gem_rbs)
      2.times do
        store = Rigor::Cache::Store.new(root: File.join(dir, "cache"))
        expect_both_bound(loader_for(sig, cache_store: store))
      end
    end
  end

  it "builds Time and IPAddr beside the collection's activesupport declarations" do
    rbs = <<~RBS
      class Time
        alias rfc3339 xmlschema
      end
      class IPAddr
        def as_json: (?untyped options) -> untyped
      end
    RBS
    Dir.mktmpdir do |dir|
      loader = loader_for(write_sig(dir, rbs))
      expect(types(loader, :rfc3339)).to eq(types(loader, :xmlschema))
      expect(types(loader, :as_json, class_name: "IPAddr").first).to eq("(?untyped options) -> untyped")
      expect(types(loader, :to_s, class_name: "IPAddr")).to eq(["() -> ::String"])
      expect(loader.definition_build_failures).to be_empty
    end
  end

  it "still reports a duplicate the project's own sig/ makes" do
    Dir.mktmpdir do |dir|
      loader = loader_for(write_sig(dir, "class Time\n  def year: () -> Integer\nend\n"), library: false)
      expect { types(loader, :year) }.to output(/Time/).to_stderr
      expect(loader.definition_build_failures).not_to be_empty
    end
  end
end
