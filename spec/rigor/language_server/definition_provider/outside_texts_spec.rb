# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"
require "rigor/language_server"

# #143 S4 (issue #3564) — the text test a lane asks before it widens an answer by the project's subclasses: a project
# file the fold does not read that spells the method's name and a holder's name.
RSpec.describe Rigor::LanguageServer::DefinitionProvider::OutsideTexts do
  let(:root) { File.realpath(Dir.mktmpdir("rigor-definition-outside-")) }
  let(:configuration) { Rigor::Configuration.new("paths" => ["lib"]).with_exclude_base(root) }
  let(:disk) { Struct.new(:missing) { def bytes_of(path) = missing.include?(path) ? nil : File.read(path) } }

  after { FileUtils.rm_rf(root) }

  def write(name, source)
    path = File.join(root, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, source)
    path
  end

  def texts(fold: [], missing: [])
    described_class.new(configuration: configuration, files: disk.new(missing),
                        fold_paths: fold)
  end

  it "answers yes for a file that spells the name and a holder's last segment, and no for either alone" do
    write("test/a_test.rb", "module Liquid\n  class Fake < Tag\n    def render = 2\n  end\nend\n")

    expect(texts.mentions?(:render, ["Liquid::Tag"])).to be(true)
    expect(texts.mentions?(:render, ["Liquid::Block"])).to be(false)
    expect(texts.mentions?(:parse, ["Liquid::Tag"])).to be(false)
  end

  it "reads a setter as its attribute, an operator as its spelling, and a name only as a whole word" do
    write("test/a_test.rb", "class Fake < V\n  attr_writer :label\n  def +(other) = 2\n  def renders = 1\nend\n")

    expect(texts.mentions?(:label=, ["V"])).to be(true)
    expect(texts.mentions?(:+, ["V"])).to be(true)
    expect(texts.mentions?(:render, ["V"])).to be(false)
  end

  it "leaves out the fold's own files and the built-in exclusions, and answers yes for a file it cannot read" do
    lib = write("lib/v.rb", "class V\n  def label = 1\nend\n")
    write("vendor/bundle/gem.rb", "class Fake < V\n  def label = 2\nend\n")

    expect(texts(fold: [lib]).mentions?(:label, ["V"])).to be(false)
    expect(texts.mentions?(:label, ["V"])).to be(true)
    expect(texts(fold: [lib], missing: [write("test/x_test.rb", "")]).mentions?(:label, ["V"])).to be(true)
  end
end
