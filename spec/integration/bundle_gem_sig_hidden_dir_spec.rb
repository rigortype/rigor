# frozen_string_literal: true

# Issue #3044 — a bundled gem's own `sig/` is loaded as rbs loads a library, without the files below a `_`-prefixed
# directory (`RBS::FileFinder`, `skip_hidden: true`). The fixture is down 6.1.2's shape: `sig/_patches/http.rbs`
# reopens the optional `http` gem's module for down's own type check. Loaded in an application without http's
# signatures, it declared an `HTTP` with no methods, and every `HTTP.get` was a false `call.undefined-method`.

require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/environment"
require "rigor/analysis/runner"
require "rigor/configuration"

RSpec.describe "a bundled gem's _-prefixed sig/ directories" do
  let(:project) { File.realpath(Dir.mktmpdir("rigor-bundle-gem-hidden-sig-")) }

  after { FileUtils.rm_rf(project) }

  def write(relative, content)
    path = File.join(project, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end

  def gem_dir(layout) = "vendor/bundle/ruby/4.0.0/#{layout}"

  def write_fetcher(dir)
    write("#{dir}/sig/fetcher.rbs", <<~RBS)
      class Fetcher
        def client: () -> HTTQ::Client
        def fetch: () -> String
      end
    RBS
    write("#{dir}/sig/_patches/httq.rbs", <<~RBS)
      module HTTQ
        class Client
          def request: (String) -> String
                     | ...
        end
      end
    RBS
    write("#{dir}/sig/nested/_internal/deep/tool.rbs", "class FetcherTool\nend\n")
    write("#{dir}/sig/_public.rbs", "class FetcherUnderscoreFile\nend\n")
  end

  def loader(signature_paths: [], plugin_registry: nil)
    Rigor::Environment.for_project(root: project, signature_paths: signature_paths, bundler_auto_detect: true,
                                   plugin_registry: plugin_registry).rbs_loader
  end

  {
    "gems/fetcher-1.0" => "GEM\n  remote: https://rubygems.org/\n  specs:\n    fetcher (1.0)\n",
    "bundler/gems/fetcher-0123456789ab" => "GIT\n  remote: https://example.test/fetcher.git\n  " \
                                           "revision: 0123456789abcdef0123456789abcdef01234567\n  " \
                                           "specs:\n    fetcher (1.0)\n"
  }.each do |layout, lock|
    it "skips them for #{layout}" do
      write("Gemfile.lock", "#{lock}\nPLATFORMS\n  ruby\n\nDEPENDENCIES\n  fetcher\n")
      write_fetcher(gem_dir(layout))

      rbs_loader = loader

      expect(rbs_loader.instance_method(class_name: "Fetcher", method_name: :fetch)).not_to be_nil
      expect(rbs_loader.class_known?("FetcherTool")).to be(false)
      expect(rbs_loader.class_known?("FetcherUnderscoreFile")).to be(true)
      # `HTTQ::Client` is a stub for the reference in `fetcher.rbs`, not the patch's declaration.
      expect(rbs_loader.synthesized_type_names).to include("HTTQ", "HTTQ::Client")
      expect(rbs_loader.definition_build_failures).to eq([])
    end
  end

  it "reads the directory whole when the project names it in signature_paths:" do
    write_fetcher(gem_dir("gems/fetcher-1.0"))

    rbs_loader = loader(signature_paths: [File.join(project, gem_dir("gems/fetcher-1.0"), "sig")])

    expect(rbs_loader.class_known?("FetcherTool")).to be(true)
  end

  # A plugin gem installed in the analysed project's bundle is in both lists. Read by the library rule on one side
  # only, its `_`-prefixed files loaded without the `use` quarantine, and the unresolvable one below took the whole
  # environment down.
  it "reads the directory whole when a plugin's manifest names it" do
    dir = gem_dir("gems/fetcher-1.0")
    write_fetcher(dir)
    write("#{dir}/sig/_core/dangling.rbs", "use Missing::*\nclass FetcherDangling\nend\n")
    plugin_sig = Pathname(project).join(dir, "sig")
    registry = Class.new(Rigor::Plugin::Registry) { define_method(:signature_paths) { [plugin_sig] } }.new

    rbs_loader = loader(plugin_registry: registry)

    expect(rbs_loader.class_known?("Fetcher")).to be(true)
    expect(rbs_loader.class_known?("FetcherTool")).to be(true)
    expect(rbs_loader.class_known?("FetcherDangling")).to be(false)
  end

  it "reports no undefined method on a constant only the skipped files declare" do
    write_fetcher(gem_dir("gems/fetcher-1.0"))
    write("lib/app.rb", "HTTQ.get(\"https://example.test\")\nFetcher.new.client.anything\nFetcher.new.nope\n")
    configuration = Rigor::Configuration.new("paths" => ["lib"])

    diagnostics = Dir.chdir(project) do
      guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil)).diagnostics
    end

    undefined = diagnostics.select { |d| d.rule == "call.undefined-method" }
    expect(undefined.map(&:line)).to eq([3])
  end
end
