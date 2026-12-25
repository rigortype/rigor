# frozen_string_literal: true

# Issue #3597 — the one-overload interface check runs only for an interface the project declares
# (`Environment::ProjectAuthoredInterfaces`). With `signature_paths: [.]` an `rbs collection` install directory is
# under the signature path, and a gem's interface in it is still the gem's: the bundled signatures of a library
# omit methods its classes answer, so `QuackGem::Host.new.take(QuackGem::Thing.new)` must not be reported. The
# first build of the module tested a path prefix alone and reported it.

require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/configuration"

RSpec.describe "an interface parameter of a collection gem under a root signature path (#3597)" do
  def collection_lock(path, locked_gem)
    <<~YAML
      ---
      path: "#{path}"
      gems:
      - name: #{locked_gem}
        version: '1.0'
        source:
          type: git
          name: ruby/gem_rbs_collection
          remote: https://github.com/ruby/gem_rbs_collection.git
          revision: abc
          repo_dir: gems
      gemfile_lock_path: Gemfile.lock
    YAML
  end

  let(:gem_lock) do
    <<~LOCK
      GEM
        remote: https://rubygems.org/
        specs:
          quack_gem (1.0.0)

      PLATFORMS
        ruby

      DEPENDENCIES
        quack_gem

      BUNDLED WITH
         2.6.0
    LOCK
  end

  let(:gem_rbs) do
    <<~RBS
      module QuackGem
        interface _GemQuacker
          def quack: () -> String
        end
        class Thing
        end
        class Host
          def take: (_GemQuacker q) -> String
        end
      end
    RBS
  end

  let(:project_rbs) do
    <<~RBS
      interface _Mine
        def mine: () -> String
      end
      class Mine
        def take: (_Mine m) -> String
      end
    RBS
  end

  let(:source) do
    <<~RUBY
      QuackGem::Host.new.take(QuackGem::Thing.new)
      Mine.new.take(QuackGem::Thing.new)
    RUBY
  end

  def write_project(collection_dir, locked_gem: "quack_gem")
    FileUtils.mkdir_p(["#{collection_dir}/quack_gem/1.0", "sig", "lib"])
    File.write("#{collection_dir}/quack_gem/1.0/quack.rbs", gem_rbs)
    File.write("rbs_collection.lock.yaml", collection_lock(collection_dir, locked_gem))
    File.write("Gemfile.lock", gem_lock)
    File.write("sig/app.rbs", project_rbs)
    File.write("lib/app.rb", source)
  end

  def mismatches(signature_paths)
    configuration = Rigor::Configuration.new("paths" => ["lib"], "signature_paths" => signature_paths)
    runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil, collect_stats: false)
    guarded_run(runner).diagnostics.select { |d| d.rule == "call.argument-type-mismatch" }.map do |d|
      [d.line, d.message[/expected \S+/]]
    end
  end

  around do |example|
    Dir.mktmpdir("rigor-interface-collection-") { |dir| Dir.chdir(dir) { example.run } }
  end

  # Line 2 is the control: the project's own `_Mine`, from the same root signature path, is checked in the same run.
  [".", "./sig/..", :absolute].each do |spelling|
    it "is silent for the gem's interface and reports the project's, with signature_paths: [#{spelling}]" do
      write_project(".gem_rbs_collection")
      path = spelling == :absolute ? Dir.pwd : spelling
      expect(mismatches([path])).to eq([[2, "expected _Mine,"]])
    end
  end

  it "is silent for the gem's interface where the collection is installed in a directory without a dot" do
    write_project("gem_rbs")
    expect(mismatches(["."])).to eq([[2, "expected _Mine,"]])
  end

  # Issue #3044 — a bundled gem's own `sig/` is a library's too, until a `signature_paths:` entry names it.
  it "is silent for the interface of a bundled gem's sig/ under the root, and checks it when an entry names it" do
    gem_sig = "vendor/bundle/ruby/4.0.0/gems/quack_gem-1.0.0/sig"
    FileUtils.mkdir_p([gem_sig, "sig", "lib"])
    File.write("#{gem_sig}/quack.rbs", gem_rbs)
    File.write("Gemfile.lock", gem_lock)
    File.write("sig/app.rbs", project_rbs)
    File.write("lib/app.rb", source)

    expect(mismatches([Dir.pwd])).to eq([[2, "expected _Mine,"]])
    expect(mismatches([File.join(Dir.pwd, gem_sig), File.join(Dir.pwd, "sig")]).map(&:first)).to eq([1, 2])
  end

  # The lockfile names another gem, so no collection path covers `quack_gem/1.0/`: the signature path's own glob
  # loads it. It is still under the lockfile's install `path:`, which is a library's directory.
  { "vendor/rbs" => ".", "sig/collection" => "sig" }.each do |install_path, signature_path|
    it "is silent for a gem directory the lockfile does not name, under path: #{install_path}" do
      write_project(install_path, locked_gem: "other_gem")
      expect(mismatches([signature_path])).to eq([[2, "expected _Mine,"]])
    end
  end

  # Issue #4209 — the same provenance test decides whether an optional parameter of a multi-overload method is judged.
  it "judges an optional parameter the project declares, and not one the collection declares" do
    write_project(".gem_rbs_collection")
    signature = "(Integer?) -> String | (Integer) -> String"
    File.write(".gem_rbs_collection/quack_gem/1.0/quack.rbs", "class Theirs\n  def opt: #{signature}\nend\n")
    File.write("sig/app.rbs", "class Ours\n  def opt: #{signature}\nend\n")
    File.write("lib/app.rb", %(Theirs.new.opt("x")\nOurs.new.opt("x")\n))

    expect(mismatches(["."])).to eq([[2, "expected Integer?"]])
  end

  # A method with a library overload is not the project's own, whichever side writes the `| ...`.
  it "is silent where the collection adds an overload to a method the project declares" do
    write_project(".gem_rbs_collection")
    File.write(".gem_rbs_collection/quack_gem/1.0/quack.rbs",
               "class Ours\n  def opt: (Float) -> String\n         | ...\nend\n")
    File.write("sig/app.rbs", "class Ours\n  def opt: (Integer?) -> String | (Integer) -> String\nend\n")
    File.write("lib/app.rb", %(Ours.new.opt("x")\n))

    expect(mismatches(["."])).to eq([])
  end
end
