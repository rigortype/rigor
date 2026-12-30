# frozen_string_literal: true

# Integration spec for `plugins/rigor-sorbet/`. Slice 1 of ADR-11: ingests Sorbet `sig { ... }` blocks and
# contributes the parsed return type at every call site.

require "spec_helper"

SORBET_PLUGIN_LIB = File.expand_path("../../../plugins/rigor-sorbet/lib", __dir__)
$LOAD_PATH.unshift(SORBET_PLUGIN_LIB) unless $LOAD_PATH.include?(SORBET_PLUGIN_LIB)
require "rigor-sorbet"

# Stub stamp every demo source uses — `sorbet-runtime` is not loaded in the test environment, so the spec
# defines `sig` / `T::Sig` as no-ops at runtime. The plugin only reads the syntactic shape; the runtime gem is
# independent.
SIG_STUB = <<~RUBY
  module T
    module Sig
      def sig(*, &) = nil
    end
  end
RUBY

RSpec.describe "plugins/rigor-sorbet" do
  before { Rigor::Plugin.unregister! }
  after { Rigor::Plugin.unregister! }

  let(:plugin_class) { Rigor::Plugin::Sorbet }

  # Opt into the shared per-process `Cache::Store`. This file has 48 `run_plugin` examples and the warm-cache
  # savings dominate the cache I/O overhead: spec wall time drops 13.1 s → 3.9 s isolated (≈3× faster). Other
  # plugin specs with fewer examples (typically 4–11) see net-neutral or net-negative parallel-mode behaviour
  # from the shared cache because the cache I/O overhead exceeds the per-call env build savings; the
  # shared-cache default in `plugin_helpers` stays opt-in for that reason.
  let(:default_run_plugin_cache_store) { :shared }

  describe "method signature contributions (slice 1)" do
    it "narrows a chained call's receiver to the sig'd return type" do
      source = <<~RUBY
        #{SIG_STUB}
        class Slug
          extend T::Sig
          sig { returns(Integer) }
          def self.default_length; 32; end
        end
        # `.default_length.even?` resolves only when the catalog
        # contributes `Integer` for the singleton call.
        Slug.default_length.even?
      RUBY

      result = run_plugin(source: source)
      undefined_method = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(undefined_method).to be_empty
    end

    it "contributes the return type for instance-side calls when the receiver is Nominal" do
      source = <<~RUBY
        #{SIG_STUB}
        class Slug
          extend T::Sig
          sig { params(name: String).returns(String) }
          def normalise(name); name; end
        end
        slug = Slug.new
        slug.normalise("Alice").upcase
      RUBY

      result = run_plugin(source: source)
      expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
    end

    it "leaves an unrecognised method without a sig untyped, raising no plugin diagnostic" do
      source = <<~RUBY
        #{SIG_STUB}
        class Slug
          extend T::Sig
          sig { returns(Integer) }
          def self.default_length; 32; end
          def self.no_sig_method; "hi"; end
        end
        Slug.no_sig_method
      RUBY

      diags = plugin_diagnostics(run_plugin(source: source))
      expect(diags).to be_empty
    end
  end

  describe "parse-error diagnostics" do
    it "warns when a sig has no `.returns(...)` or `.void` terminus" do
      source = <<~RUBY
        #{SIG_STUB}
        class Adder
          extend T::Sig
          sig { params(a: Integer, b: Integer) }
          def add(a, b); a + b; end
        end
      RUBY

      diags = plugin_diagnostics(run_plugin(source: source))
      expect(diags.size).to eq(1)
      expect(diags.first.rule).to eq("parse-error")
      expect(diags.first.severity).to eq(:warning)
      expect(diags.first.message).to include("returns")
    end

    it "warns when a sig is not immediately followed by a method definition" do
      source = <<~RUBY
        #{SIG_STUB}
        class Stranded
          extend T::Sig
          sig { returns(Integer) }
          puts "stranded"
          def call; 1; end
        end
      RUBY

      diags = plugin_diagnostics(run_plugin(source: source))
      expect(diags.size).to eq(1)
      expect(diags.first.message).to include("immediately followed by")
    end

    it "warns when two sigs are stacked back-to-back" do
      source = <<~RUBY
        #{SIG_STUB}
        class Doubled
          extend T::Sig
          sig { returns(String) }
          sig { returns(Integer) }
          def call; 1; end
        end
      RUBY

      diags = plugin_diagnostics(run_plugin(source: source))
      expect(diags.size).to eq(1)
      expect(diags.first.message).to include("Two `sig` blocks")
    end
  end

  # A `sig { returns(T) }` above an `attr_reader` / `attr_writer` / `attr_accessor` types the generated
  # accessor — a first-class Sorbet idiom (dependabot-core uses it pervasively). It must NOT warn as a dangling
  # sig, and SHOULD contribute the accessor's type at call sites.
  describe "attribute-accessor sigs" do
    it "does not warn when a sig precedes an attr_reader" do
      source = <<~RUBY
        #{SIG_STUB}
        class User
          extend T::Sig
          sig { returns(String) }
          attr_reader :name
        end
      RUBY

      diags = plugin_diagnostics(run_plugin(source: source))
      expect(diags.select { |d| d.rule == "parse-error" }).to be_empty
    end

    it "contributes the reader's return type so a typo'd chain is caught" do
      source = <<~RUBY
        # typed: true
        #{SIG_STUB}
        class User
          extend T::Sig
          sig { returns(String) }
          attr_reader :name
        end
        User.new.name.no_such_string_method
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(a_string_matching(/no_such_string_method.*for String/))
    end

    it "types both the reader and writer for attr_accessor" do
      source = <<~RUBY
        # typed: true
        #{SIG_STUB}
        class User
          extend T::Sig
          sig { returns(Integer) }
          attr_accessor :age
        end
        User.new.age.no_such_int_method
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(a_string_matching(/no_such_int_method.*for Integer/))
    end

    it "types every name in a multi-name attr_reader" do
      source = <<~RUBY
        # typed: true
        #{SIG_STUB}
        class Point
          extend T::Sig
          sig { returns(Integer) }
          attr_reader :x, :y
        end
        Point.new.y.no_such_int_method
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(a_string_matching(/no_such_int_method.*for Integer/))
    end
  end

  # A `sig { ... }` above a visibility-wrapped def — `private def foo`, `private_class_method def self.bar`,
  # `module_function def baz` — is a common Ruby/Sorbet idiom (dependabot-core uses `private_class_method def
  # self.x`). It must NOT warn as a dangling sig, and SHOULD type the wrapped method.
  describe "visibility-wrapped def sigs" do
    %w[private public protected private_class_method public_class_method module_function].each do |macro|
      it "does not warn for `#{macro} def`" do
        receiver = macro.include?("class_method") ? "self." : ""
        source = <<~RUBY
          #{SIG_STUB}
          class Worker
            extend T::Sig
            sig { returns(Integer) }
            #{macro} def #{receiver}run; 1; end
          end
        RUBY

        diags = plugin_diagnostics(run_plugin(source: source))
        expect(diags.select { |d| d.rule == "parse-error" }).to be_empty
      end
    end

    it "contributes the wrapped def's return type at the call site" do
      source = <<~RUBY
        # typed: true
        #{SIG_STUB}
        class Registry
          extend T::Sig
          sig { returns(String) }
          public_class_method def self.host; compute_host; end
        end
        Registry.host.no_such_string_method
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(a_string_matching(/no_such_string_method.*for String/))
    end
  end

  describe "type vocabulary translation" do
    it "translates `T.nilable(X)` to a Union with nil so a guarded call type-checks" do
      source = <<~RUBY
        #{SIG_STUB}
        class Box
          extend T::Sig
          sig { returns(T.nilable(Integer)) }
          def self.maybe; nil; end
        end
        # Without the guard, the receiver would be nilable.
        v = Box.maybe
        if v
          v.even?
        end
      RUBY

      result = run_plugin(source: source)
      expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
    end

    it "translates `T.untyped` to Dynamic so call-site method-existence is silenced" do
      source = <<~RUBY
        #{SIG_STUB}
        class Mystery
          extend T::Sig
          sig { params(x: T.untyped).returns(T.untyped) }
          def self.thing(x); x; end
        end
        Mystery.thing(some_value).anything_at_all
      RUBY

      result = run_plugin(source: source)
      expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
    end

    # An enforced `sig { returns(T.untyped) }` is the author's explicit opt-out of return typing. The plugin's
    # `dynamic_return` tier sits ahead of the engine's body-inference tiers in `MethodDispatcher`, so the
    # contributed `Dynamic[top]` wins even when the body would fold to a precise value (`def thing; 1; end` →
    # `Constant[1]`) — per the false-positive discipline, the opt-out outranks the foldable body's precision.
    # The sigil gate still applies: in a sigil-less / `# typed: false` file Sorbet itself ignores the sig, so
    # the engine's fold stands there (see the contrast example).
    describe "`T.untyped` opt-out over a foldable body" do
      it "suppresses engine body-folding for an instance method (explicit receiver)" do
        source = <<~RUBY
          # typed: true
          #{SIG_STUB}
          class Mystery
            extend T::Sig
            sig { returns(T.untyped) }
            def thing; 1; end
          end
          Mystery.new.thing.anything_at_all
        RUBY

        result = run_plugin(source: source)
        expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
      end

      it "suppresses engine body-folding for a singleton method (explicit receiver)" do
        source = <<~RUBY
          # typed: true
          #{SIG_STUB}
          class Mystery
            extend T::Sig
            sig { returns(T.untyped) }
            def self.thing; 1; end
          end
          Mystery.thing.anything_at_all
        RUBY

        result = run_plugin(source: source)
        expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
      end

      it "suppresses engine body-folding for an implicit-self call in an instance method" do
        source = <<~RUBY
          # typed: true
          #{SIG_STUB}
          class Mystery
            extend T::Sig
            sig { returns(T.untyped) }
            def thing; 1; end
            def use
              thing.anything_at_all
            end
          end
          Mystery.new.use
        RUBY

        result = run_plugin(source: source)
        expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
      end

      it "suppresses engine body-folding for an implicit-self call in a singleton method" do
        source = <<~RUBY
          # typed: true
          #{SIG_STUB}
          class Mystery
            extend T::Sig
            sig { returns(T.untyped) }
            def self.thing; 1; end
            def self.use
              thing.anything_at_all
            end
          end
          Mystery.use
        RUBY

        result = run_plugin(source: source)
        expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
      end

      it "lets the engine's fold stand in a sigil-less file (Sorbet would not enforce the sig)" do
        source = <<~RUBY
          #{SIG_STUB}
          class Mystery
            extend T::Sig
            sig { returns(T.untyped) }
            def thing; 1; end
          end
          Mystery.new.thing.anything_at_all
        RUBY

        result = run_plugin(source: source)
        offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
        expect(offenders.map(&:message)).to include(a_string_matching(/anything_at_all/))
      end
    end
  end

  describe "modifier recognition" do
    it "accepts `abstract` / `override` / `overridable` / `final` modifiers without error" do
      source = <<~RUBY
        #{SIG_STUB}
        class Animal
          extend T::Sig
          sig { abstract.returns(String) }
          def name; raise "abstract"; end
          sig(:final) { returns(Integer) }
          def self.legs; 4; end
        end
      RUBY

      diags = plugin_diagnostics(run_plugin(source: source))
      expect(diags).to be_empty
    end
  end

  describe "widened type vocabulary (ADR-11 slice 3)" do
    it "translates `T::Array[E]` to a generic `Nominal[Array]`" do
      source = <<~RUBY
        #{SIG_STUB}
        class List
          extend T::Sig
          sig { returns(T::Array[Integer]) }
          def self.numbers; [1, 2, 3]; end
        end
        # Calling `.first` on the contributed Array[Integer]
        # would resolve through Rigor's array-shape dispatch.
        # Asserting only that the Sorbet sig parsed without
        # producing a plugin-side error keeps the spec robust
        # against engine-side changes to `Array#first`'s exact
        # carrier shape.
        List.numbers.first
      RUBY

      diags = plugin_diagnostics(run_plugin(source: source))
      expect(diags).to be_empty
    end

    it "translates `T::Hash[K, V]` to a generic `Nominal[Hash]`" do
      source = <<~RUBY
        #{SIG_STUB}
        class Index
          extend T::Sig
          sig { returns(T::Hash[Symbol, Integer]) }
          def self.counts; {a: 1, b: 2}; end
        end
        Index.counts.size
      RUBY

      result = run_plugin(source: source)
      expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
    end

    # The fix that unblocks rigor-mangrove on the real Sorbet-sig chain: a non-`T::`-namespaced generic
    # application in sig position now maps to `Nominal[name, type_args]` instead of degrading to `untyped`, so
    # the receiver's generic arguments survive to the call site. Verified directly against the translator — the
    # end-to-end chain (sig → translation → rigor-mangrove unwrap) is exercised by the survey fixture in
    # `docs/notes/20260530-mangrove-library-survey.md`.
    describe "user-defined generic application (non-`T::`)" do
      def translate_sig_type(expr)
        node = Prism.parse(expr).value.statements.body.first
        Rigor::Plugin::Sorbet::TypeTranslator.translate(node)
      end

      it "maps `Foo::Bar[A, B]` to a `Nominal` carrying type_args" do
        type = translate_sig_type("Mangrove::Result::Ok[String, StandardError]")
        expect(type).to be_a(Rigor::Type::Nominal)
        expect(type.class_name).to eq("Mangrove::Result::Ok")
        expect(type.type_args.map(&:class_name)).to eq(%w[String StandardError])
      end

      it "maps a top-level `Box[Integer]` too" do
        type = translate_sig_type("Box[Integer]")
        expect(type).to be_a(Rigor::Type::Nominal)
        expect(type.class_name).to eq("Box")
        expect(type.type_args.map(&:class_name)).to eq(%w[Integer])
      end

      it "translates nested `T::Array[...]` arguments recursively" do
        type = translate_sig_type("Box[T::Array[String]]")
        expect(type.class_name).to eq("Box")
        inner = type.type_args.first
        expect(inner.class_name).to eq("Array")
        expect(inner.type_args.map(&:class_name)).to eq(%w[String])
      end

      it "still degrades a `[]` call on a non-constant receiver" do
        expect(translate_sig_type("foo[bar]")).not_to be_a(Rigor::Type::Nominal)
      end
    end

    it "translates `T.class_of(C)` to a `Singleton[C]`" do
      source = <<~RUBY
        #{SIG_STUB}
        class Animal
          extend T::Sig
          sig { returns(T.class_of(Animal)) }
          def self.factory; self; end
        end
        # Calling `.new` on the contributed Singleton[Animal]
        # resolves through Rigor's normal class-method dispatch.
        Animal.factory.new
      RUBY

      result = run_plugin(source: source)
      expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
    end

    it "translates a tuple literal `[A, B]` in sig position to `Tuple`" do
      source = <<~RUBY
        #{SIG_STUB}
        class Pair
          extend T::Sig
          sig { returns([Integer, String]) }
          def self.first_pair; [1, "two"]; end
        end
        # Tuple shape preserves per-position types; .first
        # picks element 0 (Integer).
        Pair.first_pair.first
      RUBY

      diags = plugin_diagnostics(run_plugin(source: source))
      expect(diags).to be_empty
    end

    it "translates a hash-shape literal `{a: A, b: B}` in sig position to `HashShape`" do
      source = <<~RUBY
        #{SIG_STUB}
        class Record
          extend T::Sig
          sig { returns({name: String, age: Integer}) }
          def self.template; {name: "Alice", age: 30}; end
        end
        Record.template.size
      RUBY

      diags = plugin_diagnostics(run_plugin(source: source))
      expect(diags).to be_empty
    end

    # The positive half of the example above, added by #673. `translate_shape` collected an ARRAY of pairs
    # and handed it to `hash_shape_of`, which validates its argument is a Hash and raises `ArgumentError`
    # — so this module's documented "never nil; unrecognised forms degrade" contract was really "this one
    # form raises", and every sig-declared shape was lost. Asserted on the translator directly because the
    # run-level example above cannot see it: a shape that never arrives produces no diagnostics at all,
    # and Rigor's own inference of the literal body answers the same type either way.
    it "builds the HashShape rather than raising on the array of pairs it collects" do
      node = Prism.parse("{name: String, age: Integer}").value.statements.body.first
      translated = Rigor::Plugin::Sorbet::TypeTranslator.translate(node)

      expect(translated).to be_a(Rigor::Type::HashShape)
      expect(translated.describe(:short)).to eq("{ name: String, age: Integer }")
    end

    it "leaves unsupported `T.proc` / `T.attached_class` constructs as Dynamic[top] without crashing" do
      source = <<~RUBY
        #{SIG_STUB}
        class Maker
          extend T::Sig
          sig { returns(T.proc.params(x: Integer).returns(String)) }
          def self.fn; ->(x) { x.to_s }; end
          sig { returns(T.attached_class) }
          def self.make; new; end
        end
        # The two unsupported constructs degrade silently;
        # neither crashes the plugin nor emits a plugin
        # diagnostic.
        Maker.fn
        Maker.make
      RUBY

      diags = plugin_diagnostics(run_plugin(source: source))
      expect(diags).to be_empty
    end
  end

  # Issue #1097 — the annotation DSL EXPRESSIONS themselves type: `sig` resolves through
  # `extend T::Sig` (manifest `rbs_complete_extends:`), the sig block's self binds to
  # `T::Private::Methods::DeclBuilder` (`block_as_methods:`), the `T::X[...]` constructors and
  # `T.*` functions answer through the bundled `sig/sorbet.rbs`, and the `T::Struct`/`T::Enum`
  # families carry their macros through the `rbs_complete_ancestors` superclass bridge.
  describe "annotation DSL surface (issue #1097)" do
    it "resolves `sig` through `extend T::Sig` so a chained call reports NilClass" do
      source = <<~RUBY
        class Worker
          extend T::Sig
          result = sig { returns(Integer) }
          result.upcase
          def run; 1; end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      # `sig` typed to nil (declare_sig's real return) — `result.upcase` proves the call site is
      # not `Dynamic[top]`, which would silence the check entirely.
      expect(offenders.map(&:message)).to include(a_string_matching(/upcase.*for nil/))
    end

    it "does not bind DeclBuilder when the class overrides `sig` with `def self.sig`" do
      # A class's own singleton method precedes every `extend` in the singleton ancestry, so
      # F's `sig` runs and `class_exec`s the block on F — DeclBuilder is not the block's self.
      source = <<~RUBY
        class F
          extend T::Sig
          def self.sig(&blk)
            class_exec(&blk)
          end
          sig { params(x: Integer).bogus_terminus }
          def m(x); end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).not_to include(
        a_string_matching(/DeclBuilder/)
      )
    end

    # ADR-119 C1d-c. A project `T::Sig` whose `sig` is defined unconditionally owns the call, so the block's self
    # narrows to DeclBuilder; once the def sits under `if X`, the module may not answer at runtime (Ruby raises
    # NoMethodError in the world where X is false), so the narrowing is declined.
    it "binds DeclBuilder through a project T::Sig whose `sig` def is certain" do
      source = <<~RUBY
        module T
          module Sig
            def sig(*, &blk) = nil
          end
        end
        class F < T::ImmutableStruct
          sig { params(x: Integer).bogus_terminus }
          def m(x); end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(a_string_matching(/bogus_terminus.*DeclBuilder/))
    end

    # Existence, not the last write, decides: a def that is certain anywhere in the module keeps the narrowing,
    # whichever order the certain and the conditional def appear in.
    it "keeps the DeclBuilder narrowing when a certain `sig` def precedes a conditional one" do
      source = <<~RUBY
        module T
          module Sig
            def sig(*, &blk) = nil
            if ENV["RIGOR_FIXTURE_SIG"]
              def sig(*, &blk) = nil
            end
          end
        end
        class F < T::ImmutableStruct
          sig { params(x: Integer).bogus_terminus }
          def m(x); end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(a_string_matching(/bogus_terminus.*DeclBuilder/))
    end

    it "keeps the DeclBuilder narrowing when a conditional `sig` def precedes a certain one" do
      source = <<~RUBY
        module T
          module Sig
            if ENV["RIGOR_FIXTURE_SIG"]
              def sig(*, &blk) = nil
            end
            def sig(*, &blk) = nil
          end
        end
        class F < T::ImmutableStruct
          sig { params(x: Integer).bogus_terminus }
          def m(x); end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(a_string_matching(/bogus_terminus.*DeclBuilder/))
    end

    it "does not bind DeclBuilder through a project T::Sig whose `sig` def is conditional" do
      source = <<~RUBY
        module T
          module Sig
            if ENV["RIGOR_FIXTURE_SIG"]
              def sig(*, &blk) = nil
            end
          end
        end
        class F < T::ImmutableStruct
          sig { params(x: Integer).bogus_terminus }
          def m(x); end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).not_to include(a_string_matching(/DeclBuilder/))
    end

    # A possible `def self.sig` still shadows: shadowing withholds the narrowing, so the answer is unchanged.
    it "does not bind DeclBuilder when `def self.sig` is conditional" do
      source = <<~RUBY
        class F
          extend T::Sig
          if ENV["RIGOR_FIXTURE_SIG"]
            def self.sig(&blk)
              class_exec(&blk)
            end
          end
          sig { params(x: Integer).bogus_terminus }
          def m(x); end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).not_to include(a_string_matching(/DeclBuilder/))
    end

    it "does not bridge `sig` to T::Sig when `def self.sig` is conditional" do
      source = <<~RUBY
        class F
          extend T::Sig
          if ENV["RIGOR_FIXTURE_SIG"]
            def self.sig(&blk) = 1
          end
          result = sig { returns(Integer) }
          result.upcase
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).not_to include(a_string_matching(/upcase.*for nil/))
    end

    it "still binds DeclBuilder for a sig call deferred inside a method body when T::Sig owns it" do
      source = <<~RUBY
        class F
          extend T::Sig
          def self.m
            sig { params(x: Integer).bogus_terminus }
          end
          def self.target = m
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(a_string_matching(/bogus_terminus.*DeclBuilder/))
    end

    it "does not bind DeclBuilder for a deferred sig call when `def self.sig` follows `m`" do
      # `sig` inside `def self.m` runs when `m` is called — after the class body finished installing
      # `F.sig` — so the later `def self.sig` owns the call even though it lexically follows `m`.
      source = <<~RUBY
        class F
          extend T::Sig
          def self.m
            sig { params(x: Integer).bogus_terminus }
          end
          def self.sig(&blk)
            class_exec(&blk)
          end
          def self.target = m
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).not_to include(
        a_string_matching(/DeclBuilder/)
      )
    end

    it "shadows when the FIRST of two same-line `def self.sig`s precedes the call" do
      # The site table is first-wins but the def-node table is later-wins: ordering must come from the
      # earliest same-name def range, or the second def's offset would read this as unshadowed.
      source = <<~RUBY
        class F
          extend T::Sig
          def self.sig(&blk) = class_exec(&blk); sig { params(x: Integer).bogus_terminus }; def self.sig(&blk) = class_exec(&blk)
          def m(x); end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).not_to include(
        a_string_matching(/DeclBuilder/)
      )
    end

    it "shadows a sig call inside a `define_singleton_method` block" do
      # The block body runs when `m` is invoked — after `def self.sig` installed — so F's own `sig`
      # owns the call even though the block lexically precedes the def.
      source = <<~RUBY
        class F
          extend T::Sig
          define_singleton_method(:m) { sig { params(x: Integer).bogus_terminus } }
          def self.sig(&blk) = class_exec(&blk)
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).not_to include(
        a_string_matching(/DeclBuilder/)
      )
    end

    it "shadows a sig call inside an OVERWRITTEN method's dead body" do
      # `def self.m` is redefined below, so the def-node table keeps only the later body — but the
      # dead body's `sig` is still a deferred call, and the ranges table retains every def.
      source = <<~RUBY
        class F
          extend T::Sig
          def self.m
            sig { params(x: Integer).bogus_terminus }
          end
          def self.m; end
          def self.sig(&blk) = class_exec(&blk)
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).not_to include(
        a_string_matching(/DeclBuilder/)
      )
    end

    it "shadows a sig call inside a `module_function def` body" do
      # `module_function def m` wraps its DefNode in a call — the walk must still descend so the
      # body's `sig` reads as deferred and the later `def self.sig` shadows it.
      source = <<~RUBY
        module M
          extend T::Sig
          module_function def helper
            sig { params(x: Integer).bogus_terminus }
          end
          def self.sig(&blk) = class_exec(&blk)
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).not_to include(
        a_string_matching(/DeclBuilder/)
      )
    end

    it "orders against F's OWN def, not another class's earlier `def self.sig`" do
      # A's def precedes the call in the file but belongs to a different owner — at runtime F's `sig`
      # call resolves through `extend T::Sig` because F's own def has not run yet.
      source = <<~RUBY
        class A
          def self.sig(&blk) = class_exec(&blk)
        end

        class F
          extend T::Sig
          sig { params(x: Integer).bogus_terminus }
          def self.sig(&blk) = class_exec(&blk)
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(
        a_string_matching(/bogus_terminus.*DeclBuilder/)
      )
    end

    it "shadows when a `module_function` toggle hides inside a nested `if`" do
      # `module_function` inside a container still flips the module's mode when it runs — a later
      # `def sig` is a module function, so M.sig exists by the time the `sig` call evaluates.
      source = <<~RUBY
        module M
          extend T::Sig
          if true
            module_function
          end
          def sig(&blk) = class_exec(&blk)
          sig { params(x: Integer).bogus_terminus }
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).not_to include(
        a_string_matching(/DeclBuilder/)
      )
    end

    it "shadows via `module_function :sig` — the retro-install happens at the call" do
      source = <<~RUBY
        module M
          extend T::Sig
          def sig(&blk) = class_exec(&blk)
          module_function :sig
          sig { params(x: Integer).bogus_terminus }
          def self.sig(&blk) = class_exec(&blk)
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).not_to include(
        a_string_matching(/DeclBuilder/)
      )
    end

    it "does not let a def nested inside another def order an eager call" do
      # `def self.sig` inside `def self.m` only installs when `m` is invoked — it never runs during
      # the class body, so the eager `sig` call resolves through `T::Sig`.
      source = <<~RUBY
        class F
          extend T::Sig
          def self.m
            def self.sig(&blk) = class_exec(&blk)
          end
          sig { params(x: Integer).bogus_terminus }
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(
        a_string_matching(/bogus_terminus.*DeclBuilder/)
      )
    end

    it "orders an `F.class_eval`-installed `def self.sig` against the call" do
      # The eval block runs in place as F's class body, so the def inside it installs F.sig —
      # a nameable receiver gives the row its owner and the eager call orders against it. (This
      # shape also passes via the `exists` fallback; the discriminating case is the NEXT spec,
      # where the call precedes the eval call and only an ordered row answers correctly.)
      source = <<~RUBY
        class F
          extend T::Sig
          F.class_eval { def self.sig(&blk) = class_exec(&blk) }
          sig { params(x: Integer).bogus_terminus }
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).not_to include(
        a_string_matching(/DeclBuilder/)
      )
    end

    it "still binds DeclBuilder when the `class_eval`-installed `def self.sig` follows the call" do
      # `class_eval`'s block runs eagerly during the class body — but the call BEFORE it resolves
      # through `extend T::Sig` because the def has not executed yet. Without a named owner the
      # eval-installed def could never order and the answer would fall back to `exists` —
      # over-shadowing a call that really binds DeclBuilder.
      source = <<~RUBY
        class F
          extend T::Sig
          sig { params(x: Integer).bogus_terminus }
          class_eval { def self.sig(&blk) = class_exec(&blk) }
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(
        a_string_matching(/bogus_terminus.*DeclBuilder/)
      )
    end

    it "does not let `module_function` inside an `END` block mark earlier defs" do
      # `END` runs at interpreter exit — its `module_function` can never flip `def sig` during the
      # module body, so `sig` still binds T::Sig's DeclBuilder.
      source = <<~RUBY
        module M
          extend T::Sig
          END { module_function }
          def sig(&blk) = class_exec(&blk)
          sig { params(x: Integer).bogus_terminus }
          def m(x); end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(
        a_string_matching(/bogus_terminus.*DeclBuilder/)
      )
    end

    it "does not let a foreign `class_eval`-installed `def self.sig` shadow M's call" do
      # `Other.class_eval` installs `Other.sig` — the def-site tables must attribute the def to
      # the eval RECEIVER, or the phantom `M.sig` entry makes `exists` shadow a call that resolves
      # through `extend T::Sig` at runtime.
      source = <<~RUBY
        module Other; end

        module M
          extend T::Sig
          Other.class_eval { def self.sig(&blk) = class_exec(&blk) }
          sig { params(x: Integer).bogus_terminus }
          def m(x); end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(
        a_string_matching(/bogus_terminus.*DeclBuilder/)
      )
    end

    it "does not let `module_function` inside a foreign `class_eval` block mark M's defs" do
      # `Other.class_eval` rebinds self — the `module_function` inside toggles Other, not M —
      # so `def sig` stays an instance method and the call binds DeclBuilder.
      source = <<~RUBY
        module Other; end

        module M
          extend T::Sig
          Other.class_eval { module_function }
          def sig(&blk) = class_exec(&blk)
          sig { params(x: Integer).bogus_terminus }
          def m(x); end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(
        a_string_matching(/bogus_terminus.*DeclBuilder/)
      )
    end

    it "orders a `sig` call eagerly inside a `class_eval` block" do
      source = <<~RUBY
        class F
          extend T::Sig
          class_eval { sig { params(x: Integer).bogus_terminus } }
          def self.sig(&blk) = class_exec(&blk)
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(
        a_string_matching(/bogus_terminus.*DeclBuilder/)
      )
    end

    it "still binds DeclBuilder when `def self.sig` follows the call on the SAME line" do
      # Statement order within a line is execution order — `sig {}; def self.sig` resolves through
      # `T::Sig` at runtime. Ordering by def-site line alone would treat the def as shadowing.
      source = <<~RUBY
        class F
          extend T::Sig
          sig { params(x: Integer).bogus_terminus }; def self.sig(&blk) = class_exec(&blk)
          def m(x); end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(
        a_string_matching(/bogus_terminus.*DeclBuilder/)
      )
    end

    it "still binds DeclBuilder when `def self.sig` is defined AFTER the sig call" do
      # `def` takes effect at execution: a `sig { ... }` call that precedes the later override
      # still resolves through `extend T::Sig` at runtime, so the block binding must not be
      # suppressed by a def the discovery table already knows about.
      source = <<~RUBY
        class F
          extend T::Sig
          sig { params(x: Integer).bogus_terminus }
          def m(x); end
          def self.sig(&blk)
            class_exec(&blk)
          end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(
        a_string_matching(/bogus_terminus.*DeclBuilder/)
      )
    end

    it "still resolves `sig` when the class is also declared in project RBS" do
      # `class F` in `sig/` makes F RBS-known, but its RBS need not repeat the source
      # `extend T::Sig` — the bridge still honours the source edge.
      source = <<~RUBY
        class F
          extend T::Sig
          sig { params(x: Integer).bogus_terminus }
          def m(x); end
        end
      RUBY
      sig = "class F\n  def unrelated: () -> void\nend\n"

      result = run_plugin(source: source, files: { "sig/f.rbs" => sig },
                          signature_paths: ["sig"])
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(
        a_string_matching(/bogus_terminus.*DeclBuilder/)
      )
    end

    it "binds the sig block's self to DeclBuilder so unknown builder verbs still warn" do
      source = <<~RUBY
        class Worker
          extend T::Sig
          sig { params(x: Integer).bogus_terminus }
          def run(x); x; end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(
        a_string_matching(/bogus_terminus.*DeclBuilder/)
      )
    end

    it "types `params`/`returns`/`void`/`checked`/`override`/`abstract` builder chains" do
      source = <<~RUBY
        class Worker
          extend T::Sig
          sig { abstract.params(x: Integer).returns(String) }
          def run(x); x.to_s; end
          sig { override.void.checked(:never) }
          def stop; nil; end
          sig { overridable.returns(Integer) }
          def retries; 0; end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders).to be_empty
    end

    it "resolves `T::Sig::WithoutRuntime.sig` as a module-singleton call" do
      source = <<~RUBY
        class Worker
          T::Sig::WithoutRuntime.sig { params(x: Integer).bogus_terminus }
          def run(x); x; end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(
        a_string_matching(/bogus_terminus.*DeclBuilder/)
      )
    end

    it "types the `T::Array[...]` / `T::Hash[...]` constructors" do
      source = <<~RUBY
        T::Array[Integer].bogus_constructor_call
        T::Hash[Symbol, Integer].bogus_constructor_call
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(a_string_matching(/bogus_constructor_call.*TypedArray/))
      expect(offenders.map(&:message)).to include(a_string_matching(/bogus_constructor_call.*TypedHash/))
    end

    it "resolves `T::Helpers` / `T::Generic` macros through `extend`" do
      source = <<~RUBY
        class Base
          extend T::Helpers
          extend T::Generic
          abstract!
          interface!
          Elem = type_member
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders).to be_empty
    end

    it "resolves `prop` / `const` on a `T::Struct` subclass" do
      source = <<~RUBY
        class Doc < T::Struct
          prop :name, String
          const :ttl, Integer
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders).to be_empty
    end

    it "binds the sig block to DeclBuilder on a `T::ImmutableStruct` subclass (RBS-side extend edge)" do
      # `T::ImmutableStruct` is the only `T::Struct`-family class that `extend`s `T::Sig` at
      # runtime (`struct.rb`) — the match comes from that bundled-RBS edge, surfaced via
      # `singleton_extended_modules`.
      source = <<~RUBY
        class Doc < T::ImmutableStruct
          sig { params(x: Integer).bogus_terminus }
          def run(x); x; end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(
        a_string_matching(/bogus_terminus.*DeclBuilder/)
      )
    end

    it "does not bind `sig` on a plain `T::Struct` subclass (runtime has no extend T::Sig)" do
      # `T::InexactStruct`/`T::Struct` carry no `extend T::Sig` — `sig` inside the body raises at
      # runtime, so the block must NOT bind DeclBuilder (an invented edge would silently resolve
      # a call that cannot run).
      source = <<~RUBY
        class Doc < T::Struct
          sig { params(x: Integer).bogus_terminus }
          def run(x); x; end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).not_to include(
        a_string_matching(/DeclBuilder/)
      )
    end

    it "continues past an allow-listed extend module that lacks the method" do
      # `extend T::Helpers` then `extend T::Generic`: `type_member` lives on T::Generic. The
      # bridge must search every extended module (not stop at the first allow-listed one), so the
      # call resolves to `T::Types::TypeMember` and `bogus` reports against it.
      source = <<~RUBY
        class Node
          extend T::Helpers
          extend T::Generic
          type_member.bogus
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(
        a_string_matching(/bogus.*TypeMember/)
      )
    end

    it "does not bind DeclBuilder when a nearer extended module defines `sig`" do
      # `extend T::Sig; extend CustomSig` — the later extend is nearer, so `CustomSig#sig`
      # answers the call at runtime and picks the block's self. Narrowing to DeclBuilder would
      # misread a perfectly ordinary custom DSL method.
      source = <<~RUBY
        module CustomSig
          def sig(&blk)
            nil
          end
        end
        class F
          extend T::Sig
          extend CustomSig
          sig { params(x: Integer).bogus_terminus }
          def m(x); end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).not_to include(
        a_string_matching(/DeclBuilder/)
      )
    end

    it "does not type a nested CustomSig#sig through T::Sig's nil return" do
      # Nested `CustomSig` owns the call; the as-written fold key would miss it and fall through to nil.
      source = <<~RUBY
        #{SIG_STUB}
        module Outer
          module CustomSig
            def sig(&blk) = "hello"
          end
          class F
            extend T::Sig
            extend CustomSig
            result = sig { void }
            result.upcase
            result.definitely_not_on_string
          end
        end
      RUBY

      messages = run_plugin(source: source).diagnostics.select { |d| d.rule == "call.undefined-method" }.map(&:message)
      expect(messages).not_to include(a_string_matching(/DeclBuilder/), a_string_matching(/upcase/))
      expect(messages).to include(a_string_matching(/definitely_not_on_string.*hello/))
    end

    it "still binds DeclBuilder when a nearer extended module does not define `sig`" do
      source = <<~RUBY
        module Plain
          def helper
            :ok
          end
        end
        class F
          extend T::Sig
          extend Plain
          sig { params(x: Integer).bogus_terminus }
          def m(x); end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(
        a_string_matching(/bogus_terminus.*DeclBuilder/)
      )
    end

    it "does not fall through to the global `T::Sig` when a project module owns the extend edge" do
      # `Outer::T::Sig` is a project-defined module — `extend T::Sig` inside `Outer` binds it at
      # runtime, so `sig` must NOT resolve through the plugin's global `T::Sig` declaration.
      source = <<~RUBY
        module Outer
          module T
            module Sig
            end
          end
          class F
            extend T::Sig
            sig { bogus_terminus }
          end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).not_to include(
        a_string_matching(/DeclBuilder/)
      )
    end

    it "keeps a zero-arg `prop` silent on a `T::Struct` subclass (signature-reading rules stay off)" do
      # The superclass bridge is a signature LOOKUP only — the subclass stays outside RBS, so
      # `call.wrong-arity` does not fire on its calls (the ADR-43 contract; see plugin.md). This
      # example pins that deliberately-lenient reading for the Struct family.
      source = <<~RUBY
        class Doc < T::Struct
          prop
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select do |d|
        %w[call.undefined-method call.wrong-arity].include?(d.rule)
      end
      expect(offenders).to be_empty
    end

    it "resolves `enums` and the `new` calls inside its block on a `T::Enum` subclass" do
      source = <<~RUBY
        class Suit < T::Enum
          enums do
            Spades = new(true)
            Hearts = new(false)
          end
        end
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders).to be_empty
    end

    it "accepts both `T.type_alias` forms — positional type and block" do
      # Runtime signature is `type_alias(type=nil, &blk)` — the positional form is the legacy
      # migration path and must not report `call.wrong-arity`.
      source = <<~RUBY
        A = T.type_alias(String)
        B = T.type_alias { Integer }
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select do |d|
        %w[call.wrong-arity call.undefined-method].include?(d.rule)
      end
      expect(offenders).to be_empty
    end

    it "adopts the asserted type for `T.let` / `T.cast` (recognizer path stays authoritative)" do
      source = <<~RUBY
        # typed: true
        x = T.let("hi", String)
        x.no_such_string_method
        y = T.cast(1, Integer)
        y.no_such_int_method
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders.map(&:message)).to include(a_string_matching(/no_such_string_method.*for String/))
      expect(offenders.map(&:message)).to include(a_string_matching(/no_such_int_method.*for Integer/))
    end

    it "keeps an undeclared `T.*` call opaque instead of firing undefined-method" do
      source = <<~RUBY
        T.this_does_not_exist(1)
      RUBY

      result = run_plugin(source: source)
      offenders = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(offenders).to be_empty
    end
  end

  # Issue #2541 — sorbet-runtime's `prop` / `const` (`T::Props::ClassMethods`, through
  # `T::Props::Decorator#add_prop_definition`) define a reader for both and a writer for `prop` only on a
  # `T::Struct` / `T::InexactStruct` / `T::ImmutableStruct` subclass. A class the project's RBS declares
  # without those accessors (sig-gen's output, as on dependabot-core) answered `call.undefined-method`
  # for every one of them. Each example declares the structs in `sig/` so the class is RBS-known and a
  # missing accessor would fire.
  describe "T::Struct prop / const accessors (issue #2541)" do
    let(:struct_rbs) do
      <<~RBS
        class Doc < ::T::Struct
        end
        class SubDoc < Doc
        end
        class Frozen < ::T::ImmutableStruct
        end
        class Frail < ::T::ImmutableStruct
        end
        class Loose < ::T::InexactStruct
        end
        class Cond < ::T::Struct
        end
        class Plain
          def self.prop: (*untyped) -> nil
        end
        module Outer
          class Base < ::T::Struct
          end
          class Leaf < Base
          end
          class Rooted < ::T::Struct
          end
        end
        class Unsigiled < ::T::Struct
        end
      RBS
    end

    let(:struct_source) do
      <<~RUBY
        # typed: true
        class Doc < T::Struct
          prop :count, Integer
          const :title, String
          prop :note, T.nilable(String)
          const :tag, String, default: "a"
          const :made, String, factory: -> { "b" }
          const :callback, T.proc.returns(Integer)
          prop :label, String
          def label = 42
        end
        class SubDoc < Doc
          const :extra, Symbol
        end
        class Frozen < T::ImmutableStruct
          const :size, Integer
        end
        class Loose < T::InexactStruct
          prop :width, Float
        end
        class Cond < T::Struct
          if ENV["RIGOR_FIXTURE_PROP"]
            prop :maybe, Integer
          end
          prop :both, Integer
          if ENV["RIGOR_FIXTURE_PROP"]
            prop :both, String
          end
        end
        class Frail < T::ImmutableStruct
          prop :weight, Integer
        end
        class Plain
          def self.prop(*) = nil
          prop :ghost, Integer
        end
        module Outer
          class Base < T::Struct
            const :id, Integer
          end
          class Leaf < Base
          end
          class Rooted < ::T::Struct
            const :code, String
          end
        end
      RUBY
    end

    def struct_run(calls, extra_source: "", extra_files: {}, extra_rbs: "")
      run_plugin(
        source: "# typed: true\n#{calls}",
        files: { "structs.rb" => struct_source + extra_source, "sig/structs.rbs" => struct_rbs + extra_rbs,
                 **extra_files },
        paths: ["demo.rb", "structs.rb", *extra_files.keys],
        signature_paths: ["sig"]
      )
    end

    def reveals(result)
      result.diagnostics.select { |d| d.rule == "reveal-type" }.map { |d| d.message[/inferred type: (.*)\z/, 1] }
    end

    def undefined_methods(result)
      result.diagnostics.select { |d| d.rule == "call.undefined-method" }.map(&:message)
    end

    it "types `prop` and `const` readers declared in another file by their Sorbet type" do
      result = struct_run(<<~RUBY)
        doc = Doc.new(count: 1, title: "t")
        T.reveal_type(doc.count)
        T.reveal_type(doc.title)
        T.reveal_type(doc.note)
        T.reveal_type(doc.tag)
        T.reveal_type(doc.made)
      RUBY

      expect(undefined_methods(result)).to be_empty
      expect(reveals(result)).to eq(%w[Integer String String? String String])
    end

    it "answers a reader whose Sorbet type the translator cannot read as Dynamic[top]" do
      result = struct_run("T.reveal_type(Doc.new(count: 1, title: \"t\").callback)\n")

      expect(undefined_methods(result)).to be_empty
      expect(reveals(result)).to eq(["Dynamic[top]"])
    end

    it "knows the `prop` writer and still reports a `const` writer" do
      result = struct_run(<<~RUBY)
        doc = Doc.new(count: 1, title: "t")
        doc.count = 2
        doc.title = "u"
      RUBY

      expect(undefined_methods(result)).to eq(["undefined method `title=' for Doc"])
    end

    it "answers `const` readers on T::ImmutableStruct and `prop` accessors on T::InexactStruct" do
      result = struct_run(<<~RUBY)
        T.reveal_type(Frozen.new(size: 1).size)
        loose = Loose.new(width: 1.0)
        T.reveal_type(loose.width)
        loose.width = 2.0
      RUBY

      expect(undefined_methods(result)).to be_empty
      expect(reveals(result)).to eq(%w[Integer Float])
    end

    it "inherits a struct parent's accessors, resolving a relative superclass lexically" do
      result = struct_run(<<~RUBY)
        sub = SubDoc.new(count: 1, title: "t", extra: :x)
        T.reveal_type(sub.extra)
        T.reveal_type(sub.count)
        T.reveal_type(Outer::Leaf.new(id: 1).id)
      RUBY

      expect(undefined_methods(result)).to be_empty
      expect(reveals(result)).to eq(%w[Symbol Integer Integer])
    end

    it "reads a rooted `::T::Struct` superclass as the struct root" do
      result = struct_run("T.reveal_type(Outer::Rooted.new(code: \"c\").code)\n")

      expect(undefined_methods(result)).to be_empty
      expect(reveals(result)).to eq(["String"])
    end

    it "answers the accessors of a struct whose file Sorbet does not enforce (`# typed: false`)" do
      unsigiled = <<~RUBY
        # typed: false
        class Unsigiled < T::Struct
          const :level, Integer
        end
      RUBY
      result = struct_run("T.reveal_type(Unsigiled.new(level: 1).level)\n",
                          extra_files: { "unsigiled.rb" => unsigiled })

      expect(undefined_methods(result)).to be_empty
      expect(reveals(result)).to eq(["Integer"])
    end

    describe "a relative constant in the accessor's type" do
      let(:shadow_rbs) do
        <<~RBS
          module Outer
            class Thing
              def thing_only: () -> Integer
            end
            class Holder < ::T::Struct
            end
          end
          class Thing
            def top_only: () -> Integer
          end
        RBS
      end

      let(:shadow_source) do
        <<~RUBY
          module Outer
            class Thing
              def thing_only = 1
            end
            class Holder < T::Struct
              const :t, Thing
              const :maybe_t, T.nilable(Thing)
              const :ts, T::Array[Thing]
              const :ghost, NoSuchThing
            end
          end
          class Thing
            def top_only = 2
          end
        RUBY
      end

      let(:holder) { "Outer::Holder.new(t: Outer::Thing.new, maybe_t: nil, ts: [], ghost: nil)" }

      def shadow_run(calls)
        struct_run(calls, extra_source: shadow_source, extra_rbs: shadow_rbs)
      end

      it "resolves to the class the enclosing namespace declares, not the top-level one" do
        result = shadow_run(<<~RUBY)
          h = #{holder}
          h.t.thing_only
          T.must(h.maybe_t).thing_only
          h.ts.first&.thing_only
          T.reveal_type(h.t)
          T.reveal_type(h.maybe_t)
          T.reveal_type(h.ts)
        RUBY

        expect(undefined_methods(result)).to be_empty
        expect(reveals(result)).to eq(["Outer::Thing", "Outer::Thing?", "Array[Outer::Thing]"])
      end

      it "still checks calls against the resolved class" do
        result = shadow_run("#{holder}.t.top_only\n")

        expect(undefined_methods(result)).to eq(["undefined method `top_only' for Outer::Thing"])
      end

      it "resolves to a class only the walked sources declare" do
        extra = <<~RUBY
          module Solo
            class Gadget
            end
            class Box < T::Struct
              const :g, Gadget
            end
          end
        RUBY
        result = struct_run("T.reveal_type(Solo::Box.new(g: Solo::Gadget.new).g)\n", extra_source: extra)

        expect(reveals(result)).to eq(["Solo::Gadget"])
      end

      it "reads a rooted constant without its leading `::`" do
        extra = <<~RUBY
          module Outer
            class Holder
              const :rooted, ::Thing
            end
          end
        RUBY
        result = struct_run("T.reveal_type(#{holder}.rooted)\n", extra_source: shadow_source + extra,
                                                                 extra_rbs: shadow_rbs)

        expect(reveals(result)).to eq(["Thing"])
      end

      it "reads a constant no namespace declares as Dynamic[top]" do
        result = shadow_run("T.reveal_type(#{holder}.ghost)\n")

        expect(reveals(result)).to eq(["Dynamic[top]"])
      end
    end

    # Round-2 review shapes: a top-level `Thing` exists, but Ruby would find another `Thing` first —
    # through the superclass, an included module, or a constant alias in the nesting. Each reads
    # `Dynamic[top]` rather than the top-level class.
    describe "a relative constant a top-level class does not answer" do
      let(:ancestry_rbs) do
        <<~RBS
          class Thing
            def top_only: () -> Integer
          end
          class Base < ::T::Struct
            class Thing
              def base_thing: () -> Integer
            end
          end
          class Kid < Base
          end
          module Mix
            class Thing
              def mix_thing: () -> Integer
            end
          end
          class WithMix < ::T::Struct
            include Mix
          end
          module Ns
            class Other
              def other_only: () -> Integer
            end
            class Al < ::T::Struct
            end
          end
          module GemMix
            class Thing
              def gem_thing: () -> Integer
            end
          end
          class WithGem < ::T::Struct
            include GemMix
          end
          module RbsNs
            Thing: Integer
            class Al2 < ::T::Struct
            end
          end
          module Lib
            module Inner
              class Thing
                def inner_thing: () -> Integer
              end
            end
          end
          module Outer
            module Helpers
              class Thing
                def helper_thing: () -> Integer
              end
            end
          end
        RBS
      end

      # Each shape runs with only the top-level `Thing` beside it, so the check that declines it is the
      # one under test rather than another shape's walked `*::Thing`.
      def ancestry_run(shape, call)
        struct_run("T.reveal_type(#{call})\n", extra_source: "class Thing; def top_only = 2; end\n#{shape}",
                                               extra_rbs: ancestry_rbs)
      end

      {
        "a superclass's nested class" => [
          "class Base < T::Struct; class Thing; def base_thing = 3; end; end\n" \
          "class Kid < Base; const :via_super, Thing; end",
          "Kid.new(via_super: Base::Thing.new).via_super"
        ],
        "an included module's nested class" => [
          "module Mix; class Thing; def mix_thing = 4; end; end\n" \
          "class WithMix < T::Struct; include Mix; const :via_mix, Thing; end",
          "WithMix.new(via_mix: Mix::Thing.new).via_mix"
        ],
        "a constant alias in the nesting" => [
          "module Ns\n  class Other; def other_only = 5; end\n  Thing = Other\n  " \
          "class Al < T::Struct; const :aliased, Thing; end\nend",
          "Ns::Al.new(aliased: Ns::Other.new).aliased"
        ],
        "an RBS-only included module's nested class" => [
          "class WithGem < T::Struct; include GemMix; const :via_gem, Thing; end",
          "WithGem.new(via_gem: GemMix::Thing.new).via_gem"
        ],
        "an RBS-only constant in the nesting" => [
          "module RbsNs\n  class Al2 < T::Struct; const :aliased, Thing; end\nend",
          "RbsNs::Al2.new(aliased: 1).aliased"
        ],
        "a transitive include of an RBS-only module" => [
          "module Wrapper; include Lib::Inner; end\n" \
          "class Trans < T::Struct; include Wrapper; const :via_trans, Thing; end",
          "Trans.new(via_trans: Lib::Inner::Thing.new).via_trans"
        ],
        "a namespace-relative include of an RBS-only module" => [
          "module Outer\n  class S < T::Struct; include Helpers; const :x, Thing; end\nend",
          "Outer::S.new(x: Outer::Helpers::Thing.new).x"
        ],
        "a direct include of a module declaring no such class" => [
          "module Bare; end\nclass Direct < T::Struct; include Bare; const :d, Thing; end",
          "Direct.new(d: Thing.new).d"
        ],
        "a prepend" => [
          "module Bare; end\nclass Pre < T::Struct; prepend Bare; const :p, Thing; end",
          "Pre.new(p: Thing.new).p"
        ],
        "an include on a walked superclass" => [
          "module Bare; end\nclass Mid < T::Struct; include Bare; end\nclass Low < Mid; const :l, Thing; end",
          "Low.new(l: Thing.new).l"
        ],
        "an unrelated walked class of the same name" => [
          "module Elsewhere; class Thing; end; end\n" \
          "class Plainer < T::Struct; const :plain, Thing; end",
          "Plainer.new(plain: Thing.new).plain"
        ]
      }.each do |label, (shape, call)|
        it "declines the top-level class when #{label} may answer instead" do
          result = ancestry_run(shape, call)

          expect(undefined_methods(result)).to be_empty
          expect(reveals(result)).to eq(["Dynamic[top]"])
        end
      end

      it "answers the top-level class when nothing else could" do
        result = ancestry_run("class Lone < T::Struct; const :lone, Thing; end", "Lone.new(lone: Thing.new).lone")

        expect(reveals(result)).to eq(["Thing"])
      end
    end

    it "answers no writer for `prop` with `immutable: true`" do
      extra = <<~RUBY
        class Doc
          prop :locked, Integer, immutable: true
        end
      RUBY
      result = struct_run("Doc.new(count: 1, title: \"t\").locked = 1\n", extra_source: extra)

      expect(undefined_methods(result)).to eq(["undefined method `locked=' for Doc"])
    end

    it "lets an `attr_reader` of the same name win over the `prop`" do
      extra = <<~RUBY
        class Loose
          attr_reader :width
        end
      RUBY
      result = struct_run("T.reveal_type(Loose.new(width: 1.0).width)\n", extra_source: extra)

      expect(reveals(result)).to eq(["Dynamic[top]"])
    end

    it "lets a visibility-wrapped `def` of the same name win over the `prop`" do
      extra = <<~RUBY
        class Loose
          private def width = "w"
        end
      RUBY
      result = struct_run("T.reveal_type(Loose.new(width: 1.0).width)\n", extra_source: extra)

      expect(reveals(result)).to eq(['"w"'])
    end

    it "lets a `def` in the struct body win over the `prop` of the same name" do
      result = struct_run("T.reveal_type(Doc.new(count: 1, title: \"t\").label)\n")

      expect(reveals(result)).to eq(["42"])
    end

    it "synthesises nothing for a `prop` call outside the T::Struct family" do
      result = struct_run("Plain.new.ghost\n")

      expect(undefined_methods(result)).to eq(["undefined method `ghost' for Plain"])
    end

    it "keeps a conditional `prop` quiet without claiming its type" do
      result = struct_run("T.reveal_type(Cond.new.maybe)\n")

      expect(undefined_methods(result)).to be_empty
      expect(reveals(result)).to eq(["Dynamic[top]"])
    end

    it "keeps the unconditional `prop`'s type when a conditional one repeats the name" do
      result = struct_run("T.reveal_type(Cond.new.both)\n")

      expect(reveals(result)).to eq(["Integer"])
    end

    it "answers no writer under T::ImmutableStruct, whose `prop` raises at runtime" do
      result = struct_run("Frail.new.weight = 1\n")

      expect(undefined_methods(result)).to eq(["undefined method `weight=' for Frail"])
    end

    it "types an implicit-self accessor call inside the struct's own method" do
      extra = <<~RUBY
        class Doc
          def shout = title.no_such_string_method
        end
      RUBY
      result = struct_run("", extra_source: extra)

      expect(undefined_methods(result)).to eq(["undefined method `no_such_string_method' for String"])
    end

    it "still reports a name no accessor declares" do
      result = struct_run("Doc.new(count: 1, title: \"t\").missing\n")

      expect(undefined_methods(result)).to eq(["undefined method `missing' for Doc"])
    end

    it "raises no argument diagnostic on the keyword constructor" do
      result = struct_run("Doc.new(count: 1, title: \"t\", note: nil)\nSubDoc.new(count: 1, title: \"t\", extra: :x)\n")

      expect(result.diagnostics.map(&:rule).grep(/\Acall\./)).to be_empty
    end

    it "answers an accessor read inside a block in value position" do
      result = struct_run(<<~RUBY)
        [Frozen.new(size: 1)].map { |f| { "size" => f.size } }
      RUBY

      expect(undefined_methods(result)).to be_empty
    end
  end

  describe "mixin chain resolution (ADR-11 slice 8)" do
    # Tapioca's standard DSL RBI shape. Slice 8 lifts sigs declared on a `Generated*` module up to the host
    # class via the recorded `include` / `extend` chain.

    let(:tapioca_include_rbi) do
      <<~RBI
        # typed: true
        class Post
          include GeneratedAttributeMethods
          module GeneratedAttributeMethods
            extend T::Sig
            sig { returns(String) }
            def body; end
          end
        end
      RBI
    end

    let(:tapioca_extend_rbi) do
      <<~RBI
        # typed: true
        class Post
          extend GeneratedClassMethods
          module GeneratedClassMethods
            extend T::Sig
            sig { params(id: Integer).returns(String) }
            def find(id); end
          end
        end
      RBI
    end

    let(:transitive_rbi) do
      <<~RBI
        # typed: true
        class Post
          include AttributeMixin
        end
        module AttributeMixin
          include InnerMixin
        end
        module InnerMixin
          extend T::Sig
          sig { returns(String) }
          def body; end
        end
      RBI
    end

    it "resolves `post.body` through the `include`d Generated module's sig" do
      result = run_plugin(
        source: "#{SIG_STUB}post = Post.new; post.body.upcase\n",
        files: {
          "app/models/post.rb" => "class Post; end\n",
          "sorbet/rbi/dsl/post.rbi" => tapioca_include_rbi
        },
        paths: ["demo.rb", "app/models/post.rb"]
      )
      # Plugin contributed `String` for `post.body`, so the chained `.upcase` resolves through String's RBS.
      expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
    end

    it "resolves `Post.find` through the `extend`ed Generated module's sig" do
      result = run_plugin(
        source: "#{SIG_STUB}Post.find(1).upcase\n",
        files: {
          "app/models/post.rb" => "class Post; end\n",
          "sorbet/rbi/dsl/post.rbi" => tapioca_extend_rbi
        },
        paths: ["demo.rb", "app/models/post.rb"]
      )
      # `extend M` lifts M's instance methods to singleton methods on the extending class. `Post.find` resolves
      # via `GeneratedClassMethods#find`, returning `String`.
      expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
    end

    it "walks transitive `include` chains across modules" do
      result = run_plugin(
        source: "#{SIG_STUB}post = Post.new; post.body.upcase\n",
        files: {
          "app/models/post.rb" => "class Post; end\n",
          "sorbet/rbi/dsl/post.rbi" => transitive_rbi
        },
        paths: ["demo.rb", "app/models/post.rb"]
      )
      expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
    end

    it "leaves `post.bogus` untouched when no module in the chain declares it" do
      result = run_plugin(
        source: "#{SIG_STUB}post = Post.new; post.bogus\n",
        files: {
          "app/models/post.rb" => "class Post; end\n",
          "sorbet/rbi/dsl/post.rbi" => tapioca_include_rbi
        },
        paths: ["demo.rb", "app/models/post.rb"]
      )
      # `bogus` isn't in any chained module — the plugin contributes nothing and no spurious sig lands on the
      # method. (`call.undefined-method` is silenced separately by Post being a non-RBS-known class.)
      expect(plugin_diagnostics(result)).to be_empty
    end
  end

  describe "RBI tree walking (ADR-11 slice 4)" do
    let(:gem_rbi) do
      <<~RBI
        # typed: true
        module Gem
          class Connection
            extend T::Sig
            sig { returns(Gem::Connection) }
            def self.open; new; end
            sig { returns(String) }
            def handshake; "ok"; end
          end
        end
      RBI
    end

    let(:mixed_rbi) do
      # Adjacent malformed (no terminus) + well-formed sigs. Slice 4 contract: malformed silently degrades; the
      # well-formed sig in the same file is still recorded.
      <<~RBI
        # typed: true
        module Gem
          class Mixed
            extend T::Sig
            sig { params(x: Integer) }
            def malformed(x); x; end
            sig { returns(String) }
            def well_formed; "ok"; end
          end
        end
      RBI
    end

    it "loads sigs from `sorbet/rbi/**/*.rbi` and contributes them at call sites" do
      result = run_plugin(
        source: "#{SIG_STUB}Gem::Connection.open.handshake\n",
        files: { "sorbet/rbi/gems/gem.rbi" => gem_rbi }
      )
      expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
    end

    it "tolerates malformed sigs in RBI files alongside well-formed ones in the same file" do
      result = run_plugin(
        source: "#{SIG_STUB}Gem::Mixed.new.well_formed.upcase\n",
        files: { "sorbet/rbi/shims/mixed.rbi" => mixed_rbi }
      )
      expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
      expect(plugin_diagnostics(result)).to be_empty
    end

    it "respects an empty `rbi_paths` to opt out of RBI loading entirely" do
      # With rbi_paths: [] the plugin doesn't walk the RBI; the RBI's sig is therefore never recorded. We only
      # assert that the opt-out doesn't crash the plugin.
      result = run_plugin(
        source: "#{SIG_STUB}Gem::Connection.open\n",
        files: { "sorbet/rbi/gems/gem.rbi" => gem_rbi },
        plugin_entry: { "gem" => "rigor-sorbet", "config" => { "rbi_paths" => [] } }
      )
      expect(plugin_diagnostics(result)).to be_empty
    end
  end

  describe "sigil honoring (ADR-11 slice 5)" do
    it "skips a file marked `# typed: ignore` during catalog harvest" do
      # The RBI declares Slug.default_length, but the file is `# typed: ignore` so rigor-sorbet must not record
      # the sig. Without the contribution, the chained `.even?` call on the receiver wouldn't carry an Integer
      # type; we assert the silent-degradation outcome (no plugin diagnostic about the missing contribution,
      # no crash).
      ignored_rbi = <<~RBI
        # typed: ignore
        class Slug
          extend T::Sig
          sig { returns(Integer) }
          def self.default_length; 32; end
        end
      RBI

      result = run_plugin(
        source: SIG_STUB,
        files: { "sorbet/rbi/shims/slug.rbi" => ignored_rbi }
      )
      expect(plugin_diagnostics(result)).to be_empty
    end

    it "skips `# typed: false` sigs when enforce_sigil is on (default)" do
      # Sorbet itself doesn't enforce types at `# typed: false` — sigs are parsed but not used to surface
      # errors. Rigor mirrors that under the default `enforce_sigil: true`: the file's catalog entry is not
      # recorded, so the chained `.bit_length` call falls back to RBS / nominal dispatch as if the sig wasn't there.
      typed_false_rbi = <<~RBI
        # typed: false
        class Greeter
          extend T::Sig
          sig { returns(Integer) }
          def self.count; 1; end
        end
      RBI

      # Without the sig contribution, `Greeter.count.bit_length` has no inferred Integer return at the chained
      # call — we ASSERT no plugin recognised the sig (the diagnostic-trace check stays empty), not that the
      # downstream call resolves.
      result = run_plugin(
        source: "#{SIG_STUB}Greeter.count\n",
        files: { "sorbet/rbi/shims/greeter.rbi" => typed_false_rbi }
      )
      expect(plugin_diagnostics(result)).to be_empty
    end

    it "skips sigil-less files under enforce_sigil (defaults to :false)" do
      no_sigil_rbi = <<~RBI
        class Bareword
          extend T::Sig
          sig { returns(Integer) }
          def self.always; 1; end
        end
      RBI

      result = run_plugin(
        source: "#{SIG_STUB}Bareword.always\n",
        files: { "sorbet/rbi/shims/bareword.rbi" => no_sigil_rbi }
      )
      expect(plugin_diagnostics(result)).to be_empty
    end

    it "records sigs from `# typed: true`+ files under enforce_sigil (default)" do
      typed_true_rbi = <<~RBI
        # typed: true
        class Strict
          extend T::Sig
          sig { returns(Integer) }
          def self.value; 7; end
        end
      RBI

      result = run_plugin(
        source: "#{SIG_STUB}Strict.value.even?\n",
        files: { "sorbet/rbi/shims/strict.rbi" => typed_true_rbi }
      )
      expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
    end

    # Issue #4143 — the harvest reads a file through `Base#parse_source`, so an error prism 2.x reports and Ruby
    # 4.0 does not raise no longer drops the file's sigs.
    it "records sigs from a file whose only parse error the target Ruby does not raise" do
      rbi = <<~RBI
        # typed: true
        class Strict
          extend T::Sig
          sig { returns(Integer) }
          def self.value; CACHE ||= 7; end
        end
      RBI

      result = run_plugin(source: "#{SIG_STUB}Strict.value.upcase\n", files: { "sorbet/rbi/shims/strict.rbi" => rbi })
      expect(result.diagnostics.map(&:message)).to include(a_string_including("upcase' for Integer"))
    end

    it "restores pre-gate behaviour when enforce_sigil: false (records every sig)" do
      typed_false_rbi = <<~RBI
        # typed: false
        class Lenient
          extend T::Sig
          sig { returns(Integer) }
          def self.value; 7; end
        end
      RBI

      # Override default `enforce_sigil: true` via the plugin entry's config block. Now the `# typed: false`
      # file's sig DOES contribute, so the chained `.even?` resolves.
      result = run_plugin(
        source: "#{SIG_STUB}Lenient.value.even?\n",
        files: { "sorbet/rbi/shims/lenient.rbi" => typed_false_rbi },
        plugin_entry: { "gem" => "rigor-sorbet", "config" => { "enforce_sigil" => false } }
      )
      expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
    end
  end

  describe "per-call-site assertion gating (ADR-11 deferred follow-up)" do
    # Sorbet itself only enforces type errors at `# typed: true` and above. The harvest-time `enforce_sigil`
    # gate already mirrors that for cataloged sigs; this gate extends the same discipline to caller-side
    # assertion recognisers (`T.let` / `T.cast` / `T.must` / `T.bind` / `T.assert_type!` / `T.reveal_type` /
    # `T.unsafe`).
    #
    # Behaviour observability: the suppressed `T.reveal_type` never records a `record_reveal_type_call`, so
    # `diagnostics_for_file` emits no `reveal-type` :info diagnostic. We use that as the smoke signal: the
    # diagnostic IS / IS-NOT present.

    it "fires assertion recognisers at `# typed: true` files (default enforce_sigil)" do
      source = <<~RUBY
        # typed: true
        #{SIG_STUB}
        n = T.let(3, Integer)
        T.reveal_type(n)
      RUBY

      diag = run_plugin(source: source).diagnostics.find { |d| d.rule == "reveal-type" }
      expect(diag).not_to be_nil
    end

    it "suppresses assertion recognisers at `# typed: false` files (default enforce_sigil)" do
      source = <<~RUBY
        # typed: false
        #{SIG_STUB}
        n = T.let(3, Integer)
        T.reveal_type(n)
      RUBY

      diag = run_plugin(source: source).diagnostics.find { |d| d.rule == "reveal-type" }
      expect(diag).to be_nil
    end

    it "suppresses assertion recognisers in sigil-less files (treated as `:false`)" do
      source = <<~RUBY
        #{SIG_STUB}
        n = T.let(3, Integer)
        T.reveal_type(n)
      RUBY

      diag = run_plugin(source: source).diagnostics.find { |d| d.rule == "reveal-type" }
      expect(diag).to be_nil
    end

    it "fires assertion recognisers regardless of sigil when enforce_sigil: false" do
      source = <<~RUBY
        # typed: false
        #{SIG_STUB}
        n = T.let(3, Integer)
        T.reveal_type(n)
      RUBY

      diag = run_plugin(
        source: source,
        plugin_entry: { "gem" => "rigor-sorbet", "config" => { "enforce_sigil" => false } }
      ).diagnostics.find { |d| d.rule == "reveal-type" }
      expect(diag).not_to be_nil
    end
  end

  describe "T.absurd exhaustiveness (ADR-11 slice 6)" do
    # Slice 6 relies on Rigor's existing flow-sensitive narrowing to decide whether the discriminant has been
    # narrowed to `bot` at the absurd call. `is_a?` narrowing is precise; `case`/`when` over symbols isn't (as
    # of v0.1.3 — covered by an open-question in ADR-11). Tests use the precise pattern so they exercise the
    # plugin's logic, not the engine's narrowing strength.

    it "stays silent when the discriminant narrows to bot via `is_a?`" do
      # `Constant<1>` minus `Integer` collapses to `bot`, so the else branch is unreachable and `T.absurd` is
      # correct.
      source = <<~RUBY
        #{SIG_STUB}
        val = 1
        if val.is_a?(Integer)
          puts(val)
        else
          T.absurd(val)
        end
      RUBY
      reachable = plugin_diagnostics(run_plugin(source: source)).select { |d| d.rule == "absurd-reachable" }
      expect(reachable).to be_empty
    end

    it "emits `absurd-reachable` when the discriminant remains reachable" do
      # `Integer` minus `String` is `Integer`, not `bot`, so the else branch IS reachable — `T.absurd` is wrong.
      source = <<~RUBY
        #{SIG_STUB}
        val = T.let(1, Integer)
        if val.is_a?(String)
          puts(val)
        else
          T.absurd(val)
        end
      RUBY
      reachable = plugin_diagnostics(run_plugin(source: source)).select { |d| d.rule == "absurd-reachable" }
      expect(reachable.size).to eq(1)
      expect(reachable.first.message).to include("did not narrow")
    end

    it "stays silent when the engine determines the entire else branch is dead before typing" do
      # `nil.nil?` is statically `true`, so the engine prunes the else branch entirely — the dynamic_return
      # hook is never called for the `T.absurd` and our recorded set stays empty.
      source = <<~RUBY
        #{SIG_STUB}
        val = nil
        if val.nil?
          puts("nil")
        else
          T.absurd(val)
        end
      RUBY
      reachable = plugin_diagnostics(run_plugin(source: source)).select { |d| d.rule == "absurd-reachable" }
      expect(reachable).to be_empty
    end
  end

  describe "type assertion recognition (ADR-11 slice 2)" do
    it "narrows `T.let(expr, T)` to the asserted type" do
      source = <<~RUBY
        #{SIG_STUB}
        # The literal `0` would normally infer to `Constant<0>`,
        # but `T.let(0, Integer)` widens to `Integer` so the
        # variable can hold any Integer in subsequent loops /
        # branches without "type changed" errors.
        x = T.let(0, Integer)
        x.even?
        x.bit_length
      RUBY

      result = run_plugin(source: source)
      expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
    end

    it "narrows `T.cast(expr, T)` the same way as T.let for static analysis" do
      source = <<~RUBY
        #{SIG_STUB}
        # Receiver type is opaque (`Object`); the cast asserts
        # `String` and lets the chained `.upcase` resolve.
        any_value = Object.new
        T.cast(any_value, String).upcase
      RUBY

      result = run_plugin(source: source)
      expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
    end

    it "narrows `T.must(expr)` to the inner type minus nil" do
      source = <<~RUBY
        #{SIG_STUB}
        # `T.let(nil, T.nilable(Integer))` is `Integer | nil`;
        # `T.must` strips the nil so `.even?` resolves on
        # `Integer` without a possibly-nil-receiver complaint.
        maybe = T.let(nil, T.nilable(Integer))
        T.must(maybe).even?
      RUBY

      result = run_plugin(source: source)
      undefined_or_nil = result.diagnostics.select do |d|
        %w[call.undefined-method call.possible-nil-receiver].include?(d.rule)
      end
      expect(undefined_or_nil).to be_empty
    end

    it "treats `T.unsafe(expr)` as `Dynamic[top]` so any chained call is silenced" do
      source = <<~RUBY
        #{SIG_STUB}
        class Mystery
          extend T::Sig
          sig { returns(Integer) }
          def self.from_int; 1; end
        end
        # T.unsafe forces the result back to untyped, which
        # silences `call.undefined-method` for any subsequent
        # call against unknown methods on the value.
        T.unsafe(Mystery.from_int).never_defined_anywhere
      RUBY

      result = run_plugin(source: source)
      expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
    end

    it "leaves a non-Sorbet `T.let`-shaped call alone (different receiver)" do
      # If the user's project defines its own `T` constant that is NOT Sorbet's, the plugin should not
      # interfere. The recognizer keys on receiver name `T`; a renamed constant doesn't match and the call
      # falls through.
      source = <<~RUBY
        #{SIG_STUB}
        module NotSorbet
          def self.let(expr, type) = expr
        end
        NotSorbet.let("hello", String)
      RUBY

      diags = plugin_diagnostics(run_plugin(source: source))
      expect(diags).to be_empty
    end
  end

  describe "T.must_because + T.reveal_type (ADR-11 light follow-up)" do
    it "narrows `T.must_because(expr, \"reason\")` identically to T.must" do
      source = <<~RUBY
        #{SIG_STUB}
        # Same shape as the slice-2 T.must test, just with the
        # second-argument string explanation Sorbet supports.
        maybe = T.let(nil, T.nilable(Integer))
        T.must_because(maybe, "outer caller guarantees non-nil").even?
      RUBY

      result = run_plugin(source: source)
      undefined_or_nil = result.diagnostics.select do |d|
        %w[call.undefined-method call.possible-nil-receiver].include?(d.rule)
      end
      expect(undefined_or_nil).to be_empty
    end

    it "passes `T.reveal_type(expr)` through unchanged for chained call resolution" do
      source = <<~RUBY
        #{SIG_STUB}
        # T.reveal_type returns expr unchanged at runtime; the
        # static contribution preserves the inferred type so the
        # `.even?` chained call still resolves on Integer.
        n = T.let(3, Integer)
        T.reveal_type(n).even?
      RUBY

      result = run_plugin(source: source)
      expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
    end

    it "emits a `plugin.sorbet.reveal-type` :info diagnostic naming the inferred type" do
      # Per-call-site assertion gating (ADR-11 deferred follow-up): the `T.reveal_type` recogniser only fires
      # at files Sorbet itself would enforce. The sigil is required so the gate stays open.
      source = <<~RUBY
        # typed: true
        #{SIG_STUB}
        n = T.let(3, Integer)
        T.reveal_type(n)
      RUBY

      diag = run_plugin(source: source).diagnostics.find { |d| d.rule == "reveal-type" }

      expect(diag).not_to be_nil
      expect(diag.severity).to eq(:info)
      expect(diag.message).to include("T.reveal_type")
      expect(diag.message).to include("Integer")
    end
  end

  describe "T.assert_type! (T.bind / T.assert_type! priority slice 1)" do
    it "narrows the call's return to the asserted type (T.cast-compatible)" do
      source = <<~RUBY
        #{SIG_STUB}
        # T.assert_type! returns the asserted type so chained
        # calls resolve through it (same return-type contract
        # as T.cast).
        any_value = Object.new
        T.assert_type!(any_value, String).upcase
      RUBY

      result = run_plugin(source: source)
      expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
    end

    it "accepts a `method(:sym)` value asserted to be a Method (#4424)" do
      source = <<~RUBY
        # typed: true
        T.assert_type!("x".method(:upcase), Method)
      RUBY

      rules = run_plugin(source: source).diagnostics.map(&:rule)

      expect(rules).not_to include("assert-type-mismatch")
    end

    it "emits `plugin.sorbet.assert-type-mismatch` when the inferred type is provably incompatible" do
      # Per-call-site assertion gating (ADR-11 deferred follow-up): the `T.assert_type!` mismatch check only
      # fires at files Sorbet itself would enforce.
      source = <<~RUBY
        # typed: true
        #{SIG_STUB}
        # `s` is provably `Constant<"hello">`; asserting Integer
        # is definitely incompatible — the gradual-acceptance
        # check returns :no, so the plugin records a mismatch.
        s = "hello"
        T.assert_type!(s, Integer)
      RUBY

      diag = run_plugin(source: source).diagnostics.find { |d| d.rule == "assert-type-mismatch" }

      expect(diag).not_to be_nil
      expect(diag.severity).to eq(:error)
      expect(diag.message).to include("Integer")
    end

    it "stays silent when the inferred type is Dynamic (gradual consistency)" do
      source = <<~RUBY
        #{SIG_STUB}
        # T.unsafe widens the value back to Dynamic[top]; under
        # gradual consistency, the assertion is silenced.
        opaque = T.unsafe(Object.new)
        T.assert_type!(opaque, Integer)
      RUBY

      diags = run_plugin(source: source).diagnostics.select { |d| d.rule == "assert-type-mismatch" }
      expect(diags).to be_empty
    end

    it "stays silent when the inferred type is :maybe-compatible (trust the user)" do
      source = <<~RUBY
        #{SIG_STUB}
        # `n` is Integer (literal-folded). Asserting Integer is
        # definitely compatible (:yes) — no diagnostic.
        n = T.let(3, Integer)
        T.assert_type!(n, Integer)
      RUBY

      diags = run_plugin(source: source).diagnostics.select { |d| d.rule == "assert-type-mismatch" }
      expect(diags).to be_empty
    end
  end

  describe "T.bind (T.bind / T.assert_type! priority slice 3)" do
    it "narrows self in a block via post_return_facts(target_kind: :self)" do
      # Without T.bind, an implicit-self call to `upcase` at top level would emit `call.undefined-method`
      # (default self is Object). After `T.bind(self, String)`, the engine narrows self to String, and
      # `upcase` resolves on the narrowed self via the standard String method dispatch.
      source = <<~RUBY
        #{SIG_STUB}
        T.bind(self, String)
        upcase
      RUBY

      result = run_plugin(source: source)
      expect(result.diagnostics.select { |d| d.rule == "call.undefined-method" }).to be_empty
    end

    it "rejects non-self first argument silently (matches Sorbet's contract)" do
      source = <<~RUBY
        #{SIG_STUB}
        # `T.bind(other, String)` is invalid Sorbet syntax —
        # bind is self-only. The recogniser declines, the call
        # falls through to RBS (no sig), and Rigor stays silent.
        other = Object.new
        T.bind(other, String)
      RUBY

      diags = run_plugin(source: source).diagnostics.select do |d|
        d.source_family == "plugin.sorbet"
      end
      expect(diags).to be_empty
    end
  end

  # Issue #4233 — the two types name text of two encodings, which could not be joined into one message.
  it "reports an assertion between types named in two encodings" do
    demo = "# coding: iso-8859-1\n# typed: true\n#{SIG_STUB}class Th\xE9; end\nT.assert_type!(Maker.sym, Th\xE9)\n".b
    result = run_plugin(source: demo, files: { "maker.rb" => "class Maker\n  def self.sym = :é\nend\n" },
                        paths: ["demo.rb", "maker.rb"])

    expect(result.diagnostics.find { |d| d.rule == "assert-type-mismatch" }&.message)
      .to eq("`T.assert_type!` failed: inferred type :é is not compatible with asserted type Thé.")
  end
end
