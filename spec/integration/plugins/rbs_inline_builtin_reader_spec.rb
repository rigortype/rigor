# frozen_string_literal: true

# ADR-141 — the built-in inline-RBS reader (`reader: builtin`), beyond what the differential gate
# (`rbs_inline_reader_differential_spec.rb`) compares against the gem: selection, the presence gate, the notices that
# have no gem counterpart, fail-closed, provenance as the engine reads it, and Ractor safety.

require "spec_helper"
require "tmpdir"
require "open3"
require "fileutils"
require "rbconfig"

unless defined?(RBS_INLINE_PLUGIN_LIB)
  RBS_INLINE_PLUGIN_LIB = File.expand_path(
    "../../../plugins/rigor-rbs-inline/lib", __dir__
  )
end
$LOAD_PATH.unshift(RBS_INLINE_PLUGIN_LIB) unless $LOAD_PATH.include?(RBS_INLINE_PLUGIN_LIB)
require "rigor-rbs-inline"

RSpec.describe "plugins/rigor-rbs-inline: the built-in reader (ADR-141)", type: :plugin_integration do
  before { Rigor::Plugin.unregister! }
  after { Rigor::Plugin.unregister! }

  let(:plugin_class) { Rigor::Plugin::RbsInline }

  def build(config)
    plugin_class.new(
      services: Rigor::Plugin::Services.new(
        reflection: Rigor::Reflection,
        type: Rigor::Type::Combinator,
        configuration: Rigor::Configuration.new
      ),
      config: config
    )
  end

  def synthesize(source, require_magic_comment: false)
    Dir.mktmpdir("rigor-rbs-inline-builtin-") do |dir|
      path = File.join(dir, "subject.rb")
      File.binwrite(path, source)
      Rigor::Plugin::RbsInline::Synthesizer.new(require_magic_comment: require_magic_comment, reader: :builtin)
                                           .call(path)
    end
  end

  def text_of(outcome)
    outcome.is_a?(Array) ? outcome[1] : outcome
  end

  def notices_of(outcome)
    outcome.is_a?(Array) && outcome[0] == :ok ? outcome[2] : []
  end

  describe "selection" do
    it "runs the built-in reader when `reader:` is unset or names it, and the gem when `reader: rbs-inline` does" do
      expect(build({}).synthesizer.reader).to eq(:builtin)
      expect(build("reader" => "builtin").synthesizer.reader).to eq(:builtin)
      expect(build("reader" => "rbs-inline").synthesizer.reader).to eq(:gem)
    end

    it "falls back to the gem when `reader:` is unset on an rbs older than 4.1.0" do
      stub_const("RBS::VERSION", "4.0.2")

      expect(build({}).synthesizer.reader).to eq(:gem)
    end

    it "refuses `reader: builtin` on an rbs older than 4.1.0" do
      stub_const("RBS::VERSION", "4.0.2")

      expect { build("reader" => "builtin") }.to raise_error(ArgumentError, /needs `rbs` 4\.1\.0 or newer/)
    end

    it "moves the per-file synthesizer cache key when the reader changes" do
      builtin = build("reader" => "builtin").plugin_entry.config_hash

      expect(builtin).not_to eq(build("reader" => "rbs-inline").plugin_entry.config_hash)
      expect(builtin).to eq(build("reader" => "builtin").plugin_entry.config_hash)
    end

    # ADR-141 WD7 — an unset `reader:` writes the same plugin config whichever reader the build's default picks, so
    # the key must carry the reader it resolved to, or a flip of the default would serve the other reader's text.
    it "moves the per-file synthesizer cache key when the default the unset reader resolves by moves" do
      flipped = build({}).plugin_entry.config_hash
      allow(Rigor::InlineRbsReader).to receive(:builtin_default?).and_return(false)

      expect(build({}).synthesizer.reader).to eq(:gem)
      expect(build({}).plugin_entry.config_hash).not_to eq(flipped)
    end

    it "checks the rbs version without RubyGems, which a non-main Ractor may not touch" do
      available = Ractor.new { Rigor::InlineRbsReader.builtin_available?(rbs_version: "4.2.0") }.value

      expect(available).to be(true)
    end

    it "builds and reads without RubyGems state" do
      allow(Gem).to receive(:loaded_specs).and_call_original

      synthesizer = build("reader" => "builtin").synthesizer
      Dir.mktmpdir do |dir|
        path = File.join(dir, "a.rb")
        File.write(path, "class A\n  #: () -> Integer\n  def x = 1\nend\n")
        synthesizer.call(path)
      end

      expect(Gem).not_to have_received(:loaded_specs)
    end
  end

  # ADR-141 WD1 — a plugin left with no reader says so once, as a run-level warning, where it used to `warn` on stderr
  # at load time, and the built-in reader needs no gem, so a missing one is no news on its own.
  describe "a plugin with no reader" do
    before do
      stub_const("Rigor::Plugin::RBS_INLINE_AVAILABLE", false)
      stub_const("Rigor::Plugin::RBS_INLINE_LOAD_ERROR", "cannot load such file -- rbs/inline")
    end

    def disclosures(config)
      plugin = build(config)
      plugin.prepare(plugin.services)
      plugin.run_disclosure_records
    end

    it "warns once when `reader: rbs-inline` is set and the gem does not load" do
      expect(disclosures("reader" => "rbs-inline")).to contain_exactly(
        include(severity: :warning, message: include("`reader: rbs-inline` is set", "rbs/inline", "remove `reader:`"))
      )
    end

    it "warns once when `reader:` is unset on an rbs older than 4.1.0 and the gem does not load" do
      stub_const("RBS::VERSION", "4.0.2")

      expect(disclosures({})).to contain_exactly(
        include(severity: :warning, message: include("`rbs` 4.0.2 is older than 4.1.0", "install the `rbs-inline` gem"))
      )
    end

    it "says nothing when the built-in reader runs without the gem" do
      expect(disclosures({})).to be_empty
    end

    it "lands the warning at the configuration file, not on stderr" do
      result = nil
      expect do
        result = run_plugin(
          source: "class Quiet\n  #: () -> Integer\n  def x = 1\nend\n",
          plugin_entry: { "gem" => "rigor-rbs-inline", "config" => { "reader" => "rbs-inline" } }
        )
      end.not_to output.to_stderr

      expect(result.diagnostics.select { |d| d.severity == :warning && d.message.include?("`reader: rbs-inline`") })
        .to contain_exactly(have_attributes(line: 1, column: 1))
    end
  end

  it "loads without a word on stderr when the rbs-inline gem is absent" do
    Dir.mktmpdir("rigor-no-rbs-inline-") do |dir|
      FileUtils.mkdir_p(File.join(dir, "rbs"))
      File.write(File.join(dir, "rbs", "inline.rb"), "raise LoadError, 'cannot load such file -- rbs/inline'\n")
      lib = File.expand_path("../../../lib", __dir__)
      script = "require 'rigor'; require 'rigor-rbs-inline'; print Rigor::Plugin::RBS_INLINE_AVAILABLE"
      out, err, status = Open3.capture3(RbConfig.ruby, "-I", dir, "-I", lib, "-I", RBS_INLINE_PLUGIN_LIB, "-e", script,
                                        stdin_data: "")

      expect([out, err, status.success?]).to eq(["false", "", true])
    end
  end

  # The built-in reader is picked without the gem that used to bring `rbs` in, and `rigor plugins` builds the
  # plugin before anything else has required it (the Nix package, 2026-12-08).
  it "builds the plugin where nothing has required rbs and the gem is absent" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "rbs"))
      File.write(File.join(dir, "rbs", "inline.rb"), "raise LoadError, 'cannot load such file -- rbs/inline'\n")
      lib = File.expand_path("../../../lib", __dir__)
      # `require "rigor"` loads `rbs` itself; the `plugins` command's own requires do not.
      script = "require 'rigor/cli'; require 'rigor/cli/plugins_command'; require 'rigor-rbs-inline'; " \
               "Rigor::Plugin::RbsInline.new(services: nil, config: {}); print 'built'"
      out, err, status = Open3.capture3(RbConfig.ruby, "-I", dir, "-I", lib, "-I", RBS_INLINE_PLUGIN_LIB, "-e",
                                        script, stdin_data: "")

      expect([out, err, status.success?]).to eq(["built", "", true])
    end
  end

  # ADR-141 WD5 — where the gem is installed but the unset `reader:` chose the built-in reader, the run totals the
  # gem-only grammar it dropped in one line, beside each file's own notice.
  describe "the run's gem-only grammar line" do
    let(:sources) do
      {
        "override.rb" => <<~RUBY,
          class Child
            # @rbs override
            def name = "x"

            # @rbs override
            def size = 1
          end
        RUBY
        "embedded.rb" => <<~RUBY
          class Widget
            # @rbs!
            #   def magic: () -> Integer
            define_method(:magic) { 1 }
          end
        RUBY
      }
    end

    def summary_rows(config)
      result = run_plugin(
        source: "Child.new.name\n", files: sources, paths: ["."],
        plugin_entry: { "gem" => "rigor-rbs-inline", "config" => config }
      )
      result.diagnostics.select { |d| d.message.include?("dropped grammar only the `rbs-inline` gem reads") }
    end

    it "prints one line with the counts at the configuration file" do
      rows = summary_rows({})

      expect(rows).to contain_exactly(have_attributes(severity: :info, line: 1, column: 1))
      expect(rows.first.message).to include(
        "in 2 files", "`@rbs override` 2 (1 file)", "`@rbs!` (whole file) 1 (1 file)", "set `reader: rbs-inline`"
      )
    end

    it "prints none when `reader: builtin` chose the built-in reader" do
      expect(summary_rows("reader" => "builtin")).to be_empty
    end

    it "prints none when the gem is not installed" do
      stub_const("Rigor::Plugin::RBS_INLINE_AVAILABLE", false)

      expect(summary_rows({})).to be_empty
    end

    it "prints none when nothing gem-only was dropped" do
      expect(build({}).synthesizer.run_summary([["a.rb", "the inline-RBS annotation on line 2 (`#: (`) was not read"]]))
        .to be_nil
    end
  end

  it "declares a written type end to end" do
    result = run_plugin(
      source: <<~RUBY,
        class Typed
          #: (Integer) -> String
          def label(count) = count.to_s
        end

        Typed.new.label("not a number")
      RUBY
      plugin_entry: { "gem" => "rigor-rbs-inline", "config" => { "reader" => "builtin" } }
    )

    expect(result.diagnostics.map(&:qualified_rule)).to include("call.argument-type-mismatch")
  end

  # WD3 guards 2 and 5 drop a name an annotation elsewhere may use: `Item = Data.define(...)`, or a class in a file
  # stood down for `@rbs inherits` / `@rbs generic` / `@rbs!`. Left undeclared, the name fails the build of every class
  # whose annotation names it (`RBS::NoTypeFoundError`), and all of that class's annotations are lost with it.
  describe "a name a WD3 guard drops, named by another annotation" do
    let(:stood_down) do
      {
        "names.rb" => <<~RUBY,
          module Herbish
            # @rbs inherits Array[String]
            class Names < Array
              #: () -> Integer
              def total = size
            end
          end
        RUBY
        "box.rb" => <<~RUBY,
          # @rbs generic T
          class Box
            #: (T) -> void
            def initialize(value) = @value = value
          end
        RUBY
        "widget.rb" => <<~RUBY
          class Widget
            # @rbs!
            #   def magic: () -> Integer
            define_method(:magic) { 1 }
          end
        RUBY
      }
    end
    let(:source) do
      <<~RUBY
        class Catalog
          Item = Data.define(:name)
          Row = Struct.new(:id, keyword_init: true)

          #: () -> Array[Item]
          def items = []

          #: (Row, Integer) -> Hash[Item, Integer]
          def index(row, count) = {}

          #: () -> Herbish::Names
          def names = Herbish::Names.new

          #: () -> Widget
          def widget = Widget.new

          #: () -> Integer
          def size = 0
        end

        catalog = Catalog.new
        catalog.size.upcase
        catalog.names.total
        catalog.widget.magic
        catalog.widget.nope
        Catalog::Item.new("a").name
        catalog.items.each { |item| item.name }
        catalog.index(Catalog::Row.new(id: 1), 1).each_key { |item| item.name }
        def renumber(row) = row.id = 2 #: (Catalog::Row) -> Integer
      RUBY
    end
    let(:superclass_files) do
      {
        "widget.rb" => <<~RUBY,
          class Other; end

          class Widget < Other
            # @rbs!
            #   def magic: () -> Integer
            define_method(:magic) { 1 }
          end
        RUBY
        "names.rb" => <<~RUBY,
          # @rbs generic T
          class Holder; end

          class Names < Array
            #: () -> Integer
            def total = size
          end
        RUBY
        "sig/widget.rbs" => "class Base\nend\n\nclass Widget < Base\n  def size: () -> Integer\nend\n"
      }
    end
    let(:inexact_source) do
      <<~RUBY
        class Fields
          FIELDS = %i[a b].freeze
          Spread = Data.define(*FIELDS)
          Named = Data.define("a", "b")
          Bag = Struct.new(*FIELDS)
          Tagged = Struct.new("Tagged")
          Keyed = Struct.new(keyword_init: true)
          Flagged = Struct.new(:a, keyword_init: FIELDS.empty?)
          Pair = Struct.new("Pair", :a, keyword_init: false)
          Mixed = Struct.new(:a, keyword_init: true, size: 1)

          #: () -> Integer
          def count = 2
        end

        Fields::Spread.new(1, 2)
        Fields::Named.new(a: 1, b: 2)
        Fields::Flagged.new(a: 1)
        Fields.new.count.upcase
        Fields::Pair.new(1, 2)
      RUBY
    end
    # Review of #3813: what a stood-down file cannot state exactly is declared by name only (`rigor:v1:opaque`), and
    # a call on it reads as untyped, so no class that names it fails its build and no call on it is reported.
    let(:shapes) do
      <<~RUBY
        class Base
          def initialize(a, b) = nil
          def hello = "hi"
        end

        # @rbs! type state = :on | :off
        class Derived < Base
          # @rbs!
          #   class Entry
          #   end
          #   interface _Each
          #     def each: () -> void
          #   end

          FIELDS = %i[a b].freeze
          Pair = Data.define(*FIELDS)

          def initialize(a, b, c)
            super(a, b)
          end
        end
      RUBY
    end

    def rows(reader)
      result = run_plugin(source: source, files: stood_down, paths: ["demo.rb", *stood_down.keys],
                          plugin_entry: { "gem" => "rigor-rbs-inline", "config" => { "reader" => reader } })
      result.diagnostics.map { |d| [d.qualified_rule, d.line, d.message] }
    end

    it "declares the name, so the class that names it builds and keeps its other annotations" do
      builtin = rows("builtin")

      expect(builtin.map(&:first)).not_to include("rbs.coverage.definition-build-failed")
      expect(builtin).to include(["call.undefined-method", 22, "undefined method `upcase' for Integer"])
      expect(builtin.reject { |rule, _, _| rule == "source-rbs-annotation-not-honoured" })
        .to eq(rows("rbs-inline"))
    end

    it "says what a stood-down file declares, and no more about the others" do
      notices = rows("builtin").select { |rule, _, _| rule == "source-rbs-annotation-not-honoured" }
                               .to_h { |_, _, message| [message[/`@rbs\S* *\w*`/], message] }

      expect(notices.keys).to contain_exactly("`@rbs inherits`", "`@rbs generic`", "`@rbs!`")
      expect(notices.values).to all(
        include("so no other annotation in this file was read. Of the file it declares its modules and classes " \
                "without their members, with the type parameters their `@rbs generic` tags write and the superclass " \
                "a matching `@rbs inherits` tag names, its `Data.define` / `Struct.new` classes, and the classes, " \
                "modules, interfaces and type aliases an `@rbs!` block declares; a class whose superclass the code " \
                "writes without a matching tag, and those `@rbs!` names, by name only, so a call on one reads as " \
                "untyped.",
                "Unless that says otherwise, the file's other annotations are unaffected.")
      )
    end

    # Where the reader cannot declare a name exactly, it declares nothing for it: a half-true declaration conflicts
    # with a signature, or misstates a call, where a missing one only loses the class that names it.
    def builtin_rows(source, files: {}, signature_paths: nil)
      result = run_plugin(source: source, files: files, paths: ["demo.rb", *files.keys.grep(/\.rb\z/)],
                          signature_paths: signature_paths,
                          plugin_entry: { "gem" => "rigor-rbs-inline", "config" => { "reader" => "builtin" } })
      result.diagnostics.map { |d| [d.qualified_rule, d.line, d.message] }
    end

    def failures(rows)
      rows.reject { |rule, _, _| rule == "source-rbs-annotation-not-honoured" }
    end

    it "leaves a generic class out of a stood-down file, so a signature's `class Box[T]` stands" do
      signature = <<~RBS
        class Box[T]
          def initialize: (T) -> void
          def size: () -> Integer
        end
      RBS
      rows = builtin_rows(<<~RUBY, files: { "box.rb" => stood_down.fetch("box.rb"), "sig/box.rbs" => signature },
        #: (Box[Integer]) -> Integer
        def unbox(box) = box.size
        unbox(Box.new(1)).upcase
      RUBY
                                   signature_paths: ["sig"])

      expect(failures(rows)).to eq([["call.undefined-method", 3, "undefined method `upcase' for Integer"]])
    end

    # `Names` is declared by name only (`rigor:v1:opaque`): a call on it reads as untyped, so `count`, whose top-level
    # annotation no reader reads, infers nothing for line 4. `Widget`'s `sig/` superclass stands.
    it "declares a stood-down class whose superclass no matching `@rbs inherits` tag names by name only" do
      rows = builtin_rows(<<~RUBY, files: superclass_files, signature_paths: ["sig"])
        Widget.new.size.upcase
        #: (Names) -> Integer
        def count(names) = names.size
        count(Names.new).upcase
      RUBY

      expect(failures(rows)).to eq([["call.undefined-method", 1, "undefined method `upcase' for Integer"]])
    end

    # Review of #3813: a stood-down generic class is declared with its tag's type parameters, so `Box[Integer]` in
    # another file resolves and that class keeps its annotations.
    it "declares a stood-down generic class with the type parameters its tag writes" do
      box = "# @rbs generic T\nclass Box\n  # @rbs @v: T\n\n  #: (T) -> void\n  def initialize(v)\n    @v = v\n  " \
            "end\n\n  #: () -> T\n  def get = @v\nend\n"
      rows = builtin_rows(<<~RUBY, files: { "box.rb" => box })
        class User
          #: () -> Box[Integer]
          def box = Box.new(1)

          #: () -> Integer
          def age = 3
        end

        User.new.age.upcase
      RUBY

      expect(failures(rows)).to eq([["call.undefined-method", 9, "undefined method `upcase' for Integer"]])
      expect(text_of(synthesize(box))).to start_with("%a{rigor:v1:annotation-not-read}\nclass Box[T]\n")
    end

    it "declares by name only what a stood-down file cannot state, so naming it fails no build, and a call passes" do
      rows = builtin_rows(<<~RUBY, files: { "shapes.rb" => shapes })
        class User
          #: () -> Derived
          def derived = Derived.new(1, 2, 3)

          #: () -> Derived::Pair
          def pair = Derived::Pair.new(1, 2)

          #: () -> Derived::Entry
          def entry = raise

          #: (Derived::_Each) -> state
          def each_state(x) = :on

          #: () -> Integer
          def age = 3

          #: (Base) -> String
          def greet(base) = base.hello
        end

        u = User.new
        u.age.upcase
        u.derived.hello
        u.greet(u.derived)
        u.pair.a
        Derived.new(1, 2, 3)
        u.entry.anything
      RUBY

      expect(failures(rows)).to eq([["call.undefined-method", 22, "undefined method `upcase' for Integer"]])
    end

    # Issue #4233 — the members were read by the escape as it is written.
    it "reads escaped member names and an escaped `keyword_init:` by their values" do
      outcome = synthesize(<<~'RUBY')
        D = Data.define(
          :"a\x62", #: Integer
          :c #: String
        )
        S = Struct.new(:"a\x62", "keyword_\x69nit": true)
      RUBY

      expect(text_of(outcome))
        .to include("attr_reader ab(): Integer", "attr_accessor ab(): untyped", "({ ?ab: untyped })")
      expect(text_of(outcome)).not_to include("x62")
    end

    it "names a dropped annotation's method in another encoding" do
      outcome = synthesize("# coding: iso-8859-1\nclass Y\n  instance_eval do\n    #: () -> Integer\n    " \
                           "def caf\xE9 = 1\n  end\nend\n".b)

      expect(notices_of(outcome)).to include(include("café", "a block that runs with another `self`"))
    end

    it "names the member as Ruby reads it when its type does not parse" do
      outcome = synthesize("D = Data.define(\n  :\"a\\x62\" #: Integer[\n)\n")

      expect(notices_of(outcome)).to include(include("so `ab` was declared `untyped`"))
    end

    it "declares by name only a class with a member the RBS cannot hold, and keeps the file's other annotations" do
      ["# coding: iso-8859-1\nD = Data.define(:caf\xE9)\n".b,
       "# coding: iso-8859-1\nD\xE9 = Data.define(*F)\n".b,
       "# coding: us-ascii\nD = Data.define(:\"a\\xB1\")\n"]
        .each do |head|
          outcome = synthesize("#{head}class Z\n  #: () -> Integer\n  def z = 1\nend\n")

          expect(text_of(outcome)).to include("class D", "def z: () -> Integer")
          expect(notices_of(outcome)).to include(include("does not name its members as literal symbols"))
        end
    end

    # Issue #4244 — `new` was declared with a keyword RBS cannot spell, and the file's whole RBS did not parse.
    it "declares by name only a class with a member that is no RBS keyword, and keeps the file's other annotations" do
      ['"a b"', '"x-y"', '"1a"', '"a\\nb"', '""', '"a="', '"a: Integer\\n attr_reader b"', "[]"].each do |member|
        text = text_of(synthesize("S = Struct.new(:#{member})\nclass Z\n  #: () -> Integer\n  def z = 1\nend\n"))

        expect(text).to include("class S", "def z: () -> Integer")
        expect { RBS::Parser.parse_signature(text) }.not_to raise_error
        expect(text).not_to include("attr_accessor")
      end
      exact = synthesize("S = Struct.new(\n  :end, #: Integer\n  :a?, :B, :café, :_\n)\n")
      expect(text_of(exact)).to include("attr_accessor end", "attr_accessor a?", "attr_accessor B", "café", "?_:")
    end

    # Issue #4245 — one such annotation lost the whole file, or bound to nothing without a word.
    it "reports an annotation that involves a name of a file that is not UTF-8, and binds the others" do
      ok = "  #: () -> Integer\n  def ok = 1\nend\n"
      { "  #: () -> Integer\n  def th\xE9 = 1\n" => ["def thé", 4],
        "  attr_reader :caf\xE9 #: Integer\n" => ["attr_reader café", 3],
        "  attr_reader :a #: Th\xE9\n" => ["attr_reader a", 3],
        "  # @rbs return: Integer\n  def k(caf\xE9:) = 1\n" => ["def k", 4],
        "  # @rbs return: Integer\n  def k(caf\xE9: 1) = 1\n" => ["def k", 4],
        "  #: () { (caf\xE9: Integer) -> void } -> void\n  def each = 1\n" => ["def each", 4],
        "  # @rbs () ->\n  #   Th\xE9\n  def two = 1\n" => ["def two", 5],
        "  # @rbs () ->\n  #\tTh\xE9\n  def two = 1\n" => ["def two", 5],
        "  #: () -> 'caf\xE9'\n  def text = 1\n" => ["def text", 4],
        "  # @extrbs return: 'caf\xE9'\n  def text = 1\n" => ["def text", 4],
        "  # @rbs @a: Th\xE9\n\n" => ["@rbs @a", 3],
        "  include Fo\xE9 #[Integer]\n" => ["include Foé", 3],
        "  include Enumerable #[Fo\xE9]\n" => ["include Enumerable", 3],
        "  CAF\xC9 = foo #: Integer\n" => ["constant CAFÉ", 3],
        "  Th\xE9 = Foo #: class-alias\n" => ["alias Thé", 3],
        "  Th\xE9 = Struct.new(\n    :a #: Integer\n  )\n" => ["Thé = Struct.new(…)", 3],
        "  #: [T < Th\xE9] (T) -> T\n  def bound(x) = x\n" => ["def bound", 4],
        "  # @rbs module-self: Fo\xE9\n  module M\n  end\n" => ["module-self Foé", 4],
        "  class A < Th\xE9 #[Integer]\n  end\n" => ["class A", 3] }.each do |member, (named, line)|
        outcome = synthesize("# coding: iso-8859-1\nclass Y\n".b + member.b + ok.b)

        expect(text_of(outcome)).to include("def ok: () -> Integer")
        expect(text_of(outcome)).not_to match(/thé|café|Foé|CAFÉ|Integer\]|: Thé/)
        expect(notices_of(outcome)).to contain_exactly(include("`#{named}` on line #{line}", "DROPPED", "ISO-8859-1"))
      end
    end

    it "reports an annotation that involves a name such a file writes with escapes, and binds the others" do
      ok = "  #: () -> Integer\n  def ok = 1\nend\n"
      { "  attr_reader :\"caf\\xE9\" #: Integer\n  V = '\xE9'\n" => ["attr_reader café", 3],
        "  attr_reader :\"caf\\u00E9\" #: Integer\n" => ["attr_reader café", 3],
        "  attr_reader :\"caf\\M-i\" #: Integer\n  V = '\xE9'\n" => ["attr_reader café", 3],
        "  V = [:\"\\xE9\\xE8\", :\"a\\xE9\", :\"b\\xE9\\\" c\", '\xE9']\n  attr_reader :\"caf\\xE9\" #: Integer\n" =>
          ["attr_reader café", 4],
        "  V = :\"caf\\\n\\xE9\"; W = '\xE9'\n  #: () -> Integer\n  def th\xE9 = 1\n" =>
          ["def thé", 6],
        "  attr_reader :\"\\xB1 x\" #: Integer\n" => ["attr_reader ± x", 3],
        "  attr_reader(*%I[\\xE9])\n  attr_reader :\"\\xC3\\xA9\" #: Integer\n" =>
          ["attr_reader Ã©", 4] }.each do |member, (named, line)|
        outcome = synthesize("# coding: iso-8859-1\nclass Y\n".b + member.b + ok.b)

        expect(text_of(outcome)).to include("def ok: () -> Integer")
        expect(text_of(outcome)).not_to match(/thé|café/)
        expect(notices_of(outcome)).to contain_exactly(include("`#{named}` on line #{line}", "DROPPED", "ISO-8859-1"))
      end
    end

    it "declares the members of a class whose name is not ASCII, and says the file does not read their annotations" do
      outcome = synthesize("# coding: iso-8859-1\nclass Th\xE9\n  include Enumerable #[Integer]\n  " \
                           "#: () -> Integer\n  def ok = 1\n  X = foo #: Integer\n  def foo = 1\n  " \
                           "attr_reader :b\nend\n".b)

      expect(text_of(outcome)).to include("class Thé", "include Enumerable[Integer]", "def ok: () -> Integer",
                                          "X: Integer", "def foo: (?) -> untyped", "attr_reader b: untyped")
      unread = "is not read in this file: `Thé` is not ASCII"
      expect(notices_of(outcome))
        .to match_array(["include Enumerable", "def ok", "constant X"].map { include(it, unread) })
    end

    it "says of every kind of annotation on or in a class whose name is not ASCII that the file does not read it" do
      { "class Th\xE9 < Array #[Integer]\nend" => "class Thé",
        "# @rbs module-self: Object\nmodule Th\xE9\nend" => "module-self Object",
        "class Th\xE9\n  # @rbs @a: Integer\n\nend" => "@rbs @a",
        "class Th\xE9\n  attr_reader :a #: Integer\nend" => "attr_reader a",
        "class Th\xE9\n  P = Data.define(\n    :a #: Integer\n  )\nend" => "P = Data.define",
        "class Th\xE9\nend\nAl = Th\xE9 #: class-alias" => "alias Al" }.each do |source, spelling|
        outcome = synthesize("# coding: iso-8859-1\n".b + source.b + "\n".b)

        expect(notices_of(outcome)).to contain_exactly(include("`#{spelling}", "is not read in this file"))
        expect(text_of(outcome)).not_to include(Rigor::Plugin::RbsInline::Synthesizer::OPAQUE_ANNOTATION)
      end
    end

    it "keeps a class opaque when it drops another annotation after the ancestor" do
      %w[class module].each do |keyword|
        outcome = synthesize("# coding: iso-8859-1\n#{keyword} Y\n  ".b + "include Fo\xE9 #[Integer]\n  ".b +
                             "#: () -> Th\xE9\n  def a = 1\nend\n".b)

        expect(text_of(outcome)).to include("%a{rigor:v1:opaque}\n%a{rigor:v1:annotation-not-read}\n#{keyword} Y")
      end
    end

    it "reads a file that is another program in UTF-8 as before" do
      # `\x87\x54` is `Ⅰ`, a local variable in Windows-31J and a constant in UTF-8.
      { "class Y\n  def h(\x87\x54) = \x87\x54 /2\n  #: () -> String\n  def value = 'a'\nend\n" \
        "class Z\n  # and/or\n  #: () -> Integer\n  def value = 1\nend\n" =>
          ["def value: () -> String\nend", "def value: () -> Integer\nend"],
        "class Y\n  def h(\x87\x54, a) = \x87\x54 %i[a]\n  attr_reader :\"\\u00E9\", :r #: Integer\n  " \
        "attr_reader :s, :t #: String\n  V = :\"\\u00EA\"\nend\n" =>
          ["attr_reader r: Integer", "attr_reader s: String", "attr_reader t: String"] }.each do |source, kept|
        expect(text_of(synthesize("# coding: windows-31j\n".b + source.b))).to include(*kept)
      end
    end

    it "keeps a member whose annotation it drops, untyped, and hides no method of a class it leaves incomplete" do
      { "#: () -> Th\xE9\n  def a = 1" => "def a: (?) -> untyped",
        "#: %a{rigor:v1:return: Th\xE9} () -> untyped\n  def a = 1" => "def a: (?) -> untyped",
        "#: () -> void\n  #: %a{rigor:v1:return: Th\xE9} (Integer) -> void\n  def a(*) = 1" => "def a: (?) -> untyped",
        "# @extrbs return: non-empty-string | 'caf\xE9'\n  def a = 'x'" => "def a: (?) -> untyped",
        "# @rbs module-self: Th\xE9\n  module W\n  end" => "%a{rigor:v1:opaque}\n  module W",
        "attr_reader :a #: Th\xE9" => "attr_reader a: untyped",
        "include Enumerable #[Th\xE9]" => "include Enumerable[untyped]",
        "include Th\xE9 #[Integer]" => Rigor::Plugin::RbsInline::Synthesizer::OPAQUE_ANNOTATION }
        .each do |member, kept|
        outcome = synthesize("# coding: iso-8859-1\nclass Y\n  ".b + member.b + "\nend\n".b)

        expect(text_of(outcome)).to include(kept).and(satisfy(&:ascii_only?))
        expect(notices_of(outcome)).to contain_exactly(include("was DROPPED"))
      end
    end

    it "keeps the text of a string that holds a character UTF-8 has no counterpart for" do
      { "shift_jis" => "\x87\x5C", "gbk" => "\xA2\x5C" }.each do |encoding, character|
        # The comment is what keeps the unconverted reading from giving the same answer.
        outcome = synthesize("# coding: #{encoding}\n# ".b + character.b + "\nclass Y\n  X = '".b + character.b +
                             "'\nend\nclass Z\n  # the page's\n  #: () -> Integer\n  def ok = 1\nend\n".b)

        expect(text_of(outcome)).to include("X: ::String\nend", "class Z\n  def ok: () -> Integer")
      end
    end

    it "reads a file in an encoding Ruby cannot convert as it stands" do
      outcome = synthesize("# coding: macJapanese\nclass Y\n  X = '\x95\x5C'\n  #: () -> Integer\n  " \
                           "def ok = 1\nend\n".b)

      expect(text_of(outcome)).to include("def ok: () -> Integer")
    end

    it "names an annotation it cannot read with the bytes of the file" do
      { "#: () -> (\x81\n  def a = 1" => "\\x81", "def th\x81 = 1 #: Integer" => "`def th\\x81` on line 3" }
        .each do |member, spelling|
        outcome = synthesize("# coding: windows-1252\nclass Y\n  ".b + member.b + "\nend\n".b)

        expect(notices_of(outcome)).to contain_exactly(include(spelling))
      end
    end

    it "keeps an alias of a class the file declares in the same class, or by its absolute name" do
      text = text_of(synthesize("# coding: iso-8859-1\nclass Th\xE9\nend\nclass Q\n  class In\xE9\n  end\n  " \
                                "Al = In\xE9 #: class-alias\n  Ab = ::Th\xE9 #: class-alias\nend\n".b))

      expect(text).to include("class Al = Iné", "class Ab = ::Thé")
    end

    it "reads a decomposed UTF8-MAC name as one name, whatever else the file holds" do
      ["# \xFF", "# text"].each do |comment|
        members = "  def th = 'x'\n  attr_accessor :the\u0301, :'the\u0301\\d', :c #: Integer\n".b
        source = "# coding: utf8-mac\n".b + comment.b + "\nclass Y\n".b + members + "end\n".b
        outcome = synthesize(source)

        expect(text_of(outcome)).to include("attr_accessor c: Integer").and(satisfy(&:ascii_only?))
        expect(text_of(outcome)).not_to match(/attr_accessor (?!c:)/)
        expect(notices_of(outcome)).to include(include("attr_accessor", "DROPPED"))
      end
    end

    it "keeps a name another annotation uses declared, by name only when no class of the file has the target's" do
      text = text_of(synthesize("# coding: iso-8859-1\nclass Th\xE9\nend\nAl = Th\xE9 #: class-alias\n" \
                                "Mo = Fo\xE9 #: module-alias\nclass A < Th\xE9 #[Integer]\nend\n".b))
      opaque = /%a\{#{Rigor::Plugin::RbsInline::Synthesizer::OPAQUE_ANNOTATION}\}\n(?:%a.*\n)?/

      expect(text).to include("class Al = Thé").and match(/#{opaque}module Mo\nend/)
        .and match(/#{opaque}class A\nend/)
    end

    it "drops a literal type that is not ASCII in a locale that is not UTF-8" do
      external = Encoding.default_external
      verbose = $VERBOSE
      $VERBOSE = nil
      Encoding.default_external = Encoding::US_ASCII
      outcome = synthesize("# coding: iso-8859-1\nclass Y\n  #: () -> 'caf\xE9'\n  def text = 1\nend\n".b)

      expect(notices_of(outcome)).to contain_exactly(include("def text", "DROPPED"))
    ensure
      Encoding.default_external = external
      $VERBOSE = verbose
    end

    it "binds a literal type whose ASCII text holds a backslash" do
      outcome = synthesize("# coding: iso-8859-1\nclass Y\n  #: ('\\\\d+\\\\x41\\\\u00E9') -> Integer\n  " \
                           "def ok(s) = 1\nend\n")

      expect(text_of(outcome)).to match(/def ok: \(".*"\) -> Integer/)
      expect(notices_of(outcome)).to eq([])
    end

    it "reads a file with bytes its encoding gives no character" do
      { "us-ascii" => "", "binary" => "  def th\xE9 = 1\n", "windows-1252" => "" }.each do |encoding, more|
        head = "# coding: #{encoding}\n# \x81\nclass Y\n  attr_reader :\"\\x81 x\", :\"\\x8D\"\n"
        outcome = synthesize(head.b + more.b +
                             "  attr_writer :\"\\x81\" #: Integer\n  #: () -> Integer\n  def ok = 1\nend\n".b)

        expect(text_of(outcome)).to include("def ok: () -> Integer").and(satisfy(&:ascii_only?))
        expect(notices_of(outcome)).to contain_exactly(include("`attr_writer \\x81` on line", "`\\x81` is not ASCII"))
      end
    end

    it "leaves out a `def` and an `attr_*` with a name that is not ASCII, and says nothing without an annotation" do
      outcome = synthesize("# coding: iso-8859-1\nclass Y\n  attr_reader :caf\xE9, :\"\\xB1 x\", :b\n  " \
                           "def th\xE9 = 1\n  #: () -> Integer\n  def ok = 1\nend\n".b)

      expect(text_of(outcome)).to include("attr_reader b: untyped", "def ok: () -> Integer").and(satisfy(&:ascii_only?))
      expect(notices_of(outcome)).to eq([])
    end

    it "declares a file it stands down for without the names that are not ASCII" do
      text = text_of(synthesize("# coding: iso-8859-1\n# @rbs generic T\nclass Box\nend\n" \
                                "D = Data.define(:th\xE9, :n)\nE = Data.define(:n)\n# @rbs generic T < Th\xE9\n" \
                                "class Bound\nend\n# @rbs inherits Array[Th\xE9]\nclass List < Array\nend\n".b))
      opaque = /%a\{#{Rigor::Plugin::RbsInline::Synthesizer::OPAQUE_ANNOTATION}\}\n(?:%a.*\n)?/

      expect(text).to include("class Box[T]", "attr_reader n").and(satisfy(&:ascii_only?))
      %w[D Bound List].each { |name| expect(text).to match(/#{opaque}class #{name}\nend/) }
    end

    it "reads a file with no annotation problem as a file of the same names" do
      source = "class Y\n  #: () -> Integer\n  def ok = 1\n  A = [:\"a\\xB1\", \"\\xB1\", /\\xB1/n]\nend\n"

      expect(synthesize("# coding: binary\n#{source}")).to include("def ok: () -> Integer")
    end

    it "reads every comment Ruby takes the encoding from" do
      ["# coding : iso-8859-1", "# -*- coding: \"iso-8859-1\" -*-", "# vim: set fileencoding=iso-8859-1 :",
       "#!/usr/bin/env ruby\n# encoding: ISO-8859-1"].each do |comment|
        outcome = synthesize("#{comment}\n# caf\xE9\nclass Y\n  #: () -> Integer\n  def ok = 1\nend\n".b)

        expect(text_of(outcome)).to include("def ok: () -> Integer")
      end
    end

    it "marks a class such an annotation was dropped from, so `rigor sig-gen` writes nothing over it" do
      outcome = synthesize("# coding: iso-8859-1\nclass Y\n  #: () -> Integer\n  def th\xE9 = 1\nend\n".b)

      expect(text_of(outcome)).to include(Rigor::Plugin::RbsInline::Synthesizer::ANNOTATION_NOT_READ_ANNOTATION)
    end

    it "reads a file that is not UTF-8 as its UTF-8 twin where the text that is not ASCII is prose" do
      body = <<~RUBY
        # café module
        class Y
          # café
          #: () -> Integer
          # café
          def ok = 1 # café

          attr_reader :x #: Integer
          #   café prose

          # @rbs café: Integer -- café
          # @rbs return: String
          def m(café) = "é"

          def plain
            y = 1 #: té
            #['café', 1]
            y
          end
        end
      RUBY
      twin = synthesize("# coding: utf-8\n#{body}")
      %w[iso-8859-1 Windows-1252].each do |encoding|
        outcome = synthesize("# -*- coding: #{encoding} -*-\n#{body}".encode(encoding).b)

        expect([text_of(outcome), notices_of(outcome)]).to eq([text_of(twin), notices_of(twin)])
      end
      expect(text_of(twin)).to include("def ok: () -> Integer", "attr_reader x: Integer", "-> String")
      expect(synthesize("# coding: iso-8859-1\nx = 1 #['caf\xE9']\n".b)).to eq(synthesize("x = 1 #['café']\n"))
    end

    it "declares no `Data.define` / `Struct.new` whose members are not literal symbols, and says so" do
      rows = builtin_rows(inexact_source)

      # `Pair` is declared: its class name and `keyword_init: false` are read, and `new` takes one argument.
      expect(failures(rows)).to eq([["call.undefined-method", 19, "undefined method `upcase' for Integer"],
                                    ["call.wrong-arity", 20,
                                     "wrong number of arguments to `new' on Fields::Pair (given 2, expected 0..1)"]])
      expect(rows.map { |_, _, message| message[/`(\w+) = \w+\.\w+\(…\)` on line (\d+)/] }.compact)
        .to eq(["`Spread = Data.define(…)` on line 3", "`Named = Data.define(…)` on line 4",
                "`Bag = Struct.new(…)` on line 5", "`Tagged = Struct.new(…)` on line 6",
                "`Keyed = Struct.new(…)` on line 7", "`Flagged = Struct.new(…)` on line 8",
                "`Mixed = Struct.new(…)` on line 10"])
    end
  end

  # Known limits of a reader that reads one file: a conflict with a declaration in `sig/` it cannot see. Each pins
  # today's behaviour, and flips when the engine-side issue it names is fixed.
  describe "known limits against `sig/`" do
    def rows_with_sig(source, files)
      result = run_plugin(source: source, files: files, paths: ["demo.rb", *files.keys.grep(/\.rb\z/)],
                          signature_paths: ["sig"],
                          plugin_entry: { "gem" => "rigor-rbs-inline", "config" => { "reader" => "builtin" } })
      result.diagnostics.map { |d| [d.qualified_rule, d.line, d.message] }
    end

    it "merges a stood-down class with no `@rbs generic` tag into the generic `sig/` class (#3812)" do
      files = {
        "foo.rb" => "class Foo\n  # @rbs!\n  #   def magic: () -> Integer\n  define_method(:magic) { 1 }\nend\n",
        "sig/foo.rbs" => "class Foo[T]\n  def size: () -> Integer\nend\n"
      }
      rows = rows_with_sig("#: (Foo[Integer]) -> Integer\ndef unfoo(foo) = foo.size\nFoo.new.size.upcase\n", files)

      # The skeleton takes `Foo[T]`'s parameters, so `Foo` builds and its `sig/` method resolves precisely. Before
      # #3812 the class failed to build, `rbs.coverage.definition-build-failed` named it, and the call read untyped.
      expect(rows.map(&:first)).not_to include("rbs.coverage.definition-build-failed")
      expect(rows).to include(["call.undefined-method", 3, "undefined method `upcase' for Integer"])
    end

    it "reports the dropped annotations when a `sig/` constant of a declared name wins the collision (#3811)" do
      files = {
        "catalog.rb" => "class Catalog\n  Item = Data.define(:name)\n\n  #: () -> Integer\n  def size = 0\nend\n",
        "sig/catalog.rbs" => "class Catalog\n  Item: untyped\nend\n"
      }
      rows = rows_with_sig("Catalog.new.size.upcase\n", files)

      # The `sig/` constant `Item` wins, so the inline file is dropped: the annotation `() -> Integer` is lost with it
      # (`size` is read off its body), and `rbs.coverage.inline-rbs-dropped` reports the drop.
      expect(rows).to include(["rbs.coverage.inline-rbs-dropped", 1, a_string_including("catalog.rb")])
      expect(rows).to include(["call.undefined-method", 1, "undefined method `upcase' for 0"])
    end
  end

  describe "the presence gate (ADR-93 WD1)" do
    it "contributes nothing for a file with no annotation, structural diagnostics or not" do
      expect(synthesize(<<~RUBY)).to be_nil
        def top_level = 1

        class Plain < Struct.new(:a)
          include Comparable, Enumerable
          def value(x) = x
          LIMIT = compute
        end
      RUBY
    end

    it "contributes nothing for a file whose only `#:` comments are RDoc directives" do
      expect(synthesize(<<~RUBY)).to be_nil
        class Documented
          def hidden #:nodoc:
            1
          end
        end
      RUBY
    end

    it "contributes for a file whose only annotation does not parse, with the notice" do
      outcome = synthesize(<<~RUBY)
        class Broken
          #: (Integer -> String
          def label(count) = count.to_s
        end
      RUBY

      expect(text_of(outcome)).to include("def label: (?) -> untyped")
      expect(notices_of(outcome)).to include(match(/annotation on line 2 .* was not read by the built-in/))
    end

    it "contributes for a file whose only annotation is an `@extrbs` line, and reads it" do
      outcome = synthesize(<<~RUBY)
        class Refined
          # @extrbs return: positive-int
          def count = 1
        end
      RUBY

      expect(text_of(outcome)).to include("%a{rigor:v1:return: positive-int}\n  def count: () -> Integer")
      expect(notices_of(outcome)).to eq([])
    end

    # ADR-141 WD1: the built-in reader runs where the gem is not installed, so its `@extrbs` reading uses none of it.
    describe "`@extrbs` without the rbs-inline gem" do
      before { hide_const("RBS::Inline") }

      it "reads a line in a form the tag takes, and reports one it cannot read" do
        outcome = synthesize(<<~RUBY)
          class Refined
            # @extrbs (non-empty-string s) -> positive-int
            def count(s) = 1

            # @extrbs *rest: String
            # @extrbs %a{pure}
            def many(*rest) = 1
          end
        RUBY

        expect(text_of(outcome)).to include(
          "%a{rigor:v1:param: s is non-empty-string}\n  %a{rigor:v1:return: positive-int}\n  " \
          "def count: (String s) -> Integer"
        )
        expect(text_of(outcome)).to include("%a{pure}\n  def many:")
        expect(notices_of(outcome)).to contain_exactly(include("line 5", "is not one of the forms"))
      end

      it "leaves a file alone whose only `@extrbs` line is prose, as the gem reader does" do
        source = "class Refined\n  # @extrbs note: not a form the tag takes\n  def count = 1\nend\n"

        expect(synthesize(source)).to be_nil
      end
    end

    it "contributes every member of a file that opts in with the magic comment" do
      outcome = synthesize(<<~RUBY, require_magic_comment: true)
        # rbs_inline: enabled
        class Plain
          def value(x) = x
        end
      RUBY

      expect(text_of(outcome)).to include("def value: (?) -> untyped")
    end

    # The gate before the parse (`BuiltinReader::ANNOTATION_CANDIDATE`): it costs an annotation-free file the parse
    # and nothing else. Each source below is one spelling the parser or a Rigor-side reader acts on, and contributes;
    # narrowing the gate past any of them turns its outcome to nil.
    describe "before the parse" do
      {
        "a leading `#:`" => "class A\n  #: () -> Integer\n  def a = 1\nend\n",
        "`# @rbs`" => "class A\n  # @rbs return: Integer\n  def a = 1\nend\n",
        "`@rbs` with no space after `#`" => "class A\n  \#@rbs return: Integer\n  def a = 1\nend\n",
        "a trailing `#:`" => "class A\n  LIMIT = compute #: Integer\nend\n",
        "a trailing `#[` that does not parse" => "class A\n  LIMIT = compute #[\nend\n",
        "`#   @rbs!`, which stands the file down" => "class A\n  #   @rbs! def b: () -> void\n  def a = 1\nend\n",
        "`# @extrbs`" => "class A\n  # @extrbs return: positive-int\n  def a = 1\nend\n",
        "`# @rbs use`" => "# @rbs use Ledger::Entry\nclass A\n  def a = 1\nend\n"
      }.each do |spelling, source|
        it "reads a file whose only annotation is #{spelling}, as it would without the gate" do
          gated = synthesize(source)
          stub_const("Rigor::Plugin::RbsInline::Readers::BuiltinReader::ANNOTATION_CANDIDATE", /(?:)/)

          expect(gated).not_to be_nil
          expect(gated).to eq(synthesize(source))
        end
      end

      it "does not parse a file none of whose comments can be an annotation" do
        allow(RBS::InlineParser).to receive(:parse).and_call_original
        source = "# A plain comment.\n# @param x [Integer]\nclass A\n  def a(x) = x # rubric: none\nend\n"

        expect(synthesize(source)).to be_nil
        expect(RBS::InlineParser).not_to have_received(:parse)
      end
    end
  end

  describe "provenance (ADR-141 WD4)" do
    it "marks what upstream defaulted the way the engine's readers look for it" do
      text = text_of(synthesize(<<~RUBY))
        class Provenance
          def bare(x) = x

          # @rbs num: Float
          def parameter_only(num) = num

          #: (untyped) -> untyped
          def written(x) = x
        end
      RUBY
      _, _, decls = RBS::Parser.parse_signature(RBS::Buffer.new(name: "(spec)", content: text))
      members = decls.first.members.to_h { |member| [member.name, member] }

      expect(members.transform_values { |m| Rigor::RbsExtended.inferred_return?(m) })
        .to eq(bare: true, parameter_only: true, written: false)
      expect(members.transform_values { |m| Rigor::RbsExtended.inferred_signature?(m) })
        .to eq(bare: true, parameter_only: false, written: false)
      expect(text).to include(
        "%a{rigor:v1:inferred-return}\n  %a{rigor:v1:inferred-signature}\n  def bare: (?) -> untyped"
      )
    end
  end

  describe "WD3 guards with no gem counterpart" do
    let(:stood_down_shapes) do
      <<~RBS
        %a{rigor:v1:opaque}
        %a{rigor:v1:annotation-not-read}
        class Outer
          class Item < Data
            %a{rigor:v1:inferred-return}
            %a{rigor:v1:inferred-signature}
            attr_reader a(): untyped

            def self.new: (untyped a) -> instance
                        | (a: untyped) -> instance

            def self.members: () -> [ :a ]

            def members: () -> [ :a ]
          end
        end

        %a{rigor:v1:annotation-not-read}
        class Plain
          %a{rigor:v1:opaque}
          class Inner
          end

          %a{rigor:v1:annotation-not-read}
          module G[T]
          end

          interface _Each
          end
        end

        type t = untyped
      RBS
    end

    it "keeps a `class << self` member upstream already declares singleton, so the guard stands down by itself" do
      # What a fixed upstream would hand over: the same member, declared `:singleton`.
      original = RBS::InlineParser.method(:parse)
      allow(RBS::InlineParser).to receive(:parse) do |*args|
        original.call(*args).tap do |result|
          result.declarations.first.members.each { |member| member.instance_variable_set(:@kind, :singleton) }
        end
      end

      text = text_of(synthesize(<<~RUBY))
        class Registry
          class << self
            #: () -> Integer
            def size = 0
          end
        end
      RUBY

      expect(text).to include("def self.size: () -> Integer")
    end

    it "declares a `Data.define` member whose `#:` type does not parse `untyped`, and says so" do
      outcome = synthesize(<<~RUBY)
        class Shapes
          Point = Data.define(
            :x, #: Array[
            :y  #: Integer
          )
        end
      RUBY

      expect(text_of(outcome)).to include("attr_reader x(): untyped", "attr_reader y(): Integer")
      expect(notices_of(outcome)).to contain_exactly(
        include("the member type `Array[` on line 3 does not parse", "so `x` was declared `untyped`")
      )
    end

    it "reports only the stand-down notice for a stood-down file, a member type that does not parse included" do
      outcome = synthesize(
        "# @rbs inherits Array[String]\nclass Box < Array\n  Point = Data.define(\n    :x #: Array[\n  )\nend\n"
      )

      expect(text_of(outcome)).to include("attr_reader x(): untyped")
      expect(notices_of(outcome)).to contain_exactly(include("uses `@rbs inherits`"))
    end

    it "declares by name only what a stood-down file cannot state, and the names its `@rbs!` blocks declare" do
      outcome = synthesize(<<~RUBY)
        # @rbs!
        #   type t = Integer
        class Outer < Base
          Item = Data.define(:a)
        end

        class Plain
          Inner = Data.define(*X)

          # @rbs generic T
          module G; end

          # @rbs!
          #   interface _Each
          #     def each: () -> void
          #   end
        end
      RUBY

      expect(text_of(outcome)).to eq(stood_down_shapes)
      expect(notices_of(outcome)).to contain_exactly(include("uses `@rbs!`", "by name only"))
    end

    # Review of #3813: a doc-style parameter named `use`, `generic` or `inherits` is no tag.
    it "does not stand a file down for a parameter named like a guard-5 tag" do
      outcome = synthesize(<<~RUBY)
        class A
          # @rbs use: Symbol
          # @rbs generic: Integer
          # @rbs inherits: String
          # @rbs return: Integer
          def m(use, generic, inherits) = 1
        end
      RUBY

      expect(outcome).to eq("class A\n  def m: (Symbol use, Integer generic, String inherits) -> Integer\nend\n")
    end

    it "fails a file closed on a declaration it has no rule for (ADR-32 WD6)" do
      original = RBS::InlineParser.method(:parse)
      allow(RBS::InlineParser).to receive(:parse) do |*args|
        original.call(*args).tap { |result| result.declarations << Object.new }
      end

      outcome = synthesize("class A\n  #: () -> Integer\n  def x = 1\nend\n")

      expect(outcome).to match([:error, /UnknownNode: unsupported inline declaration Object/])
    end

    it "drops an `@extrbs` line on a member it cannot place, and points out of the singleton class to an `.rbs` file" do
      outcome = synthesize(<<~RUBY)
        class Keeper
          class << self
            instance_eval do
              # @extrbs return: positive-int
              def meta = 1
            end
          end

          #: () -> Integer
          def control = 1
        end
      RUBY

      expect(text_of(outcome)).not_to include("meta", "positive-int")
      expect(notices_of(outcome)).to contain_exactly(
        include("`def meta` on line 5", "Declare it where it belongs in an `.rbs` file")
      )
    end

    it "says so when a visibility call names members it cannot resolve" do
      outcome = synthesize(<<~RUBY)
        class Account
          NAMES = %i[secret].freeze

          #: () -> Integer
          def secret = 1
          private(*NAMES)
        end
      RUBY

      expect(notices_of(outcome)).to include(include("`private *NAMES` on line 6 names members the built-in"))
    end

    it "reads `private_class_method` for a singleton `def`" do
      text = text_of(synthesize(<<~RUBY))
        class Factory
          #: () -> Factory
          def self.build = new
          private_class_method :build
        end
      RUBY

      expect(text).to include("private def self.build: () -> Factory")
    end

    # Issue #4211 — `"\xff".to_sym` raises EncodingError; a name no Symbol holds is no member's.
    it "reads the valid names of a visibility call beside one with invalid bytes" do
      text = text_of(synthesize(<<~'RUBY'))
        class Factory
          #: () -> Factory
          def self.build = new
          private_class_method "\xff", "build"

          #: () -> Integer
          def rank = 1
          private "\xff", "rank"
        end

        module Tools
          #: () -> Integer
          def size = 1
          module_function "\xff", "size"
        end
      RUBY

      expect(text).to include("private def self.build: () -> Factory", "private def rank: () -> Integer",
                              "def self?.size: () -> Integer")
    end

    it "keeps a `protected` member public, as RBS declares it" do
      text = text_of(synthesize(<<~RUBY))
        class Peer
          protected

          #: () -> Integer
          def rank = 1
        end
      RUBY

      expect(text).to include("def rank: () -> Integer")
      expect(text).not_to include("private def rank")
    end

    it "ends a `module_function` section at a visibility section" do
      text = text_of(synthesize(<<~RUBY))
        module Helpers
          module_function

          #: () -> Integer
          def shared = 1

          private

          #: () -> Integer
          def internal = 1
        end
      RUBY

      expect(text).to include("def self?.shared: () -> Integer", "private def internal: () -> Integer")
    end

    it "reads a bare `module_function` only in a module body" do
      text = text_of(synthesize(<<~RUBY))
        class Plain
          module_function

          #: () -> Integer
          def plain = 1
        end
      RUBY

      expect(text).to include("def plain: () -> Integer")
      expect(text).not_to include("self?.plain")
    end

    it "ends a section a rebinding block opens with the block" do
      text = text_of(synthesize(<<~RUBY))
        class Evaluated
          instance_eval do
            private
          end

          #: () -> Integer
          def visible = 1
        end
      RUBY

      expect(text).to include("def visible: () -> Integer")
      expect(text).not_to include("private def visible")
    end

    it "reads `self.class_eval` as the class body, and `Class.new` as a rebinding block" do
      source = <<~RUBY
        class Host
          self.class_eval do
            def own = 1
          end

          Class.new do
            def anonymous = 1
          end
        end
      RUBY
      program = Prism.parse(source).value
      index = Rigor::Plugin::RbsInline::Readers::BuiltinReader::ScopeIndex.new(program)
      defs = {}
      collect = lambda do |node|
        defs[node.name] = node if node.is_a?(Prism::DefNode)
        node.compact_child_nodes.each { |child| collect.call(child) }
      end
      collect.call(program)

      expect(defs.transform_values { |node| index.context(node) }).to eq(own: nil, anonymous: :rebound)
    end

    it "ends a section a block opens with the block, which may run later and elsewhere (`included do`)" do
      text = text_of(synthesize(<<~RUBY))
        module Concern
          included do
            private
          end

          #: () -> Integer
          def visible = 1
        end
      RUBY

      expect(text).to include("def visible: () -> Integer")
      expect(text).not_to include("private def visible")
    end
  end

  # ADR-141 WD7 amendment (#2542): `@rbs use` is read, and heads the file's RBS as the `use` directive the gem writes.
  describe "`@rbs use`" do
    let(:book) { "class Book\n  #: () -> Entry\n  def first = nil\nend\n" }

    def gem_text(source)
      Dir.mktmpdir("rigor-rbs-inline-gem-") do |dir|
        path = File.join(dir, "subject.rb")
        File.binwrite(path, source)
        text_of(Rigor::Plugin::RbsInline::Synthesizer.new(require_magic_comment: false, reader: :gem).call(path))
      end
    end

    {
      "# @rbs use Ledger::Entry" => "use Ledger::Entry",
      "# @rbs use Ledger::Entry as E, Ledger::*" => "use Ledger::Entry as E, Ledger::*",
      "# @rbs use ::Ledger::_Each as _E, Ledger::alias_t as t2" => "use ::Ledger::_Each as _E, Ledger::alias_t as t2",
      "# @rbs use Ledger::Entry,\n#   Ledger::Line" => "use Ledger::Entry, Ledger::Line",
      "# @rbs use Ledger::Entry,\n#\n#   Ledger::Line" => "use Ledger::Entry, Ledger::Line",
      "# @rbs use Ledger::Entry\n  #   Ledger::Line" => "use Ledger::Entry",
      "# @rbs use Ledger::Entry -- the ledger's" => "use Ledger::Entry",
      "# @rbs use Ledger::Entry --note" => "use Ledger::Entry",
      "# @rbs use Ledger::Entry, Ledger::Line # trailing, Ledger::Kind" => "use Ledger::Entry, Ledger::Line",
      "# @rbs use::Ledger::Entry" => "use ::Ledger::Entry",
      "\#@rbs use Ledger::Entry" => "use Ledger::Entry",
      "require \"set\" # @rbs use Ledger::Entry" => "use Ledger::Entry"
    }.each do |tag, directive|
      it "writes `#{tag.tr("\n", ' ')}` as `#{directive}` heading the RBS, as the gem does, with no notice" do
        source = "#{tag}\n#{book}"

        expect(synthesize(source)).to eq("#{directive}\n\nclass Book\n  def first: () -> Entry\nend\n")
        expect(gem_text(source)).to start_with("#{directive}\n")
      end
    end

    it "reads a tag in a method's comment block, and the block's other annotations, with no notice" do
      outcome = synthesize(<<~RUBY)
        class Book
          # @rbs use Ledger::Entry
          # @rbs index: Integer
          # @rbs return: Entry
          def at(index) = nil
        end
      RUBY

      expect(outcome).to eq("use Ledger::Entry\n\nclass Book\n  def at: (Integer index) -> Entry\nend\n")
    end

    it "keeps a parameter named `use` a parameter, beside a tag" do
      outcome = synthesize(<<~RUBY)
        # @rbs use Ledger::Entry
        class Book
          # @rbs use: Symbol
          # @rbs return: Entry
          def find(use) = nil
        end
      RUBY

      expect(outcome).to eq("use Ledger::Entry\n\nclass Book\n  def find: (Symbol use) -> Entry\nend\n")
    end

    it "reads a file whose only annotation is a tag as the gem does: it declares its classes, or nothing" do
      expect(synthesize("# @rbs use Ledger::Entry\n")).to be_nil
      expect(synthesize("# @rbs use Ledger::Entry\nclass Book\n  def first = nil\nend\n")).to eq(
        "use Ledger::Entry\n\nclass Book\n  %a{rigor:v1:inferred-return}\n  %a{rigor:v1:inferred-signature}\n  " \
        "def first: (?) -> untyped\nend\n"
      )
    end

    [
      "# @rbs use",
      "# @rbs use Ledger::Entry,",
      "# @rbs use Ledger Entry",
      "# @rbs use Ledger:: Entry",
      "# @rbs use Ledger::Entry as entry",
      "# @rbs use Ledger::* as L",
      # Known limit (review of #3826): the gem reads these two as `use Ledger::Entry, Ledger::Line` / `use Ledger::Entry`.
      "# @rbs use Ledger::Entry Ledger::Line",
      "# @rbs use Ledger::Entry?"
    ].each do |tag|
      it "declares nothing for a file whose `#{tag}` it cannot read, and says so" do
        outcome = synthesize("# @rbs inherits Object\n#{tag}\n#{book}")

        expect(outcome).to match([:ok, "", [start_with("the `@rbs use` on line 2 (`#{tag}`) is not a list of")]])
        expect(notices_of(outcome).first).to include("so nothing in this file was read or declared")
      end
    end

    it "does not read a tag that continues the `#:` annotation above it, as the gem does not, and stands down" do
      outcome = synthesize("#: () -> Integer\n# @rbs use Ledger::Entry\ndef x = 1\n#{book}")

      expect(outcome).to match([:ok, "%a{rigor:v1:annotation-not-read}\nclass Book\nend\n",
                                [start_with("the file uses `@rbs use` (line 2)")]])
    end

    it "heads a stood-down file's skeleton with the imports, which resolve the short names it writes" do
      outcome = synthesize(<<~RUBY)
        # @rbs use Ledger::Entry
        # @rbs generic T < Entry
        class Box
        end
      RUBY

      expect(text_of(outcome)).to eq(
        "use Ledger::Entry\n\n%a{rigor:v1:annotation-not-read}\nclass Box[T < Entry]\nend\n"
      )
    end

    it "does not count a tag it read, or one it could not, in the run's gem-only line" do
      readable = notices_of(synthesize("# @rbs use Ledger::Entry\n#{book}"))
      unreadable = notices_of(synthesize("# @rbs use Ledger::\n#{book}"))

      expect(readable).to eq([])
      expect(build({}).synthesizer.run_summary(unreadable.map { |notice| ["a.rb", notice] })).to be_nil
    end

    describe "in a run" do
      let(:ledger) do
        <<~RUBY
          module Ledger
            class Entry
              #: () -> Integer
              def amount = 1
            end
          end

          module Other
            class Entry
              #: () -> Float
              def amount = 1.0
            end
          end

          class Entry
            #: () -> String
            def amount = "x"
          end
        RUBY
      end

      def rows(tag, reader, body: "")
        files = { "ledger.rb" => ledger, "book.rb" => <<~RUBY }
          #{tag}
          class Book
          #{body}  #: () -> Entry
            def first = Ledger::Entry.new

            #: () -> Integer
            def count = 1
          end
        RUBY
        result = run_plugin(source: "Book.new.first.amount.upcase\nBook.new.count.upcase\n", files: files,
                            paths: ["demo.rb", *files.keys],
                            plugin_entry: { "gem" => "rigor-rbs-inline", "config" => { "reader" => reader } })
        result.diagnostics.map { |d| [File.basename(d.path), d.qualified_rule, d.line, d.message] }
      end

      def upcase(receiver, line)
        ["demo.rb", "call.undefined-method", line, "undefined method `upcase' for #{receiver}"]
      end

      it "resolves an annotation's name through the import, as the gem reader does" do
        builtin = rows("# @rbs use Ledger::Entry", "builtin")

        expect(builtin).to contain_exactly(upcase("Integer", 1), upcase("Integer", 2))
        expect(builtin).to eq(rows("# @rbs use Ledger::Entry", "rbs-inline"))
      end

      it "binds a short name two clauses import to the later one, as RBS does" do
        builtin = rows("# @rbs use Ledger::Entry, Other::Entry", "builtin")

        expect(builtin).to contain_exactly(upcase("Float", 1), upcase("Integer", 2))
        expect(builtin).to eq(rows("# @rbs use Ledger::Entry, Other::Entry", "rbs-inline"))
      end

      it "binds an imported name over a constant of the class, as RBS does" do
        builtin = rows("# @rbs use Ledger::Entry", "builtin", body: "  class Entry; end\n")

        expect(builtin).to contain_exactly(upcase("Integer", 1), upcase("Integer", 2))
        expect(builtin).to eq(rows("# @rbs use Ledger::Entry", "rbs-inline", body: "  class Entry; end\n"))
      end

      it "imports nothing through a wildcard over a namespace nothing declares, where RBS fails the environment" do
        builtin = rows("# @rbs use Nope::*", "builtin")

        expect(builtin).to contain_exactly(upcase("Integer", 2))
        expect(builtin).to eq(rows("# @rbs use Nope::*", "rbs-inline"))
      end

      it "known limit: an import of a name nothing declares fails its class's build, as a misspelled type does" do
        builtin = nil
        expect { builtin = rows("# @rbs use Nope::Entry", "builtin") }
          .to output(/Could not find ::Nope::Entry/).to_stderr

        expect(builtin).to include(
          ["demo.rb", "call.undefined-method", 2, "undefined method `upcase' for 1"],
          [".rigor.yml", "rbs.coverage.definition-build-failed", 1, include("RBS::NoTypeFoundError on `::Nope::Entry`")]
        )
      end
    end
  end

  it "repairs a stray invalid byte in an ordinary comment rather than failing the file" do
    outcome = synthesize("class A\n  # caf\xFF\n  #: () -> Integer\n  def x = 1\nend\n".b)

    expect(text_of(outcome)).to include("def x: () -> Integer")
  end
end
