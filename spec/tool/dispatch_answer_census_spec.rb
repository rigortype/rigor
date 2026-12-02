# frozen_string_literal: true

# The pure parts of `tool/dispatch_answer_census.rb` (ADR-116 WD14 G-C, #3570): the value dump, the fixture keys, a
# mutant's signature, the anchors of the mutation table against this checkout's engine, and the pinned signature
# file. Nothing here runs an engine; `--self-test` does that (its use is in the tool's header).

require "spec_helper"

require_relative "../../tool/dispatch_answer_census"

RSpec.describe "tool/dispatch_answer_census.rb" do
  let(:root) { DispatchAnswerCensus::ROOT }

  describe ".census_dump" do
    it "writes a type by its description, with no class path" do
      dump = DispatchAnswerCensus.census_dump(Rigor::Type::Combinator.nominal_of("Integer"))
      expect(dump).to eq("T(Integer)")
    end

    it "writes a Data value member by member, so a move of its class changes nothing" do
      value = Data.define(:required, :rest).new(required: [Rigor::Type::Combinator.nominal_of("String")], rest: nil)
      expect(DispatchAnswerCensus.census_dump(value)).to eq("{required: [T(String)], rest: nil}")
    end

    it "marks a carrier it does not know, for the run to refuse" do
      unknown = Set.new
      expect(DispatchAnswerCensus.census_dump(Object.new, unknown)).to eq("?")
      expect(unknown).to eq(Set["Object"])
    end
  end

  describe ".fixture_keys" do
    it "keys each row by configuration, label, rule and its column order on the line" do
      rows = [["lib/parity.rb", 3, 40, "dump.type", "dump_type: P0"],
              ["lib/parity.rb", 3, 11, "dump.type", "dump_type: :r0"],
              ["lib/parity.rb", 9, 1, "call.x", "m"]]
      keys = DispatchAnswerCensus.fixture_keys("default", rows, { 3 => "pos_int" })
      expect(keys).to eq("default:pos_int:dump.type:0" => ":r0", "default:pos_int:dump.type:1" => "P0",
                         "default:line9:call.x:0" => "m")
    end
  end

  describe ".signature" do
    it "lists the rows a mutant changed, the census rows it moved and its NameErrors" do
      clean = { keys: { "a" => "1", "b" => "2" }, census: %w[x y], name_errors: 0 }
      mutant = { keys: { "a" => "1", "b" => "3", "c" => "4" }, census: %w[x z], name_errors: 2 }
      expect(DispatchAnswerCensus.signature(clean, mutant))
        .to eq("rows" => { "b" => %w[2 3], "c" => [nil, "4"] }, "census_rows" => 2, "name_errors" => 2)
    end

    it "is empty for an engine the mutant did not change" do
      clean = { keys: { "a" => "1" }, census: %w[x], name_errors: 0 }
      expect(DispatchAnswerCensus.signature(clean, clean))
        .to eq("rows" => {}, "census_rows" => 0, "name_errors" => 0)
    end
  end

  describe ".apply_mutant" do
    let(:files) { DispatchAnswerCensus.mutation_files(root) }

    DispatchAnswerCensus::MUTANTS.each do |mutant|
      it "finds mutant #{mutant[:id]}'s anchor once in this engine, and the edit changes the file" do
        path, mutated = DispatchAnswerCensus.apply_mutant(mutant, files)
        expect(mutated).not_to eq(files.fetch(path))
      end
    end

    it "refuses an anchor that matches nothing" do
      mutant = { id: "lost", find: [[/no such text anywhere/, ""]] }
      expect { DispatchAnswerCensus.apply_mutant(mutant, files) }.to raise_error(ArgumentError, /found nothing/)
    end

    it "refuses an anchor that matches in one file more often than stated" do
      mutant = { id: "loose", find: [[/if overloads\.size == 1\n/, "if true\n"]] }
      expect { DispatchAnswerCensus.apply_mutant(mutant, files) }.to raise_error(ArgumentError, /\(2 of 1\)/)
    end

    it "refuses an anchor that matches in more than one file" do
      mutant = { id: "wide", find: [[/def /, "def "]] }
      expect { DispatchAnswerCensus.apply_mutant(mutant, files) }.to raise_error(ArgumentError, /exactly one file/)
    end

    it "refuses an edit that leaves the file as it was" do
      mutant = { id: "noop", find: [[/block_fallback: false/, "block_fallback: false"]] }
      expect { DispatchAnswerCensus.apply_mutant(mutant, files) }.to raise_error(ArgumentError, /changes nothing/)
    end
  end

  describe "the pinned signatures" do
    let(:pinned) { DispatchAnswerCensus.load_signatures }

    it "pins one signature per mutant" do
      expect(pinned.keys).to match_array(DispatchAnswerCensus::MUTANTS.map { |mutant| mutant[:id] })
    end

    it "pins nineteen mutants" do
      expect(pinned.size).to eq(19)
    end

    it "pins the control as changing nothing" do
      expect(pinned.fetch("control")).to eq("rows" => {}, "census_rows" => 0, "name_errors" => 0)
    end

    it "pins every other mutant as changing a fixture row" do
      blind = pinned.reject { |id, signature| id == "control" || !signature.fetch("rows").empty? }
      expect(blind.keys).to be_empty
    end

    it "keys every row by a label the fixture still has" do
      labels = DispatchAnswerCensus.fixture_labels(File.join(root, DispatchAnswerCensus::FIXTURE)).values
      named = pinned.values.flat_map { |signature| signature.fetch("rows").keys.map { |key| key.split(":")[1] } }
      expect(named.uniq - labels).to be_empty
    end
  end

  describe ".compare_signatures" do
    it "names each mutant whose observed signature differs from the pinned one" do
      pinned = { "A" => { "rows" => { "k" => %w[1 2] } }, "B" => { "rows" => {} } }
      observed = { "A" => { "rows" => {} }, "B" => { "rows" => {} } }
      expect(DispatchAnswerCensus.compare_signatures(pinned, observed).join).to start_with("mutant A:")
    end
  end

  describe ".compare_corpus" do
    let(:side) { { "census" => %w[a b], "files" => 3, "name_errors" => {} } }

    it "passes two identical runs" do
      expect(DispatchAnswerCensus.compare_corpus("c", side, side)).to be_empty
    end

    it "fails a census row only one side has" do
      head = side.merge("census" => %w[a c])
      expect(DispatchAnswerCensus.compare_corpus("c", side, head).first).to include("census differs")
    end

    it "fails a NameError on the head" do
      head = side.merge("name_errors" => { "lib/rigor/inference/method_dispatcher/x.rb:1 NameError" => 2 })
      expect(DispatchAnswerCensus.compare_corpus("c", side, head).first).to include("NameError x2")
    end

    it "fails when no file was analysed, or the arms analysed different counts" do
      expect(DispatchAnswerCensus.compare_corpus("c", side.merge("files" => 0),
                                                 side.merge("files" => 0))).not_to be_empty
      expect(DispatchAnswerCensus.compare_corpus("c", side, side.merge("files" => 4))).not_to be_empty
    end
  end
end
