# frozen_string_literal: true

require "fileutils"
require "tmpdir"

RSpec.describe Rigor::SigGen::PathMapper do
  let(:tmpdir) { Dir.mktmpdir }

  after { FileUtils.remove_entry(tmpdir) }

  def configuration(paths: ["lib"], signature_paths: ["sig"])
    Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge(
        "paths" => paths,
        "signature_paths" => signature_paths
      ).compact
    )
  end

  def mapper(**)
    described_class.new(configuration: configuration(**), project_root: tmpdir)
  end

  it "maps lib/foo.rb to sig/foo.rbs by stripping the source root prefix" do
    target = mapper.target_for("lib/foo.rb")

    expect(target.to_s).to eq(File.join(tmpdir, "sig/foo.rbs"))
  end

  it "preserves the relative subpath under the source root" do
    target = mapper.target_for("lib/foo/bar/baz.rb")

    expect(target.to_s).to eq(File.join(tmpdir, "sig/foo/bar/baz.rbs"))
  end

  it "honours a custom source root and signature root" do
    target = mapper(paths: ["/abs/app"], signature_paths: ["sig-rbs"]).target_for("app/models/user.rb")

    expect(target.to_s).to eq(File.join(tmpdir, "sig-rbs/models/user.rbs"))
  end

  it "leaves paths that are not under any source root in place" do
    target = mapper.target_for("vendor/extra.rb")

    expect(target.to_s).to eq(File.join(tmpdir, "sig/vendor/extra.rbs"))
  end

  describe "layout-index integration" do
    let(:layout_index) do
      dir = File.join(tmpdir, "sig")
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "foo.rbs"), "class MyClass\nend\n")
      Rigor::SigGen::LayoutIndex.new(signature_paths: [dir], project_root: tmpdir)
    end

    def mapper_with_index(**)
      described_class.new(configuration: configuration(**), project_root: tmpdir, layout_index: layout_index)
    end

    it "resolves a mapped file through the layout index" do
      m = mapper_with_index
      result = m.existing_target_for("MyClass")
      expect(result).not_to be_nil
      expect(result.to_s).to match(%r{sig/foo\.rbs$})
    end

    it "returns nil for class names not in the index" do
      m = mapper_with_index
      expect(m.existing_target_for("NoSuchClass")).to be_nil
    end
  end

  # Issue #4248 — the first component compared with the source root was `.`.
  it "maps a path spelled with `./` as the path without it" do
    expect(mapper.target_for("./lib/a.rb").to_s).to eq(File.join(tmpdir, "sig/a.rbs"))
    expect(mapper.target_for("lib/../lib/x/a.rb").to_s).to eq(File.join(tmpdir, "sig/x/a.rbs"))
  end

  # Issue #4230 — the file name was stripped as if it were the source root, leaving `sig/.rbs`.
  it "keeps the name of a file listed directly in `paths:`" do
    m = mapper(paths: ["a.rb", "lib"])

    expect(m.target_for("a.rb").to_s).to eq(File.join(tmpdir, "sig/a.rbs"))
    expect(m.target_for("b.rb").to_s).to eq(File.join(tmpdir, "sig/b.rbs"))
  end
end
