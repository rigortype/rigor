# frozen_string_literal: true

require "fileutils"
require "tmpdir"

RSpec.describe Rigor::SigGen::Generator, :neutral_cwd do
  let(:tmpdir) { Dir.mktmpdir }

  after { FileUtils.remove_entry(tmpdir) }

  def write_fixture(rel_path, contents)
    full = File.join(tmpdir, rel_path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, contents)
    full
  end

  # `rbs validate`'s type check over the core signatures: the error class a written `sig/` would fail with, or nil.
  def rbs_type_error(rbs)
    env = (@rbs_core_env ||= RBS::Environment.from_loader(RBS::EnvironmentLoader.new).resolve_type_names)
    validator = RBS::Validator.new(env: env, resolver: RBS::Resolver::TypeNameResolver.build(env))
    validator.validate_type(RBS::Parser.parse_type(rbs), context: nil)
    nil
  rescue RBS::BaseError => e
    e.class
  end

  def generator(paths:, signature_paths: nil, plugins: nil)
    configuration = Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge(
        "paths" => paths,
        "signature_paths" => signature_paths,
        "plugins" => plugins
      ).compact
    )
    described_class.new(configuration: configuration, paths: paths)
  end

  # `Configuration.new` never auto-wires `rigor-rbs-inline` (only `Configuration.load` does — the suite's bare
  # unit constructions deliberately skip it), so a spec exercising ADR-93's inline `# @rbs` synthesis has to
  # list the plugin explicitly the same way `Configuration.autowire_default_plugins` would.
  def rbs_inline_plugin_entry
    { "gem" => "rigor-rbs-inline", "id" => "rbs-inline", "config" => { "require_magic_comment" => false } }
  end

  describe "#run on a `class self::X` the indexer declined (#1518)" do
    it "emits nothing for the body, neither as a new class nor onto the real lexical class" do
      path = write_fixture("lib/registry.rb", <<~RUBY)
        module Registry
          class Opaque
            def self.real(a) = a
          end
          REGISTRY = [Class.new].freeze

          REGISTRY.first.class_eval do
            class self::Opaque
              def self.other = "s"
              def helper = :sym
            end
            module self::Mod
              def helper = :sym
            end
          end
        end
      RUBY

      candidates = generator(paths: [path]).run

      expect(candidates.map { |c| [c.class_name, c.method_name] }).to eq([["Registry::Opaque", :real]])
      expect(candidates.map(&:class_name)).not_to include("Registry::Mod")
    end
  end

  # Issue #1763 — a `def` or `attr_*` in a `refine X do … end` block is a method of the refinement module, which
  # RBS cannot declare, not of the namespace the block is written in.
  describe "#run on a refine block body (#1763)" do
    it "attributes none of the block's members to the enclosing module, in either position" do
      path = write_fixture("lib/shouting.rb", <<~RUBY)
        module Shouting
          refine(String) do
            def shout = upcase
            def self.make = new("a")
            attr_reader :volume
            class << self
              def loud = 1
            end
          end
          DOUBLER = refine(Integer) do
            def twice = self * 2
          end
          def real = 1
        end
      RUBY

      candidates = generator(paths: [path]).run

      expect(candidates.map { |c| [c.class_name, c.method_name, c.kind] }).to eq([["Shouting", :real, :instance]])
    end

    # `Class` undefines `refine`, so in a class body it is the class's own method and its block walks as any other.
    it "keeps walking a refine call in a class body" do
      path = write_fixture("lib/host.rb", <<~RUBY)
        class Host
          def self.refine(_target) = yield
          refine(String) do
            def helper = 1
          end
        end
      RUBY

      candidates = generator(paths: [path]).run

      expect(candidates.map { |c| [c.class_name, c.method_name] }).to include(["Host", :helper])
    end
  end

  # #2259 — `class_methods do … end` (ActiveSupport::Concern) defines the including class's singleton methods, not
  # the module's instance methods, so none of its defs is written on the module's instance side.
  describe "#run on a `class_methods do` block (#2259)" do
    it "omits the block's defs and attrs and keeps the module's own" do
      path = write_fixture("lib/greeter.rb", <<~RUBY)
        module Greeter
          extend ActiveSupport::Concern

          class_methods do
            attr_accessor :registry
            def build(name) = name
            def self.make = new
          end

          def greet(name) = name
        end
      RUBY

      candidates = generator(paths: [path]).run

      expect(candidates.map { |c| [c.class_name, c.method_name, c.kind] }).to eq([["Greeter", :greet, :instance]])
    end
  end

  # Issue #3015 — Ruby runs a concern's `included do … end` / `prepended do … end` block in the includer's class
  # body, so a `def self.x` or a `class << self` def there defines `x` on the includer's singleton class, not on the
  # concern's: with activesupport 8.1.4, `Concern.made` raises NoMethodError. Neither is written on the module.
  describe "#run on a concern's included or prepended block (#3015)" do
    def kinds(source)
      path = write_fixture("lib/concern.rb", source)
      generator(paths: [path]).run.map { |c| [c.class_name, c.method_name, c.kind] }
    end

    # Ruby answers 2 to `Cd::Inner.y`: a class the block opens is lexical, and its `def self.y` is its own.
    it "omits the block's def self.x and keeps the module's own, the block's instance def and a nested class's" do
      expect(kinds(<<~RUBY)).to eq([["Cd", :inst, :instance], ["Cd::Inner", :y, :singleton], ["Cd", :own, :singleton]])
        module Cd
          extend ActiveSupport::Concern

          included do
            def self.made = 3
            def inst = 1
            class Inner
              def self.y = 2
            end
          end

          def self.own = 2
        end
      RUBY
    end

    it "omits the defs of a class << self body in an included or prepended block" do
      expect(kinds(<<~RUBY)).to eq([["Ce", :own, :singleton]])
        module Ce
          extend ActiveSupport::Concern

          included do
            class << self
              def made = 4
            end
          end

          prepended do
            class << self
              def other = 5
            end
          end

          def self.own = 2
        end
      RUBY
    end

    # Ruby answers 8: `Cn`'s own `included` instance_evals the block on `Cn`, so the def is `Cn`'s.
    it "keeps the def self.x of a module that does not extend Concern" do
      expect(kinds(<<~RUBY)).to eq([["Cn", :included, :singleton], ["Cn", :made, :singleton]])
        module Cn
          def self.included(base = nil, &blk) = blk ? instance_eval(&blk) : super

          included do
            def self.made = 8
          end
        end
      RUBY
    end
  end

  describe "#run on a fresh class without RBS" do
    it "classifies a literal-returning def as new-method with the inferred return" do
      path = write_fixture("lib/widget.rb", "class Widget\n  def n\n    42\n  end\nend\n")

      candidates = generator(paths: [path]).run
      new_methods = candidates.select { |c| c.classification == Rigor::SigGen::Classification::NEW_METHOD }

      expect(new_methods.map { |c| [c.class_name, c.method_name, c.rbs] })
        .to eq([["Widget", :n, "def n: () -> 42"]])
    end

    # Issue #2411 / #2293 — a tail `each_with_object` returns the memo as its block's stores leave it. Typed off the
    # dispatch alone the tail answered the memo argument, and sig-gen proposed `-> {}` / `-> []`.
    it "proposes the mutated memo's type for a tail each_with_object" do
      path = write_fixture("lib/memo.rb", <<~RUBY)
        class Memo
          def pairs = { a: 1 }.each_with_object({}) { |(k, v), out| out[k] = v }
          def strs = [1, 2].each_with_object([]) { |x, acc| acc << x.to_s }
        end
      RUBY

      new_methods = generator(paths: [path]).run.select do |c|
        c.classification == Rigor::SigGen::Classification::NEW_METHOD
      end

      expect(new_methods.map(&:rbs))
        .to eq(["def pairs: () -> Hash[:a, 1]", 'def strs: () -> Array["1" | "2"]'])
    end

    it "resolves a directory path by recursively globbing every nested *.rb file" do
      write_fixture("lib/a/one.rb", "class One\n  def n\n    1\n  end\nend\n")
      write_fixture("lib/b/two.rb", "class Two\n  def n\n    2\n  end\nend\n")
      write_fixture("lib/README.md", "not ruby")
      lib_dir = File.join(tmpdir, "lib")

      candidates = generator(paths: [lib_dir]).run
      new_methods = candidates.select { |c| c.classification == Rigor::SigGen::Classification::NEW_METHOD }

      expect(new_methods.map(&:class_name)).to contain_exactly("One", "Two")
    end

    it "renders required-positional parameters as untyped per ADR-5 clause 2" do
      path = write_fixture("lib/adder.rb", <<~RUBY)
        class Adder
          def two(a, b)
            "constant"
          end
        end
      RUBY

      candidates = generator(paths: [path]).run

      method = candidates.find { |c| c.method_name == :two }
      expect(method.rbs).to eq(%(def two: (untyped, untyped) -> "constant"))
    end

    # #778 — every parameter shape a def can declare renders; the slice-1 gate that skipped them as
    # `sig.skipped.complex-shape` is gone.
    it "emits optional / keyword / rest / block / keyword-rest defs, mirroring the runtime shape" do
      path = write_fixture("lib/complex.rb", <<~'RUBY')
        class Complex
          def opt(a = 1); "<#{a}>"; end
          def kw(a:); "<#{a}>"; end
          def kw_opt(a: 1); "<#{a}>"; end
          def rest(*a); "<#{a.size}>"; end
          def blk(&b); "<#{b}>"; end
          def kwrest(**o); "<#{o}>"; end
        end
      RUBY

      candidates = generator(paths: [path]).run

      expect(candidates.filter_map(&:rbs)).to contain_exactly(
        "def opt: (?untyped) -> String",
        "def kw: (a: untyped) -> String",
        "def kw_opt: (?a: untyped) -> String",
        "def rest: (*untyped) -> String",
        "def blk: () ?{ (*untyped) -> untyped } -> String",
        "def kwrest: (**untyped) -> String"
      )
      expect(candidates.map(&:skip_reason)).not_to include(:complex_shape)
    end

    # Ruby 4.1's `&nil` says the method takes no block, so the signature carries none. Only Prism 2.x parses it.
    it "renders `&nil` with no block" do
      skip "prism 1.x does not parse `&nil`" unless Prism.const_defined?(:NoBlockParameterNode, false)

      path = write_fixture("lib/no_block.rb", <<~'RUBY')
        class NoBlock
          def bar(&nil) = 1
          def baz(a, &nil) = "<#{a}>"
        end
      RUBY
      configuration = Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge("paths" => [path], "target_ruby" => "4.1")
      )

      candidates = described_class.new(configuration: configuration, paths: [path]).run

      expect(candidates.filter_map(&:rbs)).to contain_exactly("def bar: () -> 1", "def baz: (untyped) -> String")
    end

    # A caller's block reaches a yielding callee's return through the callee's `yield`; `&nil` does not stop the
    # scan for it. (Ruby itself raises ArgumentError for a block handed to a `&nil` method; the reading here is the
    # one for a def without a block parameter, which never reports.)
    it "carries a block's value through a yielding `&nil` def as through one without a block parameter" do
      skip "prism 1.x does not parse `&nil`" unless Prism.const_defined?(:NoBlockParameterNode, false)

      path = write_fixture("lib/wrap.rb", <<~RUBY)
        class Loader
          def wrap(&nil)
            yield
          end

          def via = wrap { [1] }
        end
      RUBY
      configuration = Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge("paths" => [path], "target_ruby" => "4.1")
      )
      candidates = described_class.new(configuration: configuration, paths: [path]).run

      expect(candidates.find { |candidate| candidate.method_name == :via }&.rbs).to eq("def via: () -> [1]")
    end

    it "renders `...` forwarding, anonymous splats, trailing positionals and `**nil`" do
      path = write_fixture("lib/shapes.rb", <<~'RUBY')
        class Shapes
          def fwd(...); "<#{other(...)}>"; end
          def other(*); 1; end
          def trailing(a, *r, b); "<#{a}#{b}>"; end
          def no_kw(**nil); "x"; end
        end
      RUBY

      candidates = generator(paths: [path]).run

      expect(candidates.filter_map(&:rbs)).to contain_exactly(
        "def fwd: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> String",
        "def other: (*untyped) -> 1",
        "def trailing: (untyped, *untyped, untyped) -> String",
        %(def no_kw: () -> "x")
      )
    end

    it "emits every method of issue #778's fixture, the ones `rigor annotate` types" do
      path = write_fixture("lib/demo.rb", <<~'RUBY')
        module Demo
          def self.positional(text)           = "<#{text}>"
          def self.optional(text = "x")       = "<#{text}>"
          def self.keyword(name:)             = "<#{name}>"
          def self.keyword_default(name: "x") = "<#{name}>"
          def self.splat(*parts)              = "<#{parts.join}>"
        end
      RUBY

      expect(generator(paths: [path]).run.filter_map(&:rbs)).to eq(
        [
          "def self.positional: (untyped) -> String",
          "def self.optional: (?untyped) -> String",
          "def self.keyword: (name: untyped) -> String",
          "def self.keyword_default: (?name: untyped) -> String",
          "def self.splat: (*untyped) -> String"
        ]
      )
    end

    # The body typer binds every parameter to `untyped`, so a def that returns one proves nothing about its
    # return: that is the untyped-return skip, exactly as for a required positional, not a shape problem.
    it "keeps a parameter-returning def of any shape on sig.skipped.untyped-return" do
      path = write_fixture("lib/identity.rb", <<~RUBY)
        class Identity
          def opt(a = 1); a; end
          def kw(a:); a; end
          def rest(*a); a; end
          def blk(&b); b; end
        end
      RUBY

      candidates = generator(paths: [path]).run

      skipped = candidates.select { |c| c.classification == Rigor::SigGen::Classification::SKIPPED }
      expect(skipped.map(&:method_name)).to contain_exactly(:opt, :kw, :rest, :blk)
      expect(skipped.map(&:skip_reason)).to all(eq(:untyped_return))
    end

    it "credits observations across the def's optional-arity window under --params=observed (#778)" do
      path = write_fixture("lib/greeter.rb", <<~RUBY)
        class Greeter
          def greet(name = "x", punct: "!")
            "hi"
          end
        end
      RUBY
      observations = {
        ["Greeter", :greet] => [
          Rigor::SigGen::ObservedCall.new(positional: []),
          Rigor::SigGen::ObservedCall.new(positional: [Rigor::Type::Combinator.constant_of("Alice")],
                                          keyword: { punct: Rigor::Type::Combinator.constant_of("?") }),
          # Two positionals do not fit `(?name)`: a different overload, credited nowhere.
          [Rigor::Type::Combinator.constant_of("Bob"), Rigor::Type::Combinator.constant_of("extra")]
        ]
      }
      config = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS)

      candidate = described_class.new(configuration: config, paths: [path], observations: observations)
                                 .run.find { |c| c.method_name == :greet }

      expect(candidate.rbs).to eq(%(def greet: (?String, ?punct: String) -> "hi"))
    end

    # Issue #3906 — Ruby returns nil from an empty body, so it proposes the same `-> nil` as a literal nil body.
    it "proposes -> nil for an empty body, as for a literal nil body" do
      path = write_fixture("lib/empty_body.rb", <<~RUBY)
        class A
          def a; end
          def b; nil; end
        end
      RUBY

      candidates = generator(paths: [path]).run

      expect(candidates.map { |c| [c.method_name, c.rbs] }).to contain_exactly(
        [:a, "def a: () -> nil"], [:b, "def b: () -> nil"]
      )
    end

    it "skips defs whose inferred return collapses to untyped via sig.skipped.untyped-return" do
      path = write_fixture("lib/untyped.rb", <<~RUBY)
        class Untyped
          def calls
            unknown_helper(1, 2)
          end
        end
      RUBY

      candidates = generator(paths: [path]).run

      method = candidates.find { |c| c.method_name == :calls }
      expect(method.classification).to eq(Rigor::SigGen::Classification::SKIPPED)
      expect(method.skip_reason).to eq(:untyped_return)
    end

    it "never declares a `||= raise` guard reader as returning bot, and keeps the memoized singleton" do
      # `settings` returns whatever `configure` stored; only an unconfigured call raises.
      path = write_fixture("lib/app.rb", <<~RUBY)
        class App
          def self.settings = (@settings ||= raise("boot first"))
          def self.configure(h) = (@settings = h)
          def self.default = (@default ||= new)
        end
      RUBY

      candidates = generator(paths: [path]).run

      settings = candidates.find { |c| c.method_name == :settings }
      expect(settings.skip_reason).to eq(:untyped_return)
      expect(candidates.find { |c| c.method_name == :default }.rbs).to eq("def self.default: () -> App")
    end

    it "types a singleton factory that memoizes through a class-ivar table (#1155)" do
      path = write_fixture("lib/result.rb", <<~RUBY)
        class Result
          def initialize(key, tag) = (@pair = [key, tag])

          class << self
            def yes(tag) = cached(1, tag)

            private

            def cached(key, tag)
              by_key = (@cache[key] ||= {})
              by_key[tag] ||= new(key, tag)
            end
          end

          @cache = {}
        end
      RUBY

      candidates = generator(paths: [path]).run

      expect(candidates.find { |c| c.method_name == :yes }.rbs).to eq("def self.yes: (untyped) -> Result")
    end

    it "still skips a memo table reader whose rvalue is not a construction it can type (control)" do
      path = write_fixture("lib/memo.rb", <<~RUBY)
        class Memo
          def self.fetch(key)
            by_key = (@cache[key] ||= {})
            by_key[key] ||= unknown_helper(key)
          end

          @cache = {}
        end
      RUBY

      candidates = generator(paths: [path]).run

      expect(candidates.find { |c| c.method_name == :fetch }.skip_reason).to eq(:untyped_return)
    end

    it "never declares an instance method's `||= raise` guard as returning bot" do
      # The concern's ivar is written by whatever includes it; `token` by the `attr_writer`.
      path = write_fixture("lib/guards.rb", <<~RUBY)
        module Configurable
          def settings = (@settings ||= raise(NotImplementedError))
        end

        class Client
          attr_writer :token

          def token = (@token ||= raise("unset"))
        end
      RUBY

      candidates = generator(paths: [path]).run

      expect(candidates.select { |c| %i[settings token].include?(c.method_name) }.map(&:skip_reason))
        .to eq(%i[untyped_return untyped_return])
    end

    it "reports a plain top-level def as skipped, with no class and no RBS (#1676)" do
      path = write_fixture("lib/toplevel.rb", <<~RUBY)
        def at_root
          1
        end

        class Foo
          def bar = 1
        end
      RUBY

      candidates = generator(paths: [path]).run
      top = candidates.find { |c| c.method_name == :at_root }

      expect(top).to have_attributes(class_name: nil, classification: Rigor::SigGen::Classification::SKIPPED,
                                     skip_reason: :top_level_def, rbs: nil)
      expect(top.to_h).to include(skip_reason: "sig.skipped.top-level-def", file: path, method: "at_root")
      expect(candidates.map(&:method_name)).to include(:bar)
    end

    it "does not report `def self.x`, a def inside a block body or one in `class << obj` as a top-level def" do
      path = write_fixture("lib/dsl.rb", <<~RUBY)
        def self.on_main = 1

        describe "x" do
          def helper = 1
        end

        obj = Object.new
        class << obj
          def on_obj = 1
        end
      RUBY

      expect(generator(paths: [path]).run).to be_empty
    end

    it "covers both `def self.foo` singleton methods and instance methods (slice 4)" do
      src = "class Holder\n  def self.cls_method; 1; end\n  def instance_method; \"x\"; end\nend\n"
      path = write_fixture("lib/singleton.rb", src)

      candidates = generator(paths: [path]).run.select do |c|
        c.classification == Rigor::SigGen::Classification::NEW_METHOD
      end

      expect(candidates.map { |c| [c.method_name, c.kind] }).to contain_exactly(
        %i[cls_method singleton], %i[instance_method instance]
      )
    end
  end

  # #2197 — the engine reads a lookup that can miss as nil-free on purpose (`if h[k]` stays silent), but a return
  # written into `sig/` is a contract, so sig-gen keeps the `nil` a miss returns. Each row's Ruby witness calls the
  # body on a miss (an empty Hash or Array, a false `c`); a proven nil-free form keeps the nil-free return.
  describe "#run on a return that is an optimistic lookup (#2197)" do
    {
      "Hash#[]" => ["h[k]", "(String | nil)", nil],
      "Array#first" => ["a.first", "(String | nil)", nil],
      "Array#last" => ["a.last", "(String | nil)", nil],
      "Array#[]" => ["a[0]", "(String | nil)", nil],
      "a local bound to a lookup" => ["x = h[k]\n    x", "(String | nil)", nil],
      "a ternary arm" => ["c ? h[k] : \"q\"", "(String | nil)", nil],
      "a safe-navigation call on a lookup" => ["h[k]&.upcase", "(String | nil)", nil],
      "an explicit return" => ["return h[k] if c\n    \"q\"", "(String | nil)", nil],
      "the left of &&" => ["h[k] && c", "(false | nil | true)", nil],
      "the right of ||" => ["x = nil\n    x || h[k]", "(String | nil)", nil],
      "an ivar bound to a lookup" => ["@v = h[k]\n    @v", "(String | nil)", nil],
      "a local ||=" => ["x = nil\n    x ||= a.first", "(String | nil)", nil],
      "an ivar ||=" => ["@z = nil\n    @z ||= a.first", "(String | nil)", nil],
      "a local an `if` with no else tested (#2306)" => ["x = h[k]\n    if x\n      c\n    end\n    x", "(String | nil)",
                                                        nil],
      "a local a modifier `if` over `&&` tested (#2306)" => ["x = h[k]\n    c if x && c\n    x", "(String | nil)", nil],
      "a local an `unless` with no else tested (#2306)" => ["x = h[k]\n    unless x\n      c\n    end\n    x",
                                                            "(String | nil)", nil],
      "a local an `if` with an empty else tested (#2306)" => ["x = h[k]\n    if x\n    else\n    end\n    x",
                                                              "(String | nil)", nil],
      "a local a nested `if` tested (#2306)" => ["x = h[k]\n    if x\n      if c\n        c\n      end\n    end\n    x",
                                                 "(String | nil)", nil],
      "an ivar an `if` with no else tested (#2306)" => ["@v = h[k]\n    if @v\n      c\n    end\n    @v",
                                                        "(String | nil)", nil],
      "a local rebound when the lookup misses (proven; a guard: the write drops the mark)" =>
        ["x = h[k]\n    x = \"d\" unless x\n    x", "String", "d"],
      "a truthiness-guarded local (proven)" => ["v = h[k]\n    v ? v : \"d\"", "String", "d"],
      "a nil?-guarded local (proven)" => ["v = h[k]\n    v.nil? ? \"d\" : v", "String", "d"],
      "an emptiness-guarded Array#first (proven)" => ["a.empty? ? \"z\" : a.first", "String", "z"],
      "a lookup returned under its own truthiness test (proven)" => ["return h[k] if h[k]\n    \"q\"", "String", "q"],
      "Hash#fetch (proven)" => ["h.fetch(k, \"f\")", "String", "f"],
      "a lookup with a default (proven)" => ["h[k] || \"d\"", "String", "d"],
      "a guarded lookup (proven; a guard: the engine drops the mark)" => ["x = h[k]\n    return \"z\" unless x\n    x",
                                                                          "String", "z"],
      "a call on a lookup (a different value)" => ["h[k].to_s", "String", ""]
    }.each do |label, (body, expected, on_miss)|
      it "proposes #{expected} for #{label}" do
        params = "(Hash[Symbol, String] h, Symbol k, Array[String] a, bool c)"
        write_fixture("sig/box.rbs", "class Box\n  def g: #{params} -> untyped\nend\n")
        path = write_fixture("lib/box.rb", "class Box\n  def g(h, k, a, c)\n    #{body}\n  end\nend\n")
        box = Module.new.tap { it.module_eval(File.read(path)) }.const_get(:Box)

        gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
        method = gen.run.find { |c| c.method_name == :g }

        expect(box.new.g({}, :k, [], true)).to eq(on_miss)
        expect(method.rbs).to eq("def g: #{params} -> #{expected}")
        expect(rbs_type_error(expected)).to be_nil
      end
    end

    # A lookup re-read under a predicate that tested it is nil-free only when nothing runs between the two: here
    # something does, so the re-read can miss. Each witness calls the method with the key present, so the test
    # passes and the re-read then returns nil.
    {
      "a delete" => ["", "if h[k]\n      h.delete(k)\n      h[k]\n    else\n      \"d\"\n    end", nil],
      "a reassigned key" => ["", "if h[k]\n      k = :other\n      h[k]\n    else\n      \"d\"\n    end", nil],
      # Since #2595 `x.clear` is a counted write, so the callee floor reads `h` bare and the re-read is untyped:
      # sig-gen proposes nothing over `untyped` (the expectation below), the conservative direction. A remover-only
      # floor that keeps `String | nil` here is #2634.
      "a callee that mutates" => ["  def clear_it(x) = x.clear\n",
                                  "if h[k]\n      clear_it(h)\n      h[k]\n    else\n      \"d\"\n    end", nil, nil],
      "a block that mutates" => ["", "if h[k]\n      [1].each { h.clear }\n      h[k]\n    else\n      \"d\"\n    end",
                                 nil],
      "a yield" => ["", "if h[k]\n      yield h\n      h[k]\n    else\n      \"d\"\n    end", :clear],
      "a reject!" => ["", "if h[k]\n      h.reject! { true }\n      h[k]\n    else\n      \"d\"\n    end", nil],
      "an unless/else" => ["", "unless h[k]\n      \"d\"\n    else\n      h.delete(k)\n      h[k]\n    end", nil],
      "an Array#shift" => ["", "if a.first\n      a.shift\n      a.first\n    else\n      \"d\"\n    end", nil],
      "a computed key" => ["  def next_key = (@n = (@n || 0) + 1) == 1 ? :k : :z\n",
                           "h[next_key] ? h[next_key] : \"d\"", nil]
    }.each do |label, (extra, body, block, *proposal)|
      it "keeps the nil for a re-read after #{label}" do
        params = "(Hash[Symbol, String] h, Symbol k, Array[String] a, bool c)"
        write_fixture("sig/box.rbs", "class Box\n  def g: #{params} -> untyped\nend\n")
        path = write_fixture("lib/box.rb", "class Box\n#{extra}  def g(h, k, a, c)\n    #{body}\n  end\nend\n")
        box = Module.new.tap { it.module_eval(File.read(path)) }.const_get(:Box)

        gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
        method = gen.run.find { |c| c.method_name == :g }

        expect(box.new.g({ k: "v" }, :k, ["x"], true, &block)).to be_nil
        expected = proposal.empty? ? "def g: #{params} -> (String | nil)" : proposal.first
        expect(method&.rbs).to eq(expected)
      end
    end

    # #2306 — only a miss gets past the raising arm, so the return is `nil`, which sig-gen declines to write over
    # `untyped`; it used to read the bare falsey narrowing and propose `-> bot`.
    it "reads the nil a miss returns past an `if` whose arm raises" do
      params = "(Hash[Symbol, String] h, Symbol k)"
      write_fixture("sig/box.rbs", "class Box\n  def g: #{params} -> untyped\nend\n")
      path = write_fixture("lib/box.rb",
                           "class Box\n  def g(h, k)\n    x = h[k]\n    raise \"x\" if x\n    x\n  end\nend\n")
      box = Module.new.tap { it.module_eval(File.read(path)) }.const_get(:Box)

      method = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")]).run.find { it.method_name == :g }

      expect(box.new.g({}, :k)).to be_nil
      expect(method.inferred_return.describe).to eq("nil")
      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end

    it "keeps the nil an &&= binding hands on" do
      params = "(Hash[Symbol, String] h, Symbol k)"
      write_fixture("sig/box.rbs", "class Box\n  def g: #{params} -> untyped\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def g(h, k)\n    x = h[k]\n    x &&= \"y\"\n  end\nend\n")
      box = Module.new.tap { it.module_eval(File.read(path)) }.const_get(:Box)

      method = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")]).run.find { it.method_name == :g }

      expect(box.new.g({}, :k)).to be_nil
      expect(method.rbs).to end_with("| nil)")
    end

    it "keeps the nil in an attribute an instance method assigns a lookup to" do
      path = write_fixture("lib/box.rb", <<~RUBY)
        class Box
          attr_reader :v, :w
          def initialize
            @v = Dir.children(".").first
            @w = Dir.children(".").fetch(0, "f")
          end
        end
      RUBY

      candidates = generator(paths: [path]).run.select { |c| %i[v w].include?(c.method_name) }
      rbs = candidates.to_h { [it.method_name, it.rbs] }

      expect(Dir.mktmpdir { |dir| Dir.children(dir).first }).to be_nil
      expect(rbs).to eq(v: "def v: () -> (String | nil)", w: %(def w: () -> ("f" | String)))
    end
  end

  # Issue #1153 — an empty-collection early return types its arm `[]`, and the union keeps that beside a sibling
  # `Array[E]` arm. `[]` is an `Array[E]` for every `E`, so the signature drops it; a `[]` beside anything but an
  # `Array` arm, or alone, is information the declaration keeps.
  describe "an empty-literal early return beside an Array arm" do
    def rbs_of(body, name)
      path = write_fixture("lib/walker.rb", "class Walker\n#{body}\nend\n")
      generator(paths: [path]).run.find { it.method_name == name }.rbs
    end

    it "absorbs the empty tuple into the Array arm" do
      rbs = rbs_of(<<~RUBY, :walk)
        def walk(table)
          return [] if table.empty?

          names = []
          names.concat(table[0])
          names.uniq
        end
      RUBY

      expect(rbs).to eq("def walk: (untyped) -> Array[untyped]")
    end

    it "keeps a lone empty tuple" do
      expect(rbs_of("def none = []", :none)).to eq("def none: () -> []")
    end

    it "keeps the empty tuple beside a non-Array nominal arm" do
      rbs = rbs_of("def s\n return [] if rand > 0.5\n ENV.keys.first.to_s\nend", :s)

      expect(rbs).to eq("def s: () -> (String | [])")
    end

    it "keeps a non-empty tuple beside an Array arm" do
      rbs = rbs_of("def t(x)\n return [1, 2] if x.nil?\n ENV.keys\nend", :t)

      expect(rbs).to eq("def t: (untyped) -> (Array[String] | [1, 2])")
    end

    it "keeps the empty tuple beside another tuple arm" do
      rbs = rbs_of("def pair(x)\n return [] if x.nil?\n [1, 2]\nend", :pair)

      expect(rbs).to eq("def pair: (untyped) -> ([1, 2] | [])")
    end
  end

  # Issue #1149 — the Hash analogue: a frozen empty fallback (`table[key] || {}`, `return {} if ...`) types its
  # arm `{}`, which is a `Hash[K, V]` for every `K, V`. Absorbed only beside a `Hash` nominal and only when the
  # shape is the empty closed one; the Array case above must not absorb it, nor this one absorb `[]`.
  describe "an empty-hash early return beside a Hash arm" do
    def rbs_of(body, name)
      path = write_fixture("lib/walker.rb", "class Walker\n#{body}\nend\n")
      generator(paths: [path]).run.find { it.method_name == name }.rbs
    end

    it "absorbs the empty hash shape into the Hash arm" do
      rbs = rbs_of("def h(x)\n return {} if x.nil?\n ENV.to_h\nend", :h)

      expect(rbs).to eq("def h: (untyped) -> Hash[untyped, untyped]")
    end

    it "keeps a lone empty hash shape" do
      expect(rbs_of("def none = {}", :none)).to eq("def none: () -> {}")
    end

    it "keeps the empty hash shape beside a non-Hash nominal arm" do
      rbs = rbs_of("def s\n return {} if rand > 0.5\n ENV.keys.first.to_s\nend", :s)

      expect(rbs).to eq("def s: () -> (String | {})")
    end

    it "keeps the empty hash shape beside an Array arm, and the empty tuple beside a Hash arm" do
      expect(rbs_of("def a(x)\n return {} if x.nil?\n ENV.keys\nend", :a))
        .to eq("def a: (untyped) -> (Array[String] | {})")
      expect(rbs_of("def b(x)\n return [] if x.nil?\n ENV.to_h\nend", :b))
        .to eq("def b: (untyped) -> (Hash[untyped, untyped] | [])")
    end

    it "keeps a non-empty hash shape beside a Hash arm" do
      rbs = rbs_of("def t(x)\n return { a: 1 } if x.nil?\n ENV.to_h\nend", :t)

      expect(rbs).to eq("def t: (untyped) -> (Hash[untyped, untyped] | { a: 1 })")
    end

    it "keeps an open empty hash shape beside a Hash arm" do
      hash = Rigor::Type::Combinator.nominal_of("Hash", type_args: [Rigor::Type::Combinator.untyped, Rigor::Type::Combinator.untyped])
      open_empty = Rigor::Type::HashShape.new({}, extra_keys: :open)
      union = Rigor::Type::Combinator.union(hash, open_empty)

      expect(generator(paths: []).send(:absorb_empty_literals, union)).to equal(union)
    end

    it "keeps the empty hash shape beside another shape arm" do
      rbs = rbs_of("def pair(x)\n return {} if x.nil?\n { a: 1 }\nend", :pair)

      expect(rbs).to eq("def pair: (untyped) -> ({ a: 1 } | {})")
    end
  end

  # Ruby keeps the last definition of a name, so sig-gen writes one entry per method slot: a `def` and an
  # `attr_reader` of the same name, or a `module_function` name redefined after a reset, gave RBS a duplicate
  # method definition (#2008, #2023). Each example builds the written declaration with RBS's DefinitionBuilder
  # over the core signatures, and checks the kept entry against what Ruby returns.
  describe "#run on a name defined twice in one class (#2008, #2023)" do
    def rbs_definition_error(source, name)
      loader = RBS::EnvironmentLoader.new
      env = RBS::Environment.from_loader(loader)
      RBS::Parser.parse_signature(RBS::Buffer.new(name: "x.rbs", content: source)).then do |buffer, dirs, decls|
        env.add_source(RBS::Source::RBS.new(buffer, dirs, decls))
      end
      builder = RBS::DefinitionBuilder.new(env: env.resolve_type_names)
      type_name = RBS::TypeName.parse("::#{name}")
      builder.build_instance(type_name)
      builder.build_singleton(type_name)
      nil
    rescue RBS::BaseError => e
      e.class
    end

    def written(source, name)
      path = write_fixture("lib/x.rb", source)
      candidates = generator(paths: [path]).run.select { |c| c.class_name == name && c.rbs }
      candidates.map(&:rbs)
    end

    {
      "a def then an attr_reader" => [
        "class K\n  def x = 1\n  attr_reader :x\n  def initialize = (@x = \"s\")\nend\n",
        "K", ['def x: () -> "s"'], -> { it.new.x }, "s"
      ],
      "an attr_reader then a def" => [
        "class K\n  attr_reader :x\n  def x = 1\n  def initialize = (@x = \"s\")\nend\n",
        "K", ["def x: () -> 1"], -> { it.new.x }, 1
      ],
      "a def in a rescue-free begin body after a def" => [
        "class K\n  def x = 1\n  begin\n    def x = \"s\"\n  end\nend\n",
        "K", ['def x: () -> "s"'], -> { it.new.x }, "s"
      ],
      "a def in an ensure clause after a def" => [
        "class K\n  def x = 1\n  begin\n    nil\n  ensure\n    def x = \"s\"\n  end\nend\n",
        "K", ['def x: () -> "s"'], -> { it.new.x }, "s"
      ],
      "a def passed to public after a def" => [
        "class K\n  def x = 1\n  public def x = \"s\"\nend\n", "K", ['def x: () -> "s"'], -> { it.new.x }, "s"
      ],
      "an attr_reader of two names, one redefined" => [
        "class K\n  attr_reader :x, :y\n  def x = 1\n  def initialize = (@x = \"s\"; @y = :t)\nend\n",
        "K", ["def x: () -> 1", "def y: () -> :t"], -> { [it.new.x, it.new.y] }, [1, :t]
      ],
      "a module function redefined public after a reset" => [
        "module M\n  module_function\n  def label = 1\n  public\n  def label = \"x\"\nend\n",
        "M", ["def self.label: () -> 1", 'def label: () -> "x"'],
        -> { [it.label, Object.new.extend(it).label] }, [1, "x"]
      ],
      "a module function redefined private after a reset" => [
        "module M\n  module_function\n  def a = 1\n  private\n  def a = \"x\"\nend\n",
        "M", ["def self.a: () -> 1"], -> { [it.a, it.private_method_defined?(:a)] }, [1, true]
      ],
      "a module function redefined as a module function" => [
        "module M\n  module_function\n  def b = 1\n  def b = \"x\"\nend\n",
        "M", ['def self?.b: () -> "x"'], lambda(&:b), "x"
      ]
    }.each do |label, (source, name, expected, witness, runtime)|
      it "writes one entry per method slot for #{label}" do
        sandbox = Module.new
        sandbox.module_eval(source)

        expect(witness.call(sandbox.const_get(name))).to eq(runtime)
        rbs = written(source, name)
        expect(rbs).to match_array(expected)
        keyword = source.start_with?("module") ? "module" : "class"
        expect(rbs_definition_error("#{keyword} #{name}\n#{rbs.map { |l| "  #{l}\n" }.join}end\n", name)).to be_nil
      end
    end

    # A definer that may not run cannot be ranked last: whether `x` is the first body or the second depends on a
    # condition, a lambda call or a reset sig-gen cannot decide, so nothing is written for the slot. The witness
    # runs the class with the condition true and false and gets a different answer each time.
    {
      "an if/else redefinition" => ["class K\n  def x = 1\n  if COND then def x = 1 else def x = \"s\" end\nend\n", :x],
      "a modifier-if redefinition" => ["class K\n  def x = 1\n  def x = \"s\" if COND\nend\n", :x],
      "a conditional attr_reader" => [
        "class K\n  def x = 1\n  attr_reader :x if COND\n  def initialize = (@x = \"s\")\nend\n", :x
      ],
      "a begin with a rescue" => [
        "class K\n  def x = 1\n  begin\n    raise LoadError if COND\n    def x = \"s\"\n  " \
        "rescue LoadError\n  end\nend\n", :x
      ],
      "a class body with its own rescue" => [
        "class K\n  def x = 1\n  raise LoadError if COND\n  def x = \"s\"\nrescue LoadError\nend\n", :x
      ],
      "a case-arm redefinition" => ["class K\n  def x = 1\n  case COND when true then def x = \"s\" end\nend\n", :x],
      "a public def under a condition" => ["class K\n  def x = 1\n  public(def x = \"s\") if COND\nend\n", :x],
      "a redefinition in a lambda" => ["class K\n  def x = 1\n  L = -> { def x = \"s\" }\n  L.call if COND\nend\n", :x],
      "a guarded polyfill" => [
        "class K\n  def x = 1\n  remove_method(:x) if COND\n  def x = \"s\" unless method_defined?(:x)\nend\n", :x
      ]
    }.each do |label, (template, method)|
      it "writes nothing for a slot #{label} contests" do
        answers = [true, false].map do |cond|
          Module.new.tap { it.module_eval(template.gsub("COND", cond.to_s)) }.const_get(:K).new.public_send(method)
        end

        expect(answers.uniq.size).to eq(2)
        expect(written(template.gsub("COND", "rand > 0.5"), "K")).to be_empty
      end
    end

    it "writes nothing for a module function an uncertain reset may have redefined" do
      template = "module M\n  module_function\n  def j = 1\n  public if COND\n  def j = \"x\"\nend\n"
      answers = [true, false].map do |cond|
        Module.new.tap { it.module_eval(template.gsub("COND", cond.to_s)) }.const_get(:M)
      end

      expect(answers.map(&:j)).to eq([1, "x"])
      expect(written(template.gsub("COND", "rand > 0.5"), "M")).to be_empty
    end

    # A `Data.define` / `Struct.new` member is defined before the body that redefines it, so the `def` is kept and the
    # member's reader is not written beside it.
    {
      "a Data block" => ["D = Data.define(:a) do\n  def a = 1\nend\n", "D", -> { it.new(a: 5).a }],
      "a Struct block" => ["S = Struct.new(:a) do\n  def a = 1\nend\n", "S", -> { it.new(5).a }],
      "a Struct subclass" => ["class P < Struct.new(:a)\n  def a = 1\nend\n", "P", -> { it.new(5).a }]
    }.each do |label, (source, name, witness)|
      it "writes a member a #{label} redefines once" do
        expect(witness.call(Module.new.tap { it.module_eval(source) }.const_get(name))).to eq(1)
        expect(written(source, name).grep(/\Adef a:/)).to eq(["def a: () -> 1"])
      end
    end

    it "fails RBS's definition build on the duplicate entries the fix removes (the oracle's positive control)" do
      expect(rbs_definition_error("class K\n  def x: () -> 1\n  def x: () -> String\nend\n", "K"))
        .to eq(RBS::DuplicatedMethodDefinitionError)
    end
  end

  describe "namespace kind + module_function tracking (gap #3 a/b)" do
    it "records `:module` vs `:class` for every walked segment" do
      src = "module Outer\n  class Inner\n    def m; 1; end\n  end\nend\n"
      path = write_fixture("lib/x.rb", src)

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :m }

      expect(candidate.namespace_kinds["Outer"]).to eq(:module)
      expect(candidate.namespace_kinds["Outer::Inner"]).to eq(:class)
    end

    it "emits `def self?.name` for methods inside a module_function region" do
      src = "module Helper\n  module_function\n  def go; \"ok\"; end\nend\n"
      path = write_fixture("lib/x.rb", src)

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :go }

      expect(candidate.rbs).to eq(%(def self?.go: () -> "ok"))
    end

    it "does not flag methods declared BEFORE module_function as module_function" do
      src = "module Helper\n  def before_mf; 1; end\n  module_function\n  def after_mf; 2; end\nend\n"
      path = write_fixture("lib/x.rb", src)

      run = generator(paths: [path]).run
      before = run.find { |c| c.method_name == :before_mf }
      after = run.find { |c| c.method_name == :after_mf }

      expect(before.rbs).to start_with("def before_mf:")
      expect(after.rbs).to start_with("def self?.after_mf:")
    end

    it "does not propagate module_function across class boundaries inside a module" do
      src = "module Helper\n  module_function\n  class Inner\n    def m; 1; end\n  end\nend\n"
      path = write_fixture("lib/x.rb", src)

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :m }

      expect(candidate.rbs).to start_with("def m:")
    end

    it "does not treat the named form `module_function :name` as the bare region toggle" do
      # `module_function :go` names a SPECIFIC method rather than opening a region; this walker only tracks the
      # bare-form region toggle, so a subsequent def is unaffected (stays a regular instance method).
      src = "module Helper\n  module_function :go\n  def go; \"ok\"; end\nend\n"
      path = write_fixture("lib/x.rb", src)

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :go }

      expect(candidate.rbs).to start_with("def go:")
    end

    # #1968 — Ruby 4.0.5: a bare `public`, `private` or `protected` ends the module_function mode, so `M.b`, `M2.c`
    # and `M3.d` raise, `b` stays a public instance method and `c` and `d` a private and a protected one, which the
    # default run leaves out.
    it "ends the module_function region at a bare visibility call" do
      src = <<~RUBY
        module M
          module_function
          def a; 1; end
          public
          def b; 2; end
        end
        module M2
          module_function
          private
          def c; 3; end
        end
        module M3
          module_function
          protected
          def d; 4; end
        end
      RUBY
      path = write_fixture("lib/x.rb", src)

      rbs = generator(paths: [path]).run.filter_map(&:rbs)

      expect(rbs).to eq(["def self?.a: () -> 1", "def b: () -> 2"])
    end

    # #1968 — Ruby 4.0.5: a `public` under an `if` ends the mode when it runs. Whether it runs is not read, so `e`
    # is either `def self?.e` or `def e`; sig-gen writes neither and reports the skip.
    it "skips a def after a bare visibility call under an `if`" do
      src = "module M\n  module_function\n  if rand > 2\n    public\n  end\n  def e; 5; end\nend\n"
      path = write_fixture("lib/x.rb", src)

      rows = generator(paths: [path]).run.map { |c| [c.method_name, c.rbs, c.skip_reason] }

      expect(rows).to eq([[:e, nil, :uncertain_module_function]])
    end

    # #1968 — Ruby 4.0.5: `S1.later` is "s1". The `private` in the `Struct.new` block runs with the new class as
    # `self`, so it does not end the module's mode.
    it "keeps the module_function region past a `private` in a class-creating block" do
      src = <<~RUBY
        module S1
          module_function
          Pair = Struct.new(:l, :r) do
            private
            def hidden = 0
          end
          def later = "s1"
        end
      RUBY
      path = write_fixture("lib/x.rb", src)

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :later }

      expect(candidate&.rbs).to eq(%(def self?.later: () -> "s1"))
    end

    # #1968 — Ruby 4.0.5: `RB.a` is "x". The `public` in the body-level `rescue` clause does not run, so the def
    # before it stays a module function. A guard: sig-gen reads the clause as its own statement list.
    it "keeps the module_function region past a `public` in a body-level `rescue` clause" do
      src = "module RB\n  module_function\n  def a = 1\nrescue\n  public\nensure\n  def b = 2\nend\n"
      path = write_fixture("lib/x.rb", src)

      expect(generator(paths: [path]).run.filter_map(&:rbs)).to include("def self?.a: () -> 1")
    end

    # #1569 — Ruby 4.0.5: the named forms make `a` and `c` private instance methods (and public singleton ones).
    # The visibility table records them private, so the default run emits no `def a` / `def c`, which declared
    # them public; `--include-private` still emits them, and the bare toggle's `def self?.b` is unchanged.
    it "drops the private instance copy of a named module function by default, and keeps the bare toggle's" do
      src = "module MF\n  def a = 1\n  module_function :a\n  module_function def c = 3\nend\n" \
            "module MB\n  module_function\n  def b = 2\nend\n"
      path = write_fixture("lib/x.rb", src)
      config = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge("paths" => [path]))

      default = described_class.new(configuration: config, paths: [path]).run.filter_map(&:rbs)
      with_private = described_class.new(configuration: config, paths: [path], include_private: true)
                                    .run.filter_map(&:rbs)

      expect(default).to eq(["def self?.b: () -> 2"])
      expect(with_private).to eq(["def a: () -> 1", "def c: () -> 3", "def self?.b: () -> 2"])
    end

    # #1968 — Ruby 4.0.5: `N.b` is 1 and `b` a private instance method, which is what `def self?.b` declares. A
    # `private` before the toggle used to drop the method.
    it "emits a module function whose region opens after a bare `private`" do
      src = "module N\n  private\n  module_function\n  def b; 1; end\nend\n"
      path = write_fixture("lib/x.rb", src)

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :b }

      expect(candidate&.rbs).to eq("def self?.b: () -> 1")
    end

    # #1968 — Ruby 4.0.5: `M.respond_to?(:b)` is false. Each `module` body starts with the mode off, so a bare
    # `module_function` in one file does not reach a reopening in another. A guard: sig-gen reads each file's bodies
    # apart.
    it "does not carry a module_function region into a reopening in another file" do
      first = write_fixture("lib/a.rb", "module M\n  module_function\n  def a; 1; end\nend\n")
      second = write_fixture("lib/b.rb", "module M\n  def b; 2; end\nend\n")

      rbs = generator(paths: [first, second]).run.to_h { |c| [c.method_name, c.rbs] }

      expect(rbs).to eq(a: "def self?.a: () -> 1", b: "def b: () -> 2")
    end
  end

  describe "Const = Data.define / Struct.new shell recognition (gap #3 e)" do
    it "records `Const = Data.define(...)` as a class shell carried on every candidate" do
      src = <<~RUBY
        module Outer
          Shell = Data.define(:a, :b)
          def self.go; 1; end
        end
      RUBY
      path = write_fixture("lib/shells.rb", src)

      run = generator(paths: [path]).run
      candidate = run.find { |c| c.method_name == :go }

      expect(candidate.class_shells).to include("Outer::Shell")
      expect(candidate.namespace_kinds["Outer::Shell"]).to eq(:class)
    end

    it "records `Const = Struct.new(...)` as a class shell" do
      src = <<~RUBY
        module Outer
          Shell = Struct.new(:a)
          def self.go; 1; end
        end
      RUBY
      path = write_fixture("lib/shells.rb", src)

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :go }

      expect(candidate.class_shells).to include("Outer::Shell")
    end

    it "does not register unrelated Const = <expr> assignments" do
      src = <<~RUBY
        module Outer
          Other = [1, 2, 3]
          NotAShell = Set.new
          def self.go; 1; end
        end
      RUBY
      path = write_fixture("lib/shells.rb", src)

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :go }

      expect(candidate.class_shells).to be_empty
    end
  end

  # Issue #227. Before this, a `Const = Data.define(...) do ... end` assignment produced output that was WRONG,
  # not merely thin: the block body's methods were attributed to the enclosing namespace (which then rendered as
  # a `class` even when it was a `module`), and the members, the constructors, and the `::Data` ancestry were all
  # absent — so the class the file actually defines never appeared.
  describe "Data.define / Struct.new member and constructor emission (#227)" do
    def run_for(source, **)
      path = write_fixture("lib/shapes.rb", source)
      generator(paths: [path], **).run
    end

    def rbs_for(candidates, class_name)
      candidates.select { |c| c.class_name == class_name }.filter_map(&:rbs)
    end

    it "attributes a block body's defs to the constant, not the enclosing namespace" do
      candidates = run_for(<<~RUBY)
        module Outer
          Shell = Data.define(:a) do
            def label
              "x"
            end
          end
        end
      RUBY

      label = candidates.find { |c| c.method_name == :label }
      expect(label.class_name).to eq("Outer::Shell")
      expect(label.namespace_kinds["Outer"]).to eq(:module)
    end

    it "declares the members, both constructors, and the ::Data ancestry" do
      candidates = run_for("module Outer\n  Shell = Data.define(:a, :b)\nend\n")

      expect(rbs_for(candidates, "Outer::Shell")).to eq(
        ["def a: () -> untyped",
         "def b: () -> untyped",
         "def self.new: (a: untyped, b: untyped) -> instance | (untyped a, untyped b) -> instance",
         "def self.[]: (a: untyped, b: untyped) -> instance | (untyped a, untyped b) -> instance"]
      )
      expect(candidates.first.class_superclasses["Outer::Shell"]).to eq("::Data")
    end

    it "declares writers and optional constructor positions for a Struct" do
      candidates = run_for("Point = Struct.new(:x)\n")

      expect(rbs_for(candidates, "Point")).to eq(
        ["def x: () -> untyped",
         "def x=: (untyped) -> untyped",
         "def self.new: (?x: untyped) -> instance | (?untyped x) -> instance",
         "def self.[]: (?x: untyped) -> instance | (?untyped x) -> instance"]
      )
      expect(candidates.first.class_superclasses["Point"]).to eq("::Struct[untyped]")
    end

    # Issue #1816 — a block ARGUMENT is not a literal body; the shell is still declared, with its members.
    it "declares a Struct shell whose factory call takes a block argument" do
      candidates = run_for("BODY = proc { }\nPoint = Struct.new(:x, keyword_init: true, &BODY)\n")

      expect(rbs_for(candidates, "Point")).to include("def x: () -> untyped")
      expect(candidates.first.class_superclasses["Point"]).to eq("::Struct[untyped]")
    end

    it "declares a Data shell whose factory call takes a block argument" do
      candidates = run_for("BODY = proc { }\nmodule Outer\n  Shell = Data.define(:a, &BODY)\nend\n")

      expect(rbs_for(candidates, "Outer::Shell")).to include("def a: () -> untyped")
      expect(candidates.first.class_superclasses["Outer::Shell"]).to eq("::Data")
    end

    it "drops the positional constructor form under keyword_init: true" do
      candidates = run_for("Point = Struct.new(:x, keyword_init: true)\n")

      expect(rbs_for(candidates, "Point")).to include("def self.new: (?x: untyped) -> instance")
    end

    # The named-subclass form already got its `class` keyword from the source; what it never got was the computed
    # superclass (`record_superclass` refuses to guess at a CallNode) or the members.
    it "covers the `class X < Data.define(...)` form too" do
      candidates = run_for("class Named < Data.define(:id)\nend\n")

      expect(rbs_for(candidates, "Named")).to include("def id: () -> untyped")
      expect(candidates.first.class_superclasses["Named"]).to eq("::Data")
    end

    it "leaves a member the class itself already declares to the user" do
      write_fixture("sig/shapes.rbs", <<~RBS)
        class Point < ::Data
          attr_reader x: Integer
        end
      RBS
      candidates = run_for("Point = Data.define(:x, :y)\n", signature_paths: [File.join(tmpdir, "sig")])

      expect(rbs_for(candidates, "Point")).to include("def y: () -> untyped")
      expect(rbs_for(candidates, "Point")).not_to include("def x: () -> untyped")
    end

    # `::Data.new: () -> bot` answers the `.new` lookup for every value class. Deferring to it as if it were the
    # user's own declaration is what would leave the arity false positive in place.
    it "still declares .new when only the inherited ::Data one is visible" do
      write_fixture("sig/shapes.rbs", "class Point < ::Data\nend\n")
      candidates = run_for("Point = Data.define(:x)\n", signature_paths: [File.join(tmpdir, "sig")])

      expect(rbs_for(candidates, "Point")).to include(
        "def self.new: (x: untyped) -> instance | (untyped x) -> instance"
      )
    end

    it "types members from `.new` observations under --params=observed" do
      path = write_fixture("lib/shapes.rb", "Point = Data.define(:x, :y)\n")
      observations = {
        ["Point", :initialize] => [
          Rigor::SigGen::ObservedCall.new(keyword: { x: Rigor::Type::Combinator.constant_of("a") }),
          [Rigor::Type::Combinator.constant_of(1), Rigor::Type::Combinator.constant_of(2)]
        ]
      }
      config = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS)

      candidates = described_class.new(configuration: config, paths: [path], observations: observations).run

      expect(candidates.select { |c| c.class_name == "Point" }.filter_map(&:rbs))
        .to include('def x: () -> ("a" | 1)', "def y: () -> 2")
    end

    # A one-argument `Point.new(attrs)` shim must not type member 0 as that argument's type: the arities disagree,
    # so the call site says nothing about which member each position feeds.
    it "ignores positional observations whose arity does not cover the member list" do
      path = write_fixture("lib/shapes.rb", "Point = Data.define(:x, :y)\n")
      observations = { ["Point", :initialize] => [[Rigor::Type::Combinator.constant_of("attrs")]] }
      config = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS)

      candidates = described_class.new(configuration: config, paths: [path], observations: observations).run

      expect(candidates.select { |c| c.class_name == "Point" }.filter_map(&:rbs))
        .to include("def x: () -> untyped")
    end
  end

  # Issue #722 residue 3 — sig-gen builds its qualified names from the header with its own walk, so #708's
  # rooted-header defect survived here after the engine's walks were fixed. It is the copy that matters most:
  # every other reader recomputes its answer next run, and this one writes it into a `sig/` file the user keeps.
  describe "a rooted declaration header" do
    it "anchors a single-segment rooted header at the top level, not under the enclosing module" do
      path = write_fixture("lib/rooted.rb", <<~RUBY)
        module MyApp
          class ::Foo
            def a
              1
            end
          end
        end
      RUBY

      candidates = generator(paths: [path]).run

      expect(candidates.map { |c| [c.class_name, c.method_name] }).to eq([["Foo", :a]])
    end

    it "anchors a multi-segment rooted header at the top level" do
      # `class ::Rooted::Bar` inside `module Outer` was written out as `Outer::Rooted::Bar` — a namespace the
      # program never has, so the emitted sidecar described a class nothing calls.
      path = write_fixture("lib/rooted_path.rb", <<~RUBY)
        module Outer
          class ::Rooted::Bar
            def b
              2
            end
          end
        end
      RUBY

      candidates = generator(paths: [path]).run

      expect(candidates.map { |c| [c.class_name, c.method_name] }).to eq([["Rooted::Bar", :b]])
    end

    # Mandatory control: the reset is conditional on the `::`, and a fix that anchored every header would
    # flatten every nested class in the project into a top-level one.
    it "still nests an UNROOTED header under the enclosing module" do
      path = write_fixture("lib/nested.rb", <<~RUBY)
        module MyApp
          class Foo
            def a
              1
            end
          end
        end
      RUBY

      candidates = generator(paths: [path]).run

      expect(candidates.map { |c| [c.class_name, c.method_name] }).to eq([["MyApp::Foo", :a]])
    end

    # The superclass expression beside a rooted header is NOT re-anchored: Ruby evaluates it in the enclosing
    # cref, so the nesting `resolve_superclass_spellings` (#738) resolves it against stays the outer one.
    it "resolves the superclass of a rooted header in the enclosing nesting" do
      path = write_fixture("lib/rooted_super.rb", <<~RUBY)
        module MyApp
          class Base
            def b
              1
            end
          end

          class ::Foo < Base
            def a
              2
            end
          end
        end
      RUBY

      candidates = generator(paths: [path]).run

      expect(candidates.first.class_superclasses["Foo"]).to eq("MyApp::Base")
    end
  end

  describe "superclass capture (ADR-14)" do
    it "records a plain-constant superclass on every candidate" do
      src = <<~RUBY
        class Base
          def b; 1; end
        end
        class Child < Base
          def c; 2; end
        end
      RUBY
      path = write_fixture("lib/hier.rb", src)

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :c }

      expect(candidate.class_superclasses["Child"]).to eq("Base")
    end

    it "records a qualified-constant-path superclass verbatim" do
      src = <<~RUBY
        module Scm
          module Adapters
            class GitAdapter < AbstractAdapter
              def rev; 1; end
            end
          end
        end
      RUBY
      path = write_fixture("lib/git.rb", src)

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :rev }

      expect(candidate.class_superclasses["Scm::Adapters::GitAdapter"]).to eq("AbstractAdapter")
    end

    it "records a NAMESPACED-constant-path superclass verbatim (ConstantPathNode superclass)" do
      # Distinct from the class's own qualified name above: here the SUPERCLASS itself is a `Foo::Bar` path
      # (`qualified_constant_path`'s recursive `Prism::ConstantPathNode` branch).
      src = <<~RUBY
        class Widget < Acme::Base
          def go; 1; end
        end
      RUBY
      path = write_fixture("lib/widget.rb", src)

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :go }

      expect(candidate.class_superclasses["Widget"]).to eq("Acme::Base")
    end

    # A computed superclass is un-representable in RBS and guessing would misfold. The `Data.define` / `Struct.new`
    # pair is the exception the ADR-48 layouts let us resolve exactly (#227) — everything else stays unrecorded.
    it "does not record a computed superclass it cannot resolve" do
      src = <<~RUBY
        Base = Class.new
        class Point < Class.new(Base)
          def norm; 1; end
        end
      RUBY
      path = write_fixture("lib/point.rb", src)

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :norm }

      expect(candidate.class_superclasses).not_to have_key("Point")
    end

    it "records the synthesised ancestry of a `class X < Struct.new(...)`" do
      src = <<~RUBY
        class Point < Struct.new(:x, :y)
          def norm; 1; end
        end
      RUBY
      path = write_fixture("lib/point.rb", src)

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :norm }

      expect(candidate.class_superclasses["Point"]).to eq("::Struct[untyped]")
    end
  end

  describe "visibility-aware emission (post-dogfood)" do
    it "skips private methods by default" do
      src = "class Box\n  def public_one; \"x\"; end\n  private\n  def private_one; \"y\"; end\nend\n"
      path = write_fixture("lib/box.rb", src)

      methods = generator(paths: [path]).run.map(&:method_name)

      expect(methods).to eq([:public_one])
    end

    it "emits private methods when include_private: true is set" do
      src = "class Box\n  def public_one; \"x\"; end\n  private\n  def private_one; \"y\"; end\nend\n"
      path = write_fixture("lib/box.rb", src)

      config = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS)
      methods = described_class.new(configuration: config, paths: [path], include_private: true)
                               .run.map(&:method_name)

      expect(methods).to contain_exactly(:public_one, :private_one)
    end
  end

  describe "initialize exclusion (post-dogfood)" do
    it "skips `def initialize` (RBS inherits `Object#initialize`)" do
      src = "class Box\n  def initialize\n    @count = 0\n  end\n  def n; 1; end\nend\n"
      path = write_fixture("lib/box.rb", src)

      methods = generator(paths: [path]).run.map(&:method_name)

      expect(methods).to eq([:n])
    end

    it "does emit `def self.initialize` (singleton-side; not the constructor)" do
      src = "class Box\n  def self.initialize\n    \"x\"\n  end\nend\n"
      path = write_fixture("lib/box.rb", src)

      methods = generator(paths: [path]).run

      expect(methods.map(&:method_name)).to eq([:initialize])
      expect(methods.first.kind).to eq(:singleton)
    end

    it "emits an `initialize` stub when the constructor takes arguments" do
      src = "class Box\n  def initialize(name)\n    @name = name\n  end\n  def n; 1; end\nend\n"
      path = write_fixture("lib/box.rb", src)

      init = generator(paths: [path]).run.find { |c| c.method_name == :initialize }

      expect(init.rbs).to eq("def initialize: (untyped) -> void")
    end

    it "emits an `initialize` stub mirroring keyword-argument shape" do
      src = "class Box\n  def initialize(name:, opts: {})\n    @name = name\n  end\nend\n"
      path = write_fixture("lib/box.rb", src)

      init = generator(paths: [path]).run.find { |c| c.method_name == :initialize }

      expect(init.rbs).to eq("def initialize: (name: untyped, ?opts: untyped) -> void")
    end

    it "fills in observed keyword arg types in the stub when --params=observed is active" do
      src = "class Box\n  def initialize(name:, count: 0)\n    @name = name\n  end\nend\n"
      path = write_fixture("lib/box.rb", src)
      observations = {
        ["Box", :initialize] => [
          Rigor::SigGen::ObservedCall.new(
            keyword: { name: Rigor::Type::Combinator.constant_of("Alice"),
                       count: Rigor::Type::Combinator.constant_of(42) }
          )
        ]
      }

      config = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS)
      init = described_class.new(configuration: config, paths: [path], observations: observations)
                            .run.find { |c| c.method_name == :initialize }

      expect(init.rbs).to eq(%(def initialize: (name: String, ?count: Integer) -> void))
    end

    it "fills in observed positional arg types in the stub, widening a literal to its class (#2254)" do
      src = "class Box\n  def initialize(name)\n    @name = name\n  end\nend\n"
      path = write_fixture("lib/box.rb", src)
      observations = {
        ["Box", :initialize] => [
          Rigor::SigGen::ObservedCall.new(positional: [Rigor::Type::Combinator.constant_of("hello")])
        ]
      }

      config = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS)
      init = described_class.new(configuration: config, paths: [path], observations: observations)
                            .run.find { |c| c.method_name == :initialize }

      expect(init.rbs).to eq(%(def initialize: (String) -> void))
    end

    it "renders a `&block` constructor param as a valid RBS block AFTER the parens" do
      src = "class Box\n  def initialize(&block)\n    @block = block\n  end\nend\n"
      path = write_fixture("lib/box.rb", src)

      init = generator(paths: [path]).run.find { |c| c.method_name == :initialize }

      expect(init.rbs).to eq("def initialize: () ?{ (*untyped) -> untyped } -> void")
    end

    it "renders a `*args` constructor rest param as `*untyped`" do
      src = "class Box\n  def initialize(*args)\n    @args = args\n  end\nend\n"
      path = write_fixture("lib/box.rb", src)

      init = generator(paths: [path]).run.find { |c| c.method_name == :initialize }

      expect(init.rbs).to eq("def initialize: (*untyped) -> void")
    end

    it "places the block suffix after a keyword-rest param (the mastodon `(**untyped) ?{ … }` shape)" do
      src = "class Box\n  def initialize(**opts, &block)\n    @opts = opts\n  end\nend\n"
      path = write_fixture("lib/box.rb", src)

      init = generator(paths: [path]).run.find { |c| c.method_name == :initialize }

      # Regression: this used to emit `(**untyped, ?{ (?) -> void })`, which RBS rejects and which then
      # collapsed the whole `sig/` env build (the 2026-07-06 mastodon coverage note's `connection_pool` /
      # `elasticsearch` files). The block belongs after the parens.
      expect(init.rbs).to eq("def initialize: (**untyped) ?{ (*untyped) -> untyped } -> void")
      expect { RBS::Parser.parse_signature(RBS::Buffer.new(name: "x.rbs", content: "class C\n  #{init.rbs}\nend\n")) }
        .not_to raise_error
    end
  end

  # Issue #2410 — a def-level rescue chain returns the value of whichever arm completes, and an else-clause replaces
  # the body's value; the ensure-clause's value is discarded.
  describe "def-level rescue arms (#2410)" do
    let(:candidates) do
      path = write_fixture("lib/box.rb", <<~'RUBY')
        class Local; end
        class EA < StandardError; end
        class EB < StandardError; end
        class Box
          def x = Local.new
          def y = 42
          def modifier = Local.new rescue nil
          def one_arm; Local.new; rescue StandardError; nil; end
          def two_arms; x; rescue EA; :error; rescue EB; nil; end
          def empty_arm; x; rescue EA; end
          def reraise; x; rescue; raise; end
          def retrying; x; rescue; retry; end
          def returning; x; rescue; return 1; end
          def with_else; x; rescue; nil; else; y; end
          def with_ensure; x; ensure; :z; end
          def nested; v = begin; x; rescue; nil; end; v; end
          def lookup_arm(s); Integer("#{s}"); rescue ArgumentError; "#{s}".split(",").first; end
          def local_arm; y = "a"; x; rescue; y; end
        end
      RUBY
      generator(paths: [path]).run
    end

    def candidate(name) = candidates.find { |c| c.method_name == name }
    def rbs_of(name) = candidate(name).rbs

    # `Array#first` misses with nil (#2197); an arm's lookup keeps that nil like the body's would.
    it "keeps the nil of an optimistic lookup an arm returns" do
      expect(rbs_of(:lookup_arm)).to eq("def lookup_arm: (untyped) -> (Integer | String | nil)")
    end

    # The arm runs after the body raised at some point, so `y` may or may not hold the body's `"a"`; the arm reads
    # it under its own recorded scope (untyped), not the body's last expression's.
    it "proposes nothing when an arm reads a local the body assigned" do
      expect(candidate(:local_arm).skip_reason).to eq(:untyped_return)
    end

    it "unions a def-level rescue arm's value with the body's" do
      expect(rbs_of(:one_arm)).to eq("def one_arm: () -> (Local | nil)")
    end

    it "unions every arm of the chain" do
      expect(rbs_of(:two_arms)).to eq("def two_arms: () -> (:error | Local | nil)")
    end

    it "reads an empty arm as nil" do
      expect(rbs_of(:empty_arm)).to eq("def empty_arm: () -> (Local | nil)")
    end

    it "reads the else-clause's value in place of the body's" do
      expect(rbs_of(:with_else)).to eq("def with_else: () -> (42 | nil)")
    end

    it "adds nothing for an arm that re-raises, retries or returns (guard)" do
      expect([rbs_of(:reraise), rbs_of(:retrying), rbs_of(:returning)]).to eq(
        ["def reraise: () -> Local", "def retrying: () -> Local", "def returning: () -> (1 | Local)"]
      )
    end

    it "keeps the ensure-clause's value, a rescue modifier and a nested begin as before (guard)" do
      expect([rbs_of(:with_ensure), rbs_of(:modifier), rbs_of(:nested)]).to eq(
        ["def with_ensure: () -> Local", "def modifier: () -> (Local | nil)", "def nested: () -> (Local | nil)"]
      )
    end
  end

  describe "explicit-return union (post-dogfood body-typer enhancement)" do
    it "unions an explicit `return value` with the implicit-return expression" do
      src = "class Box\n  def m(flag)\n    return 1 if flag\n    \"end\"\n  end\nend\n"
      path = write_fixture("lib/box.rb", src)

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :m }

      expect(candidate.rbs.split(" -> ").last.delete("()").split(" | ").sort).to eq(['"end"', "1"])
    end

    it "treats bare `return` as `nil`" do
      src = "class Box\n  def m(flag)\n    return if flag\n    \"end\"\n  end\nend\n"
      path = write_fixture("lib/box.rb", src)

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :m }

      expect(candidate.rbs.split(" -> ").last.delete("()").split(" | ").sort).to eq(['"end"', "nil"])
    end

    # Issue #1382 — a `return` inside an ordinary block still exits the method (control-flow-analysis.md
    # § "Non-local exits"), so it joins the proposal the way `rigor check` already joins it for callers.
    it "credits a `return` inside a block the method's value flows through" do
      path = write_fixture("lib/box.rb", <<~RUBY)
        class Box
          def initialize = @m = Mutex.new

          def m(flag) = @m.synchronize { return nil if flag; 1 }
        end
      RUBY

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :m }

      expect(candidate.rbs).to eq("def m: (untyped) -> (1 | nil)")
    end

    it "credits a `return` inside an iterator block ahead of a trailing `nil`" do
      path = write_fixture("lib/box.rb", <<~RUBY)
        class Box
          def m
            [1, 2].each { |x| return x if x > 1 }
            nil
          end
        end
      RUBY

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :m }

      expect(candidate.rbs).to eq("def m: () -> (2 | nil)")
    end

    it "skips a method whose block returns an untyped value instead of proposing the trailing `nil`" do
      path = write_fixture("lib/box.rb", <<~RUBY)
        class Box
          def m(xs)
            xs.each { |x| return x if x }
            nil
          end
        end
      RUBY

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :m }

      expect(candidate.skip_reason).to eq(:untyped_return)
    end

    it "leaves a method whose blocks hold no `return` unchanged" do
      path = write_fixture("lib/box.rb", <<~RUBY)
        class Box
          def m
            [1, 2].each { |x| x }
            "end"
          end
        end
      RUBY

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :m }

      expect(candidate.rbs).to eq(%(def m: () -> "end"))
    end

    it "does not credit returns from lambdas, define_method bodies or inner defs" do
      path = write_fixture("lib/box.rb", <<~RUBY)
        class Box
          def m
            -> { return 1 }
            lambda { return 2 }
            define_method(:x) { return 3 }
            send(:define_method, :y) { return 4 }
            define_singleton_method(:z) { return 5 }
            def inner = (return 6)
            "end"
          end
        end
      RUBY

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :m }

      expect(candidate.rbs).to eq(%(def m: () -> "end"))
    end

    it "does not credit returns from a define_method or lambda block on an explicit receiver" do
      path = write_fixture("lib/box.rb", <<~RUBY)
        class Box
          def m(klass)
            klass.define_method(:x) { |v| return nil unless v; 1 }
            self.class.define_method(:y) { |v| return v }
            klass.define_singleton_method(:z) { return 3 }
            klass.public_send(:define_method, :w) { return 4 }
            Kernel.lambda { return 5 }
            "end"
          end
        end
      RUBY

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :m }

      expect(candidate.rbs).to eq(%(def m: (untyped) -> "end"))
    end
  end

  describe "lenience-preserving guard (post-dogfood tighter? hardening)" do
    it "refuses to classify as tighter when the declared union loses a `nil` member" do
      write_fixture("sig/box.rbs", "class Box\n  def fetch: () -> String?\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def fetch\n    \"hi\"\n  end\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :fetch }

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end

    it "refuses to classify as tighter when the declared union loses a member and the INFERRED side is ALSO a Union" do
      # Distinct from the `String?` case above (there the inferred side is a bare Constant, never taking the
      # `Type::Union` branch of `loses_declared_union_member?`'s inferred-side dispatch). Here both sides are
      # Unions: declared `String | Integer | nil` vs. an inferred `String | Integer` that drops the `nil` arm.
      write_fixture("sig/box.rbs", "class Box\n  def fetch: () -> (String | Integer | nil)\nend\n")
      path = write_fixture(
        "lib/box.rb", "class Box\n  def fetch\n    rand < 0.5 ? \"hi\" : 1\n  end\nend\n"
      )

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :fetch }

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end

    it "refuses to tighten Array[T] to a Tuple shape" do
      write_fixture("sig/box.rbs", "class Box\n  def each: () -> Array[Integer]\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def each\n    [1, 2, 3]\n  end\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :each }

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end

    it "refuses to tighten when the inferred Constant comes from a non-literal body expression" do
      write_fixture("sig/box.rbs", "class Box\n  def count: () -> Integer\nend\n")
      src = "class Box\n  def initialize; @items = []; end\n  def count; @items.size; end\nend\n"
      path = write_fixture("lib/box.rb", src)

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :count }

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end

    it "DOES tighten when a directly-authored literal carrier erases to a nominal" do
      # The must-still-succeed half of the pair. `Constant<3.14>` is a literal carrier, but RBS has no Float
      # literal type, so the proposal is the ordinary nominal `Float` and #837's decline does not apply —
      # only the erasure decides, not the carrier class.
      write_fixture("sig/box.rbs", "class Box\n  def load_factor: () -> Numeric\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def load_factor\n    3.14\n  end\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :load_factor }

      expect(method.classification).to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
      expect(method.rbs).to eq("def load_factor: () -> Float")
    end

    it "refuses to tighten when an `untyped` type-arg would be replaced by a concrete form" do
      write_fixture("sig/box.rbs", "class Box\n  def to_h: () -> Hash[String, untyped]\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def to_h\n    {\"k\" => 1}\n  end\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :to_h }

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end

    it "refuses to tighten when a declared Nominal `untyped` type-arg would be replaced (non-HashShape carrier)" do
      # Distinct from the HashShape case above: `narrows_collection_to_shape?` never fires here (the inferred
      # value is itself a `Nominal[Array, …]`, not a literal-shape carrier), so this exercises
      # `replaces_untyped_type_arg?`'s own class_name/type_args comparison directly.
      write_fixture("sig/box.rbs", "class Box\n  def dup_ints: (Array[Integer] arr) -> Array[untyped]\nend\n")
      path = write_fixture(
        "lib/box.rb", "class Box\n  def dup_ints(arr)\n    arr.map { |x| x }\n  end\nend\n"
      )

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :dup_ints }

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end
  end

  # Issue #2939. An inferred union keeps a nominal subclass member beside its superclass: the narrower arm is
  # evidence a caller-side reading uses (`E.new.err(false).errno` is silent only while `SystemCallError` stays).
  # Collapsing it to `StandardError` is the false positive this pins against.
  describe "an inferred union of a nominal subclass pair" do
    it "keeps both members of the union, neither absorbed by its superclass" do
      path = write_fixture(
        "lib/e.rb",
        "class E\n  def err(f) = f ? StandardError.new : SystemCallError.new(\"x\", 2)\nend\n"
      )
      method = generator(paths: [path]).run.find { it.method_name == :err }

      expect(method.rbs).to eq("def err: (untyped) -> (StandardError | SystemCallError)")
    end
  end

  # Issue #2914. A proposed member that is a subclass of a declared one keeps that member: declared
  # `Prism::Node?` against an inferred `Prism::DefNode?` (`NodeContext#enclosing_def`) narrows the nominal arm
  # and keeps the declared `nil`. Every other row is a case the lenience guard above exists for.
  describe "lenience-preserving guard against a member narrowed to a subclass" do
    def classify(sig, body, name = :fetch)
      write_fixture("sig/box.rbs", "class Box\n  #{sig}\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n#{body}\nend\n")
      generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")]).run.find { |c| c.method_name == name }
    end

    it "proposes a subclass narrowing of a nil-able union, keeping its nil" do
      method = classify(
        "def fetch: (untyped flag) -> Exception?",
        "  def fetch(flag)\n    flag ? StandardError.new(\"x\") : nil\n  end"
      )

      expect(method.classification).to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
      expect(method.rbs).to eq("def fetch: (untyped flag) -> (StandardError | nil)")
    end

    it "proposes a subclass narrowing of a non-nil declaration (guard: no union, so the member guard never ran)" do
      method = classify(
        "def fetch: () -> Exception",
        "  def fetch\n    StandardError.new(\"x\")\n  end"
      )

      expect(method.classification).to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
      expect(method.rbs).to eq("def fetch: () -> StandardError")
    end

    it "narrows one member and keeps another unchanged" do
      method = classify(
        "def fetch: (untyped flag, String text) -> (Exception | String)",
        "  def fetch(flag, text)\n    flag ? StandardError.new(text) : text\n  end"
      )

      expect(method.classification).to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
      expect(method.rbs).to eq("def fetch: (untyped flag, String text) -> (StandardError | String)")
    end

    it "keeps a non-nil literal member the declaration spells while narrowing another" do
      method = classify(
        "def fetch: (untyped flag, Integer count) -> (Numeric | :none)",
        "  def fetch(flag, count)\n    flag ? count : :none\n  end"
      )

      expect(method.classification).to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
      expect(method.rbs).to eq("def fetch: (untyped flag, Integer count) -> (:none | Integer)")
    end

    it "narrows a declared module member to a class that includes it" do
      method = classify(
        "def fetch: (untyped flag, String text) -> Comparable?",
        "  def fetch(flag, text)\n    flag ? text : nil\n  end"
      )

      expect(method.classification).to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
      expect(method.rbs).to eq("def fetch: (untyped flag, String text) -> (String | nil)")
    end

    it "narrows a declared `Kernel?` to `Object`, which includes it" do
      method = classify(
        "def fetch: (untyped flag) -> Kernel?",
        "  def fetch(flag)\n    flag ? Object.new : nil\n  end"
      )

      expect(method.classification).to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
      expect(method.rbs).to eq("def fetch: (untyped flag) -> (Object | nil)")
    end

    it "declines a subclass narrowing that drops the declared nil" do
      method = classify(
        "def fetch: () -> Exception?",
        "  def fetch\n    StandardError.new(\"x\")\n  end"
      )

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end

    it "declines a subclass narrowing that drops another declared member" do
      method = classify(
        "def fetch: (untyped flag) -> (Exception | String | nil)",
        "  def fetch(flag)\n    flag ? StandardError.new(\"x\") : nil\n  end"
      )

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end

    it "declines a narrowing between generic members, whose type arguments the subclass reading does not weigh" do
      method = classify(
        "def fetch: (untyped flag, Array[Integer] xs) -> Enumerable[Integer]?",
        "  def fetch(flag, xs)\n    flag ? xs : nil\n  end"
      )

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end

    it "declines a widening to a superclass (guard: forward acceptance refuses it)" do
      method = classify(
        "def fetch: (untyped flag) -> StandardError?",
        "  def fetch(flag)\n    flag ? Exception.new(\"x\") : nil\n  end"
      )

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end

    it "declines when no class data decides the ordering (guard: acceptance is also undecided)" do
      # `Sub` is declared in neither `sig/` nor the host process, so `class_ordering` answers `:unknown`. The
      # forward acceptance check reads the host hierarchy and answers `maybe` here too, so the row is a guard.
      write_fixture("sig/hierarchy.rbs", "class Base\nend\n")
      write_fixture("lib/hierarchy.rb", "class Base\nend\nclass Sub < Base\nend\n")
      method = classify(
        "def fetch: (untyped flag) -> Base?",
        "  def fetch(flag)\n    flag ? Sub.new : nil\n  end"
      )

      expect(method.classification).not_to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
    end

    it "still declines a literal the declaration does not spell next to the nil it does" do
      # The `Configuration.discover` shape: the shared `nil` is exempt, the `"a"` arm is not.
      method = classify(
        "def fetch: (untyped flag) -> String?",
        "  def fetch(flag)\n    flag ? \"a\" : nil\n  end"
      )

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end
  end

  describe "#run when RBS already declares the method" do
    it "classifies an exact-match declaration as equivalent" do
      write_fixture("sig/widget.rbs", "class Widget\n  def n: () -> 42\nend\n")
      path = write_fixture("lib/widget.rb", "class Widget\n  def n\n    42\n  end\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      n_method = gen.run.find { |c| c.method_name == :n }

      expect(n_method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end

    it "classifies a strict subtype as tighter-return and renders the inferred return on the declared line" do
      write_fixture("sig/box.rbs", "class Box\n  def label: (untyped text) -> Object\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def label(text)\n    \"v\#{text}\"\n  end\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :label }

      expect(method.classification).to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
      expect(method.declared_return_rbs).to eq("Object")
      expect(method.rbs).to eq("def label: (untyped text) -> String")
    end
  end

  # Issue #995. A declared `untyped` return says nothing at all — the ABSENCE of a statement — unlike a
  # declared `void` (#836), which is the author's word that the value is not part of the contract. Before the
  # fix, `tighter?`'s backward acceptance check could not tell "no information" apart from "the author
  # narrowed something real", so both landed `equivalent` — for `untyped` that meant the candidate vanished
  # with no `rbs` line AND no `skipped` entry, the silent-disappearance bug the issue reports. Two spellings
  # reach the same `compare_against_declared` comparison: the `sig/`-declared `-> untyped` return written by
  # hand, and the one ADR-93's inline `# @rbs param: Type` annotation synthesizes for a method whose return
  # clause it never mentions.
  describe "#run when the declared return is `untyped`" do
    it "proposes the inferred return as tighter, was: untyped, for a sig/-declared `-> untyped` return" do
      write_fixture("sig/box.rbs", "class Box\n  def f: (Float num) -> untyped\nend\n")
      path = write_fixture("lib/box.rb", <<~RUBY)
        class Box
          def f(num)
            if num > 0
              [num, num.to_s]
            else
              [num, num.to_s]
            end
          end
        end
      RUBY

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :f }

      expect(method.classification).to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
      expect(method.declared_return_rbs).to eq("untyped")
      # The declared `Float num` is kept: a tighter return changes the return and nothing else (#1436).
      expect(method.rbs).to eq("def f: (Float num) -> [Float, String]")
    end

    # An interface return also translates to `Dynamic`, but it is the author's word, not an absent one: reading
    # it as `untyped` rewrote `-> _Taker[1]` as `-> Integer` under `--overwrite`, and an Integer is no `_Taker`
    # (#2178). `self`, `instance`, `class`, an intersection and an alias of `untyped` translate to `Dynamic` too,
    # and are kept for the same reason. The row stays `equivalent`, as any declaration `tighter?` cannot weigh
    # does.
    {
      "a project generic interface" => ["_Taker[1]", "1"],
      "a project interface" => %w[_Plain 1],
      "a core interface" => ["_ToS", %("s")],
      "a self" => %w[self self],
      "an instance" => ["instance", "Box.new"],
      "a class" => %w[class Box],
      "an intersection of interfaces" => ["(_ToS & _Plain)", "1"],
      "an alias of untyped" => %w[any 1],
      "an overload set with one untyped return (a guard: the overloads never reached the untyped path)" =>
        ["() -> untyped | (Integer) -> _ToS", "1"]
    }.each do |label, (declared, body)|
      it "leaves #{label} return alone" do
        interfaces = "interface _Taker[T]\n  def take: () -> T\nend\n" \
                     "interface _Plain\n  def take: () -> Integer\nend\ntype any = untyped\n"
        member = declared.include?("->") ? "def g: #{declared}" : "def g: () -> #{declared}"
        write_fixture("sig/box.rbs", "#{interfaces}class Box\n  #{member}\nend\n")
        path = write_fixture("lib/box.rb", "class Box\n  def g(*) = #{body}\nend\n")

        gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
        method = gen.run.find { |c| c.method_name == :g }

        expect(1.respond_to?(:take)).to be(false)
        expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
        expect(method.rbs).to be_nil
      end
    end

    # The suite pins `Configuration.load`'s `rigor-rbs-inline` auto-wire off (see spec_helper.rb) and this spec
    # bypasses `Configuration.load` entirely (its `generator` helper builds a bare `Configuration.new`), so
    # neither pin applies here — the plugin still needs an explicit `plugins:` entry, and its class needs to be
    # registered by hand once per process the way `require`'s once-per-process no-op leaves other specs' own
    # `Plugin.unregister!` calls unable to undo (cli_spec.rb's `:rbs_inline_autowire` context does the same).
    # Since ADR-112 WD4 (#1076) the member is written as its inline declaration, so the authored `Float num`
    # survives and the row is a `new-method` for `sig/`; what #995 fixed — the inferred return is proposed, not
    # silently dropped — holds either way.
    it "proposes the inferred return for the ADR-93 inline-annotated, return-bare shape the issue reports" do
      require "rigor-rbs-inline"
      Rigor::Plugin.register(Rigor::Plugin::RbsInline) unless Rigor::Plugin.registered_for("rbs-inline")

      # No sig/ at all: the inline `# @rbs num: Float` is ADR-93's own synthesis of `def f: (Float) -> untyped`
      # — the exact repro from #995, reproduced here as a spec rather than a manual CLI run.
      path = write_fixture("lib/foo.rb", <<~RUBY)
        class Foo
          # @rbs num: Float
          def f(num)
            if num > 0
              [num, num.to_s]
            else
              [num, num.to_s]
            end
          end
        end
      RUBY

      candidates = generator(paths: [path], plugins: [rbs_inline_plugin_entry]).run
      method = candidates.find { |c| c.method_name == :f }

      expect(method.classification).to eq(Rigor::SigGen::Classification::NEW_METHOD)
      expect(method.rbs).to eq("def f: (Float num) -> [Float, String]")
    end

    # Issue #1489. A VALUE literal the body proves is widened to its class over an authored `untyped`; bool, `T?`
    # and a computed `Float` are honest types and are proposed as the base did. `true` and `false` widen to bool
    # (#1891), so a subclass override returning the other one is not `def.override-return-widened`.
    {
      "an Integer literal" => ["(x)", "1", "Integer"],
      "a union of literals" => ["(x)", "rand(2) == 0 ? 1 : 2", "Integer"],
      "a String literal" => ["(x)", %("x"), "String"],
      "a Symbol literal" => ["(x)", ":k", "Symbol"],
      "a literal union with nil" => ["(x)", %(rand(2) == 0 ? "S" : nil), "(String | nil)"],
      "true" => ["(x)", "true", "(false | true)"],
      "false" => ["(x)", "false", "(false | true)"],
      "true or nil" => ["(x)", "rand(2) == 0 ? true : nil", "(false | nil | true)"],
      "a bool" => ["(x)", "x > 0", "(false | true)"],
      "a Range literal" => ["(x)", "(1..10)", "Range[Integer]"],
      "a tuple of literals" => ["(x)", %([1, "a", :k]), "[Integer, String, Symbol]"],
      "a tuple holding true and nil" => ["(x)", "[true, nil]", "[false | true, nil]"],
      "a record of literals" => ["(x)", %({ a: 1, b: "s" }), "{ a: Integer, b: String }"],
      "a record nested in a tuple" => ["(x)", "[{ a: [1, false] }]", "[{ a: [Integer, false | true] }]"],
      "a String-keyed hash of literals" => ["(x)", %({ "k" => 1 }), "Hash[String, Integer]"],
      "a union of records" => ["(x)", %(rand(2) == 0 ? { a: 1 } : { a: 2, b: "x" }),
                               "({ a: Integer } | { a: Integer, b: String })"],
      "a generic argument of literals" => ["(x)", "[1, 2].cycle.first(x)", "Array[Integer]"],
      "a nested generic argument of literals" => ["(x)", "[1, 2].each_slice(x).to_a", "Array[Array[Integer]]"],
      "a tuple without literals (a guard)" => ["(x)", "[x, nil]", "[Integer, nil]"],
      "an Integer or nil" => ["(x)", "rand(2) == 0 ? Integer(gets) : nil", "(Integer | nil)"],
      "a computed Float" => ["(x)", "5 / 2.0", "Float"]
    }.each do |label, (params, body, expected)|
      it "proposes #{expected} for #{label} over a declared `-> untyped` (#1489)" do
        write_fixture("sig/box.rbs", "class Box\n  def v: (Integer x) -> untyped\nend\n")
        path = write_fixture("lib/box.rb", "class Box\n  def v#{params}\n    #{body}\n  end\nend\n")

        gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
        method = gen.run.find { |c| c.method_name == :v }

        expect(method.classification).to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
        expect(method.declared_return_rbs).to eq("untyped")
        expect(method.rbs).to eq("def v: (Integer x) -> #{expected}")
      end
    end

    # Issue #1891. A return that is only `nil` is a template method's shape; no type wider than `nil` is one
    # the body proves, so the authored `untyped` stays for the subclass overrides to fill in.
    it "declines a bare nil return over a declared `-> untyped`" do
      write_fixture("sig/box.rbs", "class Box\n  def v: (Integer x) -> untyped\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def v(x)\n    nil\n  end\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :v }

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
      expect(method.declared_return_rbs).to eq("untyped")
    end

    # A Range erases to the nominal `Range[E]` (#1891), so a union of Range literals over a declared nominal is
    # proposed as that nominal, as a union of Float literals is, rather than declined as a pinned literal.
    it "proposes Range[Integer] for a union of Range literals over a declared `-> Object`" do
      write_fixture("sig/box.rbs", "class Box\n  def g: () -> Object\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def g = rand(2) == 0 ? (1..2) : (3..4)\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :g }

      expect(method.classification).to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
      expect(method.rbs).to eq("def g: () -> Range[Integer]")
    end

    # A Symbol record key that needs quoting is written `:"data-x" =>`: `"data-x" =>` is the String key in RBS,
    # so the written return declared a key the body never has and `rigor check` then reported a false
    # `def.return-type-mismatch` (#2176).
    it "writes a quoted Symbol record key as a Symbol key over a declared `-> untyped`" do
      write_fixture("sig/box.rbs", "class Box\n  def g: () -> untyped\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def g = { \"data-x\": 1, if: 2 }\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :g }

      expect({ "data-x": 1, if: 2 }.keys).to eq(%i[data-x if])
      expect(method.classification).to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
      expect(method.rbs).to eq('def g: () -> { :"data-x" => Integer, if: Integer }')
      expect(RBS::Parser.parse_type(method.rbs.delete_prefix("def g: () -> ")).fields.keys).to eq(%i[data-x if])
    end

    # `Set[unchecked out A]` and `Struct[Elem]` are generic, and the bare spellings fail `rbs validate` with
    # `InvalidTypeApplicationError` (#2177), as a bare `Range` did (#1891). A set is mutable, so its element type
    # is `untyped` rather than the classes it was built with: the mutated rows return members of another class.
    # The validator is RBS's own, over the core signatures; the Ruby witness evaluates each body.
    {
      "a Set literal" => ["Set[1, 2]", "Set[untyped]", [1, 2]],
      "an empty Set" => ["Set.new", "Set[untyped]", []],
      "a Set mutated with <<" => [%(x = Set[1]; x << "a"; x), "Set[untyped]", [1, "a"]],
      "a Set mutated with merge" => [%(x = Set[1]; x.merge([:s]); x), "Set[untyped]", [1, :s]],
      "a Set mutated in a block" => [%(x = Set[1]; [2.5].each { |v| x.add(v) }; x), "Set[untyped]", [1, 2.5]],
      "an anonymous Struct instance" => ["Struct.new(:a).new(1)", "Struct[untyped]", [1]]
    }.each do |label, (body, expected, runtime_elements)|
      it "proposes #{expected}, which RBS validates, for #{label} over a declared `-> untyped`" do
        write_fixture("sig/box.rbs", "class Box\n  def g: () -> untyped\nend\n")
        path = write_fixture("lib/box.rb", "class Box\n  def g\n    #{body}\n  end\nend\n")

        gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
        method = gen.run.find { |c| c.method_name == :g }

        expect(eval(body).to_a).to eq(runtime_elements) # rubocop:disable Security/Eval
        expect(method.classification).to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
        expect(method.rbs).to eq("def g: () -> #{expected}")
        expect(rbs_type_error(expected)).to be_nil
      end
    end

    # Issue #2278 — the engine now types `Set[...]` over non-constant members precisely, and sig-gen must still write
    # `Set[untyped]` (#2177) rather than the classes. These rows are GUARDS for the elaborator's Set rule: sig-gen's
    # output for them was already `Set[untyped]` before #2278 (a bare `Set` elaborates the same way), and they fail
    # only if the elaborator stops widening a precisely typed Set.
    {
      "a frozen Set over non-constant members" => "Set[ARGV.size, ARGV.first].freeze",
      "a Set built from an array of non-constant members" => "Set.new([ARGV.size, ARGV.first])",
      "a Set holding a literal container" => "Set[[ARGV.size, :b]]",
      "a reader over a frozen Set literal constant" => "LIT"
    }.each do |label, body|
      it "proposes Set[untyped] for #{label}" do
        path = write_fixture("lib/box.rb",
                             "class Box\n  LIT = Set[[:a, :b]].freeze\n  def g\n    #{body}\n  end\nend\n")

        method = generator(paths: [path]).run.find { |c| c.method_name == :g }

        expect(method.classification).to eq(Rigor::SigGen::Classification::NEW_METHOD)
        expect(method.rbs).to eq("def g: () -> Set[untyped]")
      end
    end

    # A Set constant is a nominal, as a Range or a Float is, not a pinned literal (#2177), so it tightens a
    # declared `-> Object`.
    it "proposes Set[untyped] for a union of Set literals over a declared `-> Object`" do
      write_fixture("sig/box.rbs", "class Box\n  def g: () -> Object\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def g = rand(2) == 0 ? Set[1] : Set[2]\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :g }

      expect(method.classification).to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
      expect(method.rbs).to eq("def g: () -> Set[untyped]")
    end

    # A bare generic in a record value fails `rbs validate` as a top-level one does (#2177).
    {
      "an Enumerator over a Set" => ["{ k: Set[1].each }", "{ k: Enumerator[untyped, Set[untyped]] }"],
      "an empty Hash.new" => ["{ k: Hash.new }", "{ k: Hash[untyped, untyped] }"],
      "an Enumerator over an empty Hash" => ["{ k: {}.each }",
                                             "{ k: Enumerator[[untyped, untyped], Hash[untyped, untyped]] }"],
      "an Enumerator over an empty Array" => ["{ k: [].to_enum }", "{ k: Enumerator[untyped, Array[untyped]] }"],
      "a Hash-narrowed value" => ["x.is_a?(Hash) ? { k: x } : nil", "(nil | { k: Hash[untyped, untyped] })"]
    }.each do |label, (body, expected)|
      it "elaborates the generics in a record value for #{label}" do
        path = write_fixture("lib/box.rb", "class Box\n  def g(x) = #{body}\nend\n")

        method = generator(paths: [path]).run.find { |c| c.method_name == :g }

        expect(method.rbs).to eq("def g: (untyped) -> #{expected}")
        expect(rbs_type_error(expected)).to be_nil
      end
    end

    # The boundary of #1891: an `untyped` only the inline reader synthesizes is no word of the author's, so it keeps
    # the strictest literal, while the same bodies under a `sig/`-authored `untyped` widen to bool and decline the
    # bare nil. ADR-93 synthesizes a member for every `def` in an rbs-inline file: an unannotated one (`u`, `un`)
    # reaches {#declared_untyped_candidate} through that virtual member, and a parameter-only `# @rbs x: Integer`
    # one (`c`, `n`) is written as its inline declaration, a `new-method`.
    it "keeps true and nil over a synthesized untyped and widens them over an authored one" do
      require "rigor-rbs-inline"
      Rigor::Plugin.register(Rigor::Plugin::RbsInline) unless Rigor::Plugin.registered_for("rbs-inline")

      write_fixture("sig/authored.rbs",
                    "class Authored\n  def c: (Integer x) -> untyped\n  def n: (Integer x) -> untyped\nend\n")
      inline = write_fixture("lib/inline.rb", <<~RUBY)
        class Inline
          # @rbs x: Integer
          def c(x) = true

          # @rbs x: Integer
          def n(x) = nil

          def u = true
          def un = nil
          def ut = [1, true]
        end
      RUBY
      authored = write_fixture("lib/authored.rb", "class Authored\n  def c(x) = true\n  def n(x) = nil\nend\n")

      candidates = generator(paths: [inline, authored], signature_paths: [File.join(tmpdir, "sig")],
                             plugins: [rbs_inline_plugin_entry]).run
      row = ->(klass, name) { candidates.find { |c| c.class_name == klass && c.method_name == name } }

      expect(row.call("Inline", :c).rbs).to eq("def c: (Integer x) -> true")
      expect(row.call("Inline", :n).rbs).to eq("def n: (Integer x) -> nil")
      expect(row.call("Inline", :u).rbs).to eq("def u: () -> true")
      expect(row.call("Inline", :un).rbs).to eq("def un: () -> nil")
      expect(row.call("Inline", :ut).rbs).to eq("def ut: () -> [1, true]")
      expect(row.call("Authored", :c).rbs).to eq("def c: (Integer x) -> (false | true)")
      expect(row.call("Authored", :n).classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end

    # Guard: the #1891 widening and decline apply over an authored `untyped` only; this passes with them removed.
    it "keeps the strictest carrier for true, false and nil when no `.rbs` declares the method" do
      path = write_fixture("lib/box.rb", "class Box\n  def t = true\n  def n = nil\nend\n")

      candidates = generator(paths: [path]).run

      expect(candidates.find { |c| c.method_name == :t }.rbs).to eq("def t: () -> true")
      expect(candidates.find { |c| c.method_name == :n }.rbs).to eq("def n: () -> nil")
    end

    # Only a covariant core generic's arguments widen (#1891): under an `in` parameter `Sink[Integer]` is no
    # supertype of the body's `Sink[1]`, so the declared type argument is proposed as it is.
    it "widens the arguments of a covariant generic and leaves a contravariant one's alone" do
      write_fixture("sig/box.rbs", <<~RBS)
        class Sink[in T]
        end
        class Box
          def mk_sink: () -> Sink[1]
          def mk_arr: () -> Array[1]
          def s: () -> untyped
          def a: () -> untyped
        end
      RBS
      path = write_fixture("lib/box.rb", "class Box\n  def s = mk_sink\n  def a = mk_arr\nend\n")

      candidates = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")]).run

      expect(candidates.find { |c| c.method_name == :s }.rbs).to eq("def s: () -> Sink[1]")
      expect(candidates.find { |c| c.method_name == :a }.rbs).to eq("def a: () -> Array[Integer]")
    end

    # Guard: a nested literal keeps its strictest carrier where no `.rbs` declares the method, as a top-level one does.
    it "keeps the literals inside a tuple and a record when no `.rbs` declares the method" do
      path = write_fixture("lib/box.rb", %(class Box\n  def t = [1, true]\n  def r = { a: "s" }\nend\n))

      candidates = generator(paths: [path]).run

      expect(candidates.find { |c| c.method_name == :t }.rbs).to eq("def t: () -> [1, true]")
      expect(candidates.find { |c| c.method_name == :r }.rbs).to eq(%(def r: () -> { a: "s" }))
    end

    # The tuple and record shapes stay; only the literals inside them widen (#1891).
    it "still proposes a tuple and a record shape over a declared `-> untyped`, as the new-method path does" do
      write_fixture("sig/box.rbs", "class Box\n  def t: () -> untyped\n  def r: () -> untyped\nend\n")
      path = write_fixture("lib/box.rb", <<~RUBY)
        class Box
          def t = [1, "a"]
          def r = { a: 1 }
        end
      RUBY

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      candidates = gen.run

      expect(candidates.map(&:classification).uniq).to eq([Rigor::SigGen::Classification::TIGHTER_RETURN])
      expect(candidates.find { |c| c.method_name == :t }.rbs).to eq("def t: () -> [Integer, String]")
      expect(candidates.find { |c| c.method_name == :r }.rbs).to eq("def r: () -> { a: Integer }")
    end

    it "still classifies a declared `void` equivalent — #836's carve-out is untouched by the untyped fix" do
      write_fixture("sig/box.rbs", "class Box\n  def load_factor: () -> void\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def load_factor\n    3.14\n  end\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :load_factor }

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
      expect(method.declared_return_rbs).to eq("void")
    end

    it "does NOT propose anything new when the declared return is a real, matching type" do
      # `rand(10)` is the corpus's unknown-Integer oracle: the body proves an ordinary `Integer` nominal, never
      # folded to a literal, so this exercises the `declared_rbs == inferred_rbs` equivalence rather than the
      # literal-decline guard a folded body would also hit.
      write_fixture("sig/box.rbs", "class Box\n  def count: (untyped) -> Integer\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def count(x)\n    rand(10)\n  end\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :count }

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
      expect(method.declared_return_rbs).to eq("Integer")
    end
  end

  # Issue #1436. A tighter return changes the return and nothing else. The proposal used to be rendered from
  # the `def`'s runtime shape like a new method, so `--overwrite` replaced a declared `(Integer x)` with
  # `(untyped)` and a declared `(?)` with `(*untyped)`. The CLI half — `--print`, `--diff`, JSON, `--check` and
  # `--write --overwrite` — is `spec/rigor/cli/sig_gen_command_declared_params_spec.rb`.
  describe "#run proposing a tighter return over a declared parameter list" do
    def candidate_for(rbs, ruby, method, owner: "C")
      write_fixture("sig/c.rbs", rbs)
      path = write_fixture("lib/c.rb", ruby)
      generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
        .run.find { |c| c.class_name == owner && c.method_name == method }
    end

    it "keeps every declared parameter kind, the block and the method's type parameters verbatim" do
      rbs = <<~RBS
        class C
          def k: [T] (Integer a, ?String b, *Symbol r, T t, key: Integer, ?opt: String, **untyped) ?{ (Integer) -> void } -> untyped
        end
      RBS
      method = candidate_for(rbs, "class C\n  def k(a, b = '', *r, t, key:, opt: '', **kw, &blk) = 1.0\nend\n", :k)

      expect(method.classification).to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
      expect(method.rbs).to eq(
        "def k: [T] (Integer a, ?String b, *Symbol r, T t, key: Integer, ?opt: String, **untyped) " \
        "?{ (Integer) -> void } -> Float"
      )
      expect(method.declared_rbs).to eq(
        "def k: [T] (Integer a, ?String b, *Symbol r, T t, key: Integer, ?opt: String, **untyped) " \
        "?{ (Integer) -> void } -> untyped"
      )
    end

    it "keeps a singleton method's declared parameters" do
      method = candidate_for("class C\n  def self.s: (String s) -> untyped\nend\n",
                             "class C\n  def self.s(s) = 1.0\nend\n", :s)

      expect([method.classification, method.rbs])
        .to eq([Rigor::SigGen::Classification::TIGHTER_RETURN, "def self.s: (String s) -> Float"])
    end

    # An ancestor's parameters describe the ancestor's `def`. The subclass's may take other arguments, and the
    # proposal is a new override on the subclass, so it is rendered from the subclass's own `def` (ADR-14
    # clause 2) — copying `(Integer x)` here would make `Sub.new.m(1, 2)` a wrong-arity call.
    it "renders a declaration only an ancestor carries from the subclass's own `def`" do
      rbs = <<~RBS
        class Base
          def m: (Integer x) -> Object
          def k: (Integer x) -> untyped
        end
        class Sub < Base
        end
      RBS
      ruby = <<~RUBY
        class Base
          def m(x) = Object.new
          def k(x) = x
        end
        class Sub < Base
          def m(x, y = 1, *rest, &blk) = 1.0
          def k(x, flag: false) = 1.0
        end
      RUBY
      m = candidate_for(rbs, ruby, :m, owner: "Sub")
      k = candidate_for(rbs, ruby, :k, owner: "Sub")

      expect([m.classification, m.rbs, m.declared_rbs]).to eq(
        [Rigor::SigGen::Classification::TIGHTER_RETURN,
         "def m: (untyped, ?untyped, *untyped) ?{ (*untyped) -> untyped } -> Float", nil]
      )
      expect(k.rbs).to eq("def k: (untyped, ?flag: untyped) -> Float")
    end

    it "keeps an overload's own annotation and the declaration's visibility" do
      rbs = "class C\n  def a: %a{pure} (Integer x) -> untyped\n  private def pv: (Integer x) -> untyped\nend\n"
      write_fixture("sig/c.rbs", rbs)
      path = write_fixture("lib/c.rb", "class C\n  def a(x) = 1.0\n\n  private\n\n  def pv(x) = 1.0\nend\n")
      config = Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge("paths" => [path], "signature_paths" => [File.join(tmpdir, "sig")])
      )
      candidates = described_class.new(configuration: config, paths: [path], include_private: true).run

      expect(candidates.select { |c| c.class_name == "C" }.map(&:rbs))
        .to eq(["def a: %a{pure} (Integer x) -> Float", "private def pv: (Integer x) -> Float"])
    end

    # The alias's parameters are the aliased method's, and the proposal would read as a rewrite of `m`'s line.
    it "declines a name the class's `sig/` declares only through an `alias`" do
      al = candidate_for("class C\n  def m: (Integer x) -> untyped\n  alias al m\nend\n",
                         "class C\n  def m(x) = 1.0\n  def al(x) = nil\nend\n", :al)

      expect([al.classification, al.rbs, al.declared_rbs]).to eq([Rigor::SigGen::Classification::EQUIVALENT, nil, nil])
    end

    # Declining is for an alias the class itself declares. One only an ancestor declares is an ordinary
    # ancestor declaration: the subclass's `def` is a new override, rendered from its own shape.
    it "proposes an override of an alias only an ancestor declares, instance and singleton alike" do
      rbs = <<~RBS
        class Base
          def m: (Integer x) -> untyped
          def self.sm: (Integer x) -> untyped
          alias bal m
          alias self.bsal self.sm
        end
        class Sub < Base
        end
      RBS
      ruby = <<~RUBY
        class Base
          def m(x) = nil
          def self.sm(x) = nil
        end
        class Sub < Base
          def bal(x, y = 1) = 1.0
          def self.bsal(x, y = 1) = 1.0
        end
      RUBY

      expect(candidate_for(rbs, ruby, :bal, owner: "Sub").rbs).to eq("def bal: (untyped, ?untyped) -> Float")
      expect(candidate_for(rbs, ruby, :bsal, owner: "Sub").rbs).to eq("def self.bsal: (untyped, ?untyped) -> Float")
    end

    # One body answers for every overload at once, so the inferred return cannot be assigned to any one of
    # them; the declaration stands, as it does for any narrowing the generator declines.
    it "declines an overloaded declaration rather than collapsing its overloads into one line" do
      rbs = "class C\n  def o: (Integer x) -> untyped\n      | (String x) -> untyped\n  " \
            "def p: (Integer x) -> Numeric\n      | (Float x) -> Numeric\nend\n"
      write_fixture("sig/c.rbs", rbs)
      path = write_fixture("lib/c.rb", "class C\n  def o(x) = nil\n  def p(x) = 1.0\nend\n")
      candidates = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")]).run

      expect(candidates.select { |c| %i[o p].include?(c.method_name) }.map { |c| [c.method_name, c.classification] })
        .to eq([[:o, Rigor::SigGen::Classification::EQUIVALENT], [:p, Rigor::SigGen::Classification::EQUIVALENT]])
    end

    it "does not list a declared typed `initialize` as a new method" do
      init = candidate_for("class C\n  def initialize: (Integer a) -> void\nend\n",
                           "class C\n  def initialize(a)\n    @a = a\n  end\nend\n", :initialize)

      expect([init.classification, init.rbs]).to eq([Rigor::SigGen::Classification::EQUIVALENT, nil])
    end

    it "does not list a declared untyped `(?)` `initialize` as a new method" do
      init = candidate_for("class C\n  def initialize: (?) -> void\nend\n",
                           "class C\n  def initialize(a, b = 1)\n    @a = a\n  end\nend\n", :initialize)

      expect(init.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end

    # The one case a declared constructor is still proposed: observations clear an `untyped` it declares,
    # which `--overwrite` applies (the writer's case 2).
    it "still proposes a declared `initialize` whose `untyped` an observation tightens" do
      write_fixture("sig/c.rbs", "class C\n  def initialize: (untyped a) -> void\nend\n")
      path = write_fixture("lib/c.rb", "class C\n  def initialize(a)\n    @a = a\n  end\nend\n")
      observations = {
        ["C", :initialize] => [
          Rigor::SigGen::ObservedCall.new(positional: [Rigor::Type::Combinator.nominal_of("String")])
        ]
      }
      config = Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge("paths" => [path], "signature_paths" => [File.join(tmpdir, "sig")])
      )
      init = described_class.new(configuration: config, paths: [path], observations: observations)
                            .run.find { |c| c.method_name == :initialize }

      expect([init.classification, init.rbs])
        .to eq([Rigor::SigGen::Classification::NEW_METHOD, "def initialize: (String) -> void"])
    end
  end

  # Issue #837. A declared nominal is the author's abstraction over the body; a literal that erases into it
  # is the implementation detail the abstraction hides. `Type::Top#describe` really does return `"top"`, but
  # `describe` is the surface every `Rigor::Type::*` class implements and every one of them declares
  # `String`, so pinning the literal would break the shared contract for one sibling.
  describe "#run when the body proves a literal and the declaration is wider" do
    it "classifies the method equivalent rather than pinning the literal onto the declared nominal" do
      write_fixture("sig/top.rbs", "class Top\n  def describe: () -> String\nend\n")
      path = write_fixture("lib/top.rb", "class Top\n  def describe\n    \"top\"\n  end\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :describe }

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
      expect(method.rbs).to be_nil
      expect(method.declared_return_rbs).to eq("String")
    end

    it "declines a UNION of literals too — the `Trinary#to_s` shape, where no single arm is the contract" do
      write_fixture("sig/mood.rbs", "class Mood\n  def to_s: () -> String\nend\n")
      src = "class Mood\n  def to_s\n    rand < 0.5 ? \"yes\" : \"no\"\n  end\nend\n"
      path = write_fixture("lib/mood.rb", src)

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :to_s }

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
      expect(method.inferred_return.erase_to_rbs).to eq(%("no" | "yes"))
    end

    it "declines against a declared `top`, which is where the translator lands a widened return" do
      write_fixture("sig/box.rbs", "class Box\n  def payload: () -> top\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def payload\n    \"x\"\n  end\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :payload }

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end

    it "leaves a declared union of literals to the union guard, which already refuses a narrower arm" do
      # No literal tightening over a declared union is reachable: dropping an arm is exactly what
      # `loses_declared_union_member?` refuses, so the two guards agree without overlapping.
      write_fixture("sig/box.rbs", "class Box\n  def status: () -> (\"high\" | \"low\")\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def status\n    \"high\"\n  end\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :status }

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
    end

    it "still emits the literal for a method NO declaration covers — ADR-5 clause 1 is untouched" do
      write_fixture("sig/top.rbs", "class Top\n  def other: () -> String\nend\n")
      path = write_fixture("lib/top.rb", "class Top\n  def describe\n    \"top\"\n  end\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :describe }

      expect(method.classification).to eq(Rigor::SigGen::Classification::NEW_METHOD)
      expect(method.rbs).to eq(%(def describe: () -> "top"))
    end
  end

  # Issue #836. A declared `void` is the author's statement that the return value is not part of the
  # contract, and nothing on the synthesis side can produce one: a type built from a body is always the type
  # of the body's last expression. `Inference::RbsTypeTranslator` maps RBS `void` to `top`, `Top` accepts
  # everything, so every `void` mutator whose body returns a typed value used to read as a tightening.
  describe "#run when the declaration returns `void`" do
    it "classifies the method equivalent and carries `void` itself as the declared spelling" do
      write_fixture("sig/box.rbs", "class Box\n  def load_factor: () -> void\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def load_factor\n    0.75\n  end\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :load_factor }

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
      expect(method.declared_return_rbs).to eq("void")
      expect(method.rbs).to be_nil
    end

    it "still proposes the same body's tightening when the declaration names a value type" do
      # The control for the example above: the decline is `void`'s doing, not the fixture's. The body proves
      # a `Float`, which #837 leaves proposable — a literal one would be declined for its own reason.
      write_fixture("sig/box.rbs", "class Box\n  def load_factor: () -> Numeric\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def load_factor\n    0.75\n  end\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :load_factor }

      expect(method.classification).to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
      expect(method.rbs).to eq("def load_factor: () -> Float")
    end

    it "declines the `void` mutator shape whose body's last expression is an ivar write" do
      write_fixture("sig/registry.rbs", "class Registry\n  def register: (untyped object) -> void\nend\n")
      src = "class Registry\n  def register(object)\n    @objects = [object]\n  end\nend\n"
      path = write_fixture("lib/registry.rb", src)

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :register }

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
      expect(method.declared_return_rbs).to eq("void")
    end

    it "declines when only ONE overload declares `void` — one proposal is rendered for the whole method" do
      write_fixture("sig/box.rbs", "class Box\n  def load_factor: () -> void\n               " \
                                   "| (untyped flag) -> Numeric\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def load_factor(flag = nil)\n    0.75\n  end\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      method = gen.run.find { |c| c.method_name == :load_factor }

      expect(method.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
      expect(method.declared_return_rbs).to eq("void")
    end

    it "keeps the row out of the JSON payload, so `--diff` and `--write` see no candidate" do
      write_fixture("sig/box.rbs", "class Box\n  def load_factor: () -> void\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def load_factor\n    0.75\n  end\nend\n")

      out = StringIO.new
      candidates = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")]).run
      Rigor::SigGen::Renderer.new(out: out).render(candidates: candidates, mode: :diff, format: "json",
                                                   selection: [])

      expect(JSON.parse(out.string).fetch("candidates").map { |c| c["method"] }).not_to include("load_factor")
    end

    it "leaves a declared `initialize` alone — sig-gen spells a constructor `-> void` unconditionally" do
      write_fixture("sig/box.rbs", "class Box\n  def initialize: (untyped size) -> void\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  def initialize(size)\n    @size = size\n  end\nend\n")

      gen = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")])
      init = gen.run.find { |c| c.method_name == :initialize }

      # Not a `new-method` since #1436: the class already declares its constructor.
      expect(init.classification).to eq(Rigor::SigGen::Classification::EQUIVALENT)
      expect(init.declared_return_rbs).to eq("void")
    end
  end

  describe "#run on singleton methods (slice 4)" do
    it "emits `def self.foo: ...` for `def self.foo` defs" do
      path = write_fixture("lib/holder.rb", "class Holder\n  def self.factory\n    \"hi\"\n  end\nend\n")

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :factory }

      expect(candidate.kind).to eq(:singleton)
      expect(candidate.rbs).to eq(%(def self.factory: () -> "hi"))
    end

    it "treats `class << self; def foo; end` defs as singleton" do
      path = write_fixture("lib/holder.rb", <<~RUBY)
        class Holder
          class << self
            def helper
              42
            end
          end
        end
      RUBY

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :helper }

      expect(candidate.kind).to eq(:singleton)
      expect(candidate.rbs).to eq("def self.helper: () -> 42")
    end
  end

  describe "#run on attr_* declarations (slice 4)" do
    it "emits a long-form reader candidate for attr_reader against the ivar's accumulated type" do
      path = write_fixture("lib/box.rb", <<~RUBY)
        class Box
          def initialize
            @name = "hi"
          end
          attr_reader :name
        end
      RUBY

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :name }

      expect(candidate.kind).to eq(:instance)
      expect(candidate.rbs).to eq(%(def name: () -> "hi"))
    end

    # Issue #541 — the writer stores whatever its caller passes, so the ivar reads untyped as it does behind a
    # hand-written `def count=(v) = @count = v`. The `0` alone once rendered `def count=: (0) -> 0`.
    it "skips attr_accessor whose ivar the writer leaves untyped" do
      path = write_fixture("lib/box.rb", <<~RUBY)
        class Box
          def initialize
            @count = 0
          end
          attr_accessor :count
        end
      RUBY

      candidates = generator(paths: [path]).run.select { |c| %i[count count=].include?(c.method_name) }

      expect(candidates.map { |c| [c.method_name, c.skip_reason] }).to contain_exactly(
        %i[count untyped_return],
        %i[count= untyped_return]
      )
    end

    # #1410 — a writer stores whatever its caller passes, so the observed constructor literal describes neither
    # side: both are skipped, as a hand-written setter is, rather than rendered as `(0) -> 0` / `() -> 0`.
    it "skips the reader and writer of an attr_accessor despite initialize-param observations" do
      path = write_fixture("lib/box.rb", <<~RUBY)
        class Box
          def initialize(count)
            @count = count
          end
          attr_accessor :count
        end
      RUBY
      observations = { ["Box", :initialize] => [[Rigor::Type::Combinator.constant_of(0)]] }

      config = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS)
      candidates = described_class.new(configuration: config, paths: [path], observations: observations)
                                  .run.select { |c| %i[count count=].include?(c.method_name) }

      expect(candidates.map { |c| [c.method_name, c.skip_reason] }).to contain_exactly(
        %i[count untyped_return],
        %i[count= untyped_return]
      )
    end

    it "skips attr_* whose ivar has no accumulated write (no known type)" do
      path = write_fixture("lib/box.rb", "class Box\n  attr_reader :empty_ivar\nend\n")

      candidate = generator(paths: [path]).run.find { |c| c.method_name == :empty_ivar }

      expect(candidate.classification).to eq(Rigor::SigGen::Classification::SKIPPED)
      expect(candidate.skip_reason).to eq(:untyped_return)
    end
  end

  # #1406 — the declared ivar type serves checking only: sig-gen does not read `attr_reader x: Integer` back as the
  # inferred type of a reader of `@x`, which would make the row count as generated only because it is declared.
  describe "#run over an ivar the RBS declares (#1406)" do
    it "proposes what the writes say, not the declaration" do
      write_fixture("sig/box.rbs", "class Box\n  attr_reader x: Integer\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  attr_reader :x\n  def initialize = @x = \"zero\"\n  " \
                                         "def label = @x\nend\n")

      candidates = generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")]).run
      candidate = candidates.find { |c| c.method_name == :label }

      expect(candidate.rbs).to eq(%(def label: () -> "zero"))
    end
  end

  # #1154 — the census types `@x = x` with the declared parameter type, so the reader over it is no longer skipped.
  describe "#run on an attr_reader over an ivar a declared constructor parameter assigns (#1154)" do
    def reader_rbs(rbs, extra_write = "")
      write_fixture("sig/box.rbs", rbs)
      path = write_fixture("lib/box.rb", <<~RUBY)
        class Box
          attr_reader :x

          def initialize(x)
            @x = x
          end
          #{extra_write}
        end
      RUBY
      generator(paths: [path], signature_paths: [File.join(tmpdir, "sig")]).run.find { |c| c.method_name == :x }
    end

    it "generates the declared parameter type" do
      expect(reader_rbs("class Box\n  def initialize: (String x) -> void\nend\n").rbs).to eq("def x: () -> String")
    end

    it "joins a nil a second write stores" do
      candidate = reader_rbs("class Box\n  def initialize: (String x) -> void\nend\n", "def reset = @x = nil")

      expect(candidate.rbs).to eq("def x: () -> (String | nil)")
    end

    it "skips the reader when another file writes the ivar from outside" do
      write_fixture("sig/box.rbs", "class Box\n  def initialize: (String x) -> void\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  attr_reader :x\n\n  def initialize(x)\n    @x = x\n  end\nend\n")
      poke = write_fixture("lib/poke.rb", "def poke(o) = o.instance_variable_set(:@x, 2)\n")

      candidates = generator(paths: [path, poke], signature_paths: [File.join(tmpdir, "sig")]).run
      candidate = candidates.find { |c| c.method_name == :x }

      expect(candidate.skip_reason).to eq(:untyped_return)
    end

    it "skips the reader when a file outside the requested paths writes the ivar too" do
      write_fixture("sig/box.rbs", "class Box\n  def initialize: (String x) -> void\nend\n")
      path = write_fixture("lib/box.rb", "class Box\n  attr_reader :x\n\n  def initialize(x)\n    @x = x\n  end\nend\n")
      write_fixture("lib/box_reset.rb", "class Box\n  def reset(v) = @x = v\nend\n")
      configuration = Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge("paths" => [File.join(tmpdir, "lib")],
                                             "signature_paths" => [File.join(tmpdir, "sig")])
      )

      candidates = described_class.new(configuration: configuration, paths: [path]).run
      candidate = candidates.find { |c| c.method_name == :x }

      expect(candidate.skip_reason).to eq(:untyped_return)
    end

    it "still skips the reader when a second write is untyped" do
      candidate = reader_rbs("class Box\n  def initialize: (String x) -> void\nend\n", "def set(v) = @x = v")

      expect(candidate.skip_reason).to eq(:untyped_return)
    end
  end

  describe "#run with observations (--params=observed)" do
    it "renders observed argument types when an observation matches the method's required arity" do
      path = write_fixture("lib/box.rb", "class Box\n  def greet(name)\n    \"hi\"\n  end\nend\n")
      type = Rigor::Type::Combinator.constant_of("Alice")
      observations = { ["Box", :greet] => [[type], [Rigor::Type::Combinator.constant_of("Bob")]] }

      config = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS)
      candidate = described_class.new(configuration: config, paths: [path], observations: observations)
                                 .run.find { |c| c.method_name == :greet }

      expect(candidate.rbs).to eq(%(def greet: (String) -> "hi"))
    end

    it "falls back to untyped when no observation matches the method's required arity" do
      path = write_fixture("lib/box.rb", "class Box\n  def add(a, b)\n    \"x\"\n  end\nend\n")
      type = Rigor::Type::Combinator.constant_of(42)
      observations = { ["Box", :add] => [[type]] }

      config = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS)
      candidate = described_class.new(configuration: config, paths: [path], observations: observations)
                                 .run.find { |c| c.method_name == :add }

      expect(candidate.rbs).to eq(%(def add: (untyped, untyped) -> "x"))
    end

    it "unions the classes of distinct literal observations (#2254)" do
      path = write_fixture("lib/box.rb", "class Box\n  def m(x)\n    \"r\"\n  end\nend\n")
      observations = {
        ["Box", :m] => [
          [Rigor::Type::Combinator.constant_of("a")],
          [Rigor::Type::Combinator.constant_of(1)]
        ]
      }

      config = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS)
      candidate = described_class.new(configuration: config, paths: [path], observations: observations)
                                 .run.find { |c| c.method_name == :m }

      expect(candidate.rbs).to eq(%(def m: (Integer | String) -> "r"))
    end

    it "renders multiple observed positional params comma-joined, each unioned independently" do
      path = write_fixture("lib/box.rb", "class Box\n  def add(a, b)\n    \"x\"\n  end\nend\n")
      observations = {
        ["Box", :add] => [
          [Rigor::Type::Combinator.constant_of(1), Rigor::Type::Combinator.constant_of("y")],
          [Rigor::Type::Combinator.constant_of(2), Rigor::Type::Combinator.constant_of("z")]
        ]
      }

      config = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS)
      candidate = described_class.new(configuration: config, paths: [path], observations: observations)
                                 .run.find { |c| c.method_name == :add }

      expect(candidate.rbs).to eq(%(def add: (Integer, String) -> "x"))
    end

    # attr_reader + initialize-param observations
    #
    # When `--params=observed` is active and the observation scan sees `Person.new("Alice")`, the observed String type
    # flows through the ivar pre-pass fallback so that `attr_reader :name` can emit a concrete return type even though
    # the ivar pre-pass itself only sees `@name = name` with an untyped `name` parameter.
    it "resolves attr_reader type from initialize positional-param observations" do
      path = write_fixture("lib/person.rb", <<~RUBY)
        class Person
          def initialize(name)
            @name = name
          end
          attr_reader :name
        end
      RUBY

      observations = {
        ["Person", :initialize] => [
          [Rigor::Type::Combinator.constant_of("Alice")],
          [Rigor::Type::Combinator.constant_of("Bob")]
        ]
      }

      config = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS)
      candidate = described_class.new(configuration: config, paths: [path], observations: observations)
                                 .run.find { |c| c.method_name == :name }

      expect(candidate.classification).to eq(Rigor::SigGen::Classification::NEW_METHOD)
      expect(candidate.rbs).to eq(%(def name: () -> ("Alice" | "Bob")))
    end

    it "resolves attr_reader type from initialize keyword-param observations" do
      path = write_fixture("lib/point.rb", <<~RUBY)
        class Point
          def initialize(x:, y:)
            @x = x
            @y = y
          end
          attr_reader :x, :y
        end
      RUBY

      t_int  = Rigor::Type::Combinator.constant_of(0)
      t_str  = Rigor::Type::Combinator.constant_of("origin")
      obs    = Rigor::SigGen::ObservedCall.new(keyword: { x: t_int, y: t_str })
      observations = { ["Point", :initialize] => [obs] }

      config = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS)
      candidates = described_class.new(configuration: config, paths: [path], observations: observations)
                                  .run.select { |c| %i[x y].include?(c.method_name) }
                                  .to_h { |c| [c.method_name, c.rbs] }

      expect(candidates[:x]).to eq("def x: () -> 0")
      expect(candidates[:y]).to eq(%(def y: () -> "origin"))
    end

    it "falls back to skipped when no observations exist for initialize" do
      path = write_fixture("lib/empty.rb", <<~RUBY)
        class Widget
          def initialize(label)
            @label = label
          end
          attr_reader :label
        end
      RUBY

      # observations for a different class — Widget gets nothing
      observations = { ["Other", :initialize] => [[Rigor::Type::Combinator.constant_of("x")]] }

      config = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS)
      candidate = described_class.new(configuration: config, paths: [path], observations: observations)
                                 .run.find { |c| c.method_name == :label }

      expect(candidate.classification).to eq(Rigor::SigGen::Classification::SKIPPED)
      expect(candidate.skip_reason).to eq(:untyped_return)
    end
  end

  describe "#run output shape" do
    it "produces MethodCandidate records that round-trip through #to_h" do
      path = write_fixture("lib/round_trip.rb", "class RoundTrip\n  def m\n    \"x\"\n  end\nend\n")

      hash = generator(paths: [path]).run.first.to_h

      expect(hash).to include(
        file: path, class: "RoundTrip", method: "m", kind: "instance",
        classification: "new_method", rbs: %(def m: () -> "x")
      )
    end
  end

  # The output-validity guard. Both bugs that motivated it are fixed, so the trigger is stubbed at the render
  # step: what is pinned is the POLICY — an unparseable line never leaves the generator, it is demoted to a
  # skip and recorded as a Rigor defect. Emitting it would poison the consumer's whole file.
  describe "unparseable rendered RBS (SigGen::RbsValidity guard)" do
    it "demotes the method to :skipped and records it instead of emitting it" do
      path = write_fixture("lib/widget.rb", "class Widget\n  def n\n    42\n  end\nend\n")
      gen = generator(paths: [path])
      allow(gen).to receive(:render_rbs_line).and_return("def n: () -> { data-contrast: Integer }")

      candidate = gen.run.find { |c| c.method_name == :n }

      expect(candidate.classification).to eq(Rigor::SigGen::Classification::SKIPPED)
      expect(candidate.skip_reason).to eq(:unrenderable_rbs)
      expect(candidate.rbs).to be_nil

      expect(gen.unrenderable.size).to eq(1)
      recorded = gen.unrenderable.first
      expect(recorded.method_name).to eq(:n)
      expect(recorded.class_name).to eq("Widget")
      expect(recorded.error).to include("record key")
    end

    it "leaves a healthy run's record empty" do
      path = write_fixture("lib/widget.rb", "class Widget\n  def n\n    42\n  end\nend\n")
      gen = generator(paths: [path])
      expect(gen.run.map(&:method_name)).to include(:n)
      expect(gen.unrenderable).to be_empty
    end
  end

  # Issue #735 — a generated declaration whose superclass the RBS environment cannot resolve is worse than
  # no declaration at all: `RBS::NoSuperclassFoundError` collapses the class on the next run, so every call
  # into it reads `Dynamic[top]`. On redmine, `class Principal < ApplicationRecord` collapsed 98 classes.
  describe "#run with an unresolvable superclass" do
    def skipped_for(candidates, reason)
      candidates.select { |c| c.skip_reason == reason }.map(&:class_name).uniq.sort
    end

    it "skips the class, records why, and leaves an unrelated class emittable" do
      path = write_fixture("lib/x.rb", <<~RUBY)
        class Widget < UnknownBase
          def price = 100
        end
        class Plain
          def ok = "s"
        end
      RUBY

      gen = generator(paths: [path])
      candidates = gen.run

      expect(skipped_for(candidates, :unresolvable_superclass)).to eq(["Widget"])
      expect(gen.unresolvable_superclasses).to eq({ "Widget" => "UnknownBase" })
      # The must-still-emit half: the gate is per class, not a bail-out for the file.
      emitted = candidates.select { |c| c.classification == Rigor::SigGen::Classification::NEW_METHOD }
      expect(emitted.map(&:class_name)).to eq(["Plain"])
    end

    it "skips a class nested under the unresolvable one" do
      # `Widget::Helper` is emitted INSIDE `class Widget < UnknownBase`, so keeping it would write the
      # unresolvable header anyway — the wrapper is not a candidate of its own.
      path = write_fixture("lib/x.rb", <<~RUBY)
        class Widget < UnknownBase
          def price = 100
        end
        module Widget::Helper
          def help = :h
        end
      RUBY

      candidates = generator(paths: [path]).run

      expect(skipped_for(candidates, :unresolvable_superclass)).to eq(["Widget", "Widget::Helper"])
    end

    it "keeps a class whose superclass this run emits" do
      # The chain terminates in `Record`, which has no superclass of its own and IS declared by this run —
      # so the next run will know it. Without the emitted-class set every project subclass was skipped.
      path = write_fixture("lib/x.rb", <<~RUBY)
        class Record
          def rec = 1
        end
        class Admin::Record < Record
          def adm = 2
        end
      RUBY

      candidates = generator(paths: [path]).run

      expect(skipped_for(candidates, :unresolvable_superclass)).to be_empty
      expect(candidates.map(&:class_name).uniq.sort).to eq(["Admin::Record", "Record"])
    end

    it "writes a generic superclass with its type arguments" do
      # `class Entries < Array` yields `RBS::InvalidTypeApplicationError: ::Array expects parameters
      # [unchecked out E], but given args []` — a build failure for the same class, by another route.
      # redmine subclasses `Array` five times.
      path = write_fixture("lib/x.rb", "class Entries < Array
  def latest = 42
end
")

      candidates = generator(paths: [path]).run

      expect(candidates.first.class_superclasses).to eq({ "Entries" => "Array[untyped]" })
      expect(candidates.first.skip_reason).to be_nil
    end
  end

  # Issue #722 residue 3 — sig-gen FLATTENS a nested declaration into a compact header, and RBS resolves a
  # compact header's superclass at the top level. The source token therefore stops meaning what it meant:
  # `module Admin; class Record2 < Record` written out as `class Admin::Record2 < Record` re-points at
  # `::Record` where Ruby (and the checker, on the same tree) resolves `Admin::Record`.
  describe "#run resolving a superclass written under a nesting" do
    def superclass_of(candidates, class_name)
      candidates.filter_map { |c| c.class_superclasses[class_name] }.uniq.first
    end

    it "qualifies a superclass the nesting resolves, across files" do
      write_fixture("lib/m.rb", <<~RUBY)
        class Record
          def rec = 1
        end
        class Admin::Record < Record
          def adm = 2
        end
      RUBY
      write_fixture("lib/m2.rb", <<~RUBY)
        module Admin
          class Record2 < Record
            def two = 3
          end
        end
      RUBY

      candidates = generator(paths: [File.join(tmpdir, "lib")]).run

      # MRI: `Admin::Record2.superclass == Admin::Record`, and `Admin::Record2.new.rec` still reaches
      # `Record#rec` through it.
      expect(superclass_of(candidates, "Admin::Record2")).to eq("Admin::Record")
      # The compact header at the top level keeps the bare token: its nesting is empty, so Ruby means
      # `::Record` there and so does RBS.
      expect(superclass_of(candidates, "Admin::Record")).to eq("Record")
    end

    it "leaves a token the nesting does not resolve alone" do
      # Must-not-rewrite: `Admin::Base` does not exist, so `Base` means the top-level one and the emitted
      # spelling is already right. A pass that qualified every token by its nesting would break this.
      write_fixture("lib/m.rb", <<~RUBY)
        class Base
          def top = 1
        end
        module Admin
          class Widget < Base
            def w = 2
          end
        end
      RUBY

      candidates = generator(paths: [File.join(tmpdir, "lib")]).run

      expect(superclass_of(candidates, "Admin::Widget")).to eq("Base")
    end
  end

  # Issue #744 — RBS resolves an undeclared subclass method through its ancestors, so a precise return
  # written for a base class becomes the answer for a subclass that overrides it. redmine's
  # `FieldFormat::Base#target_class` honestly returns `nil`, `RecordList#target_class` overrides it with a
  # lookup sig-gen could not type, and the emitted `-> nil` produced four `undefined method … for nil` on
  # the subclass's own working code.
  describe "#run with a base method a subclass overrides" do
    def emitted(candidates)
      candidates.select { |c| Rigor::SigGen::Classification::EMITTABLE.include?(c.classification) }
                .map { |c| [c.class_name, c.method_name] }
    end

    it "skips the base method when the override is not emitted" do
      path = write_fixture("lib/fmt.rb", <<~RUBY)
        class Base
          def target_class = nil
          def label = "base"
        end
        class RecordList < Base
          def target_class
            @cache ||= compute_something
          end
        end
      RUBY

      candidates = generator(paths: [path]).run

      # `label` is untouched: the declaration is only dangerous when it is the only one.
      expect(emitted(candidates)).to eq([["Base", :label]])
      skipped = candidates.select { |c| c.skip_reason == :overridden_by_unsigned_subclass }
      expect(skipped.map { |c| [c.class_name, c.method_name] }).to eq([["Base", :target_class]])
    end

    it "keeps the base method when the override is emitted too" do
      # Both declarations exist, so the subclass's own answer wins on its own receiver and nothing is
      # inherited that does not describe it.
      path = write_fixture("lib/fmt.rb", <<~RUBY)
        class Base
          def target_class = nil
        end
        class RecordList < Base
          def target_class = "Issue"
        end
      RUBY

      candidates = generator(paths: [path]).run

      expect(emitted(candidates)).to contain_exactly(["Base", :target_class], ["RecordList", :target_class])
    end

    it "keeps a method nothing overrides" do
      path = write_fixture("lib/fmt.rb", <<~RUBY)
        class Base
          def target_class = nil
        end
        class RecordList < Base
          def other
            @cache ||= compute_something
          end
        end
      RUBY

      candidates = generator(paths: [path]).run

      expect(emitted(candidates)).to eq([["Base", :target_class]])
    end
  end

  # Issue #821 — the generator built its environment with `libraries:` / `signature_paths:` only, so a
  # superclass declared by an installed `rbs collection` (or by the bundle's per-gem `sig/`, or by a plugin)
  # was invisible to it while `rigor check` on the same config resolved it. The #735 skip guard above then
  # declined every class descending from one — on a Rails project, every model, with printed advice
  # ("run `rbs collection install`") that had already been followed.
  describe "#run against a superclass only the rbs collection declares" do
    def install_collection(gem_name, version, rbs)
      gem_dir = File.join(tmpdir, ".gem_rbs_collection", gem_name, version)
      FileUtils.mkdir_p(gem_dir)
      File.write(File.join(gem_dir, "#{gem_name}.rbs"), rbs)
      lockfile = File.join(tmpdir, "rbs_collection.lock.yaml")
      File.write(lockfile, <<~YAML)
        ---
        path: ".gem_rbs_collection"
        gems:
        - name: #{gem_name}
          version: '#{version}'
          source:
            type: git
            name: ruby/gem_rbs_collection
            remote: https://github.com/ruby/gem_rbs_collection.git
            revision: abc
            repo_dir: gems
        gemfile_lock_path: Gemfile.lock
      YAML
      lockfile
    end

    def collection_generator(paths:, lockfile:)
      configuration = Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge(
          "paths" => paths,
          "rbs_collection" => { "lockfile" => lockfile, "auto_detect" => false }
        )
      )
      described_class.new(configuration: configuration, paths: paths)
    end

    it "emits the subclass instead of skipping it" do
      lockfile = install_collection("legacybase", "1.0", "class LegacyBase\nend\n")
      path = write_fixture("lib/widget.rb", <<~RUBY)
        class Widget < LegacyBase
          def price = 100
        end
      RUBY

      gen = collection_generator(paths: [path], lockfile: lockfile)
      candidates = gen.run

      expect(gen.unresolvable_superclasses).to eq({})
      emitted = candidates.select { |c| c.classification == Rigor::SigGen::Classification::NEW_METHOD }
      expect(emitted.map { |c| [c.class_name, c.method_name] }).to eq([["Widget", :price]])
    end

    it "builds the environment from the configuration's dependency-discovery inputs" do
      # The regression guard proper: the keyword set, not just its effect. `rigor check` reads these five
      # axes off the same configuration (`ProjectEnvironment.dependency_discovery_options`); a generator that
      # passes fewer decides what it may emit against a smaller type universe than the run that consumes it.
      lockfile = install_collection("legacybase", "1.0", "class LegacyBase\nend\n")
      path = write_fixture("lib/widget.rb", "class Widget\n  def price = 100\nend\n")
      captured = nil
      allow(Rigor::Environment).to receive(:for_project).and_wrap_original do |original, **kwargs|
        captured ||= kwargs
        original.call(**kwargs)
      end

      collection_generator(paths: [path], lockfile: lockfile).run

      expect(captured).to include(
        rbs_collection_lockfile: lockfile, rbs_collection_auto_detect: false,
        bundler_bundle_path: nil, bundler_auto_detect: true, bundler_lockfile: nil
      )
      expect(captured[:source_files]).to eq([path])
    end
  end

  # Issue #3035 — a file `require`d only under `RUBY_ENGINE` / `RUBY_PLATFORM` / `defined?(…)` is not
  # an ordinary definition: stackprof's `truffleruby.rb` re-implements `StackProf.run` / `.results` as
  # raising stubs for an engine MRI never loads, and sig-gen proposed `-> bot` for the C extension's
  # real methods.
  describe "#run on a file required only under a platform guard (#3035)" do
    it "skips the `bot` a raising stub under a RUBY_ENGINE guard would propose" do
      entry = write_fixture("lib/backend.rb", <<~RUBY)
        if RUBY_ENGINE == "truffleruby"
          require_relative "backend/truffleruby"
        end
      RUBY
      stub_file = write_fixture("lib/backend/truffleruby.rb", <<~RUBY)
        module Backend
          class << self
            def run
              raise "unsupported engine"
            end
          end
        end
      RUBY

      candidates = generator(paths: [entry, stub_file]).run
      run = candidates.find { |c| c.method_name == :run }

      expect(run.classification).to eq(Rigor::SigGen::Classification::SKIPPED)
      expect(run.skip_reason).to eq(:platform_guarded)
      expect(run.to_h[:skip_reason]).to eq("sig.skipped.platform-guarded")
    end

    it "skips the same stub when the require sits under `defined?`" do
      entry = write_fixture("lib/backend.rb", <<~RUBY)
        require_relative "backend/truffleruby" if defined?(TruffleRuby)
      RUBY
      stub_file = write_fixture("lib/backend/truffleruby.rb", <<~RUBY)
        module Backend
          def self.run = raise("unsupported engine")
        end
      RUBY

      candidates = generator(paths: [entry, stub_file]).run
      run = candidates.find { |c| c.method_name == :run }

      expect(run.classification).to eq(Rigor::SigGen::Classification::SKIPPED)
      expect(run.skip_reason).to eq(:platform_guarded)
    end

    it "skips the stub when the guard is a compound `&&` that also reads RUBY_VERSION" do
      entry = write_fixture("lib/backend.rb", <<~RUBY)
        if RUBY_ENGINE == "truffleruby" && RUBY_VERSION >= "3.0"
          require_relative "backend/truffleruby"
        end
      RUBY
      stub_file = write_fixture("lib/backend/truffleruby.rb", <<~RUBY)
        module Backend
          def self.run = raise("unsupported engine")
        end
      RUBY

      candidates = generator(paths: [entry, stub_file]).run
      run = candidates.find { |c| c.method_name == :run }

      expect(run.classification).to eq(Rigor::SigGen::Classification::SKIPPED)
      expect(run.skip_reason).to eq(:platform_guarded)
    end

    it "skips the stub when the guard's other `||` operand reads ENV" do
      entry = write_fixture("lib/backend.rb", <<~RUBY)
        require_relative "backend/truffleruby" if RUBY_ENGINE == "truffleruby" || ENV["FORCE_STUB"]
      RUBY
      stub_file = write_fixture("lib/backend/truffleruby.rb", <<~RUBY)
        module Backend
          def self.run = raise("unsupported engine")
        end
      RUBY

      candidates = generator(paths: [entry, stub_file]).run
      run = candidates.find { |c| c.method_name == :run }

      expect(run.classification).to eq(Rigor::SigGen::Classification::SKIPPED)
      expect(run.skip_reason).to eq(:platform_guarded)
    end

    it "shelters a class the guard withheld whole, so a subclass keeps its proposal" do
      entry = write_fixture("lib/backend.rb", <<~RUBY)
        if RUBY_ENGINE == "truffleruby"
          require_relative "backend/truffleruby"
        end
      RUBY
      stub_file = write_fixture("lib/backend/truffleruby.rb", <<~RUBY)
        class Backend
          def self.run = raise("unsupported engine")
        end
      RUBY
      sub = write_fixture("lib/sub.rb", <<~RUBY)
        class Sub < Backend
          def size = 3
        end
      RUBY

      candidates = generator(paths: [entry, stub_file, sub]).run
      size = candidates.find { |c| c.class_name == "Sub" && c.method_name == :size }
      run = candidates.find { |c| c.class_name == "Backend" && c.method_name == :run }

      expect(run.skip_reason).to eq(:platform_guarded)
      expect(Rigor::SigGen::Classification::EMITTABLE).to include(size.classification)
      expect(size.class_shells).to include("Backend")
    end

    it "yields a method another file also provides to that file's proposal" do
      entry = write_fixture("lib/prof.rb", <<~RUBY)
        if RUBY_PLATFORM =~ /jruby/
          require_relative "prof/jruby"
        end

        module Prof
          def self.run = "main"
        end
      RUBY
      fallback = write_fixture("lib/prof/jruby.rb", <<~RUBY)
        module Prof
          def self.run = "jruby"
        end
      RUBY

      candidates = generator(paths: [entry, fallback]).run
      by_path = candidates.select { |c| c.method_name == :run }.to_h { |c| [c.path, c] }

      expect(by_path[fallback].classification).to eq(Rigor::SigGen::Classification::SKIPPED)
      expect(by_path[fallback].skip_reason).to eq(:platform_guarded)
      expect(Rigor::SigGen::Classification::EMITTABLE).to include(by_path[entry].classification)
    end

    it "still proposes `bot` for a raising method an unguarded require reaches" do
      entry = write_fixture("lib/backend.rb", <<~RUBY)
        require_relative "backend/plain"
      RUBY
      plain = write_fixture("lib/backend/plain.rb", <<~RUBY)
        module Backend
          def self.run = raise("boom")
        end
      RUBY

      candidates = generator(paths: [entry, plain]).run
      run = candidates.find { |c| c.method_name == :run }

      expect(Rigor::SigGen::Classification::EMITTABLE).to include(run.classification)
      expect(run.rbs).to include("-> bot")
    end

    it "reads a file a guarded AND an unguarded require both reach as ordinary" do
      guarded = write_fixture("lib/entry_a.rb", <<~RUBY)
        require_relative "shared" if RUBY_ENGINE == "truffleruby"
      RUBY
      unguarded = write_fixture("lib/entry_b.rb", <<~RUBY)
        require_relative "shared"
      RUBY
      shared = write_fixture("lib/shared.rb", <<~RUBY)
        module Shared
          def self.run = raise("boom")
        end
      RUBY

      candidates = generator(paths: [guarded, unguarded, shared]).run
      run = candidates.find { |c| c.method_name == :run }

      expect(Rigor::SigGen::Classification::EMITTABLE).to include(run.classification)
    end
  end
end
