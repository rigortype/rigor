# frozen_string_literal: true

require "spec_helper"
require "tempfile"

RSpec.describe Rigor::Effects::ObjectEffects do
  # A table of two modules, `Box` and the `Mixin` it includes, small enough to say what each query answers.
  let(:rows) do
    {
      "Box" => {
        "put" => { "receiver" => ["adds"], "parts" => ["elements"], "arguments" => ["kept"], "result" => ["self"] },
        "stow" => { "receiver" => ["adds"], "parts" => %w[keys values], "arguments" => { "last" => "kept" } },
        "drop" => { "receiver" => ["removes"], "removes" => ["nil"], "result" => %w[self value] },
        "sort" => { "receiver" => ["reorders"], "result" => ["self"] },
        "lookup" => { "receiver" => ["reconfigures"] },
        "peek" => { "receiver" => ["reads"], "result" => %w[part arg1], "part_arity" => "1..2" },
        "grab" => { "receiver" => ["reads"], "result" => %w[part arg0], "part_arity" => "0" }
      },
      "Mixin" => {
        "peek" => { "receiver" => ["reads"], "result" => ["value"] },
        "spin" => { "receiver" => ["reads"], "result" => ["self_block"], "block" => "immediate" },
        "bend" => { "receiver" => ["rewrites"] }
      }
    }
  end
  let(:singleton_rows) { { "Box" => { "build" => { "receiver" => ["reads"], "result" => ["arg0"] } } } }
  let(:base) do
    {
      "rows" => rows, "singleton_rows" => singleton_rows, "ancestry" => { "Box" => %w[Box Mixin] },
      "positions" => { "Box" => { "elements" => 0, "keys" => 0, "values" => 1 } }
    }
  end

  def table(projections) = described_class::Table.new(base.merge("projections" => projections))

  def project(spec) = table("x" => spec).projection(:x)

  describe "a row" do
    let(:subject_table) { table({}) }

    it "is the class's own before its ancestry's" do
      expect(subject_table.row("Box", :peek).owner).to eq("Box")
      expect(subject_table.row("Box", :spin).owner).to eq("Mixin")
    end

    it "is nil for a selector no module of the lineage rows" do
      expect(subject_table.row("Box", :fly)).to be_nil
    end

    it "keeps the singleton side apart from the instance side" do
      expect(subject_table.row("Box", :build)).to be_nil
      expect(subject_table.row("Box", :build, side: :singleton).values("result")).to eq(["arg0"])
    end

    it "reads a class the ancestry does not name as its own lineage" do
      expect(subject_table.lineage("Mixin")).to eq(["Mixin"])
      expect(subject_table.row("Mixin", :peek).owner).to eq("Mixin")
    end

    it "answers a facet given by slot as its values, and a silent one as none" do
      row = subject_table.row("Box", :stow)
      expect(row.values("arguments")).to eq(["kept"])
      expect(row.values("result")).to eq([])
      expect(subject_table.row("Box", :spin).values("block")).to eq(["immediate"])
    end

    it "lists every selector of the lineage once" do
      expect(subject_table.selectors("Box")).to eq(%i[put stow drop sort lookup peek grab spin bend])
    end
  end

  describe ".satisfies?" do
    let(:put) { table({}).row("Box", :put) }

    it "holds a where: facet that shares a value" do
      expect(described_class.satisfies?(put, "where" => { "receiver" => %w[adds removes] })).to be(true)
      expect(described_class.satisfies?(put, "where" => { "receiver" => ["reads"] })).to be(false)
    end

    it "reads `writes` as every receiver kind but reads" do
      expect(described_class.satisfies?(put, "where" => { "receiver" => ["writes"] })).to be(true)
      expect(described_class.satisfies?(table({}).row("Box", :peek), "where" => { "receiver" => ["writes"] }))
        .to be(false)
    end

    it "fails a not: facet that shares a value" do
      expect(described_class.satisfies?(put, "not" => { "result" => ["self"] })).to be(false)
      expect(described_class.satisfies?(put, "not" => { "result" => ["part"] })).to be(true)
    end

    it "holds an only: facet whose every value is listed, and fails a silent one" do
      expect(described_class.satisfies?(put, "only" => { "result" => %w[self fresh] })).to be(true)
      expect(described_class.satisfies?(table({}).row("Box", :drop), "only" => { "result" => ["self"] })).to be(false)
      expect(described_class.satisfies?(table({}).row("Box", :lookup), "only" => { "result" => ["self"] }))
        .to be(false)
    end

    it "needs every facet of where:" do
      query = { "where" => { "receiver" => ["adds"], "arguments" => ["borrowed"] } }
      expect(described_class.satisfies?(put, query)).to be(false)
    end
  end

  describe "an exact projection" do
    it "answers every selector of its classes whose row matches, as a frozen Set" do
      value = project("of" => ["Box"], "where" => { "receiver" => ["writes"] })
      expect(value).to eq(Set[:put, :stow, :drop, :sort, :lookup, :bend])
      expect(value).to be_frozen
    end

    it "keeps an inherited row out under own:" do
      expect(project("of" => ["Box"], "own" => true, "where" => { "receiver" => ["writes"] }))
        .to eq(Set[:put, :stow, :drop, :sort, :lookup])
    end

    it "reads an overridden selector through the class's own row" do
      expect(project("of" => ["Box"], "where" => { "result" => ["value"] })).to eq(Set[:drop])
    end

    it "takes the except: rows out and puts the plus: rows in" do
      value = project(
        "of" => ["Box"], "where" => { "receiver" => ["writes"] }, "not" => { "receiver" => ["reconfigures"] },
        "except" => { "bend" => "why" }, "plus" => { "peek" => "why" }
      )
      expect(value).to eq(Set[:put, :stow, :drop, :sort, :peek])
    end

    it "keeps only the rows whose every receiver kind is listed under only:" do
      expect(project("of" => ["Box"], "only" => { "receiver" => %w[removes reorders] })).to eq(Set[:drop, :sort])
    end

    it "queries the singleton side when asked" do
      expect(project("of" => ["Box"], "side" => "singleton", "where" => { "result" => ["arg0"] })).to eq(Set[:build])
    end

    it "joins its classes" do
      expect(project("of" => %w[Box Mixin], "own" => true, "where" => { "receiver" => ["rewrites"] }))
        .to eq(Set[:bend])
    end
  end

  describe "a curated projection" do
    it "answers its names, in order, as an array" do
      value = project("shape" => "array", "of" => ["Box"], "names" => %w[sort put], "where" => {})
      expect(value).to eq(%i[sort put])
      expect(value).to be_frozen
    end

    it "answers its names whatever the query, which the oracle spec holds them to" do
      expect(project("of" => ["Box"], "names" => ["put"], "where" => { "receiver" => ["reads"] })).to eq(Set[:put])
    end
  end

  describe "the shapes" do
    it "answers one value per class, by_class as given and by_class_set as a Set" do
      by_class = project(
        "shape" => "by_class", "of" => %w[Box Mixin], "names" => { "Box" => %w[put drop], "Mixin" => ["spin"] }
      )
      expect(by_class).to eq("Box" => %i[put drop], "Mixin" => [:spin])
      expect(by_class).to be_frozen
      by_set = project("shape" => "by_class_set", "of" => %w[Box Mixin], "own" => true,
                       "where" => { "receiver" => ["writes"] })
      expect(by_set).to eq("Box" => Set[:put, :stow, :drop, :sort, :lookup], "Mixin" => Set[:bend])
    end

    it "reads by_class sides per class" do
      value = project(
        "shape" => "by_class", "of" => ["Box"], "side" => { "Box" => "singleton" },
        "where" => { "result" => ["arg0"] }
      )
      expect(value).to eq("Box" => [:build])
    end

    it "answers each group as its own query over the projection's classes" do
      value = project(
        "shape" => "groups", "of" => ["Box"],
        "groups" => {
          "always" => { "where" => { "result" => ["self"] }, "plus" => { "lookup" => "why" } },
          "with_block" => { "where" => { "result" => ["self_block"] }, "not" => { "result" => ["self"] } }
        }
      )
      expect(value).to eq(always: Set[:put, :drop, :sort, :lookup], with_block: Set[:spin])
    end

    it "runs its groups on the projection's side" do
      value = project(
        "shape" => "groups", "of" => ["Box"], "side" => "singleton",
        "groups" => { "built" => { "where" => { "result" => ["arg0"] } } }
      )
      expect(value).to eq(built: Set[:build])
    end

    it "answers the argument positions a result may be, over every source" do
      value = project(
        "shape" => "indexed", "where" => { "result" => %w[arg0 arg1] },
        "sources" => [{ "of" => ["Box"] }, { "of" => ["Box"], "side" => "singleton" }]
      )
      expect(value).to eq(peek: [1], grab: [0], build: [0])
    end

    it "answers the type-argument positions of the parts each row writes" do
      value = project(
        "shape" => "by_class_indexed", "of" => ["Box"], "names" => { "Box" => %w[put stow] }
      )
      expect(value).to eq("Box" => { put: [0], stow: [0, 1] })
    end

    it "answers the argument counts under which each row's result is a part" do
      expect(project("shape" => "arities", "of" => ["Box"], "names" => %w[peek grab]))
        .to eq(peek: 1..2, grab: 0..0)
    end

    it "refuses an arity it has no row for, and a shape it does not know" do
      expect { project("shape" => "arities", "of" => ["Box"], "names" => ["put"]) }
        .to raise_error(described_class::Error, /part_arity/)
      expect { project("shape" => "pairs", "of" => ["Box"], "names" => ["put"]) }
        .to raise_error(described_class::Error, /pairs/)
    end
  end

  describe ".parse_arity" do
    it "reads an exact count, a closed range and an open one" do
      expect(described_class.parse_arity("1")).to eq(1..1)
      expect(described_class.parse_arity("1..2")).to eq(1..2)
      expect(described_class.parse_arity("1..")).to eq(1..)
    end
  end

  describe "the shipped table" do
    it "is loaded once, as a constant shareable across Ractors" do
      expect(described_class::TABLE).to be_a(described_class::Table)
      expect(Ractor.shareable?(described_class::TABLE)).to be(true)
    end

    it "opens its own file and no other, never data/builtins (ADR-103 WD3)" do
      opened = []
      allow(YAML).to receive(:safe_load_file).and_wrap_original do |original, path, **options|
        opened << path.to_s
        original.call(path, **options)
      end
      described_class.load_file(described_class::DATA_PATH)
      expect(opened).to eq([described_class::DATA_PATH])
    end

    it "refuses a file that holds no table" do
      Tempfile.create(%w[object_effects .yml]) do |file|
        file.write("- not a table\n")
        file.flush
        expect { described_class.load_file(file.path) }.to raise_error(described_class::Error)
      end
    end

    it "answers a row and a generated-method rule" do
      expect(described_class.row("Array", :<<).values("receiver")).to eq(["adds"])
      expect(described_class.row("Array", :tap).owner).to eq("Kernel")
      expect(described_class.generated(:attr_writer)["arguments"]).to eq(["kept"])
    end

    it "raises for a projection it does not define" do
      expect { described_class.projection(:no_such_list) }.to raise_error(KeyError)
    end

    it "reads a projection through the reader of its own shape only" do
      expect(described_class.selector_set(:array_mutators)).to equal(described_class.projection(:array_mutators))
      expect(described_class.selector_list(:pure_self_returners)).to eq(%i[freeze dup clone itself])
      expect(described_class.sets_by_class(:keepers).keys).to eq(%w[Array Hash Set])
      expect { described_class.selector_set(:pure_self_returners) }.to raise_error(described_class::Error, /array/)
      expect { described_class.selector_list(:array_mutators) }.to raise_error(described_class::Error, /set/)
      expect { described_class.lists_by_class(:keepers) }.to raise_error(described_class::Error, /by_class_set/)
    end
  end
end
