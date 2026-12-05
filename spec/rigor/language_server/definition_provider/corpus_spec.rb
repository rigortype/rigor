# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"
require "rigor/language_server"

# #143 S4 (issue #3564) — what go to definition reads of the project's Ruby files beyond the tables: the files the
# fold does not read that may define a method on a holder (`Corpus#open?`), and a mixin whose target no constant
# names, or whose module no source declares (`Corpus#wild?`).
RSpec.describe Rigor::LanguageServer::DefinitionProvider::Corpus do
  let(:root) { File.realpath(Dir.mktmpdir("rigor-definition-corpus-")) }
  let(:context) do
    configuration = Rigor::Configuration.new("paths" => ["lib"]).with_exclude_base(root)
    Struct.new(:configuration, :corpus_cache).new(configuration, Rigor::LanguageServer::CorpusCache.new)
  end
  let(:files) { Struct.new(:open) { def buffer_bytes(path) = open[path] } }

  after { FileUtils.rm_rf(root) }

  def write(name, source)
    path = File.join(root, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, source)
    path
  end

  def corpus(fold: [], open: {})
    described_class.new(project_context: context, files: files.new(open), fold_paths: fold)
  end

  describe "#open?" do
    it "joins a subclass, its subclass in another file, and a module one of them includes" do
      write("test/support/base_tag.rb", "class TestTag < Tag\nend\n")
      write("test/deep_test.rb", "class DeepTag < TestTag\n  def render = 'deep'\nend\n")
      write("test/support/override.rb", "module Override\n  def parse = 'mod'\nend\n")
      write("test/mod_test.rb", "class ModTag < Tag\n  include Override\nend\n")

      expect([corpus.open?(:render, ["Liquid::Tag"]), corpus.open?(:parse, ["Liquid::Tag"])]).to eq([true, true])
      expect(corpus.open?(:render, ["Block"])).to be(false)
      expect(corpus.open?(:other, ["Tag"])).to be(false)
    end

    it "reads a reopening, a class_eval on a holder, a Class.new subclass, and a dynamic definition" do
      reopened = { "a.rb" => "class Tag\n  def render = 1\nend\n",
                   "b.rb" => "Tag.class_eval do\n  def render = 1\nend\n",
                   "c.rb" => "Fake = Class.new(Tag) do\n  def render = 1\nend\n",
                   "d.rb" => "class Fake < Tag\n  define_method(NAME) { 1 }\nend\n",
                   "e.rb" => "register(Class.new(Tag) { def render = 1 })\n",
                   "f.rb" => "Fake = Class.new(Tag)\nclass Deeper < Fake\n  def render = 1\nend\n" }

      expect(reopened.map do |name, source|
        FileUtils.rm_rf(Dir.glob(File.join(root, "*")))
        write("test/#{name}", source)
        corpus.open?(:render, ["Tag"])
      end).to eq([true] * 6)
    end

    it "joins a class that includes a holder module" do
      write("test/a_test.rb", "class FakeView\n  include Helper\n  def page_title = 2\nend\n")

      expect([corpus.open?(:page_title, ["Helper"]), corpus.open?(:page_title, ["Other"])]).to eq([true, false])
    end

    it "opens on a module a joined class mixes in that no outside file declares" do
      write("test/a_test.rb", "class Fake < Tag\n  include ProjectHelpers\nend\n")

      expect(corpus.open?(:render, ["Tag"])).to be(true)
    end

    it "reads a setter as its attribute and an operator as its spelling, and a name as a whole word" do
      write("test/a_test.rb", "class Fake < V\n  attr_writer :label\n  def +(other) = 2\n  def renders = 1\nend\n")

      expect([corpus.open?(:label=, ["V"]), corpus.open?(:+, ["V"]), corpus.open?(:render, ["V"])])
        .to eq([true, true, false])
    end

    it "reads rake, Rakefile and shebang scripts, and leaves out the fold, vendor/bundle and other files" do
      subclass = "class Fake < Tag\n  def render = 1\nend\n"
      lib = write("lib/tag.rb", subclass)
      write("vendor/bundle/gem.rb", subclass)
      write("bin/notes.txt", subclass)
      write("bin/plain", subclass)

      write(".hidden/tag.rb", subclass)
      expect(corpus(fold: [lib]).open?(:render, ["Tag"])).to be(false)
      %w[lib/tasks/tag.rake Rakefile bin/tool].each do |name|
        path = write(name, name == "bin/tool" ? "#!/usr/bin/env ruby\n#{subclass}" : subclass)
        expect(corpus(fold: [lib]).open?(:render, ["Tag"])).to be(true)
        File.delete(path)
      end
    end

    it "reads an open document's bytes, and opens on a file it cannot read" do
      path = write("test/a_test.rb", "class Fake < Tag\nend\n")

      expect(corpus(open: { path => "class Fake < Tag\n  def render = 1\nend\n" }).open?(:render, ["Tag"])).to be(true)
      unparsed = corpus(open: { path => "class Fake <" })
      expect([unparsed.wild?(Rigor::Scope.empty, ["Unrelated"], :greet),
              corpus.wild?(Rigor::Scope.empty, ["Unrelated"], :greet)])
        .to eq([true, false])
      File.write(path, "class Fake <")
      expect(corpus.wild?(Rigor::Scope.empty, ["Unrelated"], :greet)).to be(false)
      File.chmod(0o000, path)
      # A cache that read the file before keeps its facts; a fresh one cannot read it.
      context.corpus_cache = Rigor::LanguageServer::CorpusCache.new
      expect([corpus.open?(:render, ["Tag"]),
              corpus.wild?(Rigor::Scope.empty, ["Unrelated"], :greet)]).to eq([true, true])
    ensure
      File.chmod(0o644, path)
    end
  end

  describe "#wild?" do
    let(:scope) { Rigor::Scope.empty }

    it "is wild where a file mixes a module into an object no constant names" do
      mixins = ["x.extend(Loud)", "def self.included(base) = base.include(Loud)", "c.send(:extend, Loud)",
                "c.singleton_class.include(Loud)", "Loud.send(:extend_object, c)", "class << obj\n  include Loud\nend"]

      expect(mixins.map do |text|
        FileUtils.rm_rf(Dir.glob(File.join(root, "*")))
        write("lib/a.rb", "module Loud\nend\n#{text}\n")
        corpus.wild?(scope, ["Unrelated"], :greet)
      end).to all(be(true))
    end

    it "is wild where a file mixes into a project class a module no source declares, under any spelling" do
      write("test/loud.rb", "module Outer\n  module Loud\n  end\nend\n")
      fold = write("lib/a.rb", "class C\n  include Outer::Loud\n  extend self\nend\n")

      expect(corpus(fold: [fold]).wild?(scope, ["C"], :greet)).to be(false)
      File.write(fold, "L = Outer::Loud\nclass C\n  include L\nend\n")
      # The module reaches `C` and whatever holds it, not a class whose chain and holders do not name `C`.
      expect([corpus(fold: [fold]).wild?(scope, ["C"], :greet),
              corpus(fold: [fold]).wild?(scope, ["D"], :greet)]).to eq([true, false])
    end

    it "reads a module another file declares under any nesting, and an unknown one at another file's top level" do
      write("test/loud.rb", "module Outer\n  module Loud\n  end\nend\n")
      fold = write("lib/a.rb", "class C\n  include Loud\nend\n")

      expect(corpus(fold: [fold]).wild?(scope, ["C"], :greet)).to be(false)
      write("test/test_helper.rb", "include SomeGem::Helpers\n")
      expect(corpus(fold: [fold]).wild?(scope, ["D"], :greet)).to be(true)
    end

    it "reads no call that passes only literals as a mixin, and no mixin into a class only another file declares" do
      write("Rakefile", "rdoc.rdoc_files.include('README')\n")
      write("test/a_test.rb", "class ATest\n  include SomeGem::Helpers\nend\n")

      expect(corpus.wild?(scope, ["ATest"], :greet)).to be(false)
    end
  end
end
