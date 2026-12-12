# frozen_string_literal: true

require "fileutils"
require "tmpdir"

# Issues #2230 and #2224 — the spelling sig-gen gives a core class in what it writes. Each example runs the
# generator and the writer over a fixture project and checks the written `sig/` with `RBS::Validator` and the
# definition builder, over the core signatures plus the project's own.
RSpec.describe Rigor::SigGen::Generator do
  let(:tmpdir) { Dir.mktmpdir }

  after { FileUtils.remove_entry(tmpdir) }

  def configuration
    Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge("paths" => ["lib"], "signature_paths" => ["sig"])
    )
  end

  # Writes `files` (relative path => contents) under the fixture root, runs `sig-gen --write` there, and returns
  # the generated `sig/<name>.rbs` for `lib/<name>.rb`.
  def generate(files, name:)
    files.each do |rel, contents|
      full = File.join(tmpdir, rel)
      FileUtils.mkdir_p(File.dirname(full))
      File.write(full, contents)
    end
    Dir.chdir(tmpdir) do
      candidates = described_class.new(configuration: configuration, paths: ["lib"]).run
      mapper = Rigor::SigGen::PathMapper.new(configuration: configuration, project_root: tmpdir)
      Rigor::SigGen::Writer.new(path_mapper: mapper).write_all(candidates)
    end
    File.read(File.join(tmpdir, "sig/#{name}.rbs"))
  end

  # What `rbs validate` would reject in the fixture's `sig/`: each declaration's ancestry and member types, as
  # error classes.
  def validation_errors
    loader = RBS::EnvironmentLoader.new
    loader.add(path: Pathname(File.join(tmpdir, "sig")))
    env = RBS::Environment.from_loader(loader).resolve_type_names
    builder = RBS::DefinitionBuilder.new(env: env)
    validator = RBS::Validator.new(env: env, resolver: RBS::Resolver::TypeNameResolver.build(env))
    project_class_entries(env).flat_map { |name, entry| declaration_errors(name, entry, builder, validator) }
  end

  def project_class_entries(env)
    env.class_decls.select do |_name, entry|
      entry.each_decl.any? { |decl| decl.location.buffer.name.to_s.start_with?(tmpdir) }
    end
  end

  def declaration_errors(name, entry, builder, validator)
    errors = []
    %i[build_instance build_singleton].each do |build|
      builder.public_send(build, name)
    rescue RBS::BaseError => e
      errors << e.class
    end
    entry.each_decl do |decl|
      decl.members.grep(RBS::AST::Members::MethodDefinition).each do |member|
        member.overloads.each do |overload|
          overload.method_type.each_type { |type| validator.validate_type(type, context: nil) }
        rescue RBS::BaseError => e
          errors << e.class
        end
      end
    end
    errors
  end

  describe "a core type name a namespace shadows (#2230)" do
    it "anchors a generic core name the owner's own namespace declares" do
      written = generate(
        {
          "lib/foo.rb" => "require \"set\"\nmodule Foo\n  class Set; end\n  def self.make = ::Set[1]\nend\n",
          "sig/foo_set.rbs" => "class Foo::Set\nend\n"
        },
        name: "foo"
      )

      expect(written).to include("def self.make: () -> ::Set[untyped]")
      expect(validation_errors).to be_empty
    end

    it "anchors a non-generic core name, which would otherwise type the method as the project class" do
      written = generate(
        {
          "lib/foo.rb" => "module Foo\n  class Integer; end\n  def self.num = rand(10)\nend\n",
          "sig/foo_integer.rbs" => "class Foo::Integer\nend\n"
        },
        name: "foo"
      )

      expect(written).to include("def self.num: () -> ::Integer")
      expect(validation_errors).to be_empty
    end

    it "anchors a name an enclosing namespace shadows" do
      written = generate(
        {
          "lib/outer.rb" => <<~RUBY,
            require "set"
            module Outer
              class Set; end
              class Inner
                def make = ::Set[1]
              end
            end
          RUBY
          "sig/outer_set.rbs" => "class Outer::Set\nend\n"
        },
        name: "outer"
      )

      expect(written).to include("def make: () -> ::Set[untyped]")
      expect(validation_errors).to be_empty
    end

    it "anchors the name when only `sig/` declares the shadowing class" do
      written = generate(
        {
          "lib/foo.rb" => "require \"set\"\nmodule Foo\n  def self.make = ::Set[1]\nend\n",
          "sig/foo_set.rbs" => "class Foo::Set\nend\n"
        },
        name: "foo"
      )

      expect(written).to include("def self.make: () -> ::Set[untyped]")
      expect(validation_errors).to be_empty
    end

    it "anchors the name when only the source declares the shadowing class" do
      written = generate(
        { "lib/foo.rb" => "require \"set\"\nmodule Foo\n  class Set; end\n  def self.make = ::Set[1]\nend\n" },
        name: "foo"
      )

      expect(written).to include("def self.make: () -> ::Set[untyped]")
      expect(validation_errors).to be_empty
    end

    it "keeps the unqualified spelling where nothing shadows the name" do
      written = generate(
        { "lib/bar.rb" => "require \"set\"\nmodule Bar\n  def self.make = ::Set[1]\n  def self.num = rand(10)\nend\n" },
        name: "bar"
      )

      expect(written).to include("def self.make: () -> Set[untyped]", "def self.num: () -> Integer")
      expect(validation_errors).to be_empty
    end
  end

  describe "an empty subclass of a core class (#2224)" do
    let(:source) do
      <<~RUBY
        require "set"
        class MyHash < Hash; end
        class MyArray < Array; end
        class MySet < Set; end
        class MyStruct < Struct; end
        class Maker
          def hash_ = MyHash.new
          def array_ = MyArray.new
          def set_ = MySet.new
          def struct_ = MyStruct
        end
      RUBY
    end

    it "declares each one with its superclass's type arguments, so a method returning it resolves" do
      written = generate({ "lib/subs.rb" => source }, name: "subs")

      expect(written).to include(
        "class MyHash < ::Hash[untyped, untyped]\nend",
        "class MyArray < ::Array[untyped]\nend",
        "class MySet < ::Set[untyped]\nend",
        "class MyStruct < ::Struct[untyped]\nend",
        "def hash_: () -> MyHash"
      )
      expect(validation_errors).to be_empty
    end

    # Issue #3496 — the chain above a core class: a subclass of a core-subclass shell is itself
    # undeclared, so a method returning it writes a type name `rbs validate` cannot resolve.
    it "declares a subclass of a core-subclass shell, and its own subclass (#3496)" do
      written = generate(
        { "lib/chain.rb" => <<~RUBY },
          class MyHash < Hash; end
          class SubHash < MyHash; end
          class SubSubHash < SubHash; end
          class Maker
            def make_sub = SubHash.new
            def make_subsub = SubSubHash.new
          end
        RUBY
        name: "chain"
      )

      expect(written).to include(
        "class MyHash < ::Hash[untyped, untyped]\nend",
        "class SubHash < ::MyHash\nend",
        "class SubSubHash < ::SubHash\nend",
        "def make_sub: () -> SubHash"
      )
      expect(validation_errors).to be_empty
    end

    it "declares the chain when the shells and the use sit in different files (#3496)" do
      written = generate(
        {
          "lib/shapes.rb" => "class MyHash < Hash; end\nclass SubHash < MyHash; end\n",
          "lib/maker.rb" => "class Maker\n  def make_sub = SubHash.new\nend\n"
        },
        name: "maker"
      )

      expect(written).to include("def make_sub: () -> SubHash")
      expect(validation_errors).to be_empty
    end

    # Issue #3496 (review) — a namespaced chain: the links resolve through the lexical nesting, not
    # by the bare superclass token, so `NotFound < AppError` inside `App` finds `App::AppError`.
    it "declares a namespaced chain above a core class (#3496)" do
      written = generate(
        { "lib/errors.rb" => <<~RUBY },
          module App
            class AppError < StandardError; end
            class NotFound < AppError; end
            class Raiser
              def err = NotFound.new("x")
            end
          end
        RUBY
        name: "errors"
      )

      expect(written).to include("class NotFound < ::App::AppError")
      expect(validation_errors).to be_empty
    end

    # Issue #3496 (review) — a plain subclass of a meta-defined class (`Data.define`) chains to the
    # core layout through the meta class's recorded nestings entry.
    it "declares a subclass of a meta-defined core layout (#3496)" do
      written = generate(
        { "lib/points.rb" => <<~RUBY },
          MyData = Data.define(:x)
          class Sub < MyData; end
          class Maker
            def make_sub = Sub.new(1)
          end
        RUBY
        name: "points"
      )

      expect(written).to include("class Sub < ::MyData", "def make_sub: () -> Sub")
      expect(validation_errors).to be_empty
    end

    # Issue #3496 (review) — the declaring file has written candidates of its own: the shells ride
    # there (with their superclass spellings), and the using file's signature resolves across files.
    it "declares the chain beside written candidates in the declaring file (#3496)" do
      written = generate(
        {
          "lib/shapes.rb" => "class MyHash < Hash; end\nclass SubHash < MyHash; end\n" \
                             "class Thing\n  def size = 1\nend\n",
          "lib/maker.rb" => "class Maker\n  def make_sub = SubHash.new\nend\n"
        },
        name: "maker"
      )

      expect(written).to include("def make_sub: () -> SubHash")
      expect(validation_errors).to be_empty
    end

    # Round 2 (F-E) — the declaring file's only candidates are skipped, so the shells fall
    # back to the referencing file; and the fallback shells carry their superclass spelling.
    it "carries the chain when the declaring file's only method is skipped (#3496 review)" do
      written = generate(
        {
          "lib/shapes.rb" => "class MyHash < Hash; end\nclass SubHash < MyHash; end\n" \
                             "class Thing\n  def dyn(x) = x.foo\nend\n",
          "lib/maker.rb" => "class Maker\n  def make_sub = SubHash.new\nend\n"
        },
        name: "maker"
      )

      expect(written).to include("def make_sub: () -> SubHash")
      expect(validation_errors).to be_empty
    end

    it "carries the chain when sig/ already declares the declaring file (#3496 review)" do
      written = generate(
        {
          "lib/shapes.rb" => "class MyHash < Hash; end\nclass SubHash < MyHash; end\n" \
                             "class Thing\n  def x = 1\nend\n",
          "sig/shapes.rbs" => "class Thing\n  def x: () -> 1\nend\n",
          "lib/maker.rb" => "class Maker\n  def make_sub = SubHash.new\nend\n"
        },
        name: "maker"
      )

      expect(written).to include("def make_sub: () -> SubHash")
      expect(validation_errors).to be_empty
    end

    it "spells the superclass on a fallback shell (#3496 review)" do
      written = generate(
        {
          "lib/shapes.rb" => "class MyHash < Hash; end\nclass SubHash < MyHash; end\n",
          "lib/maker.rb" => "class Maker\n  def make_sub = SubHash.new\nend\n"
        },
        name: "maker"
      )

      expect(written).to include("class SubHash < ::MyHash")
      expect(validation_errors).to be_empty
    end

    # Round 2 (F-A) — spellings resolve again after sheltering, so a chain link two project
    # classes above the core link names the emitted class, not the raw token.
    it "declares a namespaced chain two links deep in the declaring file (#3496 review)" do
      written = generate(
        {
          "lib/shadow.rb" => <<~RUBY
            class Base; end
            module App
              class Base < StandardError; end
              class Mid < Base; end
              class Leaf < Mid; end
              class Raiser
                def err = Leaf.new("x")
              end
            end
          RUBY
        },
        name: "shadow"
      )

      expect(written).to include("class Leaf < ::App::Mid")
      expect(written).to include("class Mid < ::App::Base")
      expect(validation_errors).to be_empty
    end

    it "declares a namespaced chain when only the using file is written (#3496 review)" do
      written = generate(
        {
          "lib/shapes.rb" => "module App\n  class AppError < StandardError; end\n  " \
                             "class NotFound < AppError; end\nend\n",
          "lib/maker.rb" => "module App\n  class Raiser\n    def err = NotFound.new(\"x\")\n  end\nend\n"
        },
        name: "maker"
      )

      expect(written).to include("class NotFound < ::App::AppError")
      expect(validation_errors).to be_empty
    end

    # Round 2 (F-B) — the declaring file is written at shelter time but a later demotion
    # (unsigned override) leaves it nothing to write: the second shelter re-homes the chain.
    it "carries the chain when a later demotion unwrites the declaring file (#3496 review)" do
      written = generate(
        {
          "lib/errors.rb" => <<~RUBY,
            module Lib
              class Error < StandardError; end
              class SubError < Error; end
              class Base
                def t(_x) = nil
              end
              class Over < Base
                def t(x) = x.foo
              end
            end
          RUBY
          "lib/maker.rb" => "class Maker\n  def make_err = Lib::SubError.new(\"x\")\nend\n"
        },
        name: "maker"
      )

      expect(written).to include("SubError")
      expect(validation_errors).to be_empty
    end

    # Round 2 (F-C/F-D) — a mid-chain link only a committed signature declares still ends a
    # chain the leaf shells against; a self-named superclass token falls through (#2579).
    it "declares a leaf whose mid-chain link lives only in sig/ (#3496 review)" do
      written = generate(
        {
          "sig/mid.rbs" => "class Mid < ::Hash[untyped, untyped]\nend\n",
          "lib/leaf.rb" => "class Leaf < Mid; end\nclass Maker\n  def m = Leaf.new\nend\n"
        },
        name: "leaf"
      )

      expect(written).to include("class Leaf < ::Mid")
      expect(validation_errors).to be_empty
    end

    it "chains through a self-named superclass to the outer same-name class (#3496 review)" do
      written = generate(
        {
          "lib/nest.rb" => <<~RUBY
            module A
              class B < StandardError; end
              module C
                class B < B; end
                class Raiser
                  def err = B.new("x")
                end
              end
            end
          RUBY
        },
        name: "nest"
      )

      expect(written).to include("class B < ::A::B")
      expect(validation_errors).to be_empty
    end

    it "declares a non-generic one bare" do
      written = generate(
        { "lib/errors.rb" => "class MyError < StandardError; end\nclass Raiser\n  def err = MyError.new\nend\n" },
        name: "errors"
      )

      expect(written).to include("class MyError < ::StandardError\nend")
      expect(validation_errors).to be_empty
    end

    it "leaves a class another signature already declares to that declaration" do
      written = generate(
        { "lib/subs.rb" => source, "sig/my_hash.rbs" => "class MyHash < ::Hash[untyped, untyped]\nend\n" },
        name: "subs"
      )

      expect(written).not_to include("class MyHash")
      expect(written).to include("class MyArray < ::Array[untyped]")
      expect(validation_errors).to be_empty
    end

    # A shell rides on its file's candidates, and the writer writes no file without one it acts on. A subclass in
    # another file must not be written against a shell that never reached disk: it is demoted, as before #2224.
    context "when the shell's own file has nothing to write" do
      let(:subclass) { in_lib("class NotFound < Error", "  def code = 404", "end") }

      # `lines` wrapped in `module Lib`, each indented one level.
      def in_lib(*lines)
        "module Lib\n#{lines.map { |line| "  #{line}\n" }.join}end\n"
      end

      def run_generator(files)
        files.each do |rel, contents|
          full = File.join(tmpdir, rel)
          FileUtils.mkdir_p(File.dirname(full))
          File.write(full, contents)
        end
        Dir.chdir(tmpdir) do
          generator = described_class.new(configuration: configuration, paths: ["lib"])
          candidates = generator.run
          mapper = Rigor::SigGen::PathMapper.new(configuration: configuration, project_root: tmpdir)
          Rigor::SigGen::Writer.new(path_mapper: mapper).write_all(candidates)
          [candidates, generator]
        end
      end

      def expect_subclass_demoted(candidates, generator)
        code = candidates.find { |c| c.method_name == :code }
        expect(code.classification).to eq(Rigor::SigGen::Classification::SKIPPED)
        expect(code.skip_reason).to eq(:unresolvable_superclass)
        expect(generator.unresolvable_superclasses).to include("Lib::NotFound")
        expect(File).not_to exist(File.join(tmpdir, "sig/sub.rbs"))
        expect(validation_errors).to be_empty
      end

      it "demotes the subclass when every method in that file is skipped" do
        candidates, generator = run_generator(
          "lib/errors.rb" => in_lib("class Error < StandardError; end", "class Thing", "  def dyn(x) = x.foo", "end"),
          "lib/sub.rb" => subclass
        )

        expect(File).not_to exist(File.join(tmpdir, "sig/errors.rbs"))
        expect_subclass_demoted(candidates, generator)
      end

      it "demotes the subclass when `sig/` already declares every method in that file" do
        candidates, generator = run_generator(
          "lib/errors.rb" => in_lib("class Error < StandardError; end", "class Thing", "  def x = 1", "end"),
          "sig/errors.rbs" => "module Lib\n  class Thing\n    def x: () -> Integer\n  end\nend\n",
          "lib/sub.rb" => subclass
        )

        expect(File.read(File.join(tmpdir, "sig/errors.rbs"))).not_to include("Error")
        expect_subclass_demoted(candidates, generator)
      end

      it "demotes the subclass when the file's only written class is itself demoted for its superclass" do
        candidates, generator = run_generator(
          "lib/errors.rb" => in_lib("class Error < StandardError; end", "class Thing < Missing", "  def x = 1", "end"),
          "lib/sub.rb" => subclass
        )

        expect(File).not_to exist(File.join(tmpdir, "sig/errors.rbs"))
        expect_subclass_demoted(candidates, generator)
      end

      # Repro C: without `--overwrite` the writer leaves a declared method alone, so a tighter return writes nothing.
      it "demotes the subclass when the file's only proposal is a tighter return the writer will not apply" do
        candidates, generator = run_generator(
          "lib/errors.rb" => in_lib("class Error < StandardError; end", "class Thing", "  def x = rand(10)", "end"),
          "sig/errors.rbs" => in_lib("class Thing", "  def x: () -> Numeric", "end"),
          "lib/sub.rb" => subclass
        )

        expect(candidates.find { |c| c.method_name == :x }.classification)
          .to eq(Rigor::SigGen::Classification::TIGHTER_RETURN)
        expect(File.read(File.join(tmpdir, "sig/errors.rbs"))).not_to include("Error")
        expect_subclass_demoted(candidates, generator)
      end

      # The token is resolved to the class Ruby means, `Lib::Error`, whether or not its shell is written. Left as
      # `Error`, it would resolve to the top-level class `sig/` declares, and the subclass would be written against
      # the wrong superclass.
      it "resolves the superclass to the unwritten shell rather than a top-level class of the same name" do
        candidates, generator = run_generator(
          "lib/errors.rb" => in_lib("class Error < StandardError; end", "class Thing", "  def dyn(x) = x.foo", "end"),
          "sig/top_error.rbs" => "class Error\nend\n",
          "lib/sub.rb" => subclass
        )

        expect(generator.unresolvable_superclasses).to eq("Lib::NotFound" => "Lib::Error")
        expect_subclass_demoted(candidates, generator)
      end

      # Two steps of the cascade: `Thing`'s demotion unwrites `Error`, which demotes `Middle`, which unwrites `Leaf`.
      it "follows a chain of shells each demoted by the one before" do
        candidates, generator = run_generator(
          "lib/errors.rb" => in_lib("class Error < StandardError; end", "class Thing < Missing", "  def x = 1", "end"),
          "lib/middle.rb" => in_lib("class Leaf < StandardError; end", "class Middle < Error", "  def m = 1", "end"),
          "lib/sub.rb" => "module Lib\n  class NotFound < Leaf\n    def code = 404\n  end\nend\n"
        )

        expect(File).not_to exist(File.join(tmpdir, "sig/middle.rbs"))
        expect_subclass_demoted(candidates, generator)
      end

      it "demotes the subclass when the file's only written method is demoted for an unsigned override" do
        candidates, generator = run_generator(
          "lib/errors.rb" => <<~RUBY,
            module Lib
              class Error < StandardError; end
              class Base
                def t(_x) = nil
              end
              class Over < Base
                def t(x) = x.foo
              end
            end
          RUBY
          "lib/sub.rb" => subclass
        )

        expect(File).not_to exist(File.join(tmpdir, "sig/errors.rbs"))
        expect_subclass_demoted(candidates, generator)
      end

      # The other side: when the shell's file IS written, the subclass rests on it and is declared.
      it "declares the subclass when the shell's file is written" do
        run_generator(
          "lib/errors.rb" => in_lib("class Error < StandardError; end", "class Thing", "  def x = 1", "end"),
          "lib/sub.rb" => subclass
        )

        expect(File.read(File.join(tmpdir, "sig/errors.rbs"))).to include("class Error < ::StandardError")
        expect(File.read(File.join(tmpdir, "sig/sub.rbs"))).to include("class NotFound < ::Lib::Error")
        expect(validation_errors).to be_empty
      end
    end

    # A guard on the issue's scope: a subclass of a project class keeps the pre-#2224 output.
    it "declares no empty subclass of a project class" do
      written = generate(
        { "lib/base.rb" => "class Base\n  def x = 1\nend\nclass Sub < Base; end\nclass Maker\n  def s = 1\nend\n" },
        name: "base"
      )

      expect(written).not_to include("class Sub")
    end

    # A guard: the shadowed superclass is the project's own, which is not this issue's case.
    it "declares no subclass whose superclass name the header's nesting shadows" do
      written = generate(
        {
          "lib/foo.rb" => <<~RUBY
            module Foo
              class Hash; end
              class MyHash < Hash; end
              def self.make = 1
            end
          RUBY
        },
        name: "foo"
      )

      expect(written).not_to include("MyHash")
    end
  end

  # A rooted superclass names exactly one class. Ruby reads `class Sub2 < ::Hash` inside a `module Foo` that
  # declares `Foo::Hash` as core's `Hash`, and the bare `< Hash` beside it as `Foo::Hash`.
  describe "a rooted superclass token (#2459)" do
    it "keeps the anchor past a namespace class of the same name, with the core class's type arguments" do
      written = generate(
        { "lib/foo.rb" => "module Foo\n  class Hash; def x = 1; end\n  class Sub2 < ::Hash; def y = 1; end\nend\n" },
        name: "foo"
      )

      expect(written).to include("class Sub2 < ::Hash[untyped, untyped]\n    def y: () -> 1")
      expect(validation_errors).to be_empty
    end

    it "declares an empty subclass of a rooted core class the nesting shadows" do
      written = generate(
        { "lib/bar.rb" => "module Bar\n  class Set; def x = 1; end\n  class Sub < ::Set; end\nend\n" },
        name: "bar"
      )

      expect(written).to include("class Sub < ::Set[untyped]\n  end")
      expect(validation_errors).to be_empty
    end

    # A guard (control): the unanchored token keeps #722's resolution, which the anchor work must not disturb.
    it "still resolves an unanchored token against the nesting" do
      written = generate(
        { "lib/foo.rb" => "module Foo\n  class Hash; def x = 1; end\n  class Sub3 < Hash; def z = 1; end\nend\n" },
        name: "foo"
      )

      expect(written).to include("class Sub3 < ::Foo::Hash\n")
      expect(validation_errors).to be_empty
    end

    it "counts a rooted project superclass this run declares as resolvable" do
      generate(
        {
          "lib/base.rb" => "module A\n  class Base\n    def b = 1\n  end\nend\n",
          "lib/b.rb" => "module A\n  class B < ::A::Base\n    def c = 1\n  end\nend\n"
        },
        name: "base"
      )

      expect(File.read(File.join(tmpdir, "sig/b.rbs"))).to include("class B < ::A::Base\n")
      expect(validation_errors).to be_empty
    end

    it "follows a rooted superclass when it demotes a base method an unsigned override shadows" do
      written = generate(
        {
          "lib/lib.rb" => <<~RUBY
            module Lib
              class Base
                def t(_x) = nil
                def keep = 1
              end
              class Over < ::Lib::Base
                def t(x) = x.foo
              end
            end
          RUBY
        },
        name: "lib"
      )

      expect(written).to include("def keep: () -> 1")
      expect(written).not_to include("def t:")
    end
  end
end
