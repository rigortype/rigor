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

  describe "Log.record" do
    # Issue #3995 — a description carrying a raw newline or tab (a multi-line string literal's type
    # description, as in the marcel survey target) split one census row into two and crashed
    # `--classify`'s read-back. The bound method's verbose description carries both raw.
    it "escapes newlines and tabs in the description, so the row reads back as one row" do
      log = DispatchAnswerCensus::Log
      node = Prism.parse("x = 1\n").value.statements.body.first
      value = Rigor::Type::BoundMethod.new(receiver_type: Rigor::Type::Combinator.nominal_of("String"),
                                           method_name: :"a\nb\tc")
      log.path = "f.rb"
      before = log.rows.size
      log.record("try_dispatch", node, nil, value)
      row = log.rows.last
      expect(row).to eq("try_dispatch\tf.rb:1:0\tT(Method<String#a\\nb\\tc>)")
      lines = "#{row}\n".split("\n")
      expect(lines).to eq([row])
      expect(lines.first.split("\t")).to eq(["try_dispatch", "f.rb:1:0", "T(Method<String#a\\nb\\tc>)"])
    ensure
      log.rows.pop(log.rows.size - before)
      log.path = "-"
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

  describe "Classify (ADR-140's --classify)" do
    let(:classify) { DispatchAnswerCensus::Classify }

    def row(cell, answer, entry: "try_dispatch", site: "f:1:1", method: "+")
      "#{entry}\t#{site}\t#{method}\t#{cell}\t#{answer}"
    end

    def classes(base, head) = classify.classify("c", base, head).to_h { |change| [change.site, change.klass] }

    describe ".answer_kind" do
      it "reads a decline, an empty binding and a top-level gradual type as imprecise, bot as bottom, and a nested " \
         "Dynamic as precise" do
        kinds = %w[nil [] T(Dynamic[top]) T(untyped) T(bot) T(Array[Dynamic[top]]) T(Integer)]
                .map { |answer| classify.answer_kind(answer) }
        expect(kinds).to eq(%i[imprecise imprecise imprecise imprecise bottom precise precise])
      end

      it "reads a block binding as imprecise only when every parameter is, at the top level" do
        expect(classify.answer_kind("[T(Integer), T(Dynamic[top])]")).to eq(:precise)
        expect(classify.answer_kind("[T(Dynamic[top]), T(untyped)]")).to eq(:imprecise)
        expect(classify.answer_kind("[T(Hash[Symbol, Dynamic[top]])]")).to eq(:precise)
      end
    end

    describe ".classify" do
      it "classes on the set difference, so a precise answer replaced beside an imprecise one is a LOSS" do
        # The base set already holds a decline (another evaluation of the site); the precise answer turns gradual.
        expect(classes([row("core/precise/multi", "nil"), row("core/precise/multi", "T(Float)")],
                       [row("core/precise/multi", "nil"), row("core/precise/multi", "T(Dynamic[Float])")]))
          .to eq("try_dispatch f:1:1 +" => "LOSS")
      end

      it "classes a precise answer replaced by a precise and an imprecise one as a LOSS" do
        expect(classes([row("core/precise/multi", "T(Integer)")],
                       [row("core/precise/multi", "T(Float)"), row("core/precise/multi", "nil")]))
          .to eq("try_dispatch f:1:1 +" => "LOSS")
      end

      it "classes an added imprecise answer beside a kept precise one as a LOSS" do
        expect(classes([row("core/precise/multi", "T(Integer)")],
                       [row("core/precise/multi", "T(Integer)"), row("core/precise/multi", "nil")]))
          .to eq("try_dispatch f:1:1 +" => "LOSS")
      end

      it "classes imprecise to precise as GAIN, precise to precise as SHIFT, and Dynamic to bot as SHIFT" do
        base = [row("p", "T(Dynamic[top])", site: "a"), row("p", "T(Integer)", site: "b"),
                row("p", "T(Dynamic[top])", site: "c")]
        head = [row("p", "T(Integer)", site: "a"), row("p", "T(Float)", site: "b"), row("p", "T(bot)", site: "c")]
        expect(classes(base, head)).to eq("try_dispatch a +" => "GAIN", "try_dispatch b +" => "SHIFT",
                                          "try_dispatch c +" => "SHIFT")
      end

      it "keeps a call and a call on its receiver chain apart, and reports a changed site in each cell the base " \
         "logged it in" do
        base = [row("core/precise/single", "T(Integer)", method: "i"), row("core/precise/multi", "T(Float)"),
                row("project/precise/multi", "T(Float)")]
        head = [row("core/precise/single", "T(Integer)", method: "i"), row("core/precise/multi", "nil"),
                row("project/precise/multi", "T(Float)")]
        changes = classify.classify("c", base, head)
        expect(changes.map { |c| [c.site, c.cell, c.klass] })
          .to eq([["try_dispatch f:1:1 +", "core/precise/multi", "LOSS"],
                  ["try_dispatch f:1:1 +", "project/precise/multi", "LOSS"]])
      end

      it "compares a site whose cell changed as one site, in its base cell" do
        # The argument turned gradual at head, so the head row is in another cell: still one LOSS, no phantom SHIFT.
        changes = classify.classify("c", [row("core/precise/multi", "T(Integer)")],
                                    [row("core/imprecise/multi", "T(Dynamic[Integer])")])
        expect(changes.map { |c| [c.cell, c.klass] }).to eq([%w[core/precise/multi LOSS]])
      end

      it "reports a site new at head in its head cell" do
        changes = classify.classify("c", [], [row("project/precise/single", "T(Integer)")])
        expect(changes.map { |c| [c.cell, c.klass] }).to eq([%w[project/precise/single GAIN]])
      end

      it "classes on what changed, not on the whole sets: a kept nil beside a changed precise answer is a SHIFT" do
        expect(classes([row("p", "nil"), row("p", "T(Float)")], [row("p", "nil"), row("p", "T(Integer)")]))
          .to eq("try_dispatch f:1:1 +" => "SHIFT")
      end

      it "classes a pair that loses one answer and gains another as a LOSS" do
        expect(classes([row("p", "T(Integer)"), row("p", "T(Dynamic[top])")], [row("p", "nil"), row("p", "T(Float)")]))
          .to eq("try_dispatch f:1:1 +" => "LOSS")
      end

      it "classes a block entry position by position: one parameter turning gradual is a LOSS" do
        block = lambda do |base, head, entry|
          classes([row("p", base, entry: entry)], [row("p", head, entry: entry)]).values
        end
        expect(block.call("[T(Integer), T(String)]", "[T(Integer), T(Dynamic[top])]", "block_param_types"))
          .to eq(%w[LOSS])
        expect(block.call("[T(Integer), T(String)]", "[T(Integer)]", "block_param_types(signature)")).to eq(%w[LOSS])
        signature = lambda do |second|
          "{required: [T(Integer), #{second}], optional: [], rest: nil, trailing: [], keywords: []}"
        end
        expect(block.call(signature.call("T(String)"), signature.call("T(untyped)"), "block_signature")).to eq(%w[LOSS])
        expect(block.call(signature.call("T(String)"), signature.call("T(Symbol)"), "block_signature")).to eq(%w[SHIFT])
        # A return is read whole: one gradual element of a precise Array answer is a SHIFT.
        expect(block.call("[T(Integer), T(String)]", "[T(Integer), T(Dynamic[top])]", "try_dispatch")).to eq(%w[SHIFT])
      end

      it "makes a FIX only from an adjudication on the same corpus, site, cell and head answers" do
        adjudication = { "corpus" => "c", "site" => "try_dispatch f:1:1 +", "cell" => "core/precise/multi",
                         "head" => ["T(Array[Integer])"], "verdict" => "fix", "reason" => "Ruby answers an Array" }
        base = [row("core/precise/multi", "T(String)")]
        fixed = classify.classify("c", base, [row("core/precise/multi", "T(Array[Integer])")], [adjudication])
        drifted = classify.classify("c", base, [row("core/precise/multi", "T(Array[String])")], [adjudication])
        other_corpus = classify.classify("d", base, [row("core/precise/multi", "T(Array[Integer])")], [adjudication])
        expect([fixed, drifted, other_corpus].map { |changes| changes.first.klass }).to eq(%w[FIX SHIFT SHIFT])
        expect(classify.stale_adjudications([adjudication], drifted).first).to start_with("stale adjudication: c ")
        expect(classify.stale_adjudications([adjudication], fixed)).to eq([])
        other_cell = classify.classify("c", [row("core/imprecise/multi", "T(String)")],
                                       [row("core/imprecise/multi", "T(Array[Integer])")], [adjudication])
        expect(other_cell.first).to have_attributes(klass: "SHIFT", adjudication: nil)
      end

      it "keeps an accepted change in its class" do
        adjudication = { "corpus" => "c", "site" => "try_dispatch f:1:1 +", "cell" => "core/precise/multi",
                         "head" => ["nil"], "verdict" => "accept", "reason" => "ADR-140 known loss" }
        changes = classify.classify("c", [row("core/precise/multi", "T(Integer)")], [row("core/precise/multi", "nil")],
                                    [adjudication])
        expect(changes.first).to have_attributes(klass: "LOSS", adjudication: adjudication)
      end
    end

    describe ".report" do
      it "rates unadjudicated multi-overload return LOSS against the base run's sites, and marks a precise cell " \
         "above the limit" do
        base = (1..4).map { |n| row("core/precise/multi", "T(Integer)", site: "f:#{n}:1") } +
               [row("core/precise/single", "T(Integer)", site: "f:9:1"),
                row("core/precise/multi", "[T(Integer)]", entry: "block_param_types", site: "f:8:1")]
        head = [row("core/precise/multi", "nil", site: "f:1:1"), row("core/precise/single", "nil", site: "f:9:1"),
                row("core/precise/multi", "[]", entry: "block_param_types", site: "f:8:1")]
        lines = classify.report("c", classify.classify("c", base, head), base)
        expect(lines[0]).to eq("c: 6 changed sites (FIX 0, LOSS 6, SHIFT 0, GAIN 0); base rows 6, unanchored 0")
        expect(lines[1]).to eq("  cell core/precise: returns FIX 0, LOSS 5, SHIFT 0, GAIN 0; other entries FIX 0, " \
                               "LOSS 1, SHIFT 0, GAIN 0; unadjudicated SHIFT+GAIN 0; LOSS rate 4/4 = 100.00% " \
                               "ABOVE 0.2%")
      end

      it "leaves an accepted LOSS out of the rate and an accepted SHIFT out of the adjudication count" do
        accept = lambda do |site, head|
          { "corpus" => "c", "site" => "try_dispatch #{site} +", "cell" => "core/precise/multi", "head" => [head],
            "verdict" => "accept", "reason" => "ADR-140 known loss" }
        end
        base = [row("core/precise/multi", "T(Integer)", site: "a"), row("core/precise/multi", "T(Integer)", site: "b")]
        head = [row("core/precise/multi", "nil", site: "a"), row("core/precise/multi", "T(Float)", site: "b")]
        changes = classify.classify("c", base, head, [accept.call("a", "nil"), accept.call("b", "T(Float)")])
        expect(classify.report("c", changes, base)[1])
          .to end_with("unadjudicated SHIFT+GAIN 0; LOSS rate 0/2 = 0.00%")
      end

      it "takes the rate's denominator from the base run, not the head" do
        base = { "classified" => (1..4).map { |n| row("core/precise/multi", "T(Integer)", site: "f:#{n}:1") } }
        head = { "classified" => [row("core/precise/multi", "nil", site: "f:1:1")] +
                                 (2..3).map { |n| row("core/precise/multi", "T(Integer)", site: "f:#{n}:1") } }
        _, lines, problems = classify.corpus("c", base, head, [])
        expect(lines[1]).to end_with("LOSS rate 2/4 = 50.00% ABOVE 0.2%")
        expect(problems).to eq(["c: cell core/precise LOSS rate 2/4 = 50.00% ABOVE 0.2%"])
      end

      it "fails a precise cell only above the limit, and never an imprecise one" do
        base = (1..1000).map { |n| row("core/precise/multi", "T(Integer)", site: "f:#{n}:1") } +
               (1..2).map { |n| row("core/imprecise/multi", "T(Integer)", site: "g:#{n}:1") }
        at_limit = base.dup
        at_limit[0] = row("core/precise/multi", "nil", site: "f:1:1")
        at_limit[1] = row("core/precise/multi", "nil", site: "f:2:1")
        imprecise = base[0...1000] + (1..2).map { |n| row("core/imprecise/multi", "nil", site: "g:#{n}:1") }
        problems = ->(head) { classify.corpus("c", { "classified" => base }, { "classified" => head }, [])[2] }
        expect(problems.call(at_limit)).to eq([])
        at_limit[2] = row("core/precise/multi", "nil", site: "f:3:1")
        expect(problems.call(at_limit)).to eq(["c: cell core/precise LOSS rate 3/1000 = 0.30% ABOVE 0.2%"])
        expect(problems.call(imprecise)).to eq([])
      end

      it "fails an unanchored row that resolves to a core multi-overload method, on either run" do
        unanchored = ->(cell, answer) { row("unanchored/#{cell}", answer, site: "f.rb#unanchored") }
        base = { "classified" => [unanchored.call("core/precise/single", "T(Integer)"),
                                  unanchored.call("project/precise/multi", "T(Integer)")] }
        head = { "classified" => base["classified"] + ([unanchored.call("core/imprecise/multi", "nil")] * 2) }
        changes, lines, problems = classify.corpus("c", base, head, [])
        expect(problems).to eq(["c: 2 unanchored row(s) resolve to a core multi-overload method: " \
                                "try_dispatch f.rb#unanchored +"])
        expect(changes.map(&:group).uniq).to eq(["unanchored"])
        expect(lines[0]).to end_with("base rows 2, unanchored 2")
      end

      it "counts only multi-overload try_dispatch sites of the base run" do
        rows = [row("core/precise/multi", "x", site: "a"), row("core/precise/single", "x", site: "b"),
                row("core/precise/multi", "x", site: "c", entry: "block_param_types"),
                row("project/imprecise/multi", "x", site: "d"), row("project/imprecise/multi", "y", site: "d")]
        expect(classify.multi_overload_sites(rows)).to eq("core/precise" => 1, "project/imprecise" => 1)
      end
    end

    describe "the child's cells" do
      let(:environment) { Rigor::Environment.default }

      def context(receiver, method_name, args, environment: self.environment)
        Rigor::Inference::MethodDispatcher::CallContext.build(receiver: receiver, method_name: method_name, args: args,
                                                              environment: environment)
      end

      def nominal(name) = Rigor::Type::Combinator.nominal_of(name)

      it "reads the resolved method's owner and overload count, and any gradual argument as imprecise" do
        untyped = Rigor::Type::Combinator.untyped
        expect(classify.cells_of(context(nominal("Integer"), :+, [nominal("Integer")]))).to eq(["core/precise/multi"])
        expect(classify.cells_of(context(nominal("Integer"), :+, [nominal("Integer"), untyped])))
          .to eq(["core/imprecise/multi"])
        expect(classify.cells_of(context(nominal("Integer"), :bit_length, []))).to eq(["core/precise/single"])
      end

      it "reads a refined or bounded receiver by its base class and a union member by member" do
        union = Rigor::Type::Combinator.union(nominal("Integer"), nominal("NoSuchProjectClass"))
        expect(classify.cells_of(context(Rigor::Type::Combinator.positive_int, :+, [nominal("Integer")])))
          .to eq(["core/precise/multi"])
        expect(classify.cells_of(context(union, :+, []))).to eq(%w[core/precise/multi unresolved/precise/single])
        intersection = Rigor::Type::Combinator.intersection(nominal("Integer"), nominal("NoSuchProjectClass"))
        expect(classify.cells_of(context(intersection, :+, [])))
          .to eq(%w[core/precise/multi unresolved/precise/single])
      end

      it "reads a class object's method on its singleton side" do
        expect(classify.cells_of(context(Rigor::Type::Combinator.singleton_of("Integer"), :sqrt, [nominal("Integer")])))
          .to eq(["core/precise/single"])
      end

      it "reads a method a project signature declares as project, and one it inherits from core as core" do
        Dir.mktmpdir do |dir|
          File.write(File.join(dir, "p.rbs"), "class MyList < Array[Integer]\n  def tally2: () -> Integer\nend\n")
          project = Rigor::Environment.for_project(root: dir, signature_paths: [dir])
          expect(classify.cells_of(context(nominal("MyList"), :tally2, [], environment: project)))
            .to eq(["project/precise/single"])
          expect(classify.cells_of(context(nominal("MyList"), :[], [], environment: project)))
            .to eq(["core/precise/multi"])
        end
      end

      it "fails loudly when the loader no longer answers what it reads" do
        loader = Object.new
        def loader.instance_method(**) = Struct.new(:method_types).new([1, 2])
        expect { classify.method_reading(loader, nominal("Integer"), :+) }.to raise_error(NoMethodError)
      end

      it "anchors a node-less dispatch at the innermost node or label it runs under, and marks one with none" do
        log = DispatchAnswerCensus::Log
        node = Prism.parse("x = 1\nx += 2\n").value.statements.body.last
        log.path = "f.rb"
        rows = lambda do |&block|
          before = log.classified.size
          block.call
          log.classified[before..]
        end
        call = context(nominal("Integer"), :+, [nominal("Integer")])
        expect(rows.call { log.outer(node) { log.classify_row("try_dispatch", "-", "T(Integer)", call) } })
          .to eq(["try_dispatch\tf.rb:2:0\t+\tcore/precise/multi\tT(Integer)"])
        expect(rows.call { log.outer("ivar-seed C @a") { log.classify_row("try_dispatch", "-", "T(Integer)", call) } })
          .to eq(["try_dispatch\tf.rb#ivar-seed C @a\t+\tcore/precise/multi\tT(Integer)"])
        expect(rows.call { log.outer(nil) { log.classify_row("try_dispatch", "-", "T(Integer)", call) } })
          .to eq(["try_dispatch\tf.rb#unanchored\t+\tunanchored/core/precise/multi\tT(Integer)"])
      ensure
        log.path = "-"
      end

      # The four operator-write forms, on an Integer the signature declares.
      def operator_write_corpus(corpus)
        FileUtils.mkdir_p([File.join(corpus, "lib"), File.join(corpus, "sig")])
        File.write(File.join(corpus, ".rigor.yml"), "paths:\n  - lib\nsignature_paths:\n  - sig\n")
        File.write(File.join(corpus, "sig/ops.rbs"), "class Ops\n  def run: (Integer i) -> untyped\nend\n")
        File.write(File.join(corpus, "lib/ops.rb"), <<~RUBY)
          class Ops
            def run(i)
              x = i
              x += i
              y = i
              y *= i
              @a = i
              @a += i
              idx = [i]
              idx[0] += i
              [x, y, @a, idx]
            end
          end
        RUBY
        corpus
      end

      it "anchors each operator-write form at its write, in a child run of this engine" do
        Dir.mktmpdir do |dir|
          scratch = File.realpath(dir)
          engine = File.join(scratch, "engine")
          EngineAllocAB.materialise(EngineAllocAB::WORKTREE, engine, EngineAllocAB::ENGINE_PATHS)
          corpus = operator_write_corpus(File.join(scratch, "corpus"))
          rows = DispatchAnswerCensus.run_child(engine, corpus, nil, [], scratch, cells: true).fetch("classified")
          dispatches = rows.grep(/\Atry_dispatch\t/).map { |line| line.split("\t")[1..3] }.uniq
          expect(dispatches).to include(%w[lib/ops.rb:4:4 + core/precise/multi],
                                        %w[lib/ops.rb:6:4 * core/precise/multi],
                                        %w[lib/ops.rb:8:4 + core/precise/multi],
                                        %w[lib/ops.rb:10:4 + core/precise/multi])
          expect(dispatches.map { |_, _, cell| cell }.grep(/\Aunanchored/)).to eq([])
          # The class-wide ivar pre-pass dispatches `@a += i` outside any typing, at its class and ivar.
          expect(dispatches.map(&:first)).to include("lib/ops.rb#ivar-seed Ops @a")
        end
      end

      it "asks the child for its rows only under --classify" do
        expect(classify.child_env(nil, true)).to eq(classify::ENV_KEY => "1")
        expect(classify.child_env(%w[a.rb], false)).to eq(DispatchAnswerCensus::COVERAGE_ENV => "a.rb")
      end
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
