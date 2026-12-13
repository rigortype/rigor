# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "rigor/environment/member_consistency/imports"

# Issue #3827 — member consistency compares a `sig/` member and an inline one as each file's `use` directives read
# it: `Entry` under `use Ledger::Entry` is `::Ledger::Entry`, and the same spelling without the import is not.
RSpec.describe Rigor::Environment::MemberConsistency::Imports do
  def parse(source)
    _buffer, directives, decls = RBS::Parser.parse_signature(RBS::Buffer.new(name: "a.rbs", content: source))
    [described_class.of(directives), decls.first.members.first]
  end

  def read(source)
    imports, member = parse(source)
    described_class.member(imports, member)
  end

  describe ".member" do
    it "writes a name a single clause imports absolutely, in a method's types and its bounds" do
      member = read("use Ledger::Entry, Ledger::Line as L\nclass A\n  def x: [T < Entry] (L) -> Entry?\nend\n")

      expect(member.overloads.map { |overload| overload.method_type.to_s })
        .to eq(["[T < ::Ledger::Entry] (::Ledger::Line) -> ::Ledger::Entry?"])
    end

    it "writes a qualified name through its imported head, and leaves an unimported one as written" do
      member = read("use Ledger::Entry\nclass A\n  def x: (Entry::Kind, Other) -> ::Entry\nend\n")

      expect(member.overloads.first.method_type.to_s).to eq("(::Ledger::Entry::Kind, Other) -> ::Entry")
    end

    it "reads an attribute's and an instance variable's type through the imports" do
      imports, = parse("use Ledger::Entry\nclass A\nend\n")
      _, attribute = parse("class A\n  attr_reader e: Entry\nend\n")
      _, variable = parse("class A\n  @e: Entry\nend\n")

      expect(described_class.member(imports, attribute).type.to_s).to eq("::Ledger::Entry")
      expect(described_class.member(imports, variable).type.to_s).to eq("::Ledger::Entry")
    end

    # Issue #3863 — a mixin keys by its name and arguments, so both are read through the imports.
    it "reads a mixin's name and type arguments through the imports" do
      expect(read("use Ledger::Entry\nclass A\n  include Entry\nend\n").name.to_s).to eq("::Ledger::Entry")
      expect(read("use Ledger::Entry\nclass A\n  extend Entry[Entry]\nend\n").args.map(&:to_s)).to eq(["::Ledger::Entry"])
      expect(read("use Ledger::*\nclass A\n  include Entry\nend\n")).to be_nil
    end

    it "writes the class names of a `rigor:v1:` payload absolutely, and leaves other annotations alone" do
      member = read(<<~RBS)
        use Ledger::Entry
        class A
          %a{rigor:v1:return: Entry} %a{note Entry}
          def x: () -> untyped
        end
      RBS

      expect(member.annotations.map(&:string)).to eq(["rigor:v1:return: ::Ledger::Entry", "note Entry"])
    end

    it "returns the member itself for a source without a `use`" do
      imports, member = parse("class A\n  def x: () -> Entry\nend\n")

      expect(imports).to be_nil
      expect(described_class.member(imports, member)).to equal(member)
    end

    it "is uncertain of any relative name in a source with a wildcard, a single clause's included" do
      expect(read("use Ledger::*\nclass A\n  def x: () -> Entry\nend\n")).to be_nil
      expect(read("use Ledger::Entry, Other::*\nclass A\n  def x: () -> Entry\nend\n")).to be_nil
      expect(read("use Ledger::*\nclass A\n  %a{rigor:v1:return: Entry}\n  def x: () -> ::Entry\nend\n")).to be_nil
    end

    it "reads an absolute name under a wildcard as written" do
      expect(read("use Ledger::*\nclass A\n  def x: () -> ::Entry\nend\n").overloads.first.method_type.to_s)
        .to eq("() -> ::Entry")
    end

    it "is uncertain of a payload that quotes a literal beside a class name" do
      expect(read("use Ledger::Entry\nclass A\n  %a{rigor:v1:return: \"x\" | Entry}\n  def x: () -> untyped\nend\n"))
        .to be_nil
    end
  end

  describe "in the consistency rule" do
    let(:tmpdir) { Dir.mktmpdir("rigor-member-consistency-imports-spec-") }
    let(:virtual_name) { "virtual:rbs-inline:/app/lib/book.rb" }

    after { FileUtils.rm_rf(tmpdir) }

    def resolution(signature, inline, proof: false)
      File.write(File.join(tmpdir, "book.rbs"), signature)
      files = Rigor::Environment::RbsLoader.project_sig_files([tmpdir])
      virtual = [[virtual_name, inline]]
      checker = nil
      if proof
        loader = Rigor::Environment::RbsLoader.new(signature_paths: [tmpdir], virtual_rbs: virtual)
        allow(loader).to receive(:warn)
        checker = Rigor::Environment::MemberConsistency::RbsProof.new(loader)
      end
      Rigor::Environment::RbsLoader.member_consistency_for(files, virtual, proof: checker)
    end

    def outcome(signature, inline, proof: false)
      resolution(signature, inline, proof: proof).records.map { |record| [record.outcome, record.detail] }
    end

    # The issue's reproduction: the two spell `Entry`, and name `::Entry` and `::Ledger::Entry`.
    it "does not judge one spelling under two different imports the same class" do
      expect(outcome("class Book\n  def first: () -> Entry\nend\n",
                     "use Ledger::Entry\n\nclass Book\n  def first: () -> Entry\nend\n"))
        .to eq([[:undecided, "Rigor cannot rank or separate the two return types"]])
    end

    it "reads a `sig/` file's own imports, so the same class under both is equal" do
      expect(outcome("use Ledger::Entry\n\nclass Book\n  def first: () -> Entry\nend\n",
                     "class Book\n  def first: () -> ::Ledger::Entry\nend\n")).to eq([[:equal, nil]])
      expect(outcome("use Ledger::Entry\n\nclass Book\n  def first: () -> Entry\nend\n",
                     "class Book\n  def first: () -> Entry\nend\n"))
        .to eq([[:undecided, "Rigor cannot rank or separate the two return types"]])
    end

    it "binds the inline member that is more precise once its import is read" do
      result = resolution("class Book\n  def first: () -> ::Ledger::Entry?\nend\n",
                          "use Ledger::Entry\n\nclass Book\n  def first: () -> Entry\nend\n")

      expect(result.records.map(&:outcome)).to eq([:inline])
      expect(result.signature_standdowns.values.map(&:to_a)).to eq([[["Book", :first, :instance]]])
      expect(result.inline_standdowns).to be_empty
    end

    it "keeps `sig/` where the inline member read as spelled looked more precise" do
      result = resolution("class Book\n  def first: () -> Entry?\nend\n",
                          "use Ledger::Entry\n\nclass Book\n  def first: () -> Entry\nend\n")

      expect(result.records.map(&:outcome)).to eq([:undecided])
      expect(result.inline_standdowns.to_a).to eq([["Book", :first, :instance]])
      expect(result.signature_standdowns).to be_empty
    end

    it "reads an inline payload through the import before weighing it against `sig/`'s" do
      result = resolution(
        "class Book\n  %a{rigor:v1:assert: x is ::Ledger::Entry}\n  def first: (untyped x) -> untyped\nend\n",
        "use Ledger::Entry\n\nclass Book\n  %a{rigor:v1:assert: x is Entry}\n  " \
        "def first: (::Integer x) -> untyped\nend\n"
      )

      expect(result.records.map(&:outcome)).to eq([:inline])
    end

    it "leaves a member undecided when a wildcard may import one of its names" do
      expect(outcome("class Book\n  def first: () -> Entry\nend\n",
                     "use Ledger::*\n\nclass Book\n  def first: () -> Entry\nend\n"))
        .to eq([[:undecided, "a type name may be one a wildcard `use` imports"]])
      expect(outcome("use Ledger::*\n\nclass Book\n  def first: () -> Entry\nend\n",
                     "class Book\n  def first: () -> Entry\nend\n"))
        .to eq([[:undecided, "a type name may be one a wildcard `use` imports"]])
    end

    # Review of #3861: `rbs-inline --output` copies a file's `use` lines, wildcards included, into the `.rbs` it writes.
    it "compares the two as written when both sources carry the same clauses, a wildcard's included" do
      inline = "use Ledger::*\n\nclass Book\n  @entry: Entry\n  def first: () -> Entry\nend\n"

      expect(outcome(inline, inline)).to eq([[:equal, nil], [:equal, nil]])
      expect(outcome("use Ledger::*, Other::Line\n\nclass Book\n  def first: () -> Entry\nend\n",
                     "use Other::Line, Ledger::*\n\nclass Book\n  def first: () -> Entry\nend\n"))
        .to eq([[:undecided, "a type name may be one a wildcard `use` imports"]])
    end

    # Known limit (review of #3861): `sig/`'s `Entry` reaches `Ledger::Entry` through its nesting, which would take the
    # environment to see, so the pair the base read as equal by spelling is undecided.
    it "known limit: leaves undecided a name one side imports and the other reaches through its nesting" do
      expect(outcome("module Ledger\n  class Book\n    def first: () -> Entry\n  end\nend\n",
                     "use Ledger::Entry\n\nmodule Ledger\n  class Book\n    def first: () -> Entry\n  end\nend\n"))
        .to eq([[:undecided, "Rigor cannot rank or separate the two return types"]])
    end

    it "checks a refinement against its own declared type as the imports read it, on either side" do
      inline_only = resolution("class Other\nend\n",
                               "use String as Text\n\nclass Book\n  %a{rigor:v1:return: positive-int}\n  " \
                               "def label: () -> Text\nend\n", proof: true)
      in_signature = resolution("use String as Text\n\nclass Book\n  %a{rigor:v1:return: positive-int}\n  " \
                                "def label: () -> Text\nend\n",
                                "class Book\n  def label: () -> ::String\nend\n", proof: true)

      expect(inline_only.records.map { |record| [record.outcome, record.signature_path.nil?] })
        .to eq([[:refinement, true]])
      expect(in_signature.records.map(&:outcome)).to include(:refinement)
    end

    # Issue #3863 — mixin keys resolve through each side's imports: two spellings of one module pair
    # (and the inline one stands down), one spelling of two modules does not.
    it "pairs mixins two spellings of one module, and leaves one spelling of two modules alone" do
      paired = resolution("use Ledger::Entry\n\nclass Book\n  include Entry\nend\n",
                          "class Book\n  include ::Ledger::Entry\nend\n")

      expect(paired.records.map { |record| [record.outcome, record.detail] }).to eq([[:equal, nil]])
      expect(paired.inline_standdowns.to_a).to eq([["Book", :"Book|::Ledger::Entry", :include]])
      unpaired = resolution("class Book\n  include Entry\nend\n",
                            "use Ledger::Entry\n\nclass Book\n  include Entry\nend\n")

      expect(unpaired.records).to be_empty
      expect(unpaired.inline_standdowns).to be_empty
    end

    it "leaves a mixin whose name a wildcard may import undecided" do
      expect(outcome("class Book\n  include Entry\nend\n",
                     "use Ledger::*\n\nclass Book\n  include Entry\nend\n"))
        .to eq([[:undecided, "a type name may be one a wildcard `use` imports"]])
    end

    # Issue #3863 — the standdown must strip under the same key it was recorded with: a key resolved
    # through one side's imports but stripped as written left both mixins in the environment, and the
    # class failed to build (`InstanceVariableDuplicationError`). These load the environment for real.
    describe "builds" do
      let(:ledger) do
        <<~RBS
          module Ledger
            module Entry
              @x: Integer
              def name: () -> String
            end
          end
        RBS
      end

      # A declared child type under each wildcard namespace the fixtures import: RBS 3.x's
      # `UseMap` has no entry for a namespace with no declared child, so `use Other::*` raises
      # `KeyError` at resolve time there (see the round-3 nesting examples below).
      let(:other_dummy) do
        <<~RBS
          module Other
            module Dummy
            end
          end
        RBS
      end

      let(:other2_dummy) do
        <<~RBS
          module Other2
            module Dummy
            end
          end
        RBS
      end

      def build_class(signature, inline, class_name)
        File.write(File.join(tmpdir, "book.rbs"), signature)
        loader = Rigor::Environment::RbsLoader.new(signature_paths: [tmpdir],
                                                   virtual_rbs: [[virtual_name, inline]])
        [loader.instance_definition(class_name), loader]
      end

      def build(signature, inline)
        File.write(File.join(tmpdir, "book.rbs"), signature)
        loader = Rigor::Environment::RbsLoader.new(signature_paths: [tmpdir],
                                                   virtual_rbs: [[virtual_name, inline]])
        [loader.instance_definition("Book"), loader.definition_build_failures]
      end

      it "builds when both sides spell the mixin relatively under the same single-clause `use`" do
        definition, failures = build("use Ledger::Entry\n\n#{ledger}class Book\n  include Entry\nend\n",
                                     "use Ledger::Entry\n\nclass Book\n  include Entry\nend\n")

        expect(definition).not_to be_nil
        expect(failures).to be_empty
      end

      it "builds when `sig/` spells the mixin absolutely and inline relatively under a single-clause `use`" do
        definition, failures = build("#{ledger}class Book\n  include ::Ledger::Entry\nend\n",
                                     "use Ledger::Entry\n\nclass Book\n  include Entry\nend\n")

        expect(definition).not_to be_nil
        expect(failures).to be_empty
      end

      it "builds when `sig/` spells the mixin relatively under a single-clause `use` and inline absolutely" do
        definition, failures = build("use Ledger::Entry\n\n#{ledger}class Book\n  include Entry\nend\n",
                                     "class Book\n  include ::Ledger::Entry\nend\n")

        expect(definition).not_to be_nil
        expect(failures).to be_empty
      end

      # The asymmetric wildcard case: one side's wildcard leaves the name uncertain, so the two share
      # no key as resolved — a unique same-short-name candidate on the certain side pairs them
      # undecided, the inline mixin stands down, and the class still builds.
      it "pairs a wildcard-uncertain inline mixin with the certain `sig/` one and builds" do
        signature = "use Ledger::Entry\n\n#{ledger}class Book\n  include Entry\nend\n"
        inline = "use Ledger::*\n\nclass Book\n  include Entry\nend\n"
        result = resolution(signature, inline)
        definition, failures = build(signature, inline)

        expect(result.records.map { |record| [record.outcome, record.detail] })
          .to eq([[:undecided, "a type name may be one a wildcard `use` imports"]])
        expect(result.inline_standdowns.to_a).to eq([["Book", :"Book|::Ledger::Entry", :include]])
        expect(definition).not_to be_nil
        expect(failures).to be_empty
      end

      it "pairs a wildcard-uncertain `sig/` mixin with the certain inline one and builds" do
        signature = "use Ledger::*\n\n#{ledger}class Book\n  include Entry\nend\n"
        inline = "use Ledger::Entry\n\nclass Book\n  include Entry\nend\n"
        result = resolution(signature, inline)
        definition, failures = build(signature, inline)

        expect(result.records.map { |record| [record.outcome, record.detail] })
          .to eq([[:undecided, "a type name may be one a wildcard `use` imports"]])
        expect(result.inline_standdowns.to_a).to eq([["Book", :"Book|::Ledger::Entry", :include]])
        expect(definition).not_to be_nil
        expect(failures).to be_empty
      end

      # Review of #3863 — the pairing must not strip a different module that merely shares the short
      # name: a wildcard `Ledger::*` can make `Entry` be `::Ledger::Entry`, never `::Other::Entry`.
      it "does not pair an uncertain mixin with a certain one its wildcard cannot import" do
        signature = <<~RBS
          module Other
            module Entry
              @y: Integer
              def other_method: () -> String
            end
          end
          #{ledger}class Book
            include ::Other::Entry
          end
        RBS
        inline = "use Ledger::*\n\nclass Book\n  include Entry\nend\n"
        result = resolution(signature, inline)
        definition, failures = build(signature, inline)

        expect(result.records).to be_empty
        expect(result.inline_standdowns).to be_empty
        expect(definition).not_to be_nil
        expect(failures).to be_empty
        expect(definition.methods.keys).to include(:other_method, :name)
      end

      # Review of #3863 — the same for a qualified uncertain spelling: `Foo::Entry` under
      # `Ledger::*` reads `::Ledger::Foo::Entry` (or through the nesting), never `::Ledger::Entry`.
      it "does not pair a qualified uncertain mixin by its last segment" do
        signature = "#{ledger}class Book\n  include ::Ledger::Entry\nend\n"
        inline = <<~RBS
          use Ledger::*
          module Foo
            module Entry
              @z: Integer
              def foo_method: () -> String
            end
          end
          class Book
            include Foo::Entry
          end
        RBS
        result = resolution(signature, inline)
        definition, failures = build(signature, inline)

        expect(result.records).to be_empty
        expect(result.inline_standdowns).to be_empty
        expect(definition).not_to be_nil
        expect(failures).to be_empty
        expect(definition.methods.keys).to include(:name)
      end

      # Review of #3863 — both sides under the same wildcard clauses, one spelling absolute and the
      # other relative: the pair is undecided (the relative spelling may name another module), not
      # silently equal as written.
      it "leaves a same-clauses pair with one absolute spelling undecided" do
        signature = "use Ledger::*\n\n#{ledger}class Book\n  include ::Ledger::Entry\nend\n"
        inline = "use Ledger::*\n\nclass Book\n  include Entry\nend\n"
        result = resolution(signature, inline)
        definition, failures = build(signature, inline)

        expect(result.records.map { |record| [record.outcome, record.detail] })
          .to eq([[:undecided, "a type name may be one a wildcard `use` imports"]])
        expect(result.inline_standdowns.to_a).to eq([["Book", :"Book|::Ledger::Entry", :include]])
        expect(definition).not_to be_nil
        expect(failures).to be_empty
      end

      # Review of #3863 — the alias shape: the certain side spells the module through an `as` alias,
      # so pairing must read the certain side's resolved name, not its alias.
      it "pairs a wildcard-uncertain mixin with an aliased certain one and builds" do
        signature = "use Ledger::*\n\n#{ledger}class Book\n  include Entry\nend\n"
        inline = "use Ledger::Entry as E\n\nclass Book\n  include E\nend\n"
        result = resolution(signature, inline)
        definition, failures = build(signature, inline)

        expect(result.records.map { |record| [record.outcome, record.detail] })
          .to eq([[:undecided, "a type name may be one a wildcard `use` imports"]])
        expect(result.inline_standdowns.to_a).to eq([["Book", :"Book|::Ledger::Entry", :include]])
        expect(definition).not_to be_nil
        expect(failures).to be_empty
      end

      # Review of #3863 — one nesting spelled compactly and nested: the same class and the same
      # absolute mixin are one member either way, so the pair stands down instead of failing the build.
      it "pairs the same absolute mixin under compact and nested declaration spellings" do
        signature = "#{ledger}module A\n  class C\n    include ::Ledger::Entry\n  end\nend\n"
        inline = "class A::C\n  include ::Ledger::Entry\nend\n"
        result = resolution(signature, inline)
        File.write(File.join(tmpdir, "book.rbs"), signature)
        loader = Rigor::Environment::RbsLoader.new(signature_paths: [tmpdir],
                                                   virtual_rbs: [[virtual_name, inline]])
        definition = loader.instance_definition("A::C")

        expect(result.records.map { |record| [record.outcome, record.detail] }).to eq([[:equal, nil]])
        expect(definition).not_to be_nil
        expect(loader.definition_build_failures).to be_empty
      end

      # Review of #3863 round 3 — nesting readings accumulate whole declaration parts: `module
      # Ledger; class Box` reaches `::Ledger::Entry` through the `Ledger` prefix. (The wildcard
      # namespaces declare a dummy child in these fixtures so `use Other::*` also resolves under
      # RBS 3.x, whose `UseMap` has no entry for a namespace with no declared child type.)
      it "pairs through a nested declaration's middle prefix and builds" do
        signature = "#{other_dummy}#{ledger}module Ledger\n  class Box\n    include ::Ledger::Entry\n  end\nend\n"
        inline = "use Other::*\n\nmodule Ledger\n  class Box\n    include Entry\n  end\nend\n"
        result = resolution(signature, inline)
        definition, loader = build_class(signature, inline, "Ledger::Box")

        expect(result.records.map { |record| [record.outcome, record.detail] })
          .to eq([[:undecided, "a type name may be one a wildcard `use` imports"]])
        expect(result.inline_standdowns.to_a).to eq([["Ledger::Box", :"Ledger/Box|::Ledger::Entry", :include]])
        expect(definition).not_to be_nil
        expect(loader.definition_build_failures).to be_empty
      end

      # Review of #3863 round 3 — a compact `class A::C` never reaches `::A::M`: RBS resolves the
      # relative name at the top level, so a certain `::A::M` is a different module and must stay.
      it "does not pair a compact-nesting mixin with the middle-prefix module" do
        signature = <<~RBS
          #{other_dummy}
          module M
            @t: Integer
            def top_method: () -> String
          end
          module A
            module M
              @a: Integer
              def a_method: () -> String
            end
          end
          class A::C
            include ::A::M
          end
        RBS
        inline = "use Other::*\n\nclass A::C\n  include M\nend\n"
        result = resolution(signature, inline)
        File.write(File.join(tmpdir, "book.rbs"), signature)
        loader = Rigor::Environment::RbsLoader.new(signature_paths: [tmpdir],
                                                   virtual_rbs: [[virtual_name, inline]])
        definition = loader.instance_definition("A::C")

        expect(result.records).to be_empty
        expect(result.inline_standdowns).to be_empty
        expect(definition).not_to be_nil
        expect(definition.methods.keys).to include(:a_method, :top_method)
      end

      # Review of #3863 round 3 — an absolute declaration header restarts the nesting accumulation:
      # `module A; module ::Abs` reaches `::Abs::Entry`, not `::A::Abs::Entry`.
      it "pairs through an absolute declaration header's nesting and builds" do
        signature = <<~RBS
          #{other_dummy}
          module Abs
            module Entry
              @x: Integer
              def name: () -> String
            end
          end
          module A
            module ::Abs
              include ::Abs::Entry
            end
          end
        RBS
        inline = "use Other::*\n\nmodule A\n  module ::Abs\n    include Entry\n  end\nend\n"
        result = resolution(signature, inline)
        definition, loader = build_class(signature, inline, "Abs")

        expect(result.records.map { |record| [record.outcome, record.detail] })
          .to eq([[:undecided, "a type name may be one a wildcard `use` imports"]])
        expect(definition).not_to be_nil
        expect(loader.definition_build_failures).to be_empty
      end

      # Review of #3863 round 3 — an absolute spelling reads as itself only, even when a relative
      # type argument leaves the member uncertain.
      it "does not pair an absolute-spelling mixin through a wildcard reading" do
        signature = <<~RBS
          module Entry[T]
            @val: T
            def top_method: () -> String
          end
          #{ledger}class Book
            include ::Ledger::Entry
          end
        RBS
        inline = "use Ledger::*\n\nclass Book\n  include ::Entry[Entry]\nend\n"
        result = resolution(signature, inline)
        definition, failures = build(signature, inline)

        expect(result.records).to be_empty
        expect(result.inline_standdowns).to be_empty
        expect(definition).not_to be_nil
        expect(failures).to be_empty
        expect(definition.methods.keys).to include(:name, :top_method)
      end

      # Review of #3863 round 3 — clause order is UseMap's: a single clause after the wildcard
      # settles the head, so the wildcard reading is impossible and must not pair.
      it "does not pair through a wildcard a later single clause overrules" do
        signature = <<~RBS
          module Other
            module Entry
              @y: Integer
              def other_method: () -> String
            end
          end
          #{ledger}class Book
            include ::Ledger::Entry
          end
        RBS
        inline = "use Ledger::*, Other::Entry\n\nclass Book\n  include Entry\nend\n"
        result = resolution(signature, inline)
        definition, failures = build(signature, inline)

        expect(result.records).to be_empty
        expect(result.inline_standdowns).to be_empty
        expect(definition).not_to be_nil
        expect(failures).to be_empty
        expect(definition.methods.keys).to include(:name, :other_method)
      end

      # Review of #3863 round 3 — an absolute wildcard spelling absolutizes idempotently.
      it "pairs through an absolutely-spelled wildcard and builds" do
        signature = "#{ledger}class Book\n  include ::Ledger::Entry\nend\n"
        inline = "use ::Ledger::*\n\nclass Book\n  include Entry\nend\n"
        result = resolution(signature, inline)
        definition, failures = build(signature, inline)

        expect(result.records.map { |record| [record.outcome, record.detail] })
          .to eq([[:undecided, "a type name may be one a wildcard `use` imports"]])
        expect(result.inline_standdowns.to_a).to eq([["Book", :"Book|::Ledger::Entry", :include]])
        expect(definition).not_to be_nil
        expect(failures).to be_empty
      end

      # Review of #3863 round 5 — two certain candidates both inside the readings: pair undecided
      # under the first candidate (by key) so the drop is REPORTED, never left for the strip to
      # remove silently under another member's key (the cross-talk case). Round 6: the sig lists
      # Other first, so file order and key order disagree — only the by-key selector passes.
      it "pairs a multi-candidate mixin as undecided under the first candidate and builds" do
        signature = <<~RBS
          module Other
            module Entry
              @y: Integer
              def other_method: () -> String
            end
          end
          #{ledger}class Book
            include ::Other::Entry
            include ::Ledger::Entry
          end
        RBS
        inline = "use Ledger::*, Other::*\n\nclass Book\n  include Entry\nend\n"
        result = resolution(signature, inline)
        definition, failures = build(signature, inline)

        expect(result.records.map { |record| [record.outcome, record.detail] })
          .to eq([[:undecided, "a type name may be one a wildcard `use` imports"]])
        expect(result.inline_standdowns.to_a).to eq([["Book", :"Book|::Ledger::Entry", :include]])
        expect(definition).not_to be_nil
        expect(failures).to be_empty
        expect(definition.methods.keys).to include(:name, :other_method)
      end

      # Review of #3863 round 4 — the outer prefixes stay readings after an absolute header: RBS
      # keeps searching them (`module A; module ::Abs` reaches `::A::Entry` when `::Abs::Entry` is
      # absent), so the pair must still form through the outer prefix.
      it "pairs through an outer nesting prefix kept after an absolute header" do
        signature = <<~RBS
          #{other_dummy}
          module A
            module Entry
              @x: Integer
              def name: () -> String
            end
            module ::Abs
              include ::A::Entry
            end
          end
        RBS
        inline = "use Other::*\n\nmodule A\n  module ::Abs\n    include Entry\n  end\nend\n"
        result = resolution(signature, inline)
        File.write(File.join(tmpdir, "book.rbs"), signature)
        loader = Rigor::Environment::RbsLoader.new(signature_paths: [tmpdir],
                                                   virtual_rbs: [[virtual_name, inline]])
        definition = loader.instance_definition("Abs")

        expect(result.records.map { |record| [record.outcome, record.detail] })
          .to eq([[:undecided, "a type name may be one a wildcard `use` imports"]])
        expect(definition).not_to be_nil
        expect(loader.definition_build_failures).to be_empty
      end

      # Review of #3863 round 4 — a single clause binding the head settles the spelling against the
      # lexical nesting too: `Entry` under `use Other::Entry` is never the nesting's `::Box::Entry`.
      it "does not pair through a nesting reading a single clause settles against" do
        signature = <<~RBS
          #{other2_dummy}
          module Other
            module Entry
              def other_method: () -> String
            end
          end
          module Box
            module Entry
              def box_method: () -> String
            end
            class C
              include ::Box::Entry
            end
          end
        RBS
        inline = "use Other::Entry, Other2::*\n\nmodule Box\n  class C\n    include Entry\n  end\nend\n"
        result = resolution(signature, inline)
        definition, _loader = build_class(signature, inline, "Box::C")

        expect(result.records).to be_empty
        expect(result.inline_standdowns).to be_empty
        expect(definition).not_to be_nil
        expect(definition.methods.keys).to include(:box_method, :other_method)
      end

      # Review of #3863 round 4 — last-wins applies to singles too: an earlier single's reading is
      # impossible once a later single binds the same head.
      it "does not pair through an earlier single a later single overrules" do
        signature = <<~RBS
          #{other_dummy}
          module A
            module Entry
              @a: Integer
              def a_method: () -> String
            end
          end
          module B
            module Entry
              @b: Integer
              def b_method: () -> String
            end
          end
          class Book
            include ::A::Entry
          end
        RBS
        inline = "use A::Entry, B::Entry, Other::*\n\nclass Book\n  include Entry\nend\n"
        result = resolution(signature, inline)
        definition, failures = build(signature, inline)

        expect(result.records).to be_empty
        expect(result.inline_standdowns).to be_empty
        expect(definition).not_to be_nil
        expect(failures).to be_empty
        expect(definition.methods.keys).to include(:a_method, :b_method)
      end

      it "does not pair when no certain candidate is a possible reading" do
        signature = <<~RBS
          module A
            module Entry
              @x: Integer
            end
          end
          module B
            module Entry
              @y: Integer
            end
          end
          class Book
            include ::A::Entry
            include ::B::Entry
          end
        RBS
        result = resolution(signature, "use Ledger::*\n\nclass Book\n  include Entry\nend\n")

        expect(result.records).to be_empty
        expect(result.inline_standdowns).to be_empty
      end
    end

    # Issue #3947 — the certain inline member pairs undecided and stands down; the uncertain
    # second member, whose own key matches no `sig/` key (the `A/C` vs `A::C` nesting spelling), was
    # nevertheless fallback-stripped under the paired key with no row of its own. It pairs too.
    # The sig side carries the one uncertain mixin only: a second sig spelling of the same
    # module would self-duplicate in the build (review round 1, N1).
    def signature3947
      <<~RBS
        use Z::*

        module Z
          module Dummy
          end
        end

        module Q
          module Dummy
          end
        end

        module A
          module Entry
            @x: Integer
          end

          class C
            include A::Entry
          end
        end
      RBS
    end

    def inline3947
      <<~RBS
        use Q::*

        class A::C
          include ::A::Entry
          include A::Entry
        end
      RBS
    end

    it "reports a both-uncertain member whose readings contain a paired standdown key (#3947)" do
      result = resolution(signature3947, inline3947)

      expect(result.records.map { |record| [record.outcome, record.detail] })
        .to eq([[:undecided, "a type name may be one a wildcard `use` imports"]] * 2)
      expect(result.inline_standdowns.to_a)
        .to include(["A::C", :"A/C|::A::Entry", :include], ["A::C", :"A::C|A::Entry", :include])
      File.write(File.join(tmpdir, "book.rbs"), signature3947)
      loader = Rigor::Environment::RbsLoader.new(signature_paths: [tmpdir],
                                                 virtual_rbs: [[virtual_name, inline3947]])
      allow(loader).to receive(:warn)
      loader.instance_definition("A::C")

      expect(loader.definition_build_failures).to be_empty
    end

    it "proves a contradiction from a core class an import names exactly" do
      expect(outcome("class Book\n  def count: () -> ::String\nend\n",
                     "use Integer as Count\n\nclass Book\n  def count: () -> Count\nend\n", proof: true))
        .to eq([[:contradiction, "return type is `::String` in `sig/` and `::Integer` inline, and no value is both"]])
    end
  end
end
