# frozen_string_literal: true

# The pure parts of `tool/dispatch_answer_census.rb` (ADR-116 WD14 G-C, #3570): the value dump, the fixture keys, a
# mutant's signature, the anchors of the mutation table against this checkout's engine, and the pinned signature
# file. Nothing here runs an engine; `--self-test` does that (its use is in the tool's header).

require "spec_helper"
require "tmpdir"
require "yaml"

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
    it "keys each row by configuration, label, rule and its column order, a dump by its type, any other rule by " \
       "its presence, and leaves out other files" do
      rows = [["lib/parity.rb", 3, 40, "dump.type", "dump_type: P0"],
              ["lib/parity.rb", 3, 11, "dump.type", "dump_type: :r0"],
              ["lib/parity.rb", 9, 1, "call.x", "message text"],
              ["sig/parity.rbs", 1, 1, "rbs.y", "m"]]
      keys = DispatchAnswerCensus.fixture_keys("default", rows, { 3 => "pos_int" })
      expect(keys).to eq("default:pos_int:dump.type:0" => ":r0", "default:pos_int:dump.type:1" => "P0",
                         "default:line9:call.x:0" => "present")
    end
  end

  describe ".signature" do
    it "lists the rows a mutant changed, the census keys whose answers changed, and its NameError sites" do
      clean = { keys: { "a" => "1", "b" => "2" }, census: ["e\tf:1:1\tx", "e\tf:2:1\ty"], name_errors: 0 }
      mutant = { keys: { "a" => "1", "b" => "3", "c" => "4" }, census: ["e\tf:1:1\tx", "e\tf:2:1\tz"],
                 name_errors: 2 }
      expect(DispatchAnswerCensus.signature(clean, mutant))
        .to eq("rows" => { "b" => %w[2 3], "c" => [nil, "4"] }, "census_rows" => 1, "name_errors" => 2)
    end

    it "reads a census key by the set of answers it logged, not how many times" do
      clean = { keys: {}, census: ["e\tf:1:1\tx"], name_errors: 0 }
      mutant = { keys: {}, census: ["e\tf:1:1\tx", "e\tf:1:1\tx"], name_errors: 0 }
      expect(DispatchAnswerCensus.signature(clean, mutant)["census_rows"]).to eq(0)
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
      it "finds mutant #{mutant[:id]}'s anchor once in this engine, and the edit changes the file " \
         "(re-anchoring needs a --self-test run in the same PR)" do
        mutated = DispatchAnswerCensus.apply_mutant(mutant, files)
        expect(mutated).not_to be_empty
        mutated.each { |path, text| expect(text).not_to eq(files.fetch(path)) }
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
      mutant = { id: "noop", find: [[/def block_reach\(resolved, args\)/, "def block_reach(resolved, args)"]] }
      expect { DispatchAnswerCensus.apply_mutant(mutant, files) }.to raise_error(ArgumentError, /changes nothing/)
    end
  end

  describe "the pinned signatures" do
    let(:pinned) { DispatchAnswerCensus.load_signatures }

    it "pins one signature per mutant" do
      expect(pinned.keys).to match_array(DispatchAnswerCensus::MUTANTS.map { |mutant| mutant[:id] })
    end

    it "pins twenty-seven mutants" do
      expect(pinned.size).to eq(27)
    end

    it "pins the control as changing nothing" do
      expect(pinned.fetch("control")).to eq("rows" => {}, "census_rows" => 0, "name_errors" => 0)
    end

    it "pins every other mutant as changing a fixture row" do
      blind = pinned.reject { |id, signature| id == "control" || !signature.fetch("rows").empty? }
      expect(blind.keys).to be_empty
    end

    it "keys every row by a label the fixture still has, or by line for a crash report" do
      labels = DispatchAnswerCensus.fixture_labels(File.join(root, DispatchAnswerCensus::FIXTURE)).values
      # A row off every label is allowed only as an engine crash's report, which names no rule (`rescue-dropped`).
      keys = pinned.values.flat_map { |signature| signature.fetch("rows").keys.map { |key| key.split(":") } }
      named = keys.reject { |_, label, rule| label.start_with?("line") && rule.to_s.empty? }.map { |key| key[1] }
      expect(named.uniq - labels).to be_empty
    end
  end

  describe "the coverage report" do
    it "sums runs and names the lines and arms no run reached" do
      tally = DispatchAnswerCensus::CoverageTally.new(["x.rb"])
      arms = ->(then_count, else_count) { { "1:if/then@1:0" => then_count, "1:if/else@1:0" => else_count } }
      tally.add("x.rb" => { "lines" => [1, 0, nil, 0, 0], "branches" => arms.call(0, 1) })
      tally.add("x.rb" => { "lines" => [0, 2, nil, 0, 0], "branches" => arms.call(0, 0) })
      expect(tally.report.first).to eq("coverage x.rb: 2 of 4 lines and 1 of 2 branch arms never ran\n  " \
                                       "lines: 4-5\n  arms: 1:if/then@1:0")
    end

    it "says when no run loaded a target" do
      expect(DispatchAnswerCensus::CoverageTally.new(["y.rb"]).report).to eq(["coverage y.rb: not loaded by any run"])
    end
  end

  describe "the coverage rule" do
    let(:source) do
      <<~RUBY
        def guarded(x)
          return nil if x.nil?

          x + 1
        rescue StandardError
          0
        end

        def other = 1
      RUBY
    end

    def problems(allow, unreached, stale: false)
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "x.rb"), source)
        tally = DispatchAnswerCensus::CoverageTally.new(["x.rb"])
        lines = Array.new(source.lines.size) { |index| unreached.include?(index + 1) ? 0 : 1 }
        tally.add("x.rb" => { "lines" => lines, "branches" => { "2:if/then@2:2" => 0, "2:if/else@2:2" => 1 } })
        DispatchAnswerCensus.coverage_problems(tally, allow, dir, stale: stale)
      end
    end

    it "fails an unreached line and an unreached arm no entry names" do
      found = problems([], [6])
      expect(found.size).to eq(2)
      expect(found.join("\n")).to include("x.rb:6 line", "x.rb:2 arm 2:if/then@2:2")
    end

    it "passes what an entry names by method and expression, and by a rescue clause" do
      allow = [{ "method" => "guarded", "expression" => "x.nil?", "reason" => "r" },
               { "method" => "guarded", "rescue" => true, "reason" => "r" }]
      expect(problems(allow, [6])).to be_empty
    end

    it "does not let a rescue entry allow a line outside the rescue clause" do
      allow = [{ "method" => "guarded", "rescue" => true, "reason" => "r" },
               { "expression" => "x.nil?", "reason" => "r" }]
      expect(problems(allow, [4]).join).to include("x.rb:4 line")
    end

    it "does not let an entry for one method allow another" do
      allow = [{ "method" => "other", "expression" => "x.nil?", "reason" => "r" }]
      expect(problems(allow, []).join).to include("arm 2:if/then")
    end

    it "fails a stale entry once every corpus ran" do
      allow = [{ "pattern" => "x\\.nil\\?", "reason" => "r" }, { "expression" => "never here", "reason" => "r" }]
      expect(problems(allow, [], stale: true).join).to include("matches nothing unreached")
      expect(problems(allow, [], stale: false)).to be_empty
    end

    it "refuses an entry that names no method, expression or pattern, or gives no reason" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "allow.yml")
        File.write(path, YAML.dump([{ "rescue" => true, "reason" => "r" }]))
        expect { DispatchAnswerCensus.load_allow(path) }.to raise_error(ArgumentError, /names no method/)
        File.write(path, YAML.dump([{ "method" => "m" }]))
        expect { DispatchAnswerCensus.load_allow(path) }.to raise_error(ArgumentError, /without a reason/)
      end
    end

    it "is enforced only for a run over every built-in corpus that asks for it" do
      full = { base: "b", corpora: %w[parity fixtures inference], self_test: true }
      expect(DispatchAnswerCensus.coverage_enforced?(full)).to be true
      expect(DispatchAnswerCensus.coverage_enforced?(full.merge(corpora: %w[parity]))).to be false
      expect(DispatchAnswerCensus.coverage_enforced?(full.merge(base: nil))).to be_nil
      expect(DispatchAnswerCensus.coverage_enforced?(full.merge(self_test: false))).to be_nil
      expect(DispatchAnswerCensus.coverage_enforced?(full.merge(self_test: false, explicit_coverage_targets: true)))
        .to be true
    end

    it "covers the tier, each module under rbs_dispatch/ and the WD14 Inference files the engine has, by default" do
      Dir.mktmpdir do |engine|
        dispatcher = File.join(engine, "lib/rigor/inference/method_dispatcher")
        FileUtils.mkdir_p(File.join(dispatcher, "rbs_dispatch"))
        %w[rbs_dispatch.rb rbs_dispatch/reach.rb rbs_dispatch/method_lookup.rb overload_selector.rb
           ../array_conversion.rb ../slot_landing.rb].each { |file| File.write(File.join(dispatcher, file), "") }
        expect(DispatchAnswerCensus.default_coverage_targets(engine)).to eq(
          %w[lib/rigor/inference/method_dispatcher/rbs_dispatch.rb
             lib/rigor/inference/method_dispatcher/rbs_dispatch/method_lookup.rb
             lib/rigor/inference/method_dispatcher/rbs_dispatch/reach.rb
             lib/rigor/inference/array_conversion.rb]
        )
      end
    end

    it "loads the checked-in allow-list, every entry with a reason and an anchor" do
      expect(DispatchAnswerCensus.load_allow.size).to be_between(1, 30)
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
    let(:side) { { "census" => %w[a b], "files" => 3, "name_errors" => {}, "entries" => { "try_dispatch" => 2 } } }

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

    it "fails a side that logged no census row" do
      empty = side.merge("census" => [], "entries" => {})
      expect(DispatchAnswerCensus.compare_corpus("c", empty, empty).join).to include("logged no census row")
    end

    it "fails a required entry either side never logged" do
      problems = DispatchAnswerCensus.compare_corpus("c", side, side, required: %w[try_dispatch block_signature])
      expect(problems.join).to include("logged nothing for block_signature")
    end

    it "fails an entry only one side logged" do
      head = side.merge("entries" => { "try_dispatch" => 2, "def_declaration" => 1 })
      expect(DispatchAnswerCensus.compare_corpus("c", side, head).join).to include("only one side logged")
    end
  end
end
