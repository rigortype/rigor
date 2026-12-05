# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"
require "rigor/language_server"
require "rigor/configuration"
require_relative "../../../support/ruby_run"
require_relative "../../../support/definition_witness_fixtures"
require_relative "../../../support/definition_position_witness"

# Issue #3563 (#143 S3) — the syntactic lane of `textDocument/definition`: a constant naming a class or module, a
# `class` / `module` header, a `def`'s name, and an implicit-self call in a `def` outside every block, answered
# from the request's fold view without typing the buffer.
RSpec.describe Rigor::LanguageServer::DefinitionProvider::SyntacticLane do
  let(:dir) { File.realpath(Dir.mktmpdir("rigor-definition-lane-")) }
  let(:buffer_table) { Rigor::LanguageServer::BufferTable.new }
  let(:log) { [] }

  after { FileUtils.rm_rf(dir) }

  def write(files)
    files.each { |name, source| File.write(File.join(dir, name), source) }
    File.write(File.join(dir, ".rigor.yml"), "paths:\n  - .\n")
  end

  def provider
    @provider ||= begin
      configuration = Rigor::Configuration.load(File.join(dir, ".rigor.yml"))
      context = Rigor::LanguageServer::ProjectContext.new(configuration: configuration)
      Rigor::LanguageServer::DefinitionProvider.new(buffer_table: buffer_table, project_context: context,
                                                    log: ->(line) { log << line })
    end
  end

  def uri(name) = "file://#{File.join(dir, name)}"

  def open_document(name, text = File.read(File.join(dir, name)))
    buffer_table.open(uri: uri(name), bytes: text, version: 1)
    text
  end

  # The provider's raw answer with the cursor on the `nth` occurrence of `needle` in the open buffer of `name`.
  def provide(name, needle, nth: 0, link_support: false)
    text = buffer_table[uri(name)]&.bytes || open_document(name)
    offset = (0..nth).inject(-1) { |from, _| text.index(needle, from + 1) }
    before = text.byteslice(0, text.byteslice(0, offset).bytesize)
    line = before.count("\n")
    character = before[/[^\n]*\z/].encode(Encoding::UTF_16LE).bytesize / 2
    provider.provide(uri: uri(name), line: line, character: character, link_support: link_support)
  end

  # The answer as `["a.rb:line:character", ...]` (0-based, as the protocol counts).
  def at(name, needle, nth: 0)
    provide(name, needle, nth: nth)&.map do |location|
      start = location.fetch(:range).fetch(:start)
      "#{File.basename(location.fetch(:uri))}:#{start.fetch(:line)}:#{start.fetch(:character)}"
    end
  end

  def refusal(reason, name) = ["definition: null (#{reason}) for #{uri(name)}"]

  def position(line, character) = { line: line, character: character }

  describe "an implicit-self call in a def" do
    before do
      write("a.rb" => <<~RUBY, "b.rb" => "class C\n  def greet = :c\nend\n")
        module Util
          def helper = 1
        end
        class Base
          def greet = :base
          def only_base = 1
        end
        class C < Base
          include Util
          def run = [greet, helper, only_base]
          def self.build = make
          def self.make = new
          def looped = [1].each { greet }
          def explicit = self.greet
        end
        def script_helper = 1
        class D
          def go = script_helper
        end
      RUBY
    end

    it "answers the def of the first class on the chain that records the name, in another file" do
      expect(at("a.rb", "greet", nth: 1)).to eq(["b.rb:1:6"])
      expect(log).to be_empty
    end

    it "answers a def of an included module, of a superclass and of the class object" do
      expect(at("a.rb", "helper", nth: 1)).to eq(["a.rb:1:6"])
      expect(at("a.rb", "only_base", nth: 1)).to eq(["a.rb:5:6"])
      expect(at("a.rb", "make")).to eq(["a.rb:11:11"])
    end

    it "answers a top-level def for a call that reaches the implicit tail" do
      expect(at("a.rb", "script_helper", nth: 1)).to eq(["a.rb:15:4"])
    end

    it "answers a LocationLink whose origin is the call's name and whose target is the whole def" do
      expect(provide("a.rb", "greet", nth: 1, link_support: true)).to eq(
        [{ originSelectionRange: { start: position(9, 13), end: position(9, 18) }, targetUri: uri("b.rb"),
           targetRange: { start: position(1, 2), end: position(1, 16) },
           targetSelectionRange: { start: position(1, 6), end: position(1, 11) } }]
      )
    end

    # #143 S4 — the typed lane answers them, from the typed `self` and the receiver's type.
    it "leaves a call in a block and a call with a receiver to the typed lane, which answers them" do
      allow(Rigor::LanguageServer::DefinitionProvider::TypedLane).to receive(:new).and_call_original

      expect(at("a.rb", "greet", nth: 2)).to eq(["b.rb:1:6"])
      expect(at("a.rb", "greet", nth: 3)).to eq(["b.rb:1:6"])
      expect(Rigor::LanguageServer::DefinitionProvider::TypedLane).to have_received(:new).twice
      expect(log).to be_empty
    end

    it "reads the buffer's unsaved bytes, and measures the answer in them" do
      unsaved = "# moved\n#{File.read(File.join(dir, 'a.rb'))}"
                .sub("def only_base = 1", "def only_base = 1; def fresh = 2").sub("only_base]", "only_base, fresh]")
      open_document("a.rb", unsaved)

      expect(at("a.rb", "fresh", nth: 1)).to eq(["a.rb:6:25"])
      expect(at("a.rb", "helper", nth: 1)).to eq(["a.rb:2:6"])
    end

    it "does not type the buffer: ScopeIndexer.index raising leaves every syntactic target answered" do
      allow(Rigor::Inference::ScopeIndexer).to receive(:index).and_raise("the syntactic lane typed the buffer")

      expect([at("a.rb", "greet", nth: 1), at("a.rb", "Base", nth: 1), at("a.rb", "C < Base"), at("a.rb", "run")])
        .to eq([["b.rb:1:6"], ["a.rb:3:6"], ["a.rb:7:6", "b.rb:0:6"], ["a.rb:9:6"]])
    end
  end

  describe "positions" do
    it "converts a site against the bytes of its own file, in UTF-16 code units" do
      write("a.rb" => "class C\n  def run = greet\nend\n", "b.rb" => "class C\n  A = \"あ😀\"; def greet = 1\nend\n")

      expect(at("a.rb", "greet")).to eq(["b.rb:1:17"])
    end

    it "does not count a file's byte-order mark in the first line's columns" do
      write("a.rb" => "class C\n  def run = greet\nend\n", "b.rb" => "\uFEFFclass C; def greet = 1; end\n")

      expect(at("a.rb", "greet")).to eq(["b.rb:0:13"])
    end

    # A client spells a URI its own way (`%20` for a space); the answer carries each document's URI as the client
    # sent it, the request's own included.
    it "answers under each open document's own URI when its bytes are the ones on disk" do
      write("a b.rb" => "class C\n  def run = [greet, own]\n  def own = 2\nend\n",
            "c d.rb" => "class C\n  def greet = 1\nend\n")
      buffer, other = %w[a%20b.rb c%20d.rb].map { |name| "file://#{File.join(dir, name)}" }
      buffer_table.open(uri: buffer, bytes: File.read(File.join(dir, "a b.rb")), version: 1)
      buffer_table.open(uri: other, bytes: File.read(File.join(dir, "c d.rb")), version: 1)

      expect(provider.provide(uri: buffer, line: 1, character: 13))
        .to eq([{ uri: other, range: { start: position(1, 6), end: position(1, 11) } }])
      expect(provider.provide(uri: buffer, line: 1, character: 20))
        .to eq([{ uri: buffer, range: { start: position(2, 6), end: position(2, 9) } }])
    end

    it "answers a file that is not open under the URI of its path" do
      write("a.rb" => "class C\n  def run = greet\nend\n", "c d.rb" => "class C\n  def greet = 1\nend\n")

      expect(provide("a.rb", "greet").map { |location| location.fetch(:uri) }).to eq([uri("c d.rb")])
    end
  end

  describe "a def's name" do
    it "answers that def and the other defs of its key" do
      write("a.rb" => "class C\n  def greet = 1\nend\n", "b.rb" => "class C\n  def greet = 2\nend\n")

      expect(at("a.rb", "greet")).to eq(["a.rb:1:6", "b.rb:1:6"])
    end

    it "answers that def alone where the key's site set is not whole, and logs nothing" do
      write("a.rb" => "class C\n  attr_reader :name\n  def name = 1\nend\n")

      expect(at("a.rb", "name", nth: 1)).to eq(["a.rb:2:6"])
      expect(log).to be_empty
    end

    it "answers that def for a def discovery files under no owner, and in a buffer outside the project" do
      write("a.rb" => "def helper = 1\n[1].each { def nested = 2 }\n")
      outside = "file:///rigor-definition-lane/outside.rb"
      buffer_table.open(uri: outside, bytes: "class Lone\n  def solo = 1\nend\n", version: 1)

      expect([at("a.rb", "helper"), at("a.rb", "nested")]).to eq([["a.rb:0:4"], ["a.rb:1:15"]])
      expect(provider.provide(uri: outside, line: 1, character: 7))
        .to eq([{ uri: outside, range: { start: position(1, 6), end: position(1, 10) } }])
    end

    it "answers both sides' defs for a def module_function covers" do
      write("a.rb" => "module M\n  module_function\n  def helper = 1\n  def caller = helper\nend\n")

      expect([at("a.rb", "helper"), at("a.rb", "helper", nth: 1)]).to eq([["a.rb:2:6"], ["a.rb:2:6"]])
    end
  end

  describe "a constant and a header" do
    before do
      write("a.rb" => <<~RUBY, "b.rb" => "class Foo < Base\nend\nclass Base; end\n")
        class Foo; end
        module A
          class Foo; end
          K = Class.new(Foo)
          LIMIT = 5
          def self.nested = Foo
          def self.rooted = ::Foo
          def self.made = K
          def self.value = LIMIT
          def self.core = String
          def self.unknown = Nope
          def self.path = A::Foo
        end
      RUBY
    end

    it "answers the class Ruby's lexical lookup finds, and the top-level one for a rooted reference" do
      expect(at("a.rb", "Foo", nth: 3)).to eq(["a.rb:2:8"])
      expect(at("a.rb", "Foo", nth: 4)).to eq(["b.rb:0:6", "a.rb:0:6"])
      expect(at("a.rb", "A::Foo")).to eq(["a.rb:1:7"])
      expect(at("a.rb", "Foo", nth: 5)).to eq(["a.rb:2:8"])
    end

    it "answers every header of a class, the one with a superclass clause first" do
      expect(at("a.rb", "Foo")).to eq(["b.rb:0:6", "a.rb:0:6"])
      expect(at("b.rb", "Base")).to eq(["b.rb:2:6"])
    end

    it "answers the constant write that creates a class, from a reference and from the write itself" do
      expect(at("a.rb", "K", nth: 1)).to eq(["a.rb:3:2"])
      expect(at("a.rb", "K")).to eq(["a.rb:3:2"])
    end

    it "refuses a value constant, whose writes this slice does not read" do
      expect([at("a.rb", "LIMIT", nth: 1), at("a.rb", "LIMIT")]).to eq([nil, nil])
      expect(log).to eq(refusal(:site_unrecoverable, "a.rb") * 2)
    end

    it "refuses a class RBS alone declares, and a constant nothing declares" do
      expect([at("a.rb", "String"), at("a.rb", "Nope")]).to eq([nil, nil])
      expect(log).to eq(refusal(:rbs_site_unavailable, "a.rb") + refusal(:no_definer, "a.rb"))
    end
  end

  describe "a refinement in effect" do
    let(:source) do
      <<~RUBY
        class Base; def greet = :base; end
        module Polite; def hello = :polite; end
        module Shout
          refine(Base) { def greet = :refined }
          refine(Polite) { def hello = :refined }
        end
        using Shout
        class C < Base
          include Polite
          def run = greet
          def wave = hello
          def plain = unrefined
          def unrefined = :own
        end
      RUBY
    end

    it "refuses a call a refinement of an ancestor or of an included module may answer" do
      write("a.rb" => source)

      expect(RubyRun.stdout("#{source}p [C.new.run, C.new.wave]\n")).to eq("[:refined, :refined]\n")
      expect([at("a.rb", "greet", nth: 2), at("a.rb", "hello", nth: 2)]).to eq([nil, nil])
      expect(log).to eq(refusal(:refined, "a.rb") * 2)
      expect(at("a.rb", "unrefined")).to eq(["a.rb:12:6"])
    end
  end

  # A chain cut at its budget may hold a refined ancestor past the cut. That refuses only where a refinement can
  # be in effect at all: a buffer that activates none is not asked.
  describe "a chain cut at its budget" do
    let(:chain) do
      "#{DefinitionWitnessFixtures::CHAIN_OF_102}class K101\n  def near = 1\n  def run = near\nend\n"
    end

    it "answers a hit ahead of the cut where the buffer activates no refinement" do
      write("a.rb" => chain)

      expect(at("a.rb", "near", nth: 1)).to eq(["a.rb:103:6"])
    end

    it "refuses as refined where the buffer activates one" do
      write("a.rb" => "module Loud\n  refine(String) { def shout = upcase }\nend\nusing Loud\n#{chain}")

      expect(at("a.rb", "near", nth: 1)).to be_nil
      expect(log).to eq(refusal(:refined, "a.rb"))
    end
  end

  # Review round 1 of #3662.
  describe "the implicit tail of a class that does not reach Object" do
    def ask(...) = DefinitionPositionWitness.ask(...)

    it "answers no top-level def, Object def or Kernel def for an instance of a BasicObject subclass" do
      caller = { "a.rb" => "class B < BasicObject\n  def run = greet\nend\n" }
      tails = ["def greet = :top\n", "class Object\n  def greet = :top\nend\n",
               "module Kernel\n  def greet = :top\nend\n"]

      expect(tails.map { |tail| ask(caller.merge("b.rb" => tail), "greet") }).to all(eq(:no_definer))
      expect(RubyRun.stdout("class B < BasicObject\n  def run = greet\nend\ndef greet = :top\n" \
                            "puts((B.new.run rescue $!.class))\n")).to eq("NameError\n")
    end

    # #143 S4 fix round 1 — a name with no definer is never answered with the `method_missing` Ruby calls instead:
    # a subclass's, or a gem's, may stand there.
    it "answers no Object def for a call a BasicObject proxy forwards through method_missing, and refuses" do
      files = { "a.rb" => "class Proxy < BasicObject\n  def method_missing(n, *a) = 1\n  def run = greet\nend\n",
                "b.rb" => "class Object\n  def greet = :object\nend\n" }

      expect(ask(files, "greet")).to eq(:no_definer)
    end

    it "still answers the class's own def, and the tail for its class object and for a module" do
      top = { "b.rb" => "def greet = :top\n" }

      expect(ask({ "a.rb" => "class B < BasicObject\n  def greet = 1\n  def run = greet\nend\n" }.merge(top), "greet"))
        .to eq(["a.rb:2"])
      expect(ask({ "a.rb" => "class B < BasicObject\n  def self.run = greet\nend\n" }.merge(top), "greet"))
        .to eq(["b.rb:1"])
      # A module's instance side answers for whatever includes it, which the tables need not hold (#3564).
      expect(ask({ "a.rb" => "module M\n  def run = greet\nend\nclass C\n  include M\nend\n" }.merge(top), "greet"))
        .to eq(:unknown_self)
    end
  end

  # #143 S4 (the coordinator's ruling on #3701): `self` in a `def` may be an instance of a subclass or includer of
  # the `def`'s owner, so a self call lists what such a class defines ahead of the owner, or refuses where the
  # objects that may run the `def` are beyond the tables. F-11 found 37 wrong single locations on Redmine before.
  describe "a self call a subclass or an includer may override" do
    def ask(...) = DefinitionPositionWitness.ask(...)

    it "lists a subclass's override beside the owner's def, on either side" do
      source = "class User\n  def logged? = true\n  def run = logged?\n  def self.build = make\n  " \
               "def self.make = 1\nend\nclass AnonymousUser < User\n  def logged? = false\n  def self.make = 2\nend\n"

      expect(ask(source, "logged?", nth: 1)).to eq(["a.rb:2", "a.rb:8"])
      expect(ask(source, "make", nth: 0)).to eq(["a.rb:5", "a.rb:9"])
    end

    it "lists what an includer defines ahead of a module that extends itself, and refuses for any other module" do
      included = "module Helper\n  def greet = 1\n  def run = greet\nend\nclass View\n  include Helper\n  " \
                 "def greet = 2\nend\n"
      own = "module Helper\n  extend self\n  def greet = 1\n  def run = greet\nend\nclass View\n  include Helper\n  " \
            "def greet = 2\nend\n"
      function = "module Helper\n  module_function\n  def greet = 1\n  def run = greet\nend\n"

      expect(ask(included, "greet", nth: 1)).to eq(:unknown_self)
      expect(ask(own, "greet", nth: 1)).to eq(["a.rb:3", "a.rb:8"])
      expect(ask(function, "greet", nth: 1)).to eq(["a.rb:3"])
    end

    # The coordinator's ruling in fix round 1 of #3701: a module's instance side runs on whatever includes it, and
    # the tables need not hold that class (a Rails helper, a concern a test class includes, a module mixed into a
    # gem's class or into `Object`).
    it "refuses as unknown_self in a module's instance method, whichever classes the tables say include it" do
      lone = "module Helper\n  def greet = 1\n  def run = greet\nend\n"
      included = "#{lone}class C\n  include Helper\nend\n"
      extended = "#{lone}class C\n  extend Helper\nend\n"
      gem_class = "#{lone}class Object\n  include Helper\nend\n"

      expect([lone, included, extended, gem_class].map { |source| ask(source, "greet", nth: 1) })
        .to all(eq(:unknown_self))
    end

    it "refuses as site_unrecoverable where a subclass defines names no table reads" do
      source = "class Base\n  def greet = 1\n  def run = greet\nend\nclass Sub < Base\n  " \
               "%i[greet].each { |n| define_method(n) { 2 } }\nend\n"

      expect(ask(source, "greet", nth: 1)).to eq(:site_unrecoverable)
      expect(ask(source.sub("%i[greet].each { |n| define_method(n) { 2 } }", "def other = 2"), "greet", nth: 1))
        .to eq(["a.rb:2"])
    end

    # Fix round 2 of #3701: a module the tables cannot name, mixed into a class, may stand ahead of any method of the
    # objects whose chain holds that class.
    it "refuses where an ancestor, the class or a subclass mixes in a module no source declares, and nowhere else" do
      loud = "module Loud\n  def greet = 2\nend\nL = Loud\n"
      base = "class Base\n  def greet = 1\n  def run = greet\nend\n" \
             "class Other\n  def greet = 3\n  def run = greet\nend\n"
      rooted = "#{loud}class Root\n  def initialize = extend(L)\nend\n#{base.sub('class Base', 'class Base < Root')}"
      subclassed = "#{loud}#{base}class Sub < Base\n  def initialize = extend(L)\nend\n"
      own = "#{loud}#{base}class Base\n  def initialize = extend(L)\nend\n"

      expect([own, subclassed, rooted].map { |source| ask(source, "greet", nth: 2) }).to all(eq(:unknown_self))
      # The unrelated class answers; the object-extension taint lists the extended module beside its def.
      expect(ask(subclassed, "greet", nth: 4)).to eq(["a.rb:2", "a.rb:10"])
      # A module RBS knows, and a project module named under the nesting it is read in, are placed.
      placed = "#{subclassed}module Outer\n  module Helper\n  end\n  class Box\n    include Helper\n    " \
               "include Comparable\n    def greet = 4\n    def run = greet\n  end\nend\n"
      expect(ask(placed, "greet", nth: -1)).to eq(["a.rb:2", "a.rb:22"])
    end

    # (h11) The other files are read for the Ruby the project targets: `h[0, k: 1] = 2` parses for 3.3 only.
    it "reads a file the fold does not read for the configured target_ruby" do
      files = { "lib/tag.rb" => "class Tag\n  def render_all = render\n  def render = 'tag'\nend\n",
                "test/legacy_test.rb" => "class Legacy < Tag\n  def render = 'legacy'\nend\n" \
                                         "h = {}\nh[0, k: 1] = 2 if false\n" }

      expect(ask(files, "render", nth: 1, paths: ["lib"], config: "target_ruby: \"3.3\"\n")).to eq(:unknown_self)
    end

    it "refuses as unknown_self where a file the fold does not read spells the name and the class" do
      source = "class Base\n  def greet = 1\n  def run = greet\nend\n"
      test = "class FakeBase < Base\n  def greet = 2\nend\n"
      unrelated = "class Other\n  def greet = 2\nend\n"

      in_lib = lambda do |other, at = "test/a_test.rb"|
        ask({ "lib/a.rb" => source, at => other }, "greet", nth: 1, paths: ["lib"])
      end

      expect(in_lib.call(test)).to eq(:unknown_self)
      expect(in_lib.call(unrelated)).to eq(["lib/a.rb:2"])
      expect(in_lib.call("class Other < Base\nend\n")).to eq(["lib/a.rb:2"])
      expect(in_lib.call(test, "vendor/bundle/gem.rb")).to eq(["lib/a.rb:2"])
      # A file that names only a project subclass of the class.
      with_sub = { "lib/a.rb" => "#{source}class Sub < Base\nend\n",
                   "db/deep.rb" => "class Deep < Sub\n  def greet = 3\nend\n" }
      expect(ask(with_sub, "greet", nth: 1, paths: ["lib"])).to eq(:unknown_self)
    end
  end

  describe "a def discovery files under no owner" do
    def ask(...) = DefinitionPositionWitness.ask(...)

    let(:concern) do
      "module Con\n  extend ActiveSupport::Concern\n  included do\n    def greet = :blk\n    " \
        "def self.build = :sblk\n  end\n  class_methods do\n    def greet = :cm\n    def make = :cmb\n  end\nend\n"
    end

    it "joins a concern block's def on the side it lands on only" do
      caller = "class C\n  def greet = :c\n  def self.greet = :s\n  def self.build = 1\n  def self.make = 2\n  " \
               "def run = greet\n  def self.srun = [greet, build, make]\nend\n"
      files = { "a.rb" => caller, "con.rb" => concern }

      expect(ask(files, "greet", nth: 2)).to eq(["a.rb:2", "con.rb:4"])
      expect(ask(files, "greet")).to eq(["a.rb:3", "con.rb:8"])
      expect(ask(files, "build")).to eq(["a.rb:4", "con.rb:5"])
      expect(ask(files, "make")).to eq(["a.rb:5", "con.rb:9"])
    end

    it "joins a def nested in a def to the class it is written in, and to no other" do
      source = "class C\n  def outer\n    def inner = 1\n  end\nend\nclass D\n  def inner = 2\n  def o\n    " \
               "def inner = 3\n  end\n  def run = inner\nend\nclass E < D\n  def run = inner\nend\n" \
               "class F\n  def inner = 4\n  def run = inner\nend\n"

      expect(ask(source, "inner", nth: 3)).to eq(["a.rb:7", "a.rb:9"])
      expect(ask(source, "inner", nth: 4)).to eq(["a.rb:7", "a.rb:9"])
      expect(ask(source, "inner")).to eq(["a.rb:17"])
      expect(RubyRun.stdout("#{source}D.new.o\nputs D.instance_method(:inner).source_location.last, " \
                            "F.instance_method(:inner).source_location.last\n")).to eq("9\n17\n")
    end

    it "leaves a def nested in a def out of the class object's answer" do
      source = "class C\n  def self.setup\n    def helper = 1\n  end\n  def self.helper = 2\n  " \
               "def self.run = helper\nend\n"

      expect(ask(source, "helper")).to eq(["a.rb:5"])
      expect(RubyRun.stdout("#{source}C.setup\nputs C.method(:helper).source_location.last\n")).to eq("5\n")
    end

    # Review round 2 of #3662 — an object's own method answers ahead of its class's, however it is written.
    it "joins a def written in the singleton class of an object, a constant or a local" do
      source = "class C\n  def greet = :c\n  def run = greet\nend\nX = C.new\nclass << X\n  def greet = :own\nend\n" \
               "x = C.new\nclass << x\n  def greet = :own2\nend\n"

      expect(ask(source, "greet", nth: 1)).to eq(["a.rb:2", "a.rb:7", "a.rb:11"])
      expect(RubyRun.stdout("#{source}puts X.method(:greet).source_location.last, " \
                            "x.method(:greet).source_location.last\n")).to eq("7\n11\n")
    end

    # Review round 3 of #3662 — a top-level `def self.x` has the same row (the singleton side, no owner) and is the
    # main object's.
    it "leaves a top-level def self out of an instance-side answer" do
      source = "class C\n  def greet = :c\n  def run = greet\nend\ndef self.greet = :main\n"

      expect(ask(source, "greet", nth: 1)).to eq(["a.rb:2"])
    end

    it "leaves an object's singleton def out of the class object's answer" do
      source = "class C\n  def self.greet = :s\n  def self.run = greet\nend\n" \
               "x = C.new\nclass << x\n  def greet = 1\nend\n"

      expect(ask(source, "greet", nth: 1)).to eq(["a.rb:2"])
    end

    it "still joins a def in a block, which may land on any class" do
      source = "class C\n  def greet = :c\n  def run = greet\nend\nmodule Z\n  def self.included(b)\n    " \
               "b.class_eval do\n      def greet = :z\n    end\n  end\nend\n"

      expect(ask(source, "greet", nth: 1)).to eq(["a.rb:2", "a.rb:8"])
    end
  end

  describe "a refusal" do
    def expect_refusal(reason, files, needle, nth: 0)
      write(files)
      expect(at(files.keys.fetch(0), needle, nth: nth)).to be_nil
      expect(log).to eq(refusal(reason, files.keys.fetch(0)))
    end

    # Asked on a witness fixture, at the self call its probe appends.
    def expect_witness_refusal(reason, id)
      fixture = DefinitionWitnessFixtures::ALL.find { |candidate| candidate.id == id }
      files = DefinitionPositionWitness.sources(fixture).to_a.reverse.to_h
      expect_refusal(reason, files, fixture.name.to_s, nth: files.values.fetch(0).scan(fixture.name.to_s).size - 1)
    end

    it "logs unknown_self for a constant in the singleton class of an object" do
      expect_refusal(:unknown_self, { "a.rb" => "SOURCE = Object.new\nclass << SOURCE\n  def first = String\nend\n" },
                     "String")
    end

    it "logs chain_truncated where the chain is cut before a definer" do
      expect_witness_refusal(:chain_truncated, "truncated_chain")
    end

    it "logs stray_copy where a singleton copy is stray" do
      expect_witness_refusal(:stray_copy, "stray_copy")
    end

    it "logs singleton_hook where a singleton-side hook edge may sit ahead of the hit" do
      expect_witness_refusal(:singleton_hook, "sf_hook_extend")
    end

    it "logs external_unknown for an ancestor neither RBS nor the project knows" do
      expect_refusal(:external_unknown, { "a.rb" => "class C < Unknown::Base\n  def run = greet\nend\n" }, "greet")
    end

    it "logs external_unknown for a module the project declares whose body is not concern-shaped" do
      expect_witness_refusal(:external_unknown, "r3c")
    end

    it "logs unsettled_no_definer for no hit under a mark that says the set of mixins is unknown" do
      expect_refusal(:unsettled_no_definer,
                     { "a.rb" => "MODS = [].freeze\nclass C\n  include(*MODS)\n  def run = greet\nend\n" }, "greet")
    end

    it "logs no_definer where nothing defines the name" do
      expect_refusal(:no_definer, { "a.rb" => "class C\n  def run = nope\nend\n" }, "nope")
    end

    it "logs site_unrecoverable for a definer that is no def" do
      expect_refusal(:site_unrecoverable, { "a.rb" => "class C\n  attr_reader :name\n  def run = name\nend\n" }, "name",
                     nth: 1)
    end

    it "logs site_unrecoverable where a literal define_method of the name stands where no owner places it" do
      files = { "a.rb" => "class C\n  def run = greet\n  def greet = 1\nend\n",
                "b.rb" => "[Object].each { |k| k.define_method(:greet) { 2 } }\n" }
      expect_refusal(:site_unrecoverable, files, "greet")
    end

    it "logs target_moved where another open document's bytes are not the ones the fold read" do
      files = { "a.rb" => "class C\n  def run = greet\nend\n", "b.rb" => "class C\n  def greet = 1\nend\n" }
      write(files)
      open_document("b.rb", "# unsaved\nclass C\n  def greet = 1\nend\n")

      expect_refusal(:target_moved, files, "greet")
    end

    it "logs target_moved where the server could not keep another open document in sync" do
      files = { "a.rb" => "class C\n  def run = greet\nend\n", "b.rb" => "class C\n  def greet = 1\nend\n" }
      write(files)
      open_document("b.rb")
      buffer_table.apply_changes(
        uri: uri("b.rb"), changes: [{ range: { start: { line: 0 }, end: { line: 0, character: 0 } }, text: "y" }],
        version: 2
      )

      expect(buffer_table[uri("b.rb")].bytes).to eq(files.fetch("b.rb"))
      expect_refusal(:target_moved, files, "greet")
    end

    # A file that declares a scope nearer than the binding may give it the constant by `autoload` or `const_set`;
    # one whose bytes are not the fold's cannot be asked.
    it "logs site_unrecoverable for a constant where a file that declares its namespace has unsaved changes" do
      files = { "a.rb" => "class X; end\nmodule Os\n  def self.x = X\nend\n", "b.rb" => "module Os\nend\n" }
      write(files)
      open_document("b.rb", "# unsaved\nmodule Os\nend\n")

      expect_refusal(:site_unrecoverable, files, "X", nth: 1)
    end

    it "logs target_moved where a file holding an ownerless def of the name moved under the request" do
      files = { "a.rb" => "class C\n  def greet = 1\n  def run = greet\nend\n",
                "b.rb" => "[Object].each { |k| k.class_eval { def greet = 2 } }\n" }
      write(files)
      open_document("b.rb", "# unsaved\n#{files.fetch('b.rb')}")

      expect_refusal(:target_moved, files, "greet", nth: 1)
    end

    it "logs rbs_site_unavailable for a method RBS declares on the implicit tail or on an ancestor" do
      files = { "a.rb" => "class C\n  include Comparable\n  def run = [puts, clamp(1, 2)]\nend\n" }
      expect_refusal(:rbs_site_unavailable, files, "puts")
      expect(at("a.rb", "clamp")).to be_nil
      expect(log.last).to eq(refusal(:rbs_site_unavailable, "a.rb").fetch(0))
    end

    # #143 S4 — the typed lane answers a self call in a `def` discovery files under no owner; a top-level `def` runs
    # on whatever object calls it, which the typer does not model.
    it "leaves a self call in a def discovery files under no owner to the typed lane, and logs no_target outside " \
       "the project" do
      expect_refusal(:unknown_self, { "a.rb" => "def helper = 1\ndef script = helper\n" }, "helper", nth: 1)
      outside = "file:///rigor-definition-lane/outside.rb"
      buffer_table.open(uri: outside, bytes: "class Lone\n  def solo = 1\n  def run = solo\nend\n", version: 1)

      expect(provider.provide(uri: outside, line: 2, character: 12)).to be_nil
      expect(log.last).to eq("definition: null (no_target) for #{outside}")
    end

    it "logs no_target for a constant and a header in a buffer outside the project" do
      write("a.rb" => "class Lone; end\n")
      outside = "file:///rigor-definition-lane/outside.rb"
      buffer_table.open(uri: outside, bytes: "class Lone\n  def self.make = Lone\nend\n", version: 1)

      expect([provider.provide(uri: outside, line: 0, character: 7),
              provider.provide(uri: outside, line: 1, character: 19)]).to eq([nil, nil])
      expect(log).to eq(["definition: null (no_target) for #{outside}"] * 2)
    end

    # `Target.at` answers one of four targets or nil, and the provider refuses nil before it builds a lane; the
    # lane itself still answers for anything else it is handed.
    it "answers no_target for a target that is none of the lane's" do
      write("a.rb" => "class C; end\n")
      context = Rigor::LanguageServer::ProjectContext.new(
        configuration: Rigor::Configuration.load(File.join(dir, ".rigor.yml"))
      )
      path = File.join(dir, "a.rb")
      entry = buffer_table.open(uri: uri("a.rb"), bytes: File.read(path), version: 1)
      files = Rigor::LanguageServer::DefinitionProvider::Files.new(path: path, entry: entry, buffer_table: buffer_table)
      lane = described_class.new(path: path, entry: entry, root: Prism.parse(entry.bytes).value, files: files,
                                 project_context: context)

      expect(lane.answer(Object.new).to_h).to include(sites: [], reason: :no_target)
    end

    it "names only reasons of the internal spec's closed list" do
      spec = File.read(File.expand_path("../../../../docs/internal-spec/language-server.md", __dir__))
      listed = spec[/The reasons are a closed list:(.*?)\.\n/m, 1].scan(/`(\w+)`/).flatten.map(&:to_sym)

      expect(Rigor::LanguageServer::DefinitionProvider::REASONS - listed).to be_empty
    end
  end

  # ADR-119 A5 — a consumer that lists never takes the first candidate. The provider, the lane and the answer table
  # hold candidate sets and site lists; none of them indexes into one.
  it "takes no first element of a candidate set or a site list" do
    root = File.expand_path("../../../../lib/rigor", __dir__)
    files = %w[language_server/definition_provider.rb language_server/definition_provider/syntactic_lane.rb
               language_server/definition_provider/typed_lane.rb language_server/definition_provider/files.rb
               reflection/definition_answer.rb reflection/definition_answer/constants.rb]
    pick = /\.first\b|\.last\b|\[0\]|\[-1\]|fetch\(0\)|\.sample\b|\.take\(/
    picks = files.flat_map { |file| File.readlines(File.join(root, file)).grep_v(/^\s*#/).grep(pick) }

    expect(picks).to eq([])
  end
end
