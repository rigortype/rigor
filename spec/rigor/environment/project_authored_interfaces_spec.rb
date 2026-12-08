# frozen_string_literal: true

require "spec_helper"
require "rbs"

require "rigor/environment/project_authored_interfaces"

# Issue #3597 — which interfaces are the project's own. The environment and its loader are stand-ins answering the
# readers the module uses; the declarations are real RBS ASTs parsed from a buffer of the given name, so the buffer
# name is read the way the loader's own declarations give it. The end-to-end halves are
# `spec/integration/interface_argument_project_set_spec.rb` (a collection under a root signature path) and
# `spec/integration/plugins/rbs_inline_interface_argument_plugin_spec.rb` (an inline `@rbs!` interface).
RSpec.describe Rigor::Environment::ProjectAuthoredInterfaces do
  let(:loader_class) do
    Struct.new(:entry, :project_signature_paths, :virtual_rbs, :collection_signature_paths) do
      def interface_definition(_name) = entry && Struct.new(:entry).new(entry)
    end
  end

  let(:environment_class) { Struct.new(:rbs_loader, :rbs_collection_root) }

  let(:entry_class) do
    Struct.new(:declarations) do
      def each_decl(&) = declarations.each(&)
    end
  end

  def declaration(buffer_name)
    buffer = RBS::Buffer.new(name: buffer_name, content: "interface _Quacker\n  def quack: () -> String\nend\n")
    RBS::Parser.parse_signature(buffer).last.first
  end

  # Whether `_Quacker`, declared once in each of `buffer_names`, is the project's.
  def project?(*buffer_names, signature_paths: ["/proj/sig"], virtual: [], collections: [], install_root: nil)
    entry = entry_class.new(buffer_names.map { |name| declaration(name) })
    loader = loader_class.new(entry, signature_paths.map { |p| Pathname(p) }, virtual.map { |name| [name, ""] },
                              collections.map { |p| Pathname(p) })
    environment = environment_class.new(loader, install_root && Pathname(install_root))
    described_class.include?(environment, "::_Quacker")
  end

  it "takes a file under a configured signature path, at any depth" do
    expect(project?("/proj/sig/pond.rbs")).to be(true)
    expect(project?("/proj/sig/deep/er/pond.rbs")).to be(true)
  end

  it "refuses a file outside every signature path" do
    expect(project?("/gems/quack/sig/pond.rbs")).to be(false)
  end

  it "refuses a directory that only shares the signature path's prefix" do
    expect(project?("/proj/sig_vendor/pond.rbs")).to be(false)
  end

  it "refuses a path through a dot-directory, which `<path>/**/*.rbs` does not list" do
    expect(project?("/proj/.gem_rbs_collection/quack/1.0/pond.rbs", signature_paths: ["/proj"])).to be(false)
    expect(project?("/proj/sig/.hidden/pond.rbs")).to be(false)
    expect(project?("/proj/sig/.pond.rbs")).to be(false)
  end

  it "refuses a file under an rbs-collection directory, wherever the directory is" do
    expect(project?("/proj/gem_rbs/quack/1.0/pond.rbs", signature_paths: ["/proj"])).to be(true)
    expect(project?("/proj/gem_rbs/quack/1.0/pond.rbs", signature_paths: ["/proj"],
                                                        collections: ["/proj/gem_rbs/quack/1.0"])).to be(false)
  end

  it "refuses a file under the lockfile's install directory that no collection path names" do
    file = "/proj/sig/collection/quack/1.0/pond.rbs"
    expect(project?(file)).to be(true)
    expect(project?(file, install_root: "/proj/sig/collection")).to be(false)
    expect(project?("/proj/sig/collection_notes/pond.rbs", install_root: "/proj/sig/collection")).to be(true)
  end

  it "takes an inline buffer of the project's source" do
    name = "virtual:rbs-inline:lib/pond.rb"
    expect(project?(name, virtual: [name])).to be(true)
    expect(project?(name)).to be(false)
  end

  it "wants every declaration to be the project's, not one of them" do
    expect(project?("/proj/sig/pond.rbs", "/proj/sig/more.rbs")).to be(true)
    expect(project?("/proj/sig/pond.rbs", "/gems/quack/sig/pond.rbs")).to be(false)
  end

  it "refuses a declaration whose buffer the cache did not keep" do
    cached = Rigor::Environment::RbsLoader::CACHED_LOCATION_BUFFER_NAME
    expect(project?(cached)).to be(false)
    expect(project?("/proj/sig/pond.rbs", cached)).to be(false)
  end

  it "refuses an entry that holds no declaration" do
    expect(project?).to be(false)
  end

  it "refuses a name no interface declares" do
    loader = loader_class.new(nil, [Pathname("/proj/sig")], [], [])
    expect(described_class.include?(environment_class.new(loader, nil), "_Nope")).to be(false)
    expect(described_class.include?(environment_class.new(nil, nil), "_Nope")).to be(false)
  end
end
