# frozen_string_literal: true

require "fileutils"
require "tmpdir"

# ADR-112 WD4 / #1076 — a member declared inline by `# @rbs` / `#:` is written to `sig/` by default, so the
# generated signature is a complete contract, and `sig_gen.inline_declared: skip` leaves every member the inline
# reader declares out of it, for a project whose Steep also reads the inline annotations.
RSpec.describe Rigor::SigGen::Generator do
  let(:tmpdir) { Dir.mktmpdir }
  let(:source) do
    <<~RUBY
      class Greeter
        # @rbs name: String
        # @rbs return: String
        def greet(name)
          "Hello, " + name
        end

        #: () -> Integer
        def count
          1
        end

        # @rbs num: Float
        def pair(num)
          [num, num.to_s]
        end

        def plain
          "x"
        end
      end
    RUBY
  end

  after { FileUtils.remove_entry(tmpdir) }

  # `Configuration.new` never auto-wires `rigor-rbs-inline`, and the suite empties the plugin registry, so the
  # plugin is listed and registered by hand the way `generator_spec.rb`'s #995 example does.
  before do
    require "rigor-rbs-inline"
    Rigor::Plugin.register(Rigor::Plugin::RbsInline) unless Rigor::Plugin.registered_for("rbs-inline")
  end

  def write_fixture(rel_path, contents)
    full = File.join(tmpdir, rel_path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, contents)
    full
  end

  # `reader:` names the inline-RBS reader for an example that writes grammar only the `rbs-inline` gem reads (an
  # own-line `# @rbs %a{…}`, `@rbs generic`); the built-in reader is the default since ADR-141.
  def run_generator(path, inline_declared: nil, sig: false, overwrite: false, reader: nil)
    plugin_config = { "require_magic_comment" => false }
    plugin_config["reader"] = reader if reader
    data = Rigor::Configuration::DEFAULTS.merge(
      "paths" => [path],
      "plugins" => [{ "gem" => "rigor-rbs-inline", "id" => "rbs-inline", "config" => plugin_config }]
    )
    data["signature_paths"] = [File.join(tmpdir, "sig")] if sig
    data["sig_gen"] = { "inline_declared" => inline_declared } if inline_declared
    described_class.new(configuration: Rigor::Configuration.new(data), paths: [path], overwrite: overwrite).run
  end

  def find(candidates, name)
    candidates.find { |c| c.method_name == name }
  end

  describe "by default (inline_declared: write)" do
    it "writes a fully declared member as its inline declaration, whatever the body infers" do
      candidates = run_generator(write_fixture("lib/greeter.rb", source))

      greet = find(candidates, :greet)
      count = find(candidates, :count)
      expect([greet.classification, greet.rbs])
        .to eq([Rigor::SigGen::Classification::NEW_METHOD, "def greet: (String name) -> String"])
      # The body proves `1`; the author wrote `Integer`, and the declaration is the contract that ships.
      expect([count.classification, count.rbs])
        .to eq([Rigor::SigGen::Classification::NEW_METHOD, "def count: () -> Integer"])
    end

    it "keeps the authored parameters and fills an unwritten return from the body" do
      pair = find(run_generator(write_fixture("lib/greeter.rb", source)), :pair)

      expect(pair.classification).to eq(Rigor::SigGen::Classification::NEW_METHOD)
      expect(pair.rbs).to eq("def pair: (Float num) -> [Float, String]")
    end

    it "leaves a member the author annotated nothing on to the ordinary proposal (#995)" do
      plain = find(run_generator(write_fixture("lib/greeter.rb", source)), :plain)

      expect(plain.classification).to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
      expect(plain.rbs).to eq(%(def plain: () -> "x"))
    end

    it "writes a declared member whose body types as untyped instead of skipping it" do
      path = write_fixture("lib/box.rb", <<~RUBY)
        class Box
          #: (untyped raw) -> String
          def load(raw)
            raw.fetch(:x)
          end
        end
      RUBY

      load = find(run_generator(path), :load)

      expect([load.classification, load.rbs])
        .to eq([Rigor::SigGen::Classification::NEW_METHOD, "def load: (untyped raw) -> String"])
    end

    it "carries a member annotation the author wrote inline, but not the reader's own markers" do
      path = write_fixture("lib/box.rb", <<~RUBY)
        class Box
          # @rbs %a{deprecated}
          # @rbs return: String
          def label
            "x"
          end

          # @rbs n: Integer
          def twice(n)
            n * 2
          end
        end
      RUBY

      candidates = run_generator(path, reader: "rbs-inline")

      expect(find(candidates, :label).rbs_lines).to eq(["%a{deprecated}", "def label: () -> String"])
      expect(find(candidates, :twice).rbs_lines).to eq(["def twice: (Integer n) -> Integer"])
    end

    it "writes an inline-typed attribute from its declaration" do
      path = write_fixture("lib/person.rb", <<~RUBY)
        class Person
          attr_reader :name #: String

          def initialize(name)
            @name = name
          end
        end
      RUBY

      name = find(run_generator(path), :name)

      expect([name.classification, name.rbs])
        .to eq([Rigor::SigGen::Classification::NEW_METHOD, "def name: () -> String"])
    end

    it "classifies a member sig/ already mirrors as equivalent" do
      write_fixture("sig/greeter.rbs", <<~RBS)
        class Greeter
          def greet: (String name) -> String
        end
      RBS

      greet = find(run_generator(write_fixture("lib/greeter.rb", source), sig: true), :greet)

      expect(greet.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end

    it "refuses a member whose sig/ declaration disagrees, and writes nothing" do
      write_fixture("sig/greeter.rbs", "class Greeter\n  def greet: (Symbol name) -> String\nend\n")

      greet = find(run_generator(write_fixture("lib/greeter.rb", source), sig: true), :greet)

      expect([greet.classification, greet.skip_reason, greet.rbs])
        .to eq([Rigor::SigGen::Classification::SKIPPED, :inline_differs, nil])
    end

    it "refuses a sig/ declaration that lacks an annotation the inline one carries" do
      write_fixture("sig/box.rbs", "class Box\n  def label: () -> String\nend\n")
      path = write_fixture("lib/box.rb", <<~RUBY)
        class Box
          # @rbs %a{deprecated}
          # @rbs return: String
          def label
            "x"
          end
        end
      RUBY

      label = find(run_generator(path, sig: true, reader: "rbs-inline"), :label)

      expect(label.skip_reason).to eq(:inline_differs)
    end

    it "proposes replacing the whole sig/ member under --overwrite" do
      write_fixture("sig/greeter.rbs", "class Greeter\n  def greet: (Symbol name) -> String\nend\n")

      greet = find(run_generator(write_fixture("lib/greeter.rb", source), sig: true, overwrite: true), :greet)

      expect([greet.classification, greet.rbs, greet.declared_rbs])
        .to eq([Rigor::SigGen::Classification::INLINE_OVERWRITE, "def greet: (String name) -> String",
                "def greet: (Symbol name) -> String"])
    end
  end

  describe "an initialize whose parameters are annotated" do
    it "is written `-> void`, whatever the body's last expression is" do
      path = write_fixture("lib/conn.rb", <<~RUBY)
        class Conn
          # @rbs opts: Hash[Symbol, untyped]
          def initialize(opts)
            @timeout = opts[:timeout]
          end
        end
      RUBY

      init = find(run_generator(path), :initialize)

      expect([init.classification, init.rbs])
        .to eq([Rigor::SigGen::Classification::NEW_METHOD, "def initialize: (Hash[Symbol, untyped] opts) -> void"])
    end
  end

  # Review probes `f1` (round 1) and `m2c` / `m2d` (round 2) of #1422: whatever the difference — a hand-widened
  # return on a parameter-only annotation, an overload `sig/` has and the inline declaration does not, a
  # parameter or block rbs-inline defaulted — the two declarations disagree, and sig-gen refuses rather than
  # choose or mix. `--overwrite` replaces the whole member with the inline line, never a slot-by-slot blend.
  describe "a sig/ declaration that disagrees with the inline one" do
    let(:source) do
      <<~RUBY
        class P
          # @rbs name: String
          def overl(name) = [name, name]

          # @rbs a: String
          def two(a, b) = [a, a]

          # @rbs name: String
          def blk(name, &blk) = [name, name]

          # @rbs name: String
          def over_same(name) = name.size

          # @rbs x: Integer
          def c(x) = x.to_s.size
        end
      RUBY
    end

    let(:sig) do
      <<~RBS
        class P
          def overl: (String name) -> Array[String] | (Integer name) -> Integer
          def two: (String a, Integer b) -> Array[String]
          def blk: (String name) { (String) -> void } -> Array[String]
          def over_same: (String name) -> Integer | (Integer name) -> Integer
          def c: (Integer x) -> Numeric
        end
      RBS
    end

    def classify(overwrite: false)
      write_fixture("sig/p.rbs", sig)
      run_generator(write_fixture("lib/p.rb", source), sig: true, overwrite: overwrite)
    end

    it "refuses every one whose authored parameters differ, inferring no line for any" do
      candidates = classify

      %i[overl two blk over_same].each do |name|
        candidate = find(candidates, name)
        expect([name, candidate.skip_reason, candidate.rbs]).to eq([name, :inline_differs, nil])
      end
    end

    # Round-2 review: the body is typed under `sig/`'s parameters, so `overl` would infer `[Integer | String, …]`
    # from the overload the inline line drops. A return to be inferred under parameters about to change is never
    # written; the refusal stands under --overwrite, and deleting the `sig/` member is the way through.
    it "still refuses under --overwrite where an inferred return would rest on parameters that change" do
      candidates = classify(overwrite: true)

      %i[overl two blk over_same].each do |name|
        expect([name, find(candidates, name).skip_reason]).to eq([name, :inline_differs])
      end
    end

    # Final review of #1422: with the authored parameters matching, only the inferred return is left, and it
    # follows the ordinary proposal rules — a strictly narrower body is a `tighter-return`, declined without
    # --overwrite, spelled with the authored parameters.
    it "proposes a narrower inferred return as tighter-return once the authored parameters match" do
      c = find(classify, :c)

      expect([c.classification, c.rbs, c.declared_return_rbs])
        .to eq([Rigor::SigGen::Classification::TIGHTER_RETURN, "def c: (Integer x) -> Integer", "Numeric"])
    end
  end

  # Final review of #1422: a parameter-only annotation does not overrule the return `sig/` declares on purpose.
  describe "a parameter-only annotation whose parameters sig/ already matches" do
    let(:source) do
      <<~RUBY
        class R
          # @rbs s: String
          def voidret(s)
            @x = s
          end

          # @rbs s: String
          def lit(s) = "x"

          # @rbs name: String
          def pair(name) = [name, name.to_s]
        end
      RUBY
    end

    it "leaves a declared void, a wider type over a literal and a widened collection equivalent" do
      write_fixture("sig/r.rbs", <<~RBS)
        class R
          def voidret: (String s) -> void
          def lit: (String) -> String
          def pair: (String name) -> Array[String]
        end
      RBS

      candidates = run_generator(write_fixture("lib/r.rb", source), sig: true)

      expect(%i[voidret lit pair].map { |name| find(candidates, name).classification })
        .to all(eq(Rigor::SigGen::Classification::EQUIVALENT))
    end
  end

  # Final review of #1422 (probe `eq`): the two declarations are compared as types, not text.
  describe "comparing an inline declaration with its sig/ counterpart" do
    let(:source) do
      <<~RUBY
        module NS
          class E
            #: (String) -> Integer
            def noname(s) = s.size

            # @rbs s: String
            # @rbs return: Integer
            def named(s) = s.size

            #: (String?) -> Integer
            def opt(s) = s.to_s.size

            #: (String | Integer) -> String
            def uni(x) = x.to_s

            #: () -> bool
            def boo = true

            #: (String) -> String
            #: (Integer) -> Integer
            def ovl(x) = x

            #: (String) -> String
            def dots(s) = s
          end
        end
      RUBY
    end

    let(:sig) do
      <<~RBS
        module NS
          class E
            def noname: (String s) -> Integer
            def named: (String) -> Integer
            def opt: (String | nil) -> Integer
            def uni: (Integer | String) -> String
            def boo: () -> (true | false)
            def ovl: (Integer) -> Integer
                   | (String) -> String
            def dots: (Integer) -> Integer | ...
          end
        end
      RBS
    end

    let(:candidates) do
      write_fixture("sig/e.rbs", sig)
      run_generator(write_fixture("lib/e.rb", source), sig: true)
    end

    it "ignores parameter names, in either direction, and how a union is spelled" do
      expect(%i[noname named opt uni boo].map { |name| find(candidates, name).classification })
        .to all(eq(Rigor::SigGen::Classification::EQUIVALENT))
    end

    it "keeps overload order, because RBS answers a call with the first overload that matches" do
      expect(find(candidates, :ovl).skip_reason).to eq(:inline_differs)
    end

    it "leaves a `| ...` member alone, since it adds to the inline declaration rather than restating it" do
      expect(find(candidates, :dots).skip_reason).not_to eq(:inline_differs)
    end
  end

  # Final review of #1422 (probe `ns`): `::Foo` and `Foo` are the same only where `Foo` resolves to `::Foo`.
  describe "a name written with a leading `::`" do
    let(:sig) do
      <<~RBS
        class Foo
        end
        class Bar
        end
        module NS
          class Foo
          end
          class E
            def f: () -> ::Foo
            def g: () -> ::Bar
          end
        end
      RBS
    end

    let(:source) do
      <<~RUBY
        class Foo; end
        class Bar; end

        module NS
          class Foo; end

          class E
            #: () -> Foo
            def f = Foo.new

            #: () -> Bar
            def g = Bar.new
          end
        end
      RUBY
    end

    it "counts the `::` only when the relative name resolves to the same constant" do
      write_fixture("sig/n.rbs", sig)
      candidates = run_generator(write_fixture("lib/n.rb", source), sig: true)

      expect(find(candidates, :f).skip_reason).to eq(:inline_differs)
      expect(find(candidates, :g).classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end
  end

  # #2542: `sig/` has no `use` of its own, so an imported name is written as the absolute name the import resolves it
  # to, which means there what it means in the source.
  describe "a name a `# @rbs use` imports" do
    let(:source) do
      <<~RUBY
        module Ledger
          class Entry; end
          class Line; end
        end
        class Entry; end

        # @rbs use Ledger::Entry, Ledger::*
        class Book
          #: () -> Entry
          def first = Ledger::Entry.new

          #: (Line) -> Array[Line]
          def lines(line) = [line]

          attr_reader :last #: Entry?

          #: %a{rigor:v1:return: non-empty-array[Entry]} () -> Array[Entry]
          def entries = [Ledger::Entry.new]

          #: [T < Entry] (T) -> T
          def pick(entry) = entry

          #: %a{rigor:v1:return: :Entry} () -> Symbol
          def tag = :Entry

          #: %a{rigor:v1:return: "Entry"} () -> String
          def quoted = "Entry"
        end
      RUBY
    end

    it "is written as the absolute name it resolves to" do
      candidates = run_generator(write_fixture("lib/book.rb", source))

      expect(%i[first lines last pick].map { |name| find(candidates, name).rbs }).to eq(
        ["def first: () -> ::Ledger::Entry", "def lines: (::Ledger::Line) -> Array[::Ledger::Line]",
         "def last: () -> ::Ledger::Entry?", "def pick: [T < ::Ledger::Entry] (T) -> T"]
      )
    end

    # Review of #3826: a payload is copied too, and `Entry` in `sig/` is the top-level class.
    it "writes the class names of a `rigor:v1:` payload absolute, and skips one that quotes a literal" do
      candidates = run_generator(write_fixture("lib/book.rb", source))

      expect(find(candidates, :entries).rbs_lines).to eq(
        ["%a{rigor:v1:return: non-empty-array[::Ledger::Entry]}", "def entries: () -> Array[::Ledger::Entry]"]
      )
      expect(find(candidates, :tag).rbs_lines).to eq(["%a{rigor:v1:return: :Entry}", "def tag: () -> Symbol"])
      expect(find(candidates, :quoted).skip_reason).to eq(:inline_import_unresolved)
    end

    def write_sig
      write_fixture("sig/book.rbs", <<~RBS)
        module Ledger
          class Entry
          end
          class Line
          end
        end
        class Entry
        end
        class Book
          def first: () -> Ledger::Entry
          def lines: (Ledger::Line) -> Array[Ledger::Line]
          attr_reader last: Entry?
        end
      RBS
    end

    it "matches a sig/ declaration of the imported class, and not one of the top-level class" do
      write_sig
      candidates = run_generator(write_fixture("lib/book.rb", source), sig: true)

      expect(%i[first lines].map { |name| find(candidates, name).classification })
        .to all(eq(Rigor::SigGen::Classification::EQUIVALENT))
      expect(find(candidates, :last).skip_reason).to eq(:inline_differs)
    end

    # Review of #3826: a run over one file does not see what another file declares under a wildcard's namespace.
    describe "under a wildcard, in a run over part of the project" do
      let(:kinds) do
        write_fixture("lib/kinds.rb", <<~RUBY)
          module Ledger
            class Entry; end
            module Kinds
              class Item
                #: () -> Integer
                def n = 1
              end
            end
          end
        RUBY
      end
      let(:book) do
        write_fixture("lib/book.rb", <<~RUBY)
          # @rbs use Ledger::Entry, Ledger::Kinds::*
          class Book
            #: () -> Item
            def item = Ledger::Kinds::Item.new

            #: () -> Entry
            def first = Ledger::Entry.new

            #: () -> ::Integer
            def count = 1
          end
        RUBY
      end

      def generate(paths, configured: [File.join(tmpdir, "lib")])
        data = Rigor::Configuration::DEFAULTS.merge(
          "paths" => configured,
          "plugins" => [{ "gem" => "rigor-rbs-inline", "id" => "rbs-inline",
                          "config" => { "require_magic_comment" => false } }]
        )
        described_class.new(configuration: Rigor::Configuration.new(data), paths: paths).run
      end

      it "skips a name no clause resolves and a name a later wildcard could re-bind, and writes what `::` settles" do
        candidates = generate([kinds, book])
        partial = nil
        expect { partial = generate([book]) }.to output(/Could not find Item/).to_stderr

        expect(find(candidates, :item).rbs).to eq("def item: () -> ::Ledger::Kinds::Item")
        expect(find(partial, :item).skip_reason).to eq(:inline_import_unresolved)
        # Issue #3862 — `Entry` here is the single clause's, but the later wildcard could import a
        # `Ledger::Kinds::Entry` and would win in the whole environment, so it stays unresolved.
        expect(find(partial, :first).skip_reason).to eq(:inline_import_unresolved)
        expect(find(partial, :count).rbs).to eq("def count: () -> ::Integer")
      end

      # Issue #3862 — clause order is UseMap's: a single clause after the wildcard wins over it in a
      # partial run too, because the later clause binds the name there as well. The run must be a true
      # partial one (kinds.rb configured but unread), or a whole run's known table settles it trivially.
      it "writes a name a single clause after a wildcard settles, in a partial run" do
        kinds
        reordered = write_fixture("lib/book_reordered.rb", <<~RUBY)
          # @rbs use Ledger::Kinds::*, Ledger::Entry
          class Book
            #: () -> Entry
            def first = Ledger::Entry.new
          end
        RUBY

        expect(find(generate([reordered]), :first).rbs).to eq("def first: () -> ::Ledger::Entry")
      end

      # Review of #3826: a run that reads every configured file is not whole when those paths name none, or when it
      # also reads a file outside them.
      it "skips such a name when the configured paths name no file, or the run reads a file outside them" do
        app = File.join(tmpdir, "app", "book.rb")
        FileUtils.mkdir_p(File.dirname(app))
        FileUtils.mv(book, app)
        outside = nil
        expect { outside = generate([kinds, app]) }.not_to output.to_stderr
        unconfigured = generate([kinds, app], configured: [File.join(tmpdir, "nope")])

        expect([outside, unconfigured].map { |candidates| find(candidates, :item).skip_reason })
          .to eq(%i[inline_import_unresolved inline_import_unresolved])
      end
    end

    it "replaces an attr_* declaration with the absolute name under --overwrite" do
      write_sig
      candidates = run_generator(write_fixture("lib/book.rb", source), sig: true, overwrite: true)

      expect(find(candidates, :last).rbs).to eq("attr_reader last: ::Ledger::Entry?")
    end
  end

  # #2583: `module A; class ::Box` is the top-level `Box`, so an inline member of `::Box` matches the sig/ member
  # declared there, and a stale copy keyed under `A::Box` would miss it.
  describe "an inline member of an absolute declaration nested in a module (#2583)" do
    let(:sig) do
      <<~RBS
        module A
          class ::Box
            def size: () -> Integer
          end
        end
      RBS
    end

    let(:source) do
      <<~RUBY
        module A
          class ::Box
            #: () -> Integer
            def size
              1
            end
          end
        end
      RUBY
    end

    it "classifies the member as equivalent to the sig/ declaration of the top-level class" do
      write_fixture("sig/a.rbs", sig)
      candidates = run_generator(write_fixture("lib/a.rb", source), sig: true)

      expect(find(candidates, :size).classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end

    # Without sig/ the inline member is proposed under the top-level `Box`; keyed as `A::Box` it was dropped.
    it "proposes the inline member under the top-level class when no sig/ declares it" do
      candidates = run_generator(write_fixture("lib/a.rb", source))

      expect(find(candidates, :size)).to have_attributes(class_name: "Box", rbs: "def size: () -> Integer")
    end
  end

  # Final review of #1422 (probe `at`): an `attr_*` declaration in `sig/` is compared like a `def`.
  describe "an inline-typed attribute against an attr_* declaration in sig/" do
    let(:source) do
      <<~RUBY
        class A
          attr_reader :p #: String
          attr_accessor :r #: String
          attr_reader :s #: String
        end
      RUBY
    end

    let(:sig) { "class A\n  attr_reader p: Integer\n  attr_accessor r: Integer\n  attr_reader s: String\nend\n" }

    def classify(overwrite: false)
      write_fixture("sig/a.rbs", sig)
      run_generator(write_fixture("lib/a.rb", source), sig: true, overwrite: overwrite)
    end

    it "refuses the ones that differ and leaves the matching one equivalent" do
      candidates = classify

      expect(%i[p r r=].map { |name| find(candidates, name).skip_reason }).to all(eq(:inline_differs))
      expect(find(candidates, :s).classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end

    it "replaces them in their own attr_* spelling under --overwrite" do
      candidates = classify(overwrite: true)

      expect(%i[p r].map { |name| find(candidates, name).rbs })
        .to eq(["attr_reader p: String", "attr_accessor r: String"])
    end
  end

  # Issue #1489. A parameter-only inline annotation over a sig/ `-> untyped` reaches the declared-untyped path
  # with a `rendered` line spelled from the unwidened body; widening cannot rebuild it, so nothing is proposed
  # rather than `-> 1`. A literal nested in a tuple or a record is declined the same way (#1891), even beside a typed
  # element: `[1, x]` used to be proposed as `-> [1, Integer]`.
  it "proposes no literal return for a parameter-only inline annotation over a sig/ `-> untyped`" do
    write_fixture("sig/m.rbs", <<~RBS)
      class M
        def m: (Integer x) -> untyped
        def t: (Integer x) -> untyped
        def r: (Integer x) -> untyped
      end
    RBS
    path = write_fixture("lib/m.rb", <<~RUBY)
      class M
        # @rbs x: Integer
        def m(x)
          1
        end

        # @rbs x: Integer
        def t(x) = [1, x]

        # @rbs x: Integer
        def r(x) = { a: 1, b: x }
      end
    RUBY

    candidates = run_generator(path, sig: true)

    %i[m t r].each do |name|
      expect(find(candidates, name).classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
      expect(find(candidates, name).rbs).to be_nil
    end
  end

  it "treats a sig/ copy that only spells names absolutely as current" do
    write_fixture("sig/greeter.rbs", "class Greeter\n  def greet: (::String name) -> ::String\nend\n")

    greet = find(run_generator(write_fixture("lib/greeter.rb", source), sig: true), :greet)

    expect(greet.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
  end

  # Review of #1422 (probe `g_new`): sig-gen writes no class type parameters, so a `class Box` header in `sig/`
  # beside an inline `class Box[T]` would fail the definition build of Box and of every class mentioning it.
  describe "a class made generic by an inline declaration" do
    let(:box) do
      <<~RUBY
        # @rbs generic T
        class Box
          #: () -> T
          def get = @v

          class Inner
            def n = 1
          end
        end

        class User
          #: () -> Box[Integer]
          def box = Box.new
        end
      RUBY
    end

    it "writes nothing that would open it, nested classes included, and the rest as usual" do
      candidates = run_generator(write_fixture("lib/box.rb", box), reader: "rbs-inline")

      skipped = candidates.select { |c| c.skip_reason == :inline_generic_class }.map(&:method_name)
      expect(skipped).to contain_exactly(:get, :n)
      expect(find(candidates, :box).rbs).to eq("def box: () -> Box[Integer]")
    end

    # Review round 2 (probe `g5`): rbs accepts `class Box[U]` beside an inline `Box[T]`, so a copied `-> T`
    # would name a parameter the `sig/` declaration does not bind.
    it "writes nothing into a sig/ declaration that names the type parameters otherwise" do
      write_fixture("sig/box.rbs", "class Box[U]\nend\n")

      get = find(run_generator(write_fixture("lib/box.rb", box), sig: true, reader: "rbs-inline"), :get)

      expect(get.skip_reason).to eq(:inline_generic_class)
    end

    # ADR-141 WD3: the default built-in reader stands the file down, declares `class Box[T]` from the tag, and marks
    # it not read; the guard holds by both.
    it "writes nothing that would open it under the default built-in reader either" do
      candidates = run_generator(write_fixture("lib/box.rb", box))

      expect(candidates.select { |c| c.class_name.to_s.start_with?("Box") }.map(&:skip_reason))
        .to contain_exactly(:inline_not_read, :inline_not_read)
      # `User` stands in the same file, so it is stood down too.
      expect(find(candidates, :box).skip_reason).to eq(:inline_not_read)
    end

    it "knows the class is generic under the default built-in reader" do
      path = write_fixture("lib/box.rb", box)
      generator = described_class.new(configuration: Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge(
          "paths" => [path],
          "plugins" => [{ "gem" => "rigor-rbs-inline", "id" => "rbs-inline", "config" => {} }]
        )
      ), paths: [path])
      generator.run

      expect(generator.send(:inline_declarations).generic_classes).to eq("Box" => [:T])
    end

    it "writes the members into a declaration sig/ already carries" do
      write_fixture("sig/box.rbs", "class Box[T]\nend\n")
      path = write_fixture("lib/box.rb", box)

      get = Dir.chdir(tmpdir) { find(run_generator(path, sig: true, reader: "rbs-inline"), :get) }

      expect([get.classification, get.rbs]).to eq([Rigor::SigGen::Classification::NEW_METHOD, "def get: () -> T"])
    end

    # #2583: `module A; class ::Box[T]` in sig/ is the top-level `Box`, so its type parameters are read for the
    # top-level inline `Box`; keyed as `A::Box` they were unreadable and the members were refused.
    it "writes the members into an absolute declaration nested in a module that the sig/ carries" do
      write_fixture("sig/a.rbs", "module A\n  class ::Box[T]\n  end\nend\n")
      path = write_fixture("lib/a.rb", <<~RUBY)
        module A
          # @rbs generic T
          class ::Box
            #: () -> T
            def get = @v
          end
        end
      RUBY

      get = Dir.chdir(tmpdir) { find(run_generator(path, sig: true, reader: "rbs-inline"), :get) }

      expect([get.classification, get.rbs]).to eq([Rigor::SigGen::Classification::NEW_METHOD, "def get: () -> T"])
    end
  end

  describe "with inline_declared: skip" do
    it "skips every member the inline reader declares, annotated or not, and nothing else" do
      path = write_fixture("lib/greeter.rb", source)
      other = write_fixture("lib/other.rb", "class Other\n  def n\n    1\n  end\nend\n")
      candidates = run_generator(path, inline_declared: "skip") + run_generator(other, inline_declared: "skip")

      skipped = candidates.select { |c| c.skip_reason == :inline_declared }.map(&:method_name)
      expect(skipped).to contain_exactly(:greet, :count, :pair, :plain)
      expect(find(candidates, :n).classification).to eq(Rigor::SigGen::Classification::NEW_METHOD)
    end
  end

  # ADR-141 WD3: what the default built-in reader dropped is skipped, never written from the body over what the author
  # wrote: a stood-down file's classes, `@rbs override`, a trailing `#:` on an endless `def`.
  describe "an annotation the default built-in reader did not read" do
    let(:emb) do
      <<~RUBY
        class Emb
          # @rbs!
          #   def ghost: () -> Integer

          #: (Integer) -> String
          def s(x) = x.to_s

          # @rbs return: Numeric
          def num = 1
        end

        class Sub < Emb
          #: () -> Float
          def num = 2.5
        end
      RUBY
    end
    let(:plain) do
      <<~RUBY
        class Plain
          # @rbs override
          def to_s = "p"

          def go(x) = x #: Integer

          #: () -> Integer
          def ok = 1

          def bare = 2
        end
      RUBY
    end

    it "skips every member of a stood-down file's classes" do
      candidates = run_generator(write_fixture("lib/emb.rb", emb))

      expect(candidates.map { |c| [c.class_name, c.method_name, c.skip_reason] })
        .to contain_exactly(["Emb", :s, :inline_not_read], ["Emb", :num, :inline_not_read],
                            ["Sub", :num, :inline_not_read])
    end

    it "skips a member whose own annotation it dropped, and writes the others" do
      candidates = run_generator(write_fixture("lib/plain.rb", plain))

      expect(%i[to_s go].map { |name| find(candidates, name).skip_reason }).to eq(%i[inline_not_read inline_not_read])
      expect(find(candidates, :ok).rbs).to eq("def ok: () -> Integer")
      expect(find(candidates, :bare).rbs).to eq("def bare: () -> 2")
    end

    # Guard 1 drops an annotated `def` in `class << obj` with a notice; sig-gen reads that `def` as the class's own.
    it "skips every member of a class one of whose annotations it dropped for where it stands" do
      source = "class Host\n  class << OTHER\n    #: () -> Integer\n    def away = 1\n  end\n\n  def here = 2\nend\n"
      candidates = run_generator(write_fixture("lib/host.rb", source))

      expect(candidates.map { |c| [c.class_name, c.method_name, c.skip_reason] })
        .to include(["Host", :here, :inline_not_read])
    end

    it "writes them from the gem's reading under `reader: rbs-inline`" do
      candidates = run_generator(write_fixture("lib/emb.rb", emb), reader: "rbs-inline")

      expect(find(candidates, :num).rbs).to eq("def num: () -> Numeric")
    end
  end
end
